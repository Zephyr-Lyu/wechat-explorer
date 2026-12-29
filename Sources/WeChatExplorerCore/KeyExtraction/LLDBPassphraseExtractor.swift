import Darwin
import Foundation

public enum LLDBExtractorError: LocalizedError, Sendable {
    case lldbNotFound
    case executableMissing(URL)
    case noSampleV2Image
    case processExitedWithoutKey(exitCode: Int32, detail: String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .lldbNotFound:
            return "未检测到 /usr/bin/lldb，请先安装 Xcode Command Line Tools（xcode-select --install）。"
        case .executableMissing(let url):
            return "找不到微信临时副本可执行文件：\(url.path)"
        case .noSampleV2Image:
            return "未在 msg/attach 中找到 V2 图片样本（.dat），请先在微信里点开几张图片。"
        case .processExitedWithoutKey(let code, let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "微信临时副本已退出（退出码 \(code)），未捕获到密钥。"
            }
            return "未捕获到密钥（退出码 \(code)）：\(trimmed)"
        case .timedOut:
            return "等待超时（180 秒），未捕获到密钥。"
        }
    }
}

public struct CapturedKeyMaterial: Sendable {
    public let passphrase: Data?
    public let matchedRawKeys: [String: DatabaseKey]
    public let imageAESKeyHex: String?
    public let imageXORKey: UInt8?

    public init(
        passphrase: Data?,
        matchedRawKeys: [String: DatabaseKey] = [:],
        imageAESKeyHex: String? = nil,
        imageXORKey: UInt8? = nil
    ) {
        self.passphrase = passphrase
        self.matchedRawKeys = matchedRawKeys
        self.imageAESKeyHex = imageAESKeyHex
        self.imageXORKey = imageXORKey
    }
}

/// Captures WeChat 4.1.10+/4.2.1 secrets by launching the non-sandboxed ad-hoc `get-task-allow`
/// `WeChatShadow.app` under `/usr/bin/lldb` and breaking on CommonCrypto exported symbols:
/// - `CCKeyDerivationPBKDF`: 32-byte DB master passphrase
/// - `CCCrypt` / `CCCryptorCreate`: 16-byte V2 image AES-128-ECB key
public final class LLDBPassphraseExtractor: @unchecked Sendable {
    private let lock = NSLock()
    private var lldbProcess: Process?
    private var scriptURL: URL?
    private var isCancelled = false

    public init() {}

    public func cancel() {
        let (proc, script): (Process?, URL?) = lock.withLock {
            isCancelled = true
            let pair = (lldbProcess, scriptURL)
            lldbProcess = nil
            scriptURL = nil
            return pair
        }
        if let proc, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
        if let script {
            try? FileManager.default.removeItem(at: script)
        }
    }

    public func capture(
        shadowAppURL: URL,
        targetDatabases: [String: (url: URL, saltHex: String)],
        attachURL: URL? = nil,
        timeoutSeconds: TimeInterval = 180,
        containerDataURL: URL? = nil
    ) async throws -> CapturedKeyMaterial {
        let sampleImage = attachURL.flatMap { WeChatImageDecoder.findSampleV2CiphertextBlock(in: $0) }
        let globalXOR = attachURL.flatMap { WeChatImageDecoder.inferGlobalXORKey(in: $0) }

        return try await runLLDBCapture(
            shadowAppURL: shadowAppURL,
            targetDatabases: targetDatabases,
            sampleV2FirstBlock: sampleImage?.firstBlock,
            globalXOR: globalXOR,
            requireDBKey: true,
            requireImageKey: false,
            timeoutSeconds: timeoutSeconds,
            containerDataURL: containerDataURL
        )
    }

    public func captureImageAESKey(
        shadowAppURL: URL,
        attachURL: URL,
        timeoutSeconds: TimeInterval = 180,
        containerDataURL: URL? = nil
    ) async throws -> (aesKeyHex: String, xorKey: UInt8?) {
        guard let sampleImage = WeChatImageDecoder.findSampleV2CiphertextBlock(in: attachURL) else {
            throw LLDBExtractorError.noSampleV2Image
        }
        let globalXOR = WeChatImageDecoder.inferGlobalXORKey(in: attachURL)
        let captured = try await runLLDBCapture(
            shadowAppURL: shadowAppURL,
            targetDatabases: [:],
            sampleV2FirstBlock: sampleImage.firstBlock,
            globalXOR: globalXOR,
            requireDBKey: false,
            requireImageKey: true,
            timeoutSeconds: timeoutSeconds,
            containerDataURL: containerDataURL
        )
        guard let aesHex = captured.imageAESKeyHex else {
            throw LLDBExtractorError.processExitedWithoutKey(exitCode: 0, detail: "未触发图片 AES 解密")
        }
        return (aesHex, captured.imageXORKey)
    }

    private func runLLDBCapture(
        shadowAppURL: URL,
        targetDatabases: [String: (url: URL, saltHex: String)],
        sampleV2FirstBlock: Data?,
        globalXOR: UInt8?,
        requireDBKey: Bool,
        requireImageKey: Bool,
        timeoutSeconds: TimeInterval,
        containerDataURL: URL?
    ) async throws -> CapturedKeyMaterial {
        let lldbPath = "/usr/bin/lldb"
        guard FileManager.default.isExecutableFile(atPath: lldbPath) else {
            throw LLDBExtractorError.lldbNotFound
        }
        let executableURL = shadowAppURL.appendingPathComponent("Contents/MacOS/WeChat")
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw LLDBExtractorError.executableMissing(executableURL)
        }

        let resolvedContainerDataURL = containerDataURL
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data", isDirectory: true)
        let containerDataPath = resolvedContainerDataURL.path

        lock.withLock { isCancelled = false }

        // Architecture-specific ABI registers:
        // CCKeyDerivationPBKDF(alg, password, passwordLen, salt, saltLen, ...)
        //   x86_64: rsi=password, rdx=passwordLen(32), r8=saltLen(16)
        //   arm64:  x1=password,  x2=passwordLen(32),  x4=saltLen(16)
        // CCCrypt / CCCryptorCreate(op, alg, options, key, keyLength, ...)
        //   x86_64: rsi=alg(0=AES), rcx=key, r8=keyLength(16)
        //   arm64:  x1=alg(0=AES),  x3=key,  x4=keyLength(16)
        #if arch(arm64)
        let pbkdfReg = "$x1"
        let pbkdfCond = "$x2 == 32 && $x4 == 16"
        let aesReg = "$x3"
        let aesCond = "$x1 == 0 && $x4 == 16"
        #else
        let pbkdfReg = "$rsi"
        let pbkdfCond = "$rdx == 32 && $r8 == 16"
        let aesReg = "$rcx"
        let aesCond = "$rsi == 0 && $r8 == 16"
        #endif

        var lines: [String] = [
            "settings set target.preload-symbols false",
            "settings set auto-confirm true",
            "settings append target.env-vars HOME=\"\(containerDataPath)\"",
            "settings append target.env-vars CFFIXED_USER_HOME=\"\(containerDataPath)\"",
            "process handle SIGPIPE -p true -s false -n false",
            "process handle SIGUSR1 -p true -s false -n false",
            "process handle SIGUSR2 -p true -s false -n false",
            "target create \"\(executableURL.path)\""
        ]

        if requireDBKey {
            lines.append("breakpoint set -n CCKeyDerivationPBKDF -c '\(pbkdfCond)' -G true -C \"memory read --size 1 --count 32 --format x \(pbkdfReg)\"")
        }
        if sampleV2FirstBlock != nil {
            lines.append("breakpoint set -n CCCrypt -c '\(aesCond)' -G true -C \"memory read --size 1 --count 16 --format x \(aesReg)\"")
            lines.append("breakpoint set -n CCCryptorCreate -c '\(aesCond)' -G true -C \"memory read --size 1 --count 16 --format x \(aesReg)\"")
        }
        lines.append("run")

        let tempScript = FileManager.default.temporaryDirectory
            .appendingPathComponent("wechat-explorer-lldb-\(UUID().uuidString).lldb")
        try lines.joined(separator: "\n").data(using: .utf8)?.write(to: tempScript, options: .atomic)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lldbPath)
        process.arguments = ["-b", "-s", tempScript.path]
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        lock.withLock {
            self.lldbProcess = process
            self.scriptURL = tempScript
        }

        defer {
            cancel()
        }

        let referenceDB: (relPath: String, url: URL, salt: Data)? = {
            if let entry = targetDatabases["contact/contact.db"],
               let salt = Data(hexString: entry.saltHex) {
                return ("contact/contact.db", entry.url, salt)
            }
            if let first = targetDatabases.first,
               let salt = Data(hexString: first.value.saltHex) {
                return (first.key, first.value.url, salt)
            }
            return nil
        }()

        return try await withCheckedThrowingContinuation { continuation in
            let state = CaptureStreamState(
                referenceDB: referenceDB,
                targetDatabases: targetDatabases,
                sampleV2FirstBlock: sampleV2FirstBlock,
                globalXOR: globalXOR,
                requireDBKey: requireDBKey,
                requireImageKey: requireImageKey
            )

            let finish: @Sendable (Result<CapturedKeyMaterial, Error>) -> Void = { [weak self] result in
                guard state.tryComplete() else { return }
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                self?.cancel()
                continuation.resume(with: result)
            }

            let timeoutItem = DispatchWorkItem {
                finish(.failure(LLDBExtractorError.timedOut))
            }
            let cancelTimeout = SendableTimerCanceller(item: timeoutItem)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                if let text = String(data: chunk, encoding: .utf8) {
                    if let captured = state.appendAndCheck(text) {
                        cancelTimeout.cancel()
                        finish(.success(captured))
                    }
                }
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                if let text = String(data: chunk, encoding: .utf8) {
                    state.appendStderr(text)
                }
            }

            process.terminationHandler = { proc in
                cancelTimeout.cancel()
                let cancelled = self.lock.withLock { self.isCancelled }
                if cancelled {
                    finish(.failure(CancellationError()))
                } else {
                    let detail = state.summaryErrorText()
                    finish(.failure(LLDBExtractorError.processExitedWithoutKey(exitCode: proc.terminationStatus, detail: detail)))
                }
            }

            do {
                try process.run()
            } catch {
                cancelTimeout.cancel()
                finish(.failure(error))
            }
        }
    }

    /// Parses one or more fixed-size hexdump blocks emitted by
    /// `memory read --size 1 --count <byteCount> --format x <reg>`.
    public static func parseHexDump(_ text: String, byteCount: Int = 32) -> [Data] {
        guard byteCount > 0 else { return [] }
        var candidates: [Data] = []
        var currentBytes: [UInt8] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colonIdx = line.firstIndex(of: ":"),
                  line.hasPrefix("0x") else {
                if currentBytes.count == byteCount {
                    candidates.append(Data(currentBytes))
                }
                currentBytes.removeAll(keepingCapacity: true)
                continue
            }

            let hexPart = line[line.index(after: colonIdx)...]
            var parsedAny = false
            for token in hexPart.split(whereSeparator: { $0.isWhitespace }) {
                if token.hasPrefix("0x"), token.count == 4,
                   let byte = UInt8(token.dropFirst(2), radix: 16) {
                    currentBytes.append(byte)
                    parsedAny = true
                } else {
                    break
                }
            }
            if !parsedAny {
                if currentBytes.count == byteCount {
                    candidates.append(Data(currentBytes))
                }
                currentBytes.removeAll(keepingCapacity: true)
            } else if currentBytes.count >= byteCount {
                candidates.append(Data(currentBytes.prefix(byteCount)))
                currentBytes.removeAll(keepingCapacity: true)
            }
        }

        if currentBytes.count == byteCount {
            candidates.append(Data(currentBytes))
        }
        return candidates
    }

    private final class SendableTimerCanceller: @unchecked Sendable {
        private let item: DispatchWorkItem
        init(item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }

    private final class CaptureStreamState: @unchecked Sendable {
        private let lock = NSLock()
        private let referenceDB: (relPath: String, url: URL, salt: Data)?
        private let targetDatabases: [String: (url: URL, saltHex: String)]
        private let sampleV2FirstBlock: Data?
        private let globalXOR: UInt8?
        private let requireDBKey: Bool
        private let requireImageKey: Bool

        private var stdoutBuffer = ""
        private var stderrBuffer = ""
        private var tested32: Set<String> = []
        private var tested16: Set<String> = []
        private var foundPassphrase: Data?
        private var foundRawKeys: [String: DatabaseKey] = [:]
        private var foundImageAESHex: String?
        private var completed = false

        init(
            referenceDB: (relPath: String, url: URL, salt: Data)?,
            targetDatabases: [String: (url: URL, saltHex: String)],
            sampleV2FirstBlock: Data?,
            globalXOR: UInt8?,
            requireDBKey: Bool,
            requireImageKey: Bool
        ) {
            self.referenceDB = referenceDB
            self.targetDatabases = targetDatabases
            self.sampleV2FirstBlock = sampleV2FirstBlock
            self.globalXOR = globalXOR
            self.requireDBKey = requireDBKey
            self.requireImageKey = requireImageKey
        }

        func tryComplete() -> Bool {
            lock.withLock {
                if completed { return false }
                completed = true
                return true
            }
        }

        func appendStderr(_ text: String) {
            lock.withLock {
                stderrBuffer.append(text)
                if stderrBuffer.count > 4000 {
                    stderrBuffer = String(stderrBuffer.suffix(4000))
                }
            }
        }

        func summaryErrorText() -> String {
            lock.withLock {
                let errLines = stderrBuffer.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                if let last = errLines.last {
                    return last
                }
                let outLines = stdoutBuffer.components(separatedBy: .newlines).filter {
                    $0.contains("error:") || $0.contains("exited with status") || $0.contains("attach failed")
                }
                return outLines.last ?? ""
            }
        }

        func appendAndCheck(_ text: String) -> CapturedKeyMaterial? {
            let (new32, new16): ([Data], [Data]) = lock.withLock {
                stdoutBuffer.append(text)
                let c32 = requireDBKey
                    ? LLDBPassphraseExtractor.parseHexDump(stdoutBuffer, byteCount: 32)
                        .filter { tested32.insert($0.hexString).inserted }
                    : []
                let c16 = sampleV2FirstBlock != nil
                    ? LLDBPassphraseExtractor.parseHexDump(stdoutBuffer, byteCount: 16)
                        .filter { tested16.insert($0.hexString).inserted }
                    : []
                if stdoutBuffer.count > 12_288 {
                    stdoutBuffer = String(stdoutBuffer.suffix(3_072))
                }
                return (c32, c16)
            }

            if let sampleV2FirstBlock {
                for candidate in new16 {
                    if WeChatImageDecoder.verifyV2AESKey(candidate, againstFirstBlock: sampleV2FirstBlock) {
                        lock.withLock {
                            if foundImageAESHex == nil {
                                foundImageAESHex = candidate.hexString
                            }
                        }
                        break
                    }
                }
            }

            if requireDBKey, let referenceDB {
                for candidate in new32 {
                    if let derived = SQLCipherVerifier.deriveEncKey(passphrase: candidate, salt: referenceDB.salt),
                       SQLCipherVerifier.verifyDatabaseFile(encKeyHex: derived.hexString, at: referenceDB.url) {
                        lock.withLock {
                            foundPassphrase = candidate
                        }
                        break
                    }
                    let candHex = candidate.hexString
                    for (relPath, entry) in targetDatabases {
                        if SQLCipherVerifier.verifyDatabaseFile(encKeyHex: candHex, at: entry.url) {
                            lock.withLock {
                                foundRawKeys[relPath] = DatabaseKey(relativePath: relPath, encKeyHex: candHex, saltHex: entry.saltHex)
                            }
                            break
                        }
                    }
                }
            }

            return lock.withLock {
                let dbSatisfied = !requireDBKey || foundPassphrase != nil || !foundRawKeys.isEmpty
                let imageSatisfied = !requireImageKey || foundImageAESHex != nil
                guard dbSatisfied && imageSatisfied else { return nil }
                return CapturedKeyMaterial(
                    passphrase: foundPassphrase,
                    matchedRawKeys: foundRawKeys,
                    imageAESKeyHex: foundImageAESHex,
                    imageXORKey: globalXOR
                )
            }
        }
    }
}

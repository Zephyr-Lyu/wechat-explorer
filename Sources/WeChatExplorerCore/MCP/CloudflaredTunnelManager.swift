import Darwin
import Foundation

public enum TunnelState: Equatable, Sendable {
    case stopped
    case starting
    case running(publicURL: String)
    case failed(String)
}

/// Manages a `cloudflared tunnel --url http://127.0.0.1:<port>` quick-tunnel process
/// coupled to the MCP server lifecycle.
public final class CloudflaredTunnelManager: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var isStopping = false
    private var activeRunId: UUID?

    public init() {}

    deinit {
        stop()
    }

    public static func findBinaryURL() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/local/bin/cloudflared",
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
            "/usr/bin/cloudflared",
            "\(home)/.local/bin/cloudflared",
            "\(home)/bin/cloudflared"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }

        // Fallback via login shell for custom PATH locations
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-lc", "command -v cloudflared"]
        let pipe = Pipe()
        shell.standardOutput = pipe
        shell.standardError = FileHandle.nullDevice
        do {
            try shell.run()
            shell.waitUntilExit()
            if shell.terminationStatus == 0 {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let resolved = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !resolved.isEmpty, fm.isExecutableFile(atPath: resolved) {
                    return URL(fileURLWithPath: resolved)
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    public static func parseTunnelURL(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "https://[a-zA-Z0-9-]+\\.trycloudflare\\.com", options: []) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    public func start(
        localPort: UInt16,
        onStateChange: @escaping @Sendable (TunnelState) -> Void
    ) {
        stop()

        guard let binaryURL = Self.findBinaryURL() else {
            onStateChange(.failed("未找到 cloudflared"))
            return
        }

        let runId = UUID()
        let proc = Process()
        proc.executableURL = binaryURL
        // Explicitly target IPv4 loopback to match MCPHTTPServer's 127.0.0.1 listener
        proc.arguments = ["tunnel", "--url", "http://127.0.0.1:\(localPort)", "--no-autoupdate"]
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let parserState = StreamParseState(runId: runId)

        lock.withLock {
            isStopping = false
            activeRunId = runId
            process = proc
            stdoutPipe = outPipe
            stderrPipe = errPipe
        }

        onStateChange(.starting)

        let handleChunk: @Sendable (Data) -> Void = { [weak self] data in
            guard let self, !data.isEmpty else { return }
            let isCurrent = self.lock.withLock { self.activeRunId == runId && !self.isStopping }
            guard isCurrent else { return }
            let text = String(decoding: data, as: UTF8.self)
            if let url = parserState.appendAndFindURL(text) {
                onStateChange(.running(publicURL: url))
            }
        }

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            handleChunk(handle.availableData)
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            handleChunk(handle.availableData)
        }

        proc.terminationHandler = { [weak self] finishedProc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            let shouldReport: Bool = self.lock.withLock {
                guard self.activeRunId == runId else { return false }
                let wasStopping = self.isStopping
                self.process = nil
                self.stdoutPipe = nil
                self.stderrPipe = nil
                self.activeRunId = nil
                return !wasStopping
            }
            if shouldReport {
                let errSummary = parserState.lastErrorLine() ?? "隧道已退出（\(finishedProc.terminationStatus)）"
                onStateChange(.failed(errSummary))
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            lock.withLock {
                if activeRunId == runId {
                    process = nil
                    stdoutPipe = nil
                    stderrPipe = nil
                    activeRunId = nil
                }
            }
            onStateChange(.failed(error.localizedDescription))
        }
    }

    public func stop() {
        let (proc, outPipe, errPipe): (Process?, Pipe?, Pipe?) = lock.withLock {
            isStopping = true
            activeRunId = nil
            let result = (process, stdoutPipe, stderrPipe)
            process = nil
            stdoutPipe = nil
            stderrPipe = nil
            return result
        }

        outPipe?.fileHandleForReading.readabilityHandler = nil
        errPipe?.fileHandleForReading.readabilityHandler = nil

        if let proc, proc.isRunning {
            let pid = proc.processIdentifier
            proc.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private final class StreamParseState: @unchecked Sendable {
        let runId: UUID
        private let lock = NSLock()
        private var buffer = ""
        private var emittedURL = false

        init(runId: UUID) {
            self.runId = runId
        }

        func appendAndFindURL(_ text: String) -> String? {
            lock.withLock {
                buffer.append(text)
                if buffer.count > 16_384 {
                    buffer = String(buffer.suffix(8_192))
                }
                guard !emittedURL, let url = CloudflaredTunnelManager.parseTunnelURL(from: buffer) else {
                    return nil
                }
                emittedURL = true
                return url
            }
        }

        func lastErrorLine() -> String? {
            lock.withLock {
                let lines = buffer.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                return lines.last(where: { $0.localizedCaseInsensitiveContains("err") || $0.localizedCaseInsensitiveContains("fail") })
            }
        }
    }
}

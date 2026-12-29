import Darwin
import Foundation

public enum MachScanError: LocalizedError, Sendable {
    case taskForPidFailed(kern_return_t)

    public var errorDescription: String? {
        switch self {
        case .taskForPidFailed(let kr):
            return "无法附加到微信临时副本进程（task_for_pid 错误码 \(kr)）。请确认系统未阻止调试，或使用手动导入 keys.json。"
        }
    }
}

public struct MemoryScanResult: Sendable {
    public let matchedDatabaseKeys: [String: DatabaseKey]
    public let imageAESKeyHex: String?
    public let scannedBytes: Int64

    public init(
        matchedDatabaseKeys: [String: DatabaseKey],
        imageAESKeyHex: String? = nil,
        scannedBytes: Int64 = 0
    ) {
        self.matchedDatabaseKeys = matchedDatabaseKeys
        self.imageAESKeyHex = imageAESKeyHex
        self.scannedBytes = scannedBytes
    }
}

/// Scans readable, non-executable virtual memory regions of a debuggable macOS process
/// for SQLCipher 4 raw key literals (`x'<64hex_enc_key><32hex_salt>'`) and validates
/// matches against database page-1 salts and HMAC-SHA512 checksums.
public final class MachMemoryScanner: Sendable {
    private static let chunkSize = 2 * 1024 * 1024 // 2 MB
    private static let overlapSize = 128

    public init() {}

    /// Discovers database files and their 16-byte salts under `dbStorageURL`.
    public static func discoverDatabaseSalts(in dbStorageURL: URL) -> [String: (url: URL, saltHex: String)] {
        let subdirs = ["contact", "session", "message", "head_image"]
        var result: [String: (URL, String)] = [:]
        let fm = FileManager.default
        for subdir in subdirs {
            let dirURL = dbStorageURL.appendingPathComponent(subdir, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items where url.pathExtension == "db" {
                let relPath = "\(subdir)/\(url.lastPathComponent)"
                if let saltHex = DatabaseKey.readSaltHex(from: url) {
                    result[relPath] = (url, saltHex)
                }
            }
        }
        return result
    }

    /// Scans `pid` memory for keys matching the target database salts.
    public func scanProcess(
        pid: pid_t,
        targetDatabases: [String: (url: URL, saltHex: String)],
        sampleV2ImageURL: URL? = nil,
        existingKeys: [String: DatabaseKey] = [:]
    ) throws -> MemoryScanResult {
        var task: mach_port_t = 0
        let kr = task_for_pid(mach_task_self_, pid, &task)
        guard kr == KERN_SUCCESS else {
            throw MachScanError.taskForPidFailed(kr)
        }
        defer {
            mach_port_deallocate(mach_task_self_, task)
        }

        // Index remaining target databases by salt hex for O(1) matching
        var remainingBySalt: [String: [(relPath: String, url: URL)]] = [:]
        for (relPath, entry) in targetDatabases where existingKeys[relPath] == nil {
            remainingBySalt[entry.saltHex.lowercased(), default: []].append((relPath, entry.url))
        }

        var matched = existingKeys
        var scannedBytes: Int64 = 0
        var imageCandidates: Set<String> = []
        let sampleV2Data = sampleV2ImageURL.flatMap { try? Data(contentsOf: $0) }
        var verifiedImageKeyHex: String?

        var address: mach_vm_address_t = 0
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)

        while true {
            var regionSize: mach_vm_size_t = 0
            var info = vm_region_basic_info_data_64_t()
            var infoCount = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.stride / MemoryLayout<natural_t>.stride)
            var objectName: mach_port_t = 0

            let regionResult = withUnsafeMutablePointer(to: &info) { infoPtr in
                infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { intPtr in
                    mach_vm_region(
                        task,
                        &address,
                        &regionSize,
                        VM_REGION_BASIC_INFO_64,
                        intPtr,
                        &infoCount,
                        &objectName
                    )
                }
            }
            if regionResult != KERN_SUCCESS {
                break
            }

            let isReadable = (info.protection & VM_PROT_READ) != 0
            let isExecutable = (info.protection & VM_PROT_EXECUTE) != 0
            let maxRegionToScan: mach_vm_size_t = 256 * 1024 * 1024 // guard against giant mapped files

            if isReadable && !isExecutable && regionSize > 0 && regionSize <= maxRegionToScan {
                var offset: mach_vm_size_t = 0
                while offset < regionSize {
                    let readLen = min(mach_vm_size_t(Self.chunkSize), regionSize - offset)
                    var bytesRead: mach_vm_size_t = 0
                    let readStatus = buffer.withUnsafeMutableBytes { bufRaw in
                        mach_vm_read_overwrite(
                            task,
                            address + offset,
                            readLen,
                            mach_vm_address_t(UInt(bitPattern: bufRaw.baseAddress)),
                            &bytesRead
                        )
                    }
                    if readStatus == KERN_SUCCESS && bytesRead > 0 {
                        let count = Int(bytesRead)
                        scannedBytes += Int64(count)
                        buffer.withUnsafeBufferPointer { bufPtr in
                            let slice = UnsafeBufferPointer(start: bufPtr.baseAddress, count: count)
                            if !remainingBySalt.isEmpty {
                                Self.scanForSQLCipherKeys(
                                    in: slice,
                                    remainingBySalt: &remainingBySalt,
                                    matched: &matched
                                )
                            }
                            if verifiedImageKeyHex == nil, sampleV2Data != nil {
                                Self.collectImageKeyCandidates(in: slice, into: &imageCandidates)
                            }
                        }
                    }
                    if readLen < mach_vm_size_t(Self.chunkSize) {
                        break
                    }
                    offset += readLen - mach_vm_size_t(Self.overlapSize)
                }
            }

            if address > UInt64.max - regionSize {
                break
            }
            address += regionSize

            if remainingBySalt.isEmpty && (sampleV2Data == nil || verifiedImageKeyHex != nil) {
                break
            }
        }

        // Validate candidate V2 image AES keys against a real .dat file if available
        if let sampleV2Data, !imageCandidates.isEmpty {
            for candidate in imageCandidates {
                let keyData = candidate.utf8.count == 16
                    ? Data(candidate.utf8)
                    : (Data(hexString: candidate) ?? Data())
                guard keyData.count == 16 else { continue }
                if (try? WeChatImageDecoder.decode(sampleV2Data, v2AESKey: keyData)) != nil {
                    verifiedImageKeyHex = keyData.hexString
                    break
                }
            }
        }

        return MemoryScanResult(
            matchedDatabaseKeys: matched,
            imageAESKeyHex: verifiedImageKeyHex,
            scannedBytes: scannedBytes
        )
    }

    /// Scans a raw byte buffer for `x'<96 hex chars>'` SQLCipher raw key literals.
    static func scanForSQLCipherKeys(
        in buffer: UnsafeBufferPointer<UInt8>,
        remainingBySalt: inout [String: [(relPath: String, url: URL)]],
        matched: inout [String: DatabaseKey]
    ) {
        let patternLength = 99 // x' + 96 hex + '
        let count = buffer.count
        guard count >= patternLength, let base = buffer.baseAddress else { return }

        var i = 0
        let limit = count - patternLength
        while i <= limit {
            let b0 = base[i]
            // Match 'x' (0x78) or 'X' (0x58) followed by '\'' (0x27)
            if (b0 == 0x78 || b0 == 0x58) && base[i + 1] == 0x27 && base[i + 98] == 0x27 {
                var allHex = true
                for j in 2..<98 {
                    if !isASCIIHex(base[i + j]) {
                        allHex = false
                        break
                    }
                }
                if allHex {
                    let encBytes = UnsafeBufferPointer(start: base + i + 2, count: 64)
                    let saltBytes = UnsafeBufferPointer(start: base + i + 66, count: 32)
                    let saltHex = String(decoding: saltBytes, as: UTF8.self).lowercased()
                    if let targets = remainingBySalt[saltHex] {
                        let encHex = String(decoding: encBytes, as: UTF8.self).lowercased()
                        var verifiedPaths: Set<String> = []
                        for target in targets {
                            if SQLCipherVerifier.verifyDatabaseFile(encKeyHex: encHex, at: target.url) {
                                matched[target.relPath] = DatabaseKey(
                                    relativePath: target.relPath,
                                    encKeyHex: encHex,
                                    saltHex: saltHex
                                )
                                verifiedPaths.insert(target.relPath)
                            }
                        }
                        if !verifiedPaths.isEmpty {
                            let leftovers = targets.filter { !verifiedPaths.contains($0.relPath) }
                            if leftovers.isEmpty {
                                remainingBySalt.removeValue(forKey: saltHex)
                            } else {
                                remainingBySalt[saltHex] = leftovers
                            }
                        }
                    }
                    i += patternLength
                    continue
                }
            }
            i += 1
        }
    }

    /// Collects plausible 16-char ASCII lowercase alphanumeric image AES key candidates (bounded).
    static func collectImageKeyCandidates(
        in buffer: UnsafeBufferPointer<UInt8>,
        into candidates: inout Set<String>
    ) {
        guard candidates.count < 5_000, let base = buffer.baseAddress, buffer.count >= 18 else { return }
        var i = 1
        let limit = buffer.count - 17
        while i < limit {
            if !isLowerHexOrAlnum(base[i - 1]) && isLowerHex(base[i]) {
                var ok = true
                for j in 0..<16 {
                    if !isLowerHex(base[i + j]) {
                        ok = false
                        break
                    }
                }
                if ok && !isLowerHexOrAlnum(base[i + 16]) {
                    let slice = UnsafeBufferPointer(start: base + i, count: 16)
                    let str = String(decoding: slice, as: UTF8.self)
                    candidates.insert(str)
                    if candidates.count >= 5_000 { return }
                    i += 17
                    continue
                }
            }
            i += 1
        }
    }

    private static func isASCIIHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x61 && byte <= 0x66)
            || (byte >= 0x41 && byte <= 0x46)
    }

    private static func isLowerHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func isLowerHexOrAlnum(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
    }
}

import CryptoKit
import Foundation

public enum MediaLocator {
    public static func md5Hex(_ string: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts candidate image identifiers (32-char hex MD5s and `<local_id>_<create_time>` stems)
    /// from a WeChat 4.x `packed_info_data` protobuf blob, deduplicated and preserving priority order.
    public static func extractCandidatesFromPackedInfo(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        var candidates: [String] = []
        func add(_ value: String) {
            let lower = value.lowercased()
            if !lower.isEmpty && !candidates.contains(lower) {
                candidates.append(lower)
            }
        }

        // 1. Protobuf field marker commonly used by WeChat 4.x for image MD5
        let marker: [UInt8] = [0x12, 0x22, 0x0A, 0x20]
        if let markerRange = data.range(of: Data(marker)) {
            let start = markerRange.upperBound
            if data.distance(from: start, to: data.endIndex) >= 32 {
                let end = data.index(start, offsetBy: 32)
                let slice = data[start..<end]
                if slice.allSatisfy(isASCIIHexByte) {
                    add(String(decoding: slice, as: UTF8.self))
                }
            }
        }

        // 2. All other contiguous standalone 32-byte ASCII hex strings
        let bytes = Array(data)
        if bytes.count >= 32 {
            var i = 0
            let limit = bytes.count - 32
            while i <= limit {
                if isASCIIHexByte(bytes[i]) {
                    var ok = true
                    for j in 1..<32 where !isASCIIHexByte(bytes[i + j]) {
                        ok = false
                        i += j
                        break
                    }
                    if ok {
                        let prevIsHex = i > 0 && isASCIIHexByte(bytes[i - 1])
                        let nextIsHex = (i + 32) < bytes.count && isASCIIHexByte(bytes[i + 32])
                        if !prevIsHex && !nextIsHex {
                            add(String(decoding: bytes[i..<(i + 32)], as: UTF8.self))
                        }
                        i += 32
                        continue
                    }
                }
                i += 1
            }
        }

        // 3. Standalone ASCII `<digits>_<digits>` tokens (e.g. `4_1700001234` matching WeChat 4.2.1 `_t.dat` files)
        var i = 0
        while i < bytes.count {
            if isASCIIDigit(bytes[i]) {
                let start = i
                var firstLen = 0
                while i < bytes.count && isASCIIDigit(bytes[i]) {
                    firstLen += 1
                    i += 1
                }
                if firstLen >= 1 && firstLen <= 10 && i < bytes.count && bytes[i] == 0x5F { // '_'
                    let underscoreIdx = i
                    i += 1
                    var secondLen = 0
                    while i < bytes.count && isASCIIDigit(bytes[i]) {
                        secondLen += 1
                        i += 1
                    }
                    let prevIsAlnum = start > 0 && isASCIIAlnumOrUnderscore(bytes[start - 1])
                    let nextIsAlnum = i < bytes.count && isASCIIAlnumOrUnderscore(bytes[i])
                    if secondLen >= 9 && secondLen <= 12 && !prevIsAlnum && !nextIsAlnum {
                        add(String(decoding: bytes[start..<i], as: UTF8.self))
                    } else if secondLen == 0 {
                        i = underscoreIdx + 1
                    }
                }
                continue
            }
            i += 1
        }

        return candidates
    }

    /// Extracts a 32-char lowercase hex image MD5 (or fallback stem) from WeChat 4.x `packed_info_data` protobuf blob.
    public static func extractMD5FromPackedInfo(_ data: Data) -> String? {
        let candidates = extractCandidatesFromPackedInfo(data)
        return candidates.first(where: { $0.count == 32 }) ?? candidates.first
    }

    private static func isASCIIHexByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x61 && byte <= 0x66)
            || (byte >= 0x41 && byte <= 0x46)
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    private static func isASCIIAlnumOrUnderscore(_ byte: UInt8) -> Bool {
        isASCIIHexByte(byte)
            || (byte >= 0x67 && byte <= 0x7A)
            || (byte >= 0x47 && byte <= 0x5A)
            || byte == 0x5F
    }

    /// Locates an image inside a resolved `msg/attach/<dir1>/<dir2>/[Img/]` directory from `hardlink.db`.
    public static func locateImageInAttachDir(
        account: WeChatAccount,
        dir1: String,
        dir2: String,
        fileName: String
    ) -> (full: URL?, thumbnail: URL?) {
        let trimmedFile = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir1.isEmpty, !dir2.isEmpty, !trimmedFile.isEmpty else {
            return (nil, nil)
        }
        let stem = stripImageVariantSuffix(from: trimmedFile)
        let baseDir = account.msgURL
            .appendingPathComponent("attach", isDirectory: true)
            .appendingPathComponent(dir1, isDirectory: true)
            .appendingPathComponent(dir2, isDirectory: true)
        let dirs = [
            baseDir.appendingPathComponent("Img", isDirectory: true),
            baseDir
        ]
        let fm = FileManager.default
        for dir in dirs {
            guard fm.fileExists(atPath: dir.path) else { continue }
            let hdURL = dir.appendingPathComponent("\(stem)_h.dat")
            let regularURL = dir.appendingPathComponent("\(stem).dat")
            let thumbURL = dir.appendingPathComponent("\(stem)_t.dat")
            let exactURL = dir.appendingPathComponent(trimmedFile)

            let full: URL?
            if fm.fileExists(atPath: hdURL.path) {
                full = hdURL
            } else if fm.fileExists(atPath: regularURL.path) {
                full = regularURL
            } else if fm.fileExists(atPath: exactURL.path) {
                full = exactURL
            } else {
                full = nil
            }

            let thumb: URL?
            if fm.fileExists(atPath: thumbURL.path) {
                thumb = thumbURL
            } else if fm.fileExists(atPath: regularURL.path) {
                thumb = regularURL
            } else {
                thumb = full
            }

            if full != nil || thumb != nil {
                return (full, thumb)
            }
        }
        return (nil, nil)
    }

    /// Strips `.dat` (or other extension) and trailing `_h`/`_t` suffix from a WeChat image filename.
    public static func stripImageVariantSuffix(from fileName: String) -> String {
        var stem = (fileName as NSString).deletingPathExtension
        if stem.hasSuffix("_h") || stem.hasSuffix("_t") {
            stem = String(stem.dropLast(2))
        }
        return stem
    }

    /// Locates a received file inside `msg/file/<dir2>/<fileName>` or `msg/file/<dir1>/<fileName>`.
    public static func locateFileInDir(
        account: WeChatAccount,
        dir1: String?,
        dir2: String?,
        fileName: String
    ) -> URL? {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fileRoot = account.msgURL.appendingPathComponent("file", isDirectory: true)
        let fm = FileManager.default
        for rawDir in [dir2, dir1] {
            guard let dirName = rawDir?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !dirName.isEmpty else { continue }
            let candidate = fileRoot
                .appendingPathComponent(dirName, isDirectory: true)
                .appendingPathComponent(trimmed)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Finds local `.dat` image paths (full preferred + thumbnail) under WeChat 4.x `msg/attach/`.
    public static func locateImage(
        account: WeChatAccount,
        chatUsername: String,
        imageMD5: String?,
        timestamp: Date
    ) -> (full: URL?, thumbnail: URL?) {
        guard let md5 = imageMD5?.lowercased(), !md5.isEmpty else {
            return (nil, nil)
        }
        let chatMD5 = md5Hex(chatUsername)
        let attachChatDir = account.msgURL
            .appendingPathComponent("attach", isDirectory: true)
            .appendingPathComponent(chatMD5, isDirectory: true)

        let fm = FileManager.default
        guard fm.fileExists(atPath: attachChatDir.path) else {
            return (nil, nil)
        }

        let preferredMonths = candidateMonthStrings(around: timestamp)
        let allMonths = (try? fm.contentsOfDirectory(atPath: attachChatDir.path)) ?? []
        var orderedMonths = preferredMonths
        for m in allMonths.sorted(by: >) where !orderedMonths.contains(m) {
            orderedMonths.append(m)
        }

        for month in orderedMonths {
            let imgDir = attachChatDir
                .appendingPathComponent(month, isDirectory: true)
                .appendingPathComponent("Img", isDirectory: true)
            guard fm.fileExists(atPath: imgDir.path) else { continue }

            let hdURL = imgDir.appendingPathComponent("\(md5)_h.dat")
            let regularURL = imgDir.appendingPathComponent("\(md5).dat")
            let thumbURL = imgDir.appendingPathComponent("\(md5)_t.dat")

            let full = fm.fileExists(atPath: hdURL.path) ? hdURL :
                       (fm.fileExists(atPath: regularURL.path) ? regularURL : nil)
            let thumb = fm.fileExists(atPath: thumbURL.path) ? thumbURL :
                        (fm.fileExists(atPath: regularURL.path) ? regularURL : full)

            if full != nil || thumb != nil {
                return (full, thumb)
            }
        }
        return (nil, nil)
    }

    /// Finds a locally received file under WeChat 4.x `msg/file/<YYYY-MM>/<filename>`.
    /// Also matches deduplicated variants like `name(1).ext`.
    public static func locateFile(
        account: WeChatAccount,
        filename: String,
        timestamp: Date
    ) -> URL? {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fileRoot = account.msgURL.appendingPathComponent("file", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileRoot.path) else { return nil }

        let ns = trimmed as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension

        var searchDirs: [URL] = candidateMonthStrings(around: timestamp).map {
            fileRoot.appendingPathComponent($0, isDirectory: true)
        }
        if let monthDirs = try? fm.contentsOfDirectory(at: fileRoot, includingPropertiesForKeys: nil) {
            for dir in monthDirs where !searchDirs.contains(dir) {
                searchDirs.append(dir)
            }
        }

        // 1. Exact filename match
        for dir in searchDirs {
            let candidate = dir.appendingPathComponent(trimmed)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        // 2. Deduplicated filename match e.g. `report(1).pdf`
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for item in items {
                let name = item.lastPathComponent
                let itemNS = name as NSString
                let itemStem = itemNS.deletingPathExtension
                let itemExt = itemNS.pathExtension
                if itemExt.caseInsensitiveCompare(ext) == .orderedSame && itemStem.hasPrefix("\(stem)(") && itemStem.hasSuffix(")") {
                    return item
                }
            }
        }
        return nil
    }

    private static func candidateMonthStrings(around date: Date) -> [String] {
        let calendar = Calendar(identifier: .gregorian)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"

        var months: [String] = []
        for delta in [0, 1, -1] {
            if let shifted = calendar.date(byAdding: .month, value: delta, to: date) {
                let str = formatter.string(from: shifted)
                if !months.contains(str) {
                    months.append(str)
                }
            }
        }
        return months
    }
}

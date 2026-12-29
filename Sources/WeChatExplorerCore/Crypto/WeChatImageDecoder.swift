import CommonCrypto
import CryptoKit
import Foundation

public struct DecodedImage: Sendable {
    public let data: Data
    public let fileExtension: String

    public init(data: Data, fileExtension: String) {
        self.data = data
        self.fileExtension = fileExtension
    }
}

public enum ImageDecodeError: LocalizedError, Sendable {
    case emptyData
    case missingV2AESKey
    case invalidHeader
    case aesDecryptionFailed(CCCryptorStatus)
    case unrecognizedFormat

    public var errorDescription: String? {
        switch self {
        case .emptyData:
            return "图片文件为空"
        case .missingV2AESKey:
            return "缺少 V2 图片 AES 解密密钥"
        case .invalidHeader:
            return "无效的微信 .dat 图片头"
        case .aesDecryptionFailed(let status):
            return "图片 AES 解密失败（CCCryptorStatus \(status)）"
        case .unrecognizedFormat:
            return "无法识别的图片格式"
        }
    }
}

public enum WeChatImageDecoder {
    public static let v1Magic: [UInt8] = [0x07, 0x08, 0x56, 0x31, 0x08, 0x07] // .V1.
    public static let v2Magic: [UInt8] = [0x07, 0x08, 0x56, 0x32, 0x08, 0x07] // .V2.
    public static let v1AESKey = Data("cfcd208495d565ef".utf8) // 16 bytes
    public static let headerSize = 15 // 6B magic + 4B aesSize LE + 4B xorSize LE + 1B padding

    public static func isV2(_ data: Data) -> Bool {
        data.count >= headerSize && Array(data.prefix(6)) == v2Magic
    }

    public static func isV1(_ data: Data) -> Bool {
        data.count >= headerSize && Array(data.prefix(6)) == v1Magic
    }

    /// Decrypts the first 16-byte AES-128-ECB ciphertext block (no padding) of a V2 `.dat` file
    /// and checks whether it produces a valid image magic header.
    public static func verifyV2AESKey(_ key: Data, againstFirstBlock ciphertextBlock: Data) -> Bool {
        guard key.count == 16, ciphertextBlock.count == kCCBlockSizeAES128 else {
            return false
        }
        guard let decrypted = try? aes128ECBDecrypt(ciphertextBlock, key: key, usePKCS7: false) else {
            return false
        }
        return detectImageExtension(decrypted) != nil
    }

    /// Finds up to `limit` V2 `.dat` files under `msg/attach/` and returns their first 16-byte AES-128-ECB ciphertext block.
    public static func findSampleV2Files(in attachURL: URL, limit: Int = 3) -> [(url: URL, firstBlock: Data)] {
        guard limit > 0,
              let enumerator = FileManager.default.enumerator(
                  at: attachURL,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        var results: [(url: URL, firstBlock: Data)] = []
        var checked = 0
        for case let fileURL as URL in enumerator where fileURL.pathExtension.lowercased() == "dat" {
            checked += 1
            if let handle = try? FileHandle(forReadingFrom: fileURL),
               let header = try? handle.read(upToCount: headerSize + kCCBlockSizeAES128),
               header.count >= headerSize + kCCBlockSizeAES128,
               Array(header.prefix(6)) == v2Magic {
                try? handle.close()
                let aesSize = Int(readUInt32LE(header, offset: 6))
                if aesSize >= kCCBlockSizeAES128 {
                    let block = header.subdata(in: headerSize..<(headerSize + kCCBlockSizeAES128))
                    results.append((fileURL, block))
                    if results.count >= limit { break }
                }
            }
            if checked > 500 { break }
        }
        return results
    }

    /// Finds a V2 `.dat` file under `msg/attach/` and returns its first 16-byte AES-128-ECB ciphertext block.
    public static func findSampleV2CiphertextBlock(in attachURL: URL) -> (url: URL, firstBlock: Data)? {
        findSampleV2Files(in: attachURL, limit: 1).first
    }

    /// Extracts candidate non-zero numeric UINs from WeChat 4.x `kvcomm/*.statistic` filenames.
    public static func extractUINsFromKVCommFilenames(_ filenames: [String]) -> [UInt64] {
        var uins: [UInt64] = []
        var seen = Set<UInt64>()
        for name in filenames {
            guard name.lowercased().hasSuffix(".statistic") else { continue }
            let stem = (name as NSString).deletingPathExtension
            let tokens = stem.split(separator: "_").map(String.init)
            var idx = 0
            while idx < tokens.count {
                let lower = tokens[idx].lowercased()
                if lower == "key" || lower == "reportnow" {
                    idx += 1
                    continue
                }
                break
            }
            guard idx < tokens.count else { continue }
            if let uin = UInt64(tokens[idx]), uin > 0, seen.insert(uin).inserted {
                uins.append(uin)
            }
        }
        return uins
    }

    /// Offline-derives the WeChat 4.x V2 image AES-128-ECB key and XOR tail byte from
    /// `app_data/{net,ilink}/kvcomm/*.statistic` filenames and verifies it against real local V2 `.dat` files.
    /// Formula: `AESKey = UTF8(lowercaseHexMD5("\(uin)\(cleanedWxid)").prefix(16))`, `XORKey = UInt8(uin & 0xFF)`.
    public static func deriveOfflineV2ImageKey(
        for account: WeChatAccount,
        extraSearchDirs: [URL] = []
    ) -> (aesKeyHex: String, xorKey: UInt8)? {
        let attachURL = account.msgURL.appendingPathComponent("attach", isDirectory: true)
        let samples = findSampleV2Files(in: attachURL, limit: 3)
        guard let firstSample = samples.first else {
            return nil
        }

        let fm = FileManager.default
        let docsRoot = account.rootURL.deletingLastPathComponent().deletingLastPathComponent()
        let wechatContainerDocs = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents", isDirectory: true)

        var rawDirs: [URL] = extraSearchDirs
        rawDirs.append(docsRoot.appendingPathComponent("app_data/net/kvcomm", isDirectory: true))
        rawDirs.append(docsRoot.appendingPathComponent("app_data/ilink/kvcomm", isDirectory: true))
        rawDirs.append(wechatContainerDocs.appendingPathComponent("app_data/net/kvcomm", isDirectory: true))
        rawDirs.append(wechatContainerDocs.appendingPathComponent("app_data/ilink/kvcomm", isDirectory: true))

        var searchDirs: [URL] = []
        var seenPaths = Set<String>()
        for dir in rawDirs {
            let standardized = dir.standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: standardized, isDirectory: &isDir), isDir.boolValue {
                searchDirs.append(dir)
            }
        }

        var filenames: [String] = []
        for dir in searchDirs {
            if let items = try? fm.contentsOfDirectory(atPath: dir.path) {
                filenames.append(contentsOf: items)
            }
        }
        let uins = extractUINsFromKVCommFilenames(filenames)
        guard !uins.isEmpty else { return nil }

        // Deduplicated candidate wxid strings
        var wxids: [String] = []
        func addWxid(_ value: String) {
            if !value.isEmpty && !wxids.contains(value) {
                wxids.append(value)
            }
        }
        addWxid(account.displayIdentifier)
        let dirParts = account.directoryName.split(separator: "_")
        if dirParts.count >= 2,
           let last = dirParts.last,
           last.count == 4,
           last.allSatisfy({ $0.isHexDigit }) {
            addWxid(dirParts.dropLast().joined(separator: "_"))
        }
        addWxid(account.directoryName)

        for uin in uins {
            var uinStrings = [String(uin)]
            if uin <= UInt64(UInt32.max), uin >= 0x8000_0000 {
                uinStrings.append(String(Int32(bitPattern: UInt32(uin))))
            }
            let xorKey = UInt8(uin & 0xFF)

            var materials: [String] = []
            for uinStr in uinStrings {
                for wxid in wxids {
                    materials.append("\(uinStr)\(wxid)")
                }
                materials.append(uinStr)
            }

            for material in materials {
                let md5Hex = Insecure.MD5.hash(data: Data(material.utf8))
                    .map { String(format: "%02x", $0) }
                    .joined()
                let keyData = Data(md5Hex.prefix(16).utf8)
                guard verifyV2AESKey(keyData, againstFirstBlock: firstSample.firstBlock) else {
                    continue
                }
                // Full decode confirmation to avoid false positives (e.g. random 2-byte BMP prefix)
                let confirmed = samples.contains { sample in
                    (try? decodeFile(at: sample.url, v2AESKey: keyData, xorKey: xorKey)) != nil
                }
                if confirmed {
                    return (aesKeyHex: keyData.hexString, xorKey: xorKey)
                }
            }
        }

        return nil
    }

    /// Infers the account-global single-byte XOR tail key by majority vote across up to 40 V2 `.dat` files.
    public static func inferGlobalXORKey(in attachURL: URL, maxSamples: Int = 40) -> UInt8? {
        guard let enumerator = FileManager.default.enumerator(
            at: attachURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var votes: [UInt8: Int] = [:]
        var sampled = 0
        for case let fileURL as URL in enumerator where fileURL.pathExtension.lowercased() == "dat" {
            guard sampled < maxSamples else { break }
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { continue }
            defer { try? handle.close() }
            guard let header = try? handle.read(upToCount: headerSize),
                  header.count == headerSize,
                  Array(header.prefix(6)) == v2Magic else { continue }
            let xorSize = Int(readUInt32LE(header, offset: 10))
            guard xorSize >= 2 else { continue }
            guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                  size >= headerSize + xorSize else { continue }
            try? handle.seek(toOffset: UInt64(max(0, size - min(xorSize, 4))))
            guard let tail = try? handle.readToEnd(), tail.count >= 2 else { continue }
            if let key = inferXORKeyFromTail(tail) {
                votes[key, default: 0] += 1
            }
            sampled += 1
        }
        return votes.max(by: { $0.value < $1.value })?.key
    }

    public static func decodeFile(
        at url: URL,
        v2AESKey: Data? = nil,
        xorKey: UInt8? = nil
    ) throws -> DecodedImage {
        let data = try Data(contentsOf: url)
        return try decode(data, v2AESKey: v2AESKey, xorKey: xorKey)
    }

    public static func decode(
        _ data: Data,
        v2AESKey: Data? = nil,
        xorKey: UInt8? = nil
    ) throws -> DecodedImage {
        guard !data.isEmpty else {
            throw ImageDecodeError.emptyData
        }

        // 1. Already plaintext image?
        if let ext = detectImageExtension(data) {
            return DecodedImage(data: data, fileExtension: ext)
        }

        // 2. WeChat 4.x V2 format (dynamic AES-128-ECB key + raw middle + XOR tail)
        if isV2(data) {
            guard let v2AESKey, v2AESKey.count == 16 else {
                throw ImageDecodeError.missingV2AESKey
            }
            return try decodeHybridV1V2(data, aesKey: v2AESKey, xorKey: xorKey)
        }

        // 3. WeChat 4.x V1 format (fixed AES-128-ECB key + raw middle + XOR tail)
        if isV1(data) {
            return try decodeHybridV1V2(data, aesKey: v1AESKey, xorKey: xorKey)
        }

        // 4. Legacy single-byte XOR format
        if let decoded = decodeLegacyXOR(data, preferredKey: xorKey) {
            return decoded
        }

        throw ImageDecodeError.unrecognizedFormat
    }

    /// Encodes a plaintext image into V2/V1 format (useful for round-trip unit tests).
    public static func encodeHybrid(
        plaintext: Data,
        magic: [UInt8] = v2Magic,
        aesKey: Data,
        aesSize: Int,
        xorSize: Int,
        xorKey: UInt8
    ) throws -> Data {
        guard aesKey.count == 16 else { throw ImageDecodeError.missingV2AESKey }
        let clampedAES = min(max(aesSize, 0), plaintext.count)
        let clampedXOR = min(max(xorSize, 0), plaintext.count - clampedAES)
        let rawSize = plaintext.count - clampedAES - clampedXOR

        let aesInput = plaintext.prefix(clampedAES)
        let rawMiddle = plaintext.subdata(in: clampedAES..<(clampedAES + rawSize))
        let xorInput = plaintext.suffix(clampedXOR)

        var output = Data()
        output.append(contentsOf: magic)
        var aesLenLE = UInt32(clampedAES).littleEndian
        var xorLenLE = UInt32(clampedXOR).littleEndian
        withUnsafeBytes(of: &aesLenLE) { output.append(contentsOf: $0) }
        withUnsafeBytes(of: &xorLenLE) { output.append(contentsOf: $0) }
        output.append(0x0F) // padding byte (15)

        if !aesInput.isEmpty {
            let encrypted = try aes128ECBEncrypt(aesInput, key: aesKey)
            output.append(encrypted)
        }
        output.append(rawMiddle)
        for byte in xorInput {
            output.append(byte ^ xorKey)
        }
        return output
    }

    private static func decodeHybridV1V2(
        _ data: Data,
        aesKey: Data,
        xorKey: UInt8?
    ) throws -> DecodedImage {
        guard data.count >= headerSize else {
            throw ImageDecodeError.invalidHeader
        }

        let aesSize = Int(readUInt32LE(data, offset: 6))
        let xorSize = Int(readUInt32LE(data, offset: 10))
        let body = data.subdata(in: headerSize..<data.count)

        // AES-128-ECB with PKCS#7 padding always produces a multiple of 16 bytes
        // strictly greater than aesSize (when aesSize > 0).
        let alignedAESBlockSize: Int
        if aesSize == 0 {
            alignedAESBlockSize = 0
        } else {
            let remainder = aesSize % kCCBlockSizeAES128
            alignedAESBlockSize = remainder == 0
                ? aesSize + kCCBlockSizeAES128
                : aesSize + (kCCBlockSizeAES128 - remainder)
        }

        // Handle both PKCS#7 padded ciphertext and exact-block ciphertext
        let aesCipherLength: Int
        let decryptedAES: Data
        if aesSize == 0 {
            aesCipherLength = 0
            decryptedAES = Data()
        } else if alignedAESBlockSize <= body.count,
                  let padded = try? aes128ECBDecrypt(body.prefix(alignedAESBlockSize), key: aesKey, usePKCS7: true),
                  padded.count >= aesSize {
            aesCipherLength = alignedAESBlockSize
            decryptedAES = padded.prefix(aesSize)
        } else {
            let exactBlockLen = ((aesSize + kCCBlockSizeAES128 - 1) / kCCBlockSizeAES128) * kCCBlockSizeAES128
            guard exactBlockLen <= body.count else {
                throw ImageDecodeError.invalidHeader
            }
            aesCipherLength = exactBlockLen
            let rawDecrypted = try aes128ECBDecrypt(body.prefix(exactBlockLen), key: aesKey, usePKCS7: false)
            decryptedAES = rawDecrypted.prefix(aesSize)
        }

        guard aesCipherLength + xorSize <= body.count else {
            throw ImageDecodeError.invalidHeader
        }

        let middleEnd = body.count - xorSize
        let rawMiddle = aesCipherLength < middleEnd
            ? body.subdata(in: aesCipherLength..<middleEnd)
            : Data()
        let xorTail = xorSize > 0
            ? body.subdata(in: middleEnd..<body.count)
            : Data()

        let resolvedXORKey = xorKey ?? inferXORKeyFromTail(xorTail) ?? 0x88
        var decoded = Data(capacity: decryptedAES.count + rawMiddle.count + xorTail.count)
        decoded.append(decryptedAES)
        decoded.append(rawMiddle)
        if !xorTail.isEmpty {
            decoded.reserveCapacity(decoded.count + xorTail.count)
            for byte in xorTail {
                decoded.append(byte ^ resolvedXORKey)
            }
        }

        guard let ext = detectImageExtension(decoded) else {
            throw ImageDecodeError.unrecognizedFormat
        }
        return DecodedImage(data: decoded, fileExtension: ext)
    }

    private static func decodeLegacyXOR(_ data: Data, preferredKey: UInt8?) -> DecodedImage? {
        if let preferredKey {
            let candidate = data.prefix(16).map { $0 ^ preferredKey }
            if detectImageExtension(Data(candidate)) != nil {
                let decoded = Data(data.map { $0 ^ preferredKey })
                if let ext = detectImageExtension(decoded) {
                    return DecodedImage(data: decoded, fileExtension: ext)
                }
            }
        }

        guard data.count >= 4 else { return nil }
        let signatures: [([UInt8], String)] = [
            ([0xFF, 0xD8, 0xFF], "jpg"),
            ([0x89, 0x50, 0x4E, 0x47], "png"),
            ([0x47, 0x49, 0x46, 0x38], "gif"),
            ([0x42, 0x4D], "bmp"),
            ([0x52, 0x49, 0x46, 0x46], "webp")
        ]

        let header = Array(data.prefix(12))
        for (sig, _) in signatures {
            guard header.count >= sig.count else { continue }
            let key = header[0] ^ sig[0]
            var matched = true
            for i in 1..<sig.count where (header[i] ^ key) != sig[i] {
                matched = false
                break
            }
            if matched {
                let decoded = Data(data.map { $0 ^ key })
                if let ext = detectImageExtension(decoded) {
                    return DecodedImage(data: decoded, fileExtension: ext)
                }
            }
        }
        return nil
    }

    private static func inferXORKeyFromTail(_ tail: Data) -> UInt8? {
        guard tail.count >= 2 else { return nil }
        // Check JPEG EOI marker (FF D9)
        let last2 = Array(tail.suffix(2))
        let jpegKey = last2[0] ^ 0xFF
        if (last2[1] ^ jpegKey) == 0xD9 {
            return jpegKey
        }
        // Check PNG IEND chunk tail (AE 42 60 82)
        if tail.count >= 4 {
            let pngTail: [UInt8] = [0xAE, 0x42, 0x60, 0x82]
            let last4 = Array(tail.suffix(4))
            let pngKey = last4[0] ^ pngTail[0]
            if zip(last4, pngTail).allSatisfy({ ($0 ^ pngKey) == $1 }) {
                return pngKey
            }
        }
        // Check GIF trailer (3B)
        if tail.count >= 1 {
            return nil
        }
        return nil
    }

    public static func detectImageExtension(_ data: Data) -> String? {
        guard data.count >= 3 else { return nil }
        let bytes = Array(data.prefix(12))
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "jpg"
        }
        if bytes.count >= 4 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
            return "png"
        }
        if bytes.count >= 4 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38 {
            return "gif"
        }
        if bytes.count >= 12
            && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return "webp"
        }
        if bytes.count >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D {
            return "bmp"
        }
        return nil
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let sub = data.subdata(in: offset..<(offset + 4))
        return sub.withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self))
        }
    }

    private static func aes128ECBEncrypt(_ input: Data, key: Data) throws -> Data {
        try cryptAES128ECB(input, key: key, operation: CCOperation(kCCEncrypt), usePKCS7: true)
    }

    private static func aes128ECBDecrypt(_ input: Data, key: Data, usePKCS7: Bool) throws -> Data {
        try cryptAES128ECB(input, key: key, operation: CCOperation(kCCDecrypt), usePKCS7: usePKCS7)
    }

    private static func cryptAES128ECB(
        _ input: Data,
        key: Data,
        operation: CCOperation,
        usePKCS7: Bool
    ) throws -> Data {
        let options: CCOptions = usePKCS7
            ? CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding)
            : CCOptions(kCCOptionECBMode)
        var outLength = input.count + kCCBlockSizeAES128
        var output = Data(count: outLength)
        let status: CCCryptorStatus = output.withUnsafeMutableBytes { outRaw in
            input.withUnsafeBytes { inRaw in
                key.withUnsafeBytes { keyRaw in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyRaw.baseAddress, key.count,
                        nil,
                        inRaw.baseAddress, input.count,
                        outRaw.baseAddress, outLength,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw ImageDecodeError.aesDecryptionFailed(status)
        }
        output.count = outLength
        return output
    }
}

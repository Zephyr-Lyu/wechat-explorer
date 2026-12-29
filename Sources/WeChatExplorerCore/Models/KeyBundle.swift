import Foundation

public enum KeyBundleError: LocalizedError, Sendable {
    case invalidJSON
    case emptyKeys
    case invalidHexKey(String)
    case missingKey(String)
    case cannotReadDatabaseSalt(URL)

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:
            return "无法解析 keys.json，请检查 JSON 格式。"
        case .emptyKeys:
            return "keys.json 中未包含任何有效的数据库密钥。"
        case .invalidHexKey(let value):
            return "无效的十六进制密钥格式：\(value)"
        case .missingKey(let path):
            return "缺少数据库密钥：\(path)"
        case .cannotReadDatabaseSalt(let url):
            return "无法读取数据库文件头部 salt：\(url.lastPathComponent)"
        }
    }
}

public struct DatabaseKey: Hashable, Sendable, Codable {
    public let relativePath: String
    /// 64 lowercase hex characters (32 raw bytes)
    public let encKeyHex: String
    /// Optional 32 lowercase hex characters (16 raw bytes)
    public let saltHex: String?

    public init(relativePath: String, encKeyHex: String, saltHex: String? = nil) {
        self.relativePath = Self.normalizePath(relativePath)
        self.encKeyHex = encKeyHex.lowercased()
        self.saltHex = saltHex?.lowercased()
    }

    public static func normalizePath(_ path: String) -> String {
        var normalized = path.replacingOccurrences(of: "\\", with: "/")
        while normalized.hasPrefix("./") {
            normalized.removeFirst(2)
        }
        while normalized.hasPrefix("/") {
            normalized.removeFirst()
        }
        if let range = normalized.range(of: "db_storage/") {
            normalized = String(normalized[range.upperBound...])
        }
        return normalized
    }

    public var encKeyData: Data? {
        Data(hexString: encKeyHex)
    }

    public var saltData: Data? {
        saltHex.flatMap { Data(hexString: $0) }
    }

    /// Produces SQLCipher raw key literal `x'<64hex_enc_key><32hex_salt>'`.
    /// If `saltHex` is nil, reads the first 16 bytes of `dbURL` as the salt.
    public func rawKeyPragmaValue(forDBAt dbURL: URL) throws -> String {
        guard encKeyHex.count == 64, Data(hexString: encKeyHex) != nil else {
            throw KeyBundleError.invalidHexKey(encKeyHex)
        }
        let resolvedSalt: String
        if let saltHex, saltHex.count == 32, Data(hexString: saltHex) != nil {
            resolvedSalt = saltHex.lowercased()
        } else {
            guard let saltBytes = Self.readSaltHex(from: dbURL) else {
                throw KeyBundleError.cannotReadDatabaseSalt(dbURL)
            }
            resolvedSalt = saltBytes
        }
        return "x'\(encKeyHex.lowercased())\(resolvedSalt)'"
    }

    public static func readSaltHex(from url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16), data.count == 16 else {
            return nil
        }
        return data.hexString
    }
}

public struct KeyBundle: Hashable, Sendable, Codable {
    public let accountId: String
    public var databaseKeys: [String: DatabaseKey]
    /// Optional 64-hex (32-byte) WeChat 4.1.10+ master passphrase for deriving per-DB keys via PBKDF2.
    public var passphraseHex: String?
    /// Optional 16-byte AES-128-ECB key for V2 `.dat` images (either 32 hex chars or 16 ASCII bytes encoded as hex)
    public var imageAESKeyHex: String?
    public var imageXORKey: UInt8?
    public var updatedAt: Date

    public init(
        accountId: String,
        databaseKeys: [String: DatabaseKey],
        passphraseHex: String? = nil,
        imageAESKeyHex: String? = nil,
        imageXORKey: UInt8? = nil,
        updatedAt: Date = Date()
    ) {
        self.accountId = accountId
        var normalized: [String: DatabaseKey] = [:]
        for (key, value) in databaseKeys {
            let normPath = DatabaseKey.normalizePath(key)
            normalized[normPath] = DatabaseKey(
                relativePath: normPath,
                encKeyHex: value.encKeyHex,
                saltHex: value.saltHex
            )
        }
        self.databaseKeys = normalized
        self.passphraseHex = passphraseHex?.lowercased()
        self.imageAESKeyHex = imageAESKeyHex?.lowercased()
        self.imageXORKey = imageXORKey
        self.updatedAt = updatedAt
    }

    public var passphraseData: Data? {
        guard let passphraseHex, passphraseHex.count == 64 else { return nil }
        return Data(hexString: passphraseHex)
    }

    public var imageAESKeyData: Data? {
        guard let imageAESKeyHex else { return nil }
        if imageAESKeyHex.count == 32, let raw = Data(hexString: imageAESKeyHex), raw.count == 16 {
            return raw
        }
        if imageAESKeyHex.utf8.count == 16 {
            return Data(imageAESKeyHex.utf8)
        }
        return nil
    }

    /// Finds key by normalized relative path, falling back to basename match.
    public func key(forRelativePath path: String) -> DatabaseKey? {
        let normalized = DatabaseKey.normalizePath(path)
        if let exact = databaseKeys[normalized] {
            return exact
        }
        let targetBase = (normalized as NSString).lastPathComponent
        if let match = databaseKeys.first(where: {
            ($0.key as NSString).lastPathComponent == targetBase
        }) {
            return match.value
        }
        return nil
    }

    public var hasEssentialKeys: Bool {
        key(forRelativePath: "contact/contact.db") != nil &&
        databaseKeys.keys.contains(where: {
            let base = ($0 as NSString).lastPathComponent
            return base.hasPrefix("message_") && base.hasSuffix(".db")
        })
    }

    /// Parses common GitHub `keys.json` (and `wechat-passphrase.json`) formats into a normalized `KeyBundle`.
    public static func parseJSON(
        _ data: Data,
        accountId: String,
        dbStorageURL: URL? = nil
    ) throws -> KeyBundle {
        // First try decoding our own native Codable format directly
        if let native = try? JSONDecoder().decode(KeyBundle.self, from: data),
           !native.databaseKeys.isEmpty || native.passphraseHex != nil {
            var dbKeys = native.databaseKeys
            if dbKeys.isEmpty, let passData = native.passphraseData, let dbStorageURL {
                let dbs = MachMemoryScanner.discoverDatabaseSalts(in: dbStorageURL)
                dbKeys = SQLCipherVerifier.deriveAllKeys(passphrase: passData, databases: dbs)
            }
            if !dbKeys.isEmpty || native.passphraseHex != nil {
                return KeyBundle(
                    accountId: accountId,
                    databaseKeys: dbKeys,
                    passphraseHex: native.passphraseHex,
                    imageAESKeyHex: native.imageAESKeyHex,
                    imageXORKey: native.imageXORKey,
                    updatedAt: Date()
                )
            }
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KeyBundleError.invalidJSON
        }

        var passphraseHex: String?
        if let rawPass = (root["passphrase"] ?? root["passphraseHex"]) as? String,
           let (enc, _) = parseHexKeyString(rawPass) {
            passphraseHex = enc
        }

        var imageAESKeyHex: String?
        var imageXORKey: UInt8?

        if let imgKey = (root["image_key"] ?? root["imageAESKeyHex"] ?? root["aes_key"]) as? String {
            imageAESKeyHex = normalizeImageAESKey(imgKey)
        }
        if let xorNum = (root["xor_key"] ?? root["imageXORKey"]) as? NSNumber {
            imageXORKey = UInt8(truncatingIfNeeded: xorNum.intValue)
        } else if let xorStr = (root["xor_key"] ?? root["imageXORKey"]) as? String {
            let cleaned = xorStr.lowercased().replacingOccurrences(of: "0x", with: "")
            imageXORKey = UInt8(cleaned, radix: 16)
        }

        // Unwrap nested "keys" / "databases" containers if present
        let candidatesDict: [String: Any]
        if let nested = root["keys"] as? [String: Any] {
            candidatesDict = nested
        } else if let nested = root["databases"] as? [String: Any] {
            candidatesDict = nested
        } else if let array = root["keys"] as? [[String: Any]] {
            var dict: [String: Any] = [:]
            for item in array {
                if let path = (item["path"] ?? item["name"] ?? item["db"]) as? String {
                    dict[path] = item
                }
            }
            candidatesDict = dict
        } else {
            candidatesDict = root
        }

        let metadataKeys: Set<String> = [
            "passphrase", "passphraseHex", "message_key", "salt", "hook_file_address",
            "image_key", "imageAESKeyHex", "aes_key",
            "xor_key", "imageXORKey", "account_id", "accountId",
            "version", "updated_at", "updatedAt", "wxid", "db_dir", "_db_dir"
        ]

        var parsed: [String: DatabaseKey] = [:]
        for (rawPath, rawValue) in candidatesDict {
            if metadataKeys.contains(rawPath) || rawPath.hasPrefix("_") { continue }
            let normPath = DatabaseKey.normalizePath(rawPath)

            if let obj = rawValue as? [String: Any] {
                let rawEnc = (obj["enc_key"] ?? obj["encKey"] ?? obj["key"] ?? obj["raw_key"]) as? String
                let rawSalt = (obj["salt"] ?? obj["saltHex"]) as? String
                if let rawEnc, let (enc, extractedSalt) = parseHexKeyString(rawEnc) {
                    let finalSalt = extractedSalt ?? normalizeSalt(rawSalt)
                    parsed[normPath] = DatabaseKey(
                        relativePath: normPath,
                        encKeyHex: enc,
                        saltHex: finalSalt
                    )
                }
            } else if let str = rawValue as? String {
                if let (enc, extractedSalt) = parseHexKeyString(str) {
                    parsed[normPath] = DatabaseKey(
                        relativePath: normPath,
                        encKeyHex: enc,
                        saltHex: extractedSalt
                    )
                }
            }
        }

        // If passphrase is provided without per-DB keys, derive and verify all DB keys now
        if parsed.isEmpty,
           let passphraseHex,
           let passData = Data(hexString: passphraseHex),
           let dbStorageURL {
            let dbs = MachMemoryScanner.discoverDatabaseSalts(in: dbStorageURL)
            parsed = SQLCipherVerifier.deriveAllKeys(passphrase: passData, databases: dbs)
        }

        guard !parsed.isEmpty || passphraseHex != nil else {
            throw KeyBundleError.emptyKeys
        }

        return KeyBundle(
            accountId: accountId,
            databaseKeys: parsed,
            passphraseHex: passphraseHex,
            imageAESKeyHex: imageAESKeyHex,
            imageXORKey: imageXORKey,
            updatedAt: Date()
        )
    }

    private static func parseHexKeyString(_ input: String) -> (encKey: String, salt: String?)? {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmed.hasPrefix("x'") || trimmed.hasPrefix("X'")) && trimmed.hasSuffix("'") {
            trimmed = String(trimmed.dropFirst(2).dropLast())
        } else if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            trimmed = String(trimmed.dropFirst(2))
        }
        trimmed = trimmed.lowercased()
        guard trimmed.allSatisfy({ $0.isHexDigit }) else { return nil }
        if trimmed.count == 96 {
            let splitIndex = trimmed.index(trimmed.startIndex, offsetBy: 64)
            return (String(trimmed[..<splitIndex]), String(trimmed[splitIndex...]))
        }
        if trimmed.count == 64 {
            return (trimmed, nil)
        }
        return nil
    }

    private static func normalizeSalt(_ raw: String?) -> String? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return nil
        }
        if trimmed.hasPrefix("0x") { trimmed = String(trimmed.dropFirst(2)) }
        guard trimmed.count == 32, trimmed.allSatisfy({ $0.isHexDigit }) else { return nil }
        return trimmed
    }

    private static func normalizeImageAESKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 32, trimmed.allSatisfy({ $0.isHexDigit }) {
            return trimmed.lowercased()
        }
        if trimmed.utf8.count == 16 {
            return Data(trimmed.utf8).hexString
        }
        return nil
    }
}

public extension Data {
    init?(hexString: String) {
        let clean = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let nextIndex = clean.index(index, offsetBy: 2)
            let byteString = clean[index..<nextIndex]
            guard let byte = UInt8(byteString, radix: 16) else { return nil }
            bytes.append(byte)
            index = nextIndex
        }
        self = bytes
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

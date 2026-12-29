import CommonCrypto
import Foundation

/// Verifies a candidate SQLCipher 4 raw key (32-byte enc_key + 16-byte salt)
/// against page 1 of an encrypted WeChat 4.x database using CommonCrypto.
public enum SQLCipherVerifier {
    public static let pageSize = 4096
    public static let saltSize = 16
    public static let ivSize = 16
    public static let hmacSize = 64 // HMAC-SHA512
    public static let reserveSize = ivSize + hmacSize // 80 bytes
    public static let hmacKdfIterations: UInt32 = 2
    public static let hmacSaltMask: UInt8 = 0x3A

    /// Checks whether `encKey` (32 bytes) authenticates `page1` (4096 bytes)
    /// using SQLCipher 4 HMAC-SHA512 page 1 verification.
    public static func verifyPage1(encKey: Data, page1: Data) -> Bool {
        guard encKey.count == 32, page1.count >= pageSize else {
            return false
        }
        let salt = page1.prefix(saltSize)
        return verifyPage1(encKey: encKey, salt: salt, page1: page1)
    }

    public static func verifyPage1(encKey: Data, salt: Data, page1: Data) -> Bool {
        guard encKey.count == 32, salt.count == saltSize, page1.count >= pageSize else {
            return false
        }

        // mac_salt = salt XOR 0x3a
        var macSalt = [UInt8](repeating: 0, count: saltSize)
        for (idx, byte) in salt.enumerated() {
            macSalt[idx] = byte ^ hmacSaltMask
        }

        // mac_key = PBKDF2-HMAC-SHA512(enc_key, mac_salt, 2, 32)
        var macKey = [UInt8](repeating: 0, count: 32)
        let deriveStatus: CCCryptorStatus = encKey.withUnsafeBytes { keyRaw in
            let keyPtr = keyRaw.bindMemory(to: Int8.self).baseAddress
            return CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                keyPtr, encKey.count,
                macSalt, macSalt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512),
                hmacKdfIterations,
                &macKey, macKey.count
            )
        }
        guard deriveStatus == kCCSuccess else {
            return false
        }

        // HMAC-SHA512 over page1[16 ..< (pageSize - hmacSize)] || uint32_le(1)
        let macEnd = pageSize - hmacSize // 4032
        let storedHMAC = page1.subdata(in: macEnd..<pageSize)

        var ctx = CCHmacContext()
        CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA512), macKey, macKey.count)
        page1.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            CCHmacUpdate(&ctx, base.advanced(by: saltSize), macEnd - saltSize)
        }
        var pageNumberLE: UInt32 = UInt32(1).littleEndian
        withUnsafeBytes(of: &pageNumberLE) { ptr in
            CCHmacUpdate(&ctx, ptr.baseAddress, ptr.count)
        }
        var computed = [UInt8](repeating: 0, count: hmacSize)
        CCHmacFinal(&ctx, &computed)

        return constantTimeEqual(Data(computed), storedHMAC)
    }

    public static func verifyDatabaseFile(encKeyHex: String, at url: URL) -> Bool {
        guard let encKey = Data(hexString: encKeyHex), encKey.count == 32 else {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let page1 = try? handle.read(upToCount: pageSize), page1.count == pageSize else {
            return false
        }
        return verifyPage1(encKey: encKey, page1: page1)
    }

    /// Derives a SQLCipher 4 32-byte `enc_key` from a 32-byte WeChat 4.1.10+ `passphrase`
    /// and a database's 16-byte page-1 `salt` using PBKDF2-HMAC-SHA512 (256,000 iterations).
    public static func deriveEncKey(
        passphrase: Data,
        salt: Data,
        iterations: UInt32 = 256_000
    ) -> Data? {
        guard !passphrase.isEmpty, salt.count == saltSize else {
            return nil
        }
        var derived = [UInt8](repeating: 0, count: 32)
        let status: CCCryptorStatus = passphrase.withUnsafeBytes { passRaw in
            salt.withUnsafeBytes { saltRaw in
                let passPtr = passRaw.bindMemory(to: Int8.self).baseAddress
                let saltPtr = saltRaw.bindMemory(to: UInt8.self).baseAddress
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passPtr, passphrase.count,
                    saltPtr, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512),
                    iterations,
                    &derived, derived.count
                )
            }
        }
        guard status == kCCSuccess else {
            return nil
        }
        return Data(derived)
    }

    /// Derives and verifies `DatabaseKey` entries for all discovered `.db` files from a passphrase.
    public static func deriveAllKeys(
        passphrase: Data,
        databases: [String: (url: URL, saltHex: String)]
    ) -> [String: DatabaseKey] {
        // Cache derived keys by salt so databases sharing a salt only run PBKDF2 once
        var derivedBySalt: [String: Data] = [:]
        var result: [String: DatabaseKey] = [:]

        for (relPath, entry) in databases {
            let saltHex = entry.saltHex.lowercased()
            let encKey: Data
            if let cached = derivedBySalt[saltHex] {
                encKey = cached
            } else {
                guard let saltData = Data(hexString: saltHex),
                      let computed = deriveEncKey(passphrase: passphrase, salt: saltData) else {
                    continue
                }
                derivedBySalt[saltHex] = computed
                encKey = computed
            }

            let encHex = encKey.hexString
            if verifyDatabaseFile(encKeyHex: encHex, at: entry.url) {
                result[relPath] = DatabaseKey(
                    relativePath: relPath,
                    encKeyHex: encHex,
                    saltHex: saltHex
                )
            }
        }
        return result
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}

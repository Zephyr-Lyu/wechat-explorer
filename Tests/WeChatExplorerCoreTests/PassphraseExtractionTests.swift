import Foundation
import SQLCipher
import Testing
@testable import WeChatExplorerCore

@Suite("Passphrase Derivation & LLDB Parsing")
struct PassphraseExtractionTests {
    @Test("Parses multi-line LLDB memory read hex dump into exact 32-byte candidates")
    func parseLLDBHexDump() {
        let sample = """
        (lldb)  memory read --size 1 --count 32 --format x $rsi
        0x600001234000: 0x00 0x01 0x02 0x03 0x04 0x05 0x06 0x07
        0x600001234008: 0x08 0x09 0x0a 0x0b 0x0c 0x0d 0x0e 0x0f
        0x600001234010: 0x10 0x11 0x12 0x13 0x14 0x15 0x16 0x17
        0x600001234018: 0x18 0x19 0x1a 0x1b 0x1c 0x1d 0x1e 0x1f
        Process 12345 stopped
        """
        let candidates = LLDBPassphraseExtractor.parseHexDump(sample)
        #expect(candidates.count == 1)
        #expect(candidates[0] == Data(0x00...0x1f))
    }

    @Test("Derives enc_key from 32-byte passphrase and verifies real SQLCipher 4 DB + KeyBundle JSON import")
    func deriveAndVerifyRealPassphraseDB() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("WeChatPassphraseTest-\(UUID().uuidString)", isDirectory: true)
        let contactDir = tempRoot.appendingPathComponent("db_storage/contact", isDirectory: true)
        try fm.createDirectory(at: contactDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let passphrase = Data((0..<32).map { UInt8(0xA0 + ($0 % 32)) })
        let dbURL = contactDir.appendingPathComponent("contact.db")

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let handle = db else {
            throw SQLCipherError.openFailed("Cannot create DB")
        }

        let rcKey = passphrase.withUnsafeBytes { raw in
            sqlite3_key(handle, raw.baseAddress, Int32(passphrase.count))
        }
        #expect(rcKey == SQLITE_OK)
        #expect(sqlite3_exec(handle, "PRAGMA cipher_page_size = 4096; PRAGMA kdf_iter = 256000; PRAGMA cipher_hmac_algorithm = HMAC_SHA512; PRAGMA cipher_kdf_algorithm = PBKDF2_HMAC_SHA512; CREATE TABLE contact (username TEXT PRIMARY KEY);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        db = nil

        // Ensure DB is truly encrypted
        let header = try FileHandle(forReadingFrom: dbURL).read(upToCount: 16) ?? Data()
        #expect(String(decoding: header, as: UTF8.self) != "SQLite format 3\0")

        // Verify derivation matches SQLCipher's own PBKDF2 output
        let saltHex = try #require(DatabaseKey.readSaltHex(from: dbURL))
        let saltData = try #require(Data(hexString: saltHex))
        let derived = try #require(SQLCipherVerifier.deriveEncKey(passphrase: passphrase, salt: saltData))
        #expect(SQLCipherVerifier.verifyDatabaseFile(encKeyHex: derived.hexString, at: dbURL))

        // Verify wrong passphrase fails
        let wrong = Data(repeating: 0xFF, count: 32)
        let wrongDerived = try #require(SQLCipherVerifier.deriveEncKey(passphrase: wrong, salt: saltData))
        #expect(!SQLCipherVerifier.verifyDatabaseFile(encKeyHex: wrongDerived.hexString, at: dbURL))

        // Verify KeyBundle.parseJSON derives DB keys when given passphrase + dbStorageURL
        let json = """
        { "passphrase": "\(passphrase.hexString)" }
        """
        let bundle = try KeyBundle.parseJSON(
            Data(json.utf8),
            accountId: "test_acc",
            dbStorageURL: tempRoot.appendingPathComponent("db_storage", isDirectory: true)
        )
        #expect(bundle.passphraseHex == passphrase.hexString)
        #expect(bundle.key(forRelativePath: "contact/contact.db")?.encKeyHex == derived.hexString)

        // Open DB directly with derived raw key via SQLCipherConnection (0ms PBKDF2)
        let rawPragma = try bundle.key(forRelativePath: "contact/contact.db")!.rawKeyPragmaValue(forDBAt: dbURL)
        let conn = try SQLCipherConnection(url: dbURL, rawKeyPragma: rawPragma)
        #expect(try conn.tableNames().contains("contact"))
        conn.close()
    }
}

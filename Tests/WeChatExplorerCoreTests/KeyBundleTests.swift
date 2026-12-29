import Foundation
import Testing
@testable import WeChatExplorerCore

@Suite("KeyBundle Parsing & Resolution")
struct KeyBundleTests {
    @Test("Parses nested object format with enc_key and salt")
    func parseNestedFormat() throws {
        let enc = String(repeating: "a", count: 64)
        let salt = String(repeating: "b", count: 32)
        let json = """
        {
          "contact/contact.db": { "enc_key": "\(enc)", "salt": "\(salt)" },
          "message/message_0.db": { "enc_key": "\(enc)" },
          "image_key": "0123456789abcdef"
        }
        """
        let bundle = try KeyBundle.parseJSON(Data(json.utf8), accountId: "acc1")
        #expect(bundle.databaseKeys.count == 2)
        #expect(bundle.key(forRelativePath: "contact/contact.db")?.encKeyHex == enc)
        #expect(bundle.key(forRelativePath: "contact/contact.db")?.saltHex == salt)
        // Basename fallback
        #expect(bundle.key(forRelativePath: "db_storage/contact/contact.db")?.encKeyHex == enc)
        #expect(bundle.key(forRelativePath: "message_0.db")?.encKeyHex == enc)
        #expect(bundle.imageAESKeyData == Data("0123456789abcdef".utf8))
        #expect(bundle.hasEssentialKeys)
    }

    @Test("Parses flat x'<96hex>' string map wrapped under keys")
    func parseFlatRawKeyFormat() throws {
        let enc = String(repeating: "1", count: 64)
        let salt = String(repeating: "2", count: 32)
        let json = """
        {
          "keys": {
            "db_storage/contact/contact.db": "x'\(enc)\(salt)'",
            "message/message_0.db": "\(enc)\(salt)"
          },
          "xor_key": "0x88"
        }
        """
        let bundle = try KeyBundle.parseJSON(Data(json.utf8), accountId: "acc2")
        let key = bundle.key(forRelativePath: "contact/contact.db")
        #expect(key?.encKeyHex == enc)
        #expect(key?.saltHex == salt)
        #expect(bundle.imageXORKey == 0x88)
    }

    @Test("Rejects empty or invalid JSON")
    func rejectInvalid() {
        #expect(throws: Error.self) {
            _ = try KeyBundle.parseJSON(Data("{}".utf8), accountId: "acc")
        }
        #expect(throws: Error.self) {
            _ = try KeyBundle.parseJSON(Data("not json".utf8), accountId: "acc")
        }
    }
}

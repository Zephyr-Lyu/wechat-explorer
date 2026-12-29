import CryptoKit
import Foundation
import SQLCipher
import Testing
@testable import WeChatExplorerCore

struct SyntheticWeChatFixture {
    let tempRoot: URL
    let account: WeChatAccount
    let keyBundle: KeyBundle
    let snapshotManager: SnapshotManager
    let imageAESKey: Data

    static func create() throws -> SyntheticWeChatFixture {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("WeChatExplorerTest-\(UUID().uuidString)", isDirectory: true)
        let accountDir = tempRoot.appendingPathComponent("xwechat_files/wxid_me_abcd", isDirectory: true)
        let dbStorage = accountDir.appendingPathComponent("db_storage", isDirectory: true)
        let msgDir = accountDir.appendingPathComponent("msg", isDirectory: true)

        try fm.createDirectory(at: dbStorage.appendingPathComponent("contact"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dbStorage.appendingPathComponent("session"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dbStorage.appendingPathComponent("message"), withIntermediateDirectories: true)

        let contactKeyHex = String(repeating: "a1", count: 32)
        let sessionKeyHex = String(repeating: "b2", count: 32)
        let msgKeyHex = String(repeating: "c3", count: 32)
        let imageAESKey = Data("0123456789abcdef".utf8)

        let contactDBURL = dbStorage.appendingPathComponent("contact/contact.db")
        let sessionDBURL = dbStorage.appendingPathComponent("session/session.db")
        let msgDBURL = dbStorage.appendingPathComponent("message/message_0.db")

        // Create encrypted contact.db
        try createEncryptedDB(at: contactDBURL, encKeyHex: contactKeyHex) { db in
            try execSQL(db, """
                CREATE TABLE contact (
                    username TEXT PRIMARY KEY,
                    local_type INTEGER,
                    alias TEXT,
                    remark TEXT,
                    nick_name TEXT
                );
                INSERT INTO contact VALUES ('wxid_alice', 1, 'alice_id', 'Alice 备注', 'Alice');
                INSERT INTO contact VALUES ('12345@chatroom', 2, '', '', '产品讨论组');
                INSERT INTO contact VALUES ('wxid_bob', 1, 'bob_id', '', 'Bob');
            """)
        }

        // Create encrypted session.db
        try createEncryptedDB(at: sessionDBURL, encKeyHex: sessionKeyHex) { db in
            try execSQL(db, """
                CREATE TABLE SessionTable (
                    username TEXT PRIMARY KEY,
                    summary TEXT,
                    unread_count INTEGER,
                    last_timestamp INTEGER,
                    sort_timestamp INTEGER
                );
                INSERT INTO SessionTable VALUES ('wxid_alice', '收到，谢谢', 0, 1766200000, 1766200000);
                INSERT INTO SessionTable VALUES ('12345@chatroom', '下周发版', 2, 1766190000, 1766190000);
            """)
        }

        // Prepare sample V2 image and local file
        let imgMD5 = "deadbeef00112233445566778899aabb"
        let aliceMD5 = MediaLocator.md5Hex("wxid_alice")
        let msgDate = Date(timeIntervalSince1970: 1766199950)
        let monthFormatter = DateFormatter()
        monthFormatter.locale = Locale(identifier: "en_US_POSIX")
        monthFormatter.dateFormat = "yyyy-MM"
        let monthStr = monthFormatter.string(from: msgDate)

        let imgDir = msgDir.appendingPathComponent("attach/\(aliceMD5)/\(monthStr)/Img", isDirectory: true)
        try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        jpeg.append(Data(repeating: 0x42, count: 64))
        jpeg.append(contentsOf: [0xFF, 0xD9])
        let encodedDat = try WeChatImageDecoder.encodeHybrid(
            plaintext: jpeg,
            magic: WeChatImageDecoder.v2Magic,
            aesKey: imageAESKey,
            aesSize: 32,
            xorSize: 16,
            xorKey: 0x77
        )
        try encodedDat.write(to: imgDir.appendingPathComponent("\(imgMD5).dat"))

        let fileDir = msgDir.appendingPathComponent("file/\(monthStr)", isDirectory: true)
        try fm.createDirectory(at: fileDir, withIntermediateDirectories: true)
        try Data("PDF MOCK CONTENT".utf8).write(to: fileDir.appendingPathComponent("spec.pdf"))

        // Create encrypted message_0.db with both plaintext & Zstd-compressed messages
        let aliceTable = "Msg_\(aliceMD5)"
        let groupTable = "Msg_\(MediaLocator.md5Hex("12345@chatroom"))"
        let compressedPayload = try ZstdDecompressor.compress(Data("这是一条 Zstd 压缩的历史消息：量子咖啡机".utf8))

        try createEncryptedDB(at: msgDBURL, encKeyHex: msgKeyHex) { db in
            try execSQL(db, """
                CREATE TABLE Name2Id (user_name TEXT PRIMARY KEY);
                INSERT INTO Name2Id (rowid, user_name) VALUES (1, 'wxid_me');
                INSERT INTO Name2Id (rowid, user_name) VALUES (2, 'wxid_alice');
                INSERT INTO Name2Id (rowid, user_name) VALUES (3, 'wxid_bob');

                CREATE TABLE "\(aliceTable)" (
                    local_id INTEGER PRIMARY KEY,
                    server_id INTEGER,
                    local_type INTEGER,
                    create_time INTEGER,
                    real_sender_id INTEGER,
                    message_content BLOB,
                    WCDB_CT_message_content INTEGER
                );
                INSERT INTO "\(aliceTable)" VALUES (1, 1001, 1, 1766199900, 2, '你好，周末有空吗？', 0);
                INSERT INTO "\(aliceTable)" VALUES (2, 1002, 1, 1766199910, 1, '有空的，去喝咖啡吧', 0);
                INSERT INTO "\(aliceTable)" VALUES (4, 1004, 3, 1766199950, 2, '<msg><img md5="\(imgMD5)" /></msg>', 0);
                INSERT INTO "\(aliceTable)" VALUES (5, 1005, 49, 1766199960, 2, '<msg><appmsg><title>spec.pdf</title><type>6</type><appattach><totallen>16</totallen><fileext>pdf</fileext></appattach></appmsg></msg>', 0);
                INSERT INTO "\(aliceTable)" VALUES (6, 1006, 1, 1766200000, 2, '收到，谢谢', 0);

                CREATE TABLE "\(groupTable)" (
                    local_id INTEGER PRIMARY KEY,
                    server_id INTEGER,
                    local_type INTEGER,
                    create_time INTEGER,
                    real_sender_id INTEGER,
                    message_content BLOB,
                    WCDB_CT_message_content INTEGER
                );
                INSERT INTO "\(groupTable)" VALUES (1, 2001, 1, 1766190000, 3, 'wxid_bob:\n下周发版', 0);
            """)

            // Insert Zstd-compressed BLOB row (local_id = 3)
            var stmt: OpaquePointer?
            let insertSQL = "INSERT INTO \"\(aliceTable)\" VALUES (3, 1003, 1, 1766199920, 2, ?, 4);"
            guard sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK else {
                throw SQLCipherError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            compressedPayload.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(compressedPayload.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw SQLCipherError.queryFailed(String(cString: sqlite3_errmsg(db)))
            }
        }

        let account = WeChatAccount(
            id: "wxid_me_abcd",
            directoryName: "wxid_me_abcd",
            rootURL: accountDir
        )
        let bundle = KeyBundle(
            accountId: account.id,
            databaseKeys: [
                "contact/contact.db": DatabaseKey(relativePath: "contact/contact.db", encKeyHex: contactKeyHex),
                "session/session.db": DatabaseKey(relativePath: "session/session.db", encKeyHex: sessionKeyHex),
                "message/message_0.db": DatabaseKey(relativePath: "message/message_0.db", encKeyHex: msgKeyHex)
            ],
            imageAESKeyHex: imageAESKey.hexString,
            imageXORKey: 0x77
        )
        let snapshotManager = SnapshotManager(baseURL: tempRoot.appendingPathComponent("snapshots", isDirectory: true))
        return SyntheticWeChatFixture(
            tempRoot: tempRoot,
            account: account,
            keyBundle: bundle,
            snapshotManager: snapshotManager,
            imageAESKey: imageAESKey
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private static func createEncryptedDB(at url: URL, encKeyHex: String, populate: (OpaquePointer) throws -> Void) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            throw SQLCipherError.openFailed("Cannot create test DB")
        }
        defer { sqlite3_close(db) }

        // First set raw key using a deterministic 16-byte salt so SQLCipher 4 encrypts page 1 with it
        var saltBytes = [UInt8](repeating: 0x55, count: 16)
        saltBytes[0] = UInt8(url.lastPathComponent.utf8.first ?? 1)
        let saltHex = Data(saltBytes).hexString
        let rawKeyPragma = "x'\(encKeyHex)\(saltHex)'"

        try execSQL(db, "PRAGMA key = \"\(rawKeyPragma)\";")
        try execSQL(db, "PRAGMA cipher_page_size = 4096;")
        try execSQL(db, "PRAGMA kdf_iter = 256000;")
        try execSQL(db, "PRAGMA cipher_hmac_algorithm = HMAC_SHA512;")
        try execSQL(db, "PRAGMA cipher_kdf_algorithm = PBKDF2_HMAC_SHA512;")
        try execSQL(db, "PRAGMA journal_mode = WAL;")
        try populate(db)
        try execSQL(db, "PRAGMA wal_checkpoint(FULL);")
    }

    private static func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        guard rc == SQLITE_OK else {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw SQLCipherError.queryFailed(msg)
        }
    }
}

@Suite("SQLCipher 4 Snapshot, Repository, Export & MCP Tests")
struct EndToEndTests {
    @Test("Real SQLCipher encryption, verifier, Zstd decompression, and repository queries")
    func repositoryEndToEnd() async throws {
        let fixture = try SyntheticWeChatFixture.create()
        defer { fixture.cleanup() }

        // Verify raw file on disk is actually encrypted (NOT plaintext SQLite)
        let contactDB = fixture.account.dbStorageURL.appendingPathComponent("contact/contact.db")
        let header = try FileHandle(forReadingFrom: contactDB).read(upToCount: 16) ?? Data()
        #expect(String(decoding: header, as: UTF8.self) != "SQLite format 3\0")

        // Verify CommonCrypto page-1 HMAC verifier agrees with real SQLCipher
        let contactKeyHex = fixture.keyBundle.key(forRelativePath: "contact/contact.db")!.encKeyHex
        #expect(SQLCipherVerifier.verifyDatabaseFile(encKeyHex: contactKeyHex, at: contactDB))
        #expect(!SQLCipherVerifier.verifyDatabaseFile(encKeyHex: String(repeating: "ff", count: 32), at: contactDB))

        let repo = WeChatRepository(
            account: fixture.account,
            snapshotManager: fixture.snapshotManager,
            keyBundle: fixture.keyBundle
        )
        let status = try await repo.syncSnapshot()
        #expect(status.databaseCount == 3)

        // Confirm cipher_version is SQLCipher 4.x
        let snapContactURL = fixture.snapshotManager.snapshotDatabaseURL(accountId: fixture.account.id, relativePath: "contact/contact.db")
        let pragma = try fixture.keyBundle.key(forRelativePath: "contact/contact.db")!.rawKeyPragmaValue(forDBAt: snapContactURL)
        let conn = try SQLCipherConnection(url: snapContactURL, rawKeyPragma: pragma)
        let version = try conn.cipherVersion()
        #expect(version.hasPrefix("4."))
        conn.close()

        // List contacts
        let contacts = try await repo.listContacts()
        #expect(contacts.count >= 2)
        #expect(contacts.first?.username == "wxid_alice")
        #expect(contacts.first?.displayName == "Alice 备注")

        // Fetch messages including Zstd-compressed row
        let messages = try await repo.fetchMessages(chatUsername: "wxid_alice")
        #expect(messages.count == 6)
        #expect(messages.contains(where: { $0.text.contains("量子咖啡机") }))
        #expect(messages.contains(where: { $0.isFromSelf && $0.text.contains("去喝咖啡") }))

        // Search inside Zstd-compressed message
        let searchHits = try await repo.searchMessages(query: "量子咖啡机")
        #expect(searchHits.count == 1)
        #expect(searchHits.first?.localId == 3)

        // Context around target message
        let context = try await repo.getMessageContext(chatUsername: "wxid_alice", messageLocalId: 3, before: 1, after: 1)
        #expect(context.map(\.localId) == [2, 3, 4])

        // Group message sender resolution
        let groupMessages = try await repo.fetchMessages(chatUsername: "12345@chatroom")
        #expect(groupMessages.count == 1)
        #expect(groupMessages.first?.senderName == "Bob")
        #expect(groupMessages.first?.text == "下周发版")
    }

    @Test("Export single & batch contacts to Markdown, JSON, CSV with assets")
    func exportEndToEnd() async throws {
        let fixture = try SyntheticWeChatFixture.create()
        defer { fixture.cleanup() }

        let repo = WeChatRepository(
            account: fixture.account,
            snapshotManager: fixture.snapshotManager,
            keyBundle: fixture.keyBundle
        )
        _ = try await repo.syncSnapshot()
        let contacts = try await repo.listContacts()
        let alice = try #require(contacts.first(where: { $0.username == "wxid_alice" }))
        let group = try #require(contacts.first(where: { $0.username == "12345@chatroom" }))

        let exporter = ChatExporter(repository: repo)
        let exportDest = fixture.tempRoot.appendingPathComponent("exports", isDirectory: true)

        // Single export
        let singleResult = try await exporter.export(
            contacts: [alice],
            options: ExportOptions(
                formats: [.markdown, .json, .csv],
                includeAssets: true,
                destinationURL: exportDest
            )
        )
        #expect(singleResult.exportedContacts == 1)
        #expect(singleResult.totalMessages == 6)
        #expect(singleResult.exportedAssets == 2) // 1 decoded image + 1 copied pdf

        let mdURL = singleResult.outputURL.appendingPathComponent("Alice 备注.md")
        let mdContent = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(mdContent.contains("![图片](assets/msg_4.jpg)"))
        #expect(mdContent.contains("[文件: spec.pdf](assets/spec.pdf)"))
        #expect(mdContent.contains("量子咖啡机"))

        // Batch export
        let batchResult = try await exporter.export(
            contacts: [alice, group],
            options: ExportOptions(
                formats: [.markdown],
                includeAssets: false,
                destinationURL: exportDest
            )
        )
        #expect(batchResult.exportedContacts == 2)
        #expect(batchResult.totalMessages == 7)
        let subDirs = try FileManager.default.contentsOfDirectory(at: batchResult.outputURL, includingPropertiesForKeys: nil)
        #expect(subDirs.count == 2)
    }

    @Test("Streamable HTTP MCP server enforces Bearer auth and serves all 5 tools")
    func mcpServerEndToEnd() async throws {
        let fixture = try SyntheticWeChatFixture.create()
        defer { fixture.cleanup() }

        let repo = WeChatRepository(
            account: fixture.account,
            snapshotManager: fixture.snapshotManager,
            keyBundle: fixture.keyBundle
        )
        _ = try await repo.syncSnapshot()

        let token = "test-secret-bearer-token-123456"
        let handler = MCPToolHandler(repositoryProvider: { repo })
        let server = MCPHTTPServer(handler: handler, tokenProvider: { token })
        let port = try await server.start(port: 0)
        defer { server.stop() }

        let endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!

        // 1. Missing token -> 401
        var unauthReq = URLRequest(url: endpoint)
        unauthReq.httpMethod = "POST"
        unauthReq.httpBody = Data("{}".utf8)
        let (_, unauthResp) = try await URLSession.shared.data(for: unauthReq)
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)

        func postMCP(_ body: [String: Any]) async throws -> [String: Any] {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // 2. Initialize
        let initResp = try await postMCP([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": MCPConstants.protocolVersion]
        ])
        #expect((initResp["result"] as? [String: Any]) != nil)

        // 3. List tools -> verify exact 7 read-only tools
        let listResp = try await postMCP([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list"
        ])
        let tools = ((listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        #expect(names == ["list_contacts", "get_messages", "search_messages", "get_message_context", "sync_snapshot", "list_files", "read_file"])

        // 4. Call each tool
        let contactsResp = try await postMCP([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "list_contacts", "arguments": ["query": "Alice"]]
        ])
        let contactsText = ((((contactsResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
        #expect(contactsText.contains("wxid_alice"))

        let messagesResp = try await postMCP([
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "get_messages", "arguments": ["contact": "Alice 备注", "limit": 10]]
        ])
        let messagesText = ((((messagesResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
        #expect(messagesText.contains("量子咖啡机"))

        let searchResp = try await postMCP([
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "search_messages", "arguments": ["query": "咖啡机"]]
        ])
        let searchText = ((((searchResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
        #expect(searchText.contains("量子咖啡机"))

        let ctxResp = try await postMCP([
            "jsonrpc": "2.0", "id": 6, "method": "tools/call",
            "params": ["name": "get_message_context", "arguments": ["contact": "wxid_alice", "message_id": 3, "before": 1, "after": 1]]
        ])
        let ctxText = ((((ctxResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
        #expect(ctxText.contains("去喝咖啡"))

        let syncResp = try await postMCP([
            "jsonrpc": "2.0", "id": 7, "method": "tools/call",
            "params": ["name": "sync_snapshot", "arguments": [:]]
        ])
        let syncText = ((((syncResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
        #expect(syncText.contains("database_count"))

        // 5. list_files & read_file (both text/file metadata and image base64 block)
        let filesResp = try await postMCP([
            "jsonrpc": "2.0", "id": 8, "method": "tools/call",
            "params": ["name": "list_files", "arguments": ["query": "spec"]]
        ])
        let filesText = ((((filesResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
        #expect(filesText.contains("spec.pdf"))
        #expect(filesText.contains("\"available_locally\" : true"))

        let imgReadResp = try await postMCP([
            "jsonrpc": "2.0", "id": 9, "method": "tools/call",
            "params": ["name": "read_file", "arguments": ["contact": "wxid_alice", "message_id": 4]]
        ])
        let imgContent = ((imgReadResp["result"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
        #expect(imgContent.contains(where: { ($0["type"] as? String) == "image" && (($0["data"] as? String)?.isEmpty == false) }))

        // Also write a plain text file under msg/file and read it via MCP read_file
        let monthFormatter = DateFormatter()
        monthFormatter.locale = Locale(identifier: "en_US_POSIX")
        monthFormatter.dateFormat = "yyyy-MM"
        let monthStr = monthFormatter.string(from: Date())
        let noteDir = fixture.account.msgURL.appendingPathComponent("file/\(monthStr)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        try Data("你好，这是通过 MCP 读取的测试文档。".utf8).write(to: noteDir.appendingPathComponent("notes.txt"))

        let noteReadResp = try await postMCP([
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": ["name": "read_file", "arguments": ["filename": "notes.txt"]]
        ])
        let noteText = ((((noteReadResp["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String) ?? ""
        #expect(noteText.contains("通过 MCP 读取的测试文档"))
    }

    @Test("packed_info_data MD5 extraction, V2 AES first-block verifier, 16-byte LLDB hex parser, and file traversal guard")
    func mediaAndFileHelpers() throws {
        // 1. packed_info_data protobuf marker extraction
        let expectedMD5 = "0123456789abcdef0123456789abcdef"
        var blob = Data([0x08, 0x01, 0x12, 0x22, 0x0A, 0x20])
        blob.append(Data(expectedMD5.utf8))
        blob.append(contentsOf: [0x18, 0x00])
        #expect(MediaLocator.extractMD5FromPackedInfo(blob) == expectedMD5)

        // 2. V2 AES-128-ECB first-block verifier
        let key = Data("abcdef0123456789".utf8)
        let wrongKey = Data("0000000000000000".utf8)
        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        jpeg.append(Data(repeating: 0x33, count: 42))
        jpeg.append(contentsOf: [0xFF, 0xD9])
        let v2 = try WeChatImageDecoder.encodeHybrid(
            plaintext: jpeg,
            magic: WeChatImageDecoder.v2Magic,
            aesKey: key,
            aesSize: 32,
            xorSize: 16,
            xorKey: 0x44
        )
        let firstBlock = v2.subdata(in: 15..<31)
        #expect(WeChatImageDecoder.verifyV2AESKey(key, againstFirstBlock: firstBlock))
        #expect(!WeChatImageDecoder.verifyV2AESKey(wrongKey, againstFirstBlock: firstBlock))

        // 3. 16-byte LLDB hex dump parser
        let dump = """
        0x600001000000: 0x61 0x62 0x63 0x64 0x65 0x66 0x30 0x31
        0x600001000008: 0x32 0x33 0x34 0x35 0x36 0x37 0x38 0x39
        """
        let parsed16 = LLDBPassphraseExtractor.parseHexDump(dump, byteCount: 16)
        #expect(parsed16.count == 1)
        #expect(parsed16[0] == Data("abcdef0123456789".utf8))

        // 4. FileContentExtractor traversal protection
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("WeChatFileGuard-\(UUID().uuidString)", isDirectory: true)
        let allowed = root.appendingPathComponent("msg", isDirectory: true)
        try fm.createDirectory(at: allowed, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let outside = root.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outside)
        #expect(throws: Error.self) {
            _ = try FileContentExtractor.extract(fileURL: outside, allowedRootURL: allowed)
        }
    }

    @Test("packed_info_data multi-candidate extraction and hardlink attach dir resolution")
    func packedInfoCandidatesAndAttachDir() throws {
        let md5 = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
        var blob = Data([0x08, 0x01, 0x12, 0x22, 0x0A, 0x20])
        blob.append(Data(md5.utf8))
        blob.append(contentsOf: [0x1A, 0x0C])
        blob.append(Data("4_1700001234".utf8))
        blob.append(contentsOf: [0x20, 0x01])

        let candidates = MediaLocator.extractCandidatesFromPackedInfo(blob)
        #expect(candidates.contains(md5))
        #expect(candidates.contains("4_1700001234"))

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("WeChatAttachDir-\(UUID().uuidString)", isDirectory: true)
        let imgDir = root
            .appendingPathComponent("msg", isDirectory: true)
            .appendingPathComponent("attach", isDirectory: true)
            .appendingPathComponent("dirhash1", isDirectory: true)
            .appendingPathComponent("2026-12", isDirectory: true)
            .appendingPathComponent("Img", isDirectory: true)
        try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let thumbURL = imgDir.appendingPathComponent("4_1700001234_t.dat")
        let fullURL = imgDir.appendingPathComponent("4_1700001234.dat")
        try Data([1, 2, 3]).write(to: thumbURL)
        try Data([4, 5, 6]).write(to: fullURL)

        let account = WeChatAccount(
            id: "test_acc",
            directoryName: "test_acc",
            rootURL: root,
            dbStorageURL: root.appendingPathComponent("db_storage", isDirectory: true),
            msgURL: root.appendingPathComponent("msg", isDirectory: true)
        )
        let located = MediaLocator.locateImageInAttachDir(
            account: account,
            dir1: "dirhash1",
            dir2: "2026-12",
            fileName: "4_1700001234_t.dat"
        )
        #expect(located.full == fullURL)
        #expect(located.thumbnail == thumbURL)
    }

    @Test("Offline V2 image key derivation from kvcomm .statistic filenames")
    func offlineV2ImageKeyDerivation() throws {
        let filenames = [
            "key_0_1000000001_1_1700000001_1111111111_3600_input.statistic",
            "key_2987654321_1000000001_1_1700000002_2222222222_3600_ready.statistic",
            "key_reportnow_2987654321_1000000001_1_1700000003_3333333333_600_input.statistic",
            "ignore.txt"
        ]
        #expect(WeChatImageDecoder.extractUINsFromKVCommFilenames(filenames) == [2987654321])

        let fm = FileManager.default
        let docsRoot = fm.temporaryDirectory.appendingPathComponent("WeChatOfflineImgKey-\(UUID().uuidString)", isDirectory: true)
        let accountRoot = docsRoot
            .appendingPathComponent("xwechat_files", isDirectory: true)
            .appendingPathComponent("wxid_testuser_abcd", isDirectory: true)
        let imgDir = accountRoot
            .appendingPathComponent("msg/attach/chatdir/2026-12/Img", isDirectory: true)
        let kvcommDir = docsRoot
            .appendingPathComponent("app_data/net/kvcomm", isDirectory: true)
        try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: kvcommDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: docsRoot) }

        let statFile = kvcommDir.appendingPathComponent("key_2987654321_1000000001_1_1700000002_2222222222_3600_ready.statistic")
        try Data().write(to: statFile)

        let md5Hex = Insecure.MD5.hash(data: Data("2987654321wxid_testuser".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let aesKey = Data(md5Hex.prefix(16).utf8)
        let xorKey = UInt8(2987654321 & 0xFF)

        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        jpeg.append(Data(repeating: 0x42, count: 64))
        jpeg.append(contentsOf: [0xFF, 0xD9])
        let encoded = try WeChatImageDecoder.encodeHybrid(
            plaintext: jpeg,
            magic: WeChatImageDecoder.v2Magic,
            aesKey: aesKey,
            aesSize: 32,
            xorSize: 16,
            xorKey: xorKey
        )
        try encoded.write(to: imgDir.appendingPathComponent("sample.dat"))

        let account = WeChatAccount(
            id: "wxid_testuser_abcd",
            directoryName: "wxid_testuser_abcd",
            rootURL: accountRoot
        )
        let derived = WeChatImageDecoder.deriveOfflineV2ImageKey(for: account, extraSearchDirs: [kvcommDir])
        #expect(derived?.aesKeyHex == aesKey.hexString)
        #expect(derived?.xorKey == xorKey)
    }

    @Test("SnapshotManager.syncIfNeeded skips unchanged DBs and refreshes when source DB changes")
    func snapshotAutoRefreshOnChange() async throws {
        let fixture = try SyntheticWeChatFixture.create()
        defer { fixture.cleanup() }

        let repo = WeChatRepository(
            account: fixture.account,
            snapshotManager: fixture.snapshotManager,
            keyBundle: fixture.keyBundle
        )
        _ = try await repo.syncSnapshot()

        // Unchanged source DB -> returns nil
        let skipped = try fixture.snapshotManager.syncIfNeeded(account: fixture.account)
        #expect(skipped == nil)

        // Append a brand-new encrypted message to the source message_0.db
        let msgDB = fixture.account.dbStorageURL.appendingPathComponent("message/message_0.db")
        let msgKey = fixture.keyBundle.key(forRelativePath: "message/message_0.db")!
        let pragma = try msgKey.rawKeyPragmaValue(forDBAt: msgDB)
        let conn = try SQLCipherConnection(url: msgDB, rawKeyPragma: pragma, readOnly: false)
        let tableName = "Msg_\(MediaLocator.md5Hex("wxid_alice"))"
        try conn.execute("""
        INSERT INTO "\(tableName)" (local_id, server_id, local_type, create_time, real_sender_id, message_content, WCDB_CT_message_content)
        VALUES (99, 9900, 1, 1730000999, 1, '刚刚收到的最新消息', 0);
        """)
        conn.close()

        // Bump modification time explicitly in case FS clock resolution is coarse
        let bumpedDate = Date().addingTimeInterval(2)
        try FileManager.default.setAttributes([.modificationDate: bumpedDate], ofItemAtPath: msgDB.path)

        let refreshed = try await repo.syncSnapshotIfNeeded()
        #expect(refreshed != nil)

        let msgs = try await repo.fetchMessages(chatUsername: "wxid_alice", limit: 50, newestFirst: true)
        let latest = msgs.first { $0.localId == 99 }
        #expect(latest?.text == "刚刚收到的最新消息")

        // Second check without further changes -> returns nil again
        let skippedAgain = try await repo.syncSnapshotIfNeeded()
        #expect(skippedAgain == nil)
    }
}

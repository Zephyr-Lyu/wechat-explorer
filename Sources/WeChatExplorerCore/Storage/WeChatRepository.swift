import Foundation

public enum RepositoryError: LocalizedError, Sendable {
    case snapshotMissing
    case keyMissing(String)
    case contactNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .snapshotMissing:
            return "尚未同步微信数据库快照，请先点击「同步」。"
        case .keyMissing(let path):
            return "缺少数据库密钥：\(path)"
        case .contactNotFound(let identifier):
            return "未找到联系人或群聊：\(identifier)"
        }
    }
}

/// Thread-safe, read-only repository over APFS encrypted snapshots decrypted live via SQLCipher 4.
/// Zero plaintext chat databases are ever written to disk.
public actor WeChatRepository {
    public let account: WeChatAccount
    public let snapshotManager: SnapshotManager
    private var keyBundle: KeyBundle
    private var contactCache: [String: Contact] = [:]
    private struct HardlinkEntry {
        let fileName: String
        let dir1: String?
        let dir2: String?
    }

    private var hardlinkImageIndex: [String: HardlinkEntry]?
    private var hardlinkFileIndex: [String: HardlinkEntry]?
    private var inferredXORKey: UInt8?
    private var didAttemptXORInference = false
    private let decodedImageCache = NSCache<NSString, NSData>()

    public init(
        account: WeChatAccount,
        snapshotManager: SnapshotManager,
        keyBundle: KeyBundle
    ) {
        self.account = account
        self.snapshotManager = snapshotManager
        self.keyBundle = keyBundle
        self.decodedImageCache.countLimit = 200
    }

    public func updateKeyBundle(_ bundle: KeyBundle) {
        self.keyBundle = bundle
        self.contactCache.removeAll()
        self.hardlinkImageIndex = nil
        self.hardlinkFileIndex = nil
        self.decodedImageCache.removeAllObjects()
    }

    public func hasImageAESKey() -> Bool {
        keyBundle.imageAESKeyData != nil
    }

    public func currentKeyBundle() -> KeyBundle {
        keyBundle
    }

    public func syncSnapshot() throws -> SyncStatus {
        let status = try snapshotManager.sync(account: account)
        contactCache.removeAll()
        hardlinkImageIndex = nil
        hardlinkFileIndex = nil
        return status
    }

    /// Refreshes the encrypted APFS snapshot only when source `.db`/`.db-wal` files have changed.
    public func syncSnapshotIfNeeded() throws -> SyncStatus? {
        guard let status = try snapshotManager.syncIfNeeded(account: account) else {
            return nil
        }
        contactCache.removeAll()
        hardlinkImageIndex = nil
        hardlinkFileIndex = nil
        return status
    }

    public func listContacts(
        query: String? = nil,
        filter: ContactFilter = .all,
        limit: Int = 500
    ) throws -> [Contact] {
        guard snapshotManager.hasSnapshot(for: account.id) else {
            throw RepositoryError.snapshotMissing
        }

        let contactsByUsername = try loadRawContacts()
        let sessionsByUsername = (try? loadSessions()) ?? [:]
        contactCache = contactsByUsername

        let noisyUsernames: Set<String> = [
            "fmessage", "medianote", "floatbottle", "newsapp",
            "brandsessionholder", "brandservicesessionholder",
            "notifymessage", "weixin", "qqmail", "qmessage", "tmessage", "lbsapp",
            "shakeapp", "voiceinputapp", "linkedinplugin", "masssendapp", "helper_entry",
            "filehelper_placeholder"
        ]

        var merged: [Contact] = []
        var seen = Set<String>()

        // Prefer sessions first (they have sort_timestamp and summary)
        for (username, session) in sessionsByUsername {
            if noisyUsernames.contains(username) || username.hasPrefix("gh_") {
                continue
            }
            seen.insert(username)
            let base = contactsByUsername[username]
            let isGroup = username.hasSuffix("@chatroom")
            let contact = Contact(
                username: username,
                nickName: base?.nickName ?? "",
                remark: base?.remark ?? "",
                alias: base?.alias ?? "",
                localType: base?.localType ?? (isGroup ? 2 : 1),
                isGroup: isGroup,
                lastTimestamp: session.lastTimestamp,
                sortTimestamp: session.sortTimestamp,
                summary: session.summary,
                unreadCount: session.unreadCount
            )
            merged.append(contact)
        }

        // Also include contacts from contact.db that aren't in SessionTable
        for (username, base) in contactsByUsername where !seen.contains(username) {
            if noisyUsernames.contains(username) || username.hasPrefix("gh_") {
                continue
            }
            // Skip non-friend system rows unless they are chatrooms or filehelper
            if base.localType == 0 && !base.isGroup && username != "filehelper" {
                continue
            }
            merged.append(base)
        }

        // Filter
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var filtered = merged.filter { contact in
            switch filter {
            case .all: break
            case .contact: if contact.isGroup { return false }
            case .group: if !contact.isGroup { return false }
            }
            if !trimmedQuery.isEmpty {
                return contact.displayName.lowercased().contains(trimmedQuery)
                    || contact.nickName.lowercased().contains(trimmedQuery)
                    || contact.remark.lowercased().contains(trimmedQuery)
                    || contact.alias.lowercased().contains(trimmedQuery)
                    || contact.username.lowercased().contains(trimmedQuery)
            }
            return true
        }

        // Sort: active sessions by sortTimestamp desc, then display name asc
        filtered.sort { lhs, rhs in
            if lhs.sortTimestamp != rhs.sortTimestamp {
                return lhs.sortTimestamp > rhs.sortTimestamp
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        return Array(filtered.prefix(max(1, limit)))
    }

    public func resolveContact(_ identifier: String) throws -> Contact {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = try listContacts(query: nil, filter: .all, limit: 10_000)
        if let exact = all.first(where: { $0.username == trimmed }) {
            return exact
        }
        let lower = trimmed.lowercased()
        if let exactName = all.first(where: {
            $0.remark.lowercased() == lower
                || $0.nickName.lowercased() == lower
                || $0.alias.lowercased() == lower
                || $0.displayName.lowercased() == lower
        }) {
            return exactName
        }
        if let fuzzy = all.first(where: {
            $0.displayName.lowercased().contains(lower)
                || $0.username.lowercased().contains(lower)
        }) {
            return fuzzy
        }
        throw RepositoryError.contactNotFound(identifier)
    }

    public func fetchMessages(
        chatUsername: String,
        startDate: Date? = nil,
        endDate: Date? = nil,
        limit: Int = 200,
        offset: Int = 0,
        newestFirst: Bool = false
    ) throws -> [ChatMessage] {
        guard snapshotManager.hasSnapshot(for: account.id) else {
            throw RepositoryError.snapshotMissing
        }
        if contactCache.isEmpty {
            contactCache = (try? loadRawContacts()) ?? [:]
        }

        let tableName = "Msg_\(MediaLocator.md5Hex(chatUsername))"
        let shards = messageShardPaths()
        let isGroup = chatUsername.hasSuffix("@chatroom")
        let selfUsername = account.displayIdentifier

        var collected: [ChatMessage] = []
        for relPath in shards {
            guard let conn = try? openConnection(relativePath: relPath) else { continue }
            defer { conn.close() }

            guard let tables = try? conn.tableNames(), tables.contains(tableName) else { continue }
            let cols = (try? conn.columnNames(of: tableName)) ?? []
            let name2Id = loadName2IdMap(conn: conn)

            var whereClauses: [String] = []
            var bindings: [SQLValue] = []
            if let startDate, cols.contains("create_time") {
                whereClauses.append("create_time >= ?")
                bindings.append(.integer(Int64(startDate.timeIntervalSince1970)))
            }
            if let endDate, cols.contains("create_time") {
                whereClauses.append("create_time <= ?")
                bindings.append(.integer(Int64(endDate.timeIntervalSince1970)))
            }

            let selectCols = buildMessageSelectColumns(from: cols)
            var sql = "SELECT \(selectCols) FROM \"\(tableName)\""
            if !whereClauses.isEmpty {
                sql += " WHERE " + whereClauses.joined(separator: " AND ")
            }
            sql += " ORDER BY create_time DESC, local_id DESC"
            // Fetch enough rows across shards when offset/limit is applied
            let fetchCap = max(limit + offset, 50)
            sql += " LIMIT \(fetchCap)"

            let rows = (try? conn.queryDicts(sql, bindings: bindings)) ?? []
            for row in rows {
                if let msg = parseMessageRow(
                    row,
                    chatUsername: chatUsername,
                    isGroup: isGroup,
                    name2Id: name2Id,
                    selfUsername: selfUsername
                ) {
                    collected.append(msg)
                }
            }
        }

        // Sort globally across shards
        collected.sort {
            if $0.timestamp != $1.timestamp {
                return $0.timestamp > $1.timestamp
            }
            return $0.localId > $1.localId
        }

        let start = min(offset, collected.count)
        let end = min(start + max(0, limit), collected.count)
        var page = Array(collected[start..<end])
        if !newestFirst {
            page.reverse()
        }
        return page
    }

    public func searchMessages(
        query: String,
        chatUsername: String? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil,
        limit: Int = 50
    ) throws -> [ChatMessage] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        guard snapshotManager.hasSnapshot(for: account.id) else {
            throw RepositoryError.snapshotMissing
        }
        if contactCache.isEmpty {
            contactCache = (try? loadRawContacts()) ?? [:]
        }

        // Build reverse map md5(username) -> username for global searches
        var md5ToUsername: [String: String] = [:]
        for username in contactCache.keys {
            md5ToUsername[MediaLocator.md5Hex(username)] = username
        }

        let targetTable = chatUsername.map { "Msg_\(MediaLocator.md5Hex($0))" }
        let selfUsername = account.displayIdentifier
        var matches: [ChatMessage] = []

        for relPath in messageShardPaths() {
            guard let conn = try? openConnection(relativePath: relPath) else { continue }
            defer { conn.close() }

            let tables = (try? conn.tableNames()) ?? []
            let msgTables = tables.filter { table in
                if let targetTable { return table == targetTable }
                return table.hasPrefix("Msg_")
            }
            let name2Id = loadName2IdMap(conn: conn)

            for table in msgTables {
                let hash = String(table.dropFirst(4))
                let resolvedChat = chatUsername ?? md5ToUsername[hash] ?? table
                let isGroup = resolvedChat.hasSuffix("@chatroom")
                let cols = (try? conn.columnNames(of: table)) ?? []
                let selectCols = buildMessageSelectColumns(from: cols)

                var whereClauses: [String] = []
                var bindings: [SQLValue] = []
                if let startDate, cols.contains("create_time") {
                    whereClauses.append("create_time >= ?")
                    bindings.append(.integer(Int64(startDate.timeIntervalSince1970)))
                }
                if let endDate, cols.contains("create_time") {
                    whereClauses.append("create_time <= ?")
                    bindings.append(.integer(Int64(endDate.timeIntervalSince1970)))
                }

                // Query rows in descending order and match after Zstd decompression so compressed rows are never missed
                var sql = "SELECT \(selectCols) FROM \"\(table)\""
                if !whereClauses.isEmpty {
                    sql += " WHERE " + whereClauses.joined(separator: " AND ")
                }
                sql += " ORDER BY create_time DESC, local_id DESC"

                let rows = (try? conn.queryDicts(sql, bindings: bindings)) ?? []
                for row in rows {
                    guard let msg = parseMessageRow(
                        row,
                        chatUsername: resolvedChat,
                        isGroup: isGroup,
                        name2Id: name2Id,
                        selfUsername: selfUsername
                    ) else { continue }

                    let haystack = [
                        msg.text,
                        msg.quoted?.content ?? "",
                        msg.link?.title ?? "",
                        msg.file?.filename ?? ""
                    ].joined(separator: " ").lowercased()

                    if haystack.contains(needle) {
                        matches.append(msg)
                    }
                }
            }
        }

        matches.sort {
            if $0.timestamp != $1.timestamp {
                return $0.timestamp > $1.timestamp
            }
            return $0.localId > $1.localId
        }
        return Array(matches.prefix(max(1, limit)))
    }

    public func getMessageContext(
        chatUsername: String,
        messageLocalId: Int64,
        before: Int = 10,
        after: Int = 10
    ) throws -> [ChatMessage] {
        // Fetch chronological history for this conversation and slice around localId
        let all = try fetchMessages(
            chatUsername: chatUsername,
            startDate: nil,
            endDate: nil,
            limit: 50_000,
            offset: 0,
            newestFirst: false
        )
        guard let targetIdx = all.firstIndex(where: { $0.localId == messageLocalId }) else {
            return []
        }
        let startIdx = max(0, targetIdx - max(0, before))
        let endIdx = min(all.count, targetIdx + max(0, after) + 1)
        return Array(all[startIdx..<endIdx])
    }

    public func fetchMessage(chatUsername: String, localId: Int64) throws -> ChatMessage? {
        let context = try getMessageContext(chatUsername: chatUsername, messageLocalId: localId, before: 0, after: 0)
        return context.first
    }

    public func listFileMessages(
        query: String? = nil,
        chatUsername: String? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil,
        limit: Int = 30
    ) throws -> [ChatMessage] {
        guard snapshotManager.hasSnapshot(for: account.id) else {
            throw RepositoryError.snapshotMissing
        }
        if contactCache.isEmpty {
            contactCache = (try? loadRawContacts()) ?? [:]
        }
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        var md5ToUsername: [String: String] = [:]
        for username in contactCache.keys {
            md5ToUsername[MediaLocator.md5Hex(username)] = username
        }
        let targetTable = chatUsername.map { "Msg_\(MediaLocator.md5Hex($0))" }
        let selfUsername = account.displayIdentifier

        var results: [ChatMessage] = []
        for relPath in messageShardPaths() {
            guard let conn = try? openConnection(relativePath: relPath) else { continue }
            defer { conn.close() }
            let tables = (try? conn.tableNames()) ?? []
            let msgTables = tables.filter { table in
                if let targetTable { return table == targetTable }
                return table.hasPrefix("Msg_")
            }
            let name2Id = loadName2IdMap(conn: conn)

            for table in msgTables {
                let hash = String(table.dropFirst(4))
                let resolvedChat = chatUsername ?? md5ToUsername[hash] ?? table
                let isGroup = resolvedChat.hasSuffix("@chatroom")
                let cols = (try? conn.columnNames(of: table)) ?? []
                let selectCols = buildMessageSelectColumns(from: cols)

                var whereClauses: [String] = []
                var bindings: [SQLValue] = []
                if cols.contains("local_type") {
                    whereClauses.append("(local_type & 4294967295) = 49")
                }
                if let startDate, cols.contains("create_time") {
                    whereClauses.append("create_time >= ?")
                    bindings.append(.integer(Int64(startDate.timeIntervalSince1970)))
                }
                if let endDate, cols.contains("create_time") {
                    whereClauses.append("create_time <= ?")
                    bindings.append(.integer(Int64(endDate.timeIntervalSince1970)))
                }

                var sql = "SELECT \(selectCols) FROM \"\(table)\""
                if !whereClauses.isEmpty {
                    sql += " WHERE " + whereClauses.joined(separator: " AND ")
                }
                sql += " ORDER BY create_time DESC, local_id DESC"

                let rows = (try? conn.queryDicts(sql, bindings: bindings)) ?? []
                for row in rows {
                    guard let msg = parseMessageRow(
                        row,
                        chatUsername: resolvedChat,
                        isGroup: isGroup,
                        name2Id: name2Id,
                        selfUsername: selfUsername
                    ), msg.kind == .file else { continue }

                    if !needle.isEmpty {
                        let name = (msg.file?.filename ?? msg.text).lowercased()
                        guard name.contains(needle) else { continue }
                    }
                    results.append(msg)
                }
            }
        }

        results.sort { $0.timestamp > $1.timestamp }
        return Array(results.prefix(max(1, limit)))
    }

    public func decodeImageData(for message: ChatMessage, thumbnail: Bool) -> DecodedImage? {
        guard let img = message.image else { return nil }
        let pathString = thumbnail ? (img.thumbnailPath ?? img.localPath) : (img.localPath ?? img.thumbnailPath)
        guard let pathString else { return nil }

        let cacheKey = "\(thumbnail ? "t" : "f"):\(pathString)" as NSString
        if let cached = decodedImageCache.object(forKey: cacheKey) {
            let data = Data(referencing: cached)
            let ext = WeChatImageDecoder.detectImageExtension(data) ?? "jpg"
            return DecodedImage(data: data, fileExtension: ext)
        }

        if keyBundle.imageXORKey == nil && !didAttemptXORInference {
            didAttemptXORInference = true
            let attachURL = account.msgURL.appendingPathComponent("attach", isDirectory: true)
            inferredXORKey = WeChatImageDecoder.inferGlobalXORKey(in: attachURL)
        }

        let url = URL(fileURLWithPath: pathString)
        guard let decoded = try? WeChatImageDecoder.decodeFile(
            at: url,
            v2AESKey: keyBundle.imageAESKeyData,
            xorKey: keyBundle.imageXORKey ?? inferredXORKey
        ) else {
            return nil
        }
        decodedImageCache.setObject(decoded.data as NSData, forKey: cacheKey)
        return decoded
    }

    public func contactDisplayName(for username: String) -> String {
        if contactCache.isEmpty {
            contactCache = (try? loadRawContacts()) ?? [:]
        }
        return contactCache[username]?.displayName ?? username
    }

    // MARK: - Private DB Helpers

    private func openConnection(relativePath: String) throws -> SQLCipherConnection {
        let url = snapshotManager.snapshotDatabaseURL(accountId: account.id, relativePath: relativePath)
        let resolvedKey: DatabaseKey
        if let existing = keyBundle.key(forRelativePath: relativePath) {
            resolvedKey = existing
        } else if let passData = keyBundle.passphraseData,
                  let saltHex = DatabaseKey.readSaltHex(from: url),
                  let saltData = Data(hexString: saltHex),
                  let derived = SQLCipherVerifier.deriveEncKey(passphrase: passData, salt: saltData) {
            let newKey = DatabaseKey(relativePath: relativePath, encKeyHex: derived.hexString, saltHex: saltHex)
            keyBundle.databaseKeys[DatabaseKey.normalizePath(relativePath)] = newKey
            resolvedKey = newKey
        } else {
            throw RepositoryError.keyMissing(relativePath)
        }
        let rawPragma = try resolvedKey.rawKeyPragmaValue(forDBAt: url)
        return try SQLCipherConnection(url: url, rawKeyPragma: rawPragma, readOnly: true)
    }

    private func messageShardPaths() -> [String] {
        snapshotManager.listSnapshotDatabases(accountId: account.id).filter { path in
            let base = (path as NSString).lastPathComponent
            return base.hasPrefix("message_") && base.hasSuffix(".db")
        }
    }

    private func loadRawContacts() throws -> [String: Contact] {
        let conn = try openConnection(relativePath: "contact/contact.db")
        defer { conn.close() }

        let tables = try conn.tableNames()
        let table = tables.contains("contact") ? "contact" : (tables.contains("rcontact") ? "rcontact" : nil)
        guard let table else { return [:] }

        let cols = try conn.columnNames(of: table)
        let wanted = ["username", "user_name", "nick_name", "nickname", "remark", "alias", "local_type"]
            .filter { cols.contains($0) }
        guard !wanted.isEmpty else { return [:] }

        let sql = "SELECT \(wanted.joined(separator: ", ")) FROM \"\(table)\";"
        let rows = try conn.queryDicts(sql)
        var result: [String: Contact] = [:]
        for row in rows {
            guard let username = (row["username"] ?? row["user_name"])?.stringValue,
                  !username.isEmpty else { continue }
            let nick = (row["nick_name"] ?? row["nickname"])?.stringValue ?? ""
            let remark = row["remark"]?.stringValue ?? ""
            let alias = row["alias"]?.stringValue ?? ""
            let localType = Int(row["local_type"]?.int64Value ?? 1)
            result[username] = Contact(
                username: username,
                nickName: nick,
                remark: remark,
                alias: alias,
                localType: localType
            )
        }
        return result
    }

    private struct SessionEntry {
        let lastTimestamp: Date?
        let sortTimestamp: Int64
        let summary: String
        let unreadCount: Int
    }

    private func loadSessions() throws -> [String: SessionEntry] {
        let conn = try openConnection(relativePath: "session/session.db")
        defer { conn.close() }

        let tables = try conn.tableNames()
        guard let table = tables.first(where: { $0 == "SessionTable" || $0.lowercased().contains("session") }) else {
            return [:]
        }

        let cols = try conn.columnNames(of: table)
        let wanted = [
            "username", "user_name", "summary", "unread_count",
            "last_timestamp", "sort_timestamp"
        ].filter { cols.contains($0) }
        guard !wanted.isEmpty else { return [:] }

        let rows = try conn.queryDicts("SELECT \(wanted.joined(separator: ", ")) FROM \"\(table)\";")
        var result: [String: SessionEntry] = [:]
        for row in rows {
            guard let username = (row["username"] ?? row["user_name"])?.stringValue,
                  !username.isEmpty else { continue }
            let rawLast = row["last_timestamp"]?.int64Value ?? 0
            let rawSort = row["sort_timestamp"]?.int64Value ?? rawLast
            let summary = row["summary"]?.stringValue ?? ""
            let unread = Int(row["unread_count"]?.int64Value ?? 0)
            result[username] = SessionEntry(
                lastTimestamp: rawLast > 0 ? Date(timeIntervalSince1970: TimeInterval(rawLast)) : nil,
                sortTimestamp: rawSort,
                summary: summary,
                unreadCount: unread
            )
        }
        return result
    }

    private func loadName2IdMap(conn: SQLCipherConnection) -> [Int64: String] {
        guard let tables = try? conn.tableNames(), tables.contains("Name2Id") else { return [:] }
        let cols = (try? conn.columnNames(of: "Name2Id")) ?? []
        let nameCol = cols.contains("user_name") ? "user_name" : (cols.contains("username") ? "username" : nil)
        guard let nameCol else { return [:] }
        let rows = (try? conn.query("SELECT rowid, \(nameCol) FROM Name2Id;")) ?? []
        var map: [Int64: String] = [:]
        for row in rows where row.count >= 2 {
            if let id = row[0].int64Value, let name = row[1].stringValue {
                map[id] = name
            }
        }
        return map
    }

    private func buildMessageSelectColumns(from cols: Set<String>) -> String {
        let candidates = [
            "local_id", "server_id", "svr_id", "local_type", "create_time",
            "real_sender_id", "message_content", "WCDB_CT_message_content",
            "packed_info_data", "origin_source", "status"
        ]
        let existing = candidates.filter { cols.contains($0) }
        return existing.isEmpty ? "*" : existing.joined(separator: ", ")
    }

    private func loadHardlinkIndexesIfNeeded() {
        guard hardlinkImageIndex == nil && hardlinkFileIndex == nil else { return }
        var imgMap: [String: HardlinkEntry] = [:]
        var fileMap: [String: HardlinkEntry] = [:]
        defer {
            hardlinkImageIndex = imgMap
            hardlinkFileIndex = fileMap
        }
        guard let conn = try? openConnection(relativePath: "hardlink/hardlink.db") else { return }
        defer { conn.close() }
        let tables = (try? conn.tableNames()) ?? []

        // Load dir2id mapping table (rowid -> directory name)
        var dir2IdMap: [Int64: String] = [:]
        if tables.contains("dir2id") {
            let dirCols = (try? conn.columnNames(of: "dir2id")) ?? []
            let nameCol = ["username", "dir", "name"].first(where: { dirCols.contains($0) })
                ?? dirCols.first(where: { !["id", "rowid"].contains($0.lowercased()) })
            if let nameCol,
               let rows = try? conn.query("SELECT rowid, \"\(nameCol)\" FROM \"dir2id\";") {
                for row in rows where row.count >= 2 {
                    if let id = row[0].int64Value, let val = row[1].stringValue, !val.isEmpty {
                        dir2IdMap[id] = val
                    }
                }
            }
        }

        func resolveDir(_ value: SQLValue?) -> String? {
            guard let value else { return nil }
            if let id = value.int64Value {
                return dir2IdMap[id]
            }
            if let text = value.stringValue, !text.isEmpty {
                return text
            }
            return nil
        }

        for table in tables {
            let lower = table.lowercased()
            let isImageTable = lower.hasPrefix("image_hardlink_info")
            let isFileTable = lower.hasPrefix("file_hardlink_info")
            guard isImageTable || isFileTable else { continue }
            let cols = (try? conn.columnNames(of: table)) ?? []
            guard cols.contains("md5"), cols.contains("file_name") else { continue }

            var selectCols = ["md5", "file_name"]
            if cols.contains("dir1") { selectCols.append("dir1") }
            if cols.contains("dir2") { selectCols.append("dir2") }

            let rows = (try? conn.queryDicts("SELECT \(selectCols.joined(separator: ", ")) FROM \"\(table)\";")) ?? []
            for row in rows {
                guard let md5 = row["md5"]?.stringValue?.lowercased(), !md5.isEmpty,
                      let fileName = row["file_name"]?.stringValue, !fileName.isEmpty else { continue }
                let entry = HardlinkEntry(
                    fileName: fileName,
                    dir1: resolveDir(row["dir1"]),
                    dir2: resolveDir(row["dir2"])
                )
                if isImageTable {
                    imgMap[md5] = entry
                    let stem = MediaLocator.stripImageVariantSuffix(from: fileName).lowercased()
                    if !stem.isEmpty && stem != md5 {
                        imgMap[stem] = entry
                    }
                } else {
                    fileMap[md5] = entry
                }
            }
        }
    }

    private func parseMessageRow(
        _ row: [String: SQLValue],
        chatUsername: String,
        isGroup: Bool,
        name2Id: [Int64: String],
        selfUsername: String
    ) -> ChatMessage? {
        let localId = row["local_id"]?.int64Value ?? 0
        let serverId = (row["server_id"] ?? row["svr_id"])?.int64Value ?? 0
        let localType = row["local_type"]?.int64Value ?? 1
        let createTime = row["create_time"]?.int64Value ?? 0
        let timestamp = Date(timeIntervalSince1970: TimeInterval(createTime))

        // Decompress WCDB Zstd payload if needed
        let rawContentValue = row["message_content"] ?? .null
        let ctFlag = row["WCDB_CT_message_content"]?.int64Value ?? 0
        let rawString: String
        switch rawContentValue {
        case .text(let s):
            rawString = s
        case .blob(let data):
            if ctFlag != 0 || ZstdDecompressor.isZstdCompressed(data),
               let decompressed = try? ZstdDecompressor.decompress(data) {
                rawString = String(decoding: decompressed, as: UTF8.self)
            } else {
                rawString = String(decoding: data, as: UTF8.self)
            }
        default:
            rawString = ""
        }

        let parsed = MessageXMLParser.parse(
            rawContent: rawString,
            localType: localType,
            isGroup: isGroup
        )

        // Resolve sender ID and display name
        let realSenderRowId = row["real_sender_id"]?.int64Value
        let mappedSender = realSenderRowId.flatMap { name2Id[$0] }
        let senderId: String
        if let prefix = parsed.senderPrefix {
            senderId = prefix
        } else if let mappedSender, !mappedSender.isEmpty {
            senderId = mappedSender
        } else if isGroup {
            senderId = chatUsername
        } else {
            senderId = chatUsername
        }

        let isFromSelf = senderId == selfUsername
            || senderId == account.directoryName
            || (mappedSender == selfUsername && parsed.senderPrefix == nil)

        let senderName: String
        if parsed.kind == .system {
            senderName = "系统"
        } else if isFromSelf {
            senderName = "我"
        } else if let contact = contactCache[senderId] {
            senderName = contact.displayName
        } else {
            senderName = senderId
        }

        // Locate local image or file assets
        var imageAttachment = parsed.image
        if let img = imageAttachment {
            var candidates: [String] = []
            func appendCandidate(_ value: String?) {
                guard let lower = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !lower.isEmpty,
                      !candidates.contains(lower) else { return }
                candidates.append(lower)
            }

            if let packedData = row["packed_info_data"]?.dataValue {
                for candidate in MediaLocator.extractCandidatesFromPackedInfo(packedData) {
                    appendCandidate(candidate)
                }
            }
            for hash in MessageXMLParser.extractImageCandidateHashes(in: rawString) {
                appendCandidate(hash)
            }
            appendCandidate(img.md5)
            if localId > 0 && createTime > 0 {
                appendCandidate("\(localId)_\(createTime)")
            }

            var located: (full: URL?, thumbnail: URL?) = (nil, nil)
            for candidate in candidates {
                located = MediaLocator.locateImage(
                    account: account,
                    chatUsername: chatUsername,
                    imageMD5: candidate,
                    timestamp: timestamp
                )
                if located.full == nil && located.thumbnail == nil {
                    loadHardlinkIndexesIfNeeded()
                    if let entry = hardlinkImageIndex?[candidate] {
                        if let dir1 = entry.dir1, !dir1.isEmpty,
                           let dir2 = entry.dir2, !dir2.isEmpty {
                            located = MediaLocator.locateImageInAttachDir(
                                account: account,
                                dir1: dir1,
                                dir2: dir2,
                                fileName: entry.fileName
                            )
                        }
                        if located.full == nil && located.thumbnail == nil {
                            let mappedStem = MediaLocator.stripImageVariantSuffix(from: entry.fileName)
                            located = MediaLocator.locateImage(
                                account: account,
                                chatUsername: chatUsername,
                                imageMD5: mappedStem,
                                timestamp: timestamp
                            )
                        }
                    }
                }
                if located.full != nil || located.thumbnail != nil {
                    break
                }
            }

            let resolvedMD5 = (img.md5?.isEmpty == false ? img.md5 : nil) ?? candidates.first
            imageAttachment = ImageAttachment(
                md5: resolvedMD5,
                localPath: located.full?.path,
                thumbnailPath: located.thumbnail?.path
            )
        }

        var fileAttachment = parsed.file
        if let file = fileAttachment {
            var located = MediaLocator.locateFile(
                account: account,
                filename: file.filename,
                timestamp: timestamp
            )
            if located == nil, let packedData = row["packed_info_data"]?.dataValue,
               let md5 = MediaLocator.extractMD5FromPackedInfo(packedData) {
                loadHardlinkIndexesIfNeeded()
                if let entry = hardlinkFileIndex?[md5] {
                    located = MediaLocator.locateFileInDir(
                        account: account,
                        dir1: entry.dir1,
                        dir2: entry.dir2,
                        fileName: entry.fileName
                    ) ?? MediaLocator.locateFile(
                        account: account,
                        filename: entry.fileName,
                        timestamp: timestamp
                    )
                }
            }
            fileAttachment = FileAttachment(
                filename: file.filename,
                fileExtension: file.fileExtension,
                sizeBytes: file.sizeBytes,
                localPath: located?.path
            )
        }

        return ChatMessage(
            id: "\(chatUsername):\(localId)",
            localId: localId,
            serverId: serverId,
            chatUsername: chatUsername,
            timestamp: timestamp,
            senderId: senderId,
            senderName: senderName,
            isFromSelf: isFromSelf,
            kind: parsed.kind,
            text: parsed.text,
            quoted: parsed.quoted,
            link: parsed.link,
            file: fileAttachment,
            image: imageAttachment,
            voiceDurationSeconds: parsed.voiceDurationSeconds,
            voiceTranscript: parsed.voiceTranscript,
            rawType: parsed.primaryType,
            rawSubType: parsed.subType
        )
    }
}

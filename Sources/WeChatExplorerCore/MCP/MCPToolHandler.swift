import Foundation

public final class MCPToolHandler: @unchecked Sendable {
    public typealias RepositoryProvider = @Sendable () async -> WeChatRepository?

    private let repositoryProvider: RepositoryProvider
    private let onSyncCompleted: (@Sendable (SyncStatus) async -> Void)?

    public init(
        repositoryProvider: @escaping RepositoryProvider,
        onSyncCompleted: (@Sendable (SyncStatus) async -> Void)? = nil
    ) {
        self.repositoryProvider = repositoryProvider
        self.onSyncCompleted = onSyncCompleted
    }

    public static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "list_contacts",
            description: "搜索或按最近活跃顺序只读列出微信联系人与群聊。",
            inputSchema: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "可选：按昵称、备注、微信号或群名模糊筛选"
                    ],
                    "type": [
                        "type": "string",
                        "enum": ["all", "contact", "group"],
                        "description": "可选：筛选全部 / 联系人 / 群聊，默认 all"
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "可选：返回最大条数，默认 50，最大 200"
                    ]
                ],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "get_messages",
            description: "按联系人或群聊分页拉取只读聊天记录。",
            inputSchema: [
                "type": "object",
                "properties": [
                    "contact": [
                        "type": "string",
                        "description": "联系人或群聊的 wxid / 备注 / 昵称（自动解析）"
                    ],
                    "start_date": [
                        "type": "string",
                        "description": "可选：起始时间（ISO-8601 或 YYYY-MM-DD）"
                    ],
                    "end_date": [
                        "type": "string",
                        "description": "可选：结束时间（ISO-8601 或 YYYY-MM-DD）"
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "可选：返回条数，默认 50，最大 200"
                    ],
                    "offset": [
                        "type": "integer",
                        "description": "可选：分页偏移（从最新消息往前偏移），默认 0"
                    ]
                ],
                "required": ["contact"],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "search_messages",
            description: "按关键词跨所有会话或限定联系人搜索只读聊天记录。",
            inputSchema: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "搜索关键词"
                    ],
                    "contact": [
                        "type": "string",
                        "description": "可选：限定在某个联系人或群聊内搜索"
                    ],
                    "start_date": [
                        "type": "string",
                        "description": "可选：起始时间（ISO-8601 或 YYYY-MM-DD）"
                    ],
                    "end_date": [
                        "type": "string",
                        "description": "可选：结束时间（ISO-8601 或 YYYY-MM-DD）"
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "可选：最大返回条数，默认 30，最大 100"
                    ]
                ],
                "required": ["query"],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "get_message_context",
            description: "根据某个会话中的消息 local_id 获取其前后 N 条对话上下文。",
            inputSchema: [
                "type": "object",
                "properties": [
                    "contact": [
                        "type": "string",
                        "description": "联系人或群聊的 wxid / 备注 / 昵称"
                    ],
                    "message_id": [
                        "type": "integer",
                        "description": "目标消息的 local_id"
                    ],
                    "before": [
                        "type": "integer",
                        "description": "可选：获取目标消息之前多少条，默认 10"
                    ],
                    "after": [
                        "type": "integer",
                        "description": "可选：获取目标消息之后多少条，默认 10"
                    ]
                ],
                "required": ["contact", "message_id"],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "sync_snapshot",
            description: "强制刷新一次本地 APFS 加密快照以读取微信最新收发的消息（只读工具在源文件变化时已自动刷新，不落盘明文）。",
            inputSchema: [
                "type": "object",
                "properties": [:],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "list_files",
            description: "按关键词、联系人或时间范围列出微信接收/发送的文件消息及其本地可用状态。",
            inputSchema: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "可选：按文件名模糊筛选"
                    ],
                    "contact": [
                        "type": "string",
                        "description": "可选：限定在某个联系人或群聊内查找"
                    ],
                    "start_date": [
                        "type": "string",
                        "description": "可选：起始时间（ISO-8601 或 YYYY-MM-DD）"
                    ],
                    "end_date": [
                        "type": "string",
                        "description": "可选：结束时间（ISO-8601 或 YYYY-MM-DD）"
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "可选：最大返回条数，默认 30，最大 100"
                    ]
                ],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "read_file",
            description: "只读读取微信本地文件内容（支持 txt/代码/md/csv/json/pdf/docx/pptx/xlsx/doc/rtf/zip 目录），或当目标为图片消息时解码并返回图片。",
            inputSchema: [
                "type": "object",
                "properties": [
                    "contact": [
                        "type": "string",
                        "description": "可选：联系人或群聊的 wxid / 备注 / 昵称（与 message_id 配合定位文件或图片消息）"
                    ],
                    "message_id": [
                        "type": "integer",
                        "description": "可选：文件或图片消息的 local_id"
                    ],
                    "filename": [
                        "type": "string",
                        "description": "可选：直接按文件名在本地微信文件目录中查找并读取"
                    ],
                    "offset": [
                        "type": "integer",
                        "description": "可选：文本分页起始字符偏移，默认 0"
                    ],
                    "max_chars": [
                        "type": "integer",
                        "description": "可选：单次最大返回字符数，默认 32000，最大 100000"
                    ]
                ],
                "additionalProperties": false
            ]
        )
    ]

    public func handleJSONRPC(_ data: Data) async -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return try? JSONRPCResponseBuilder.error(id: nil, code: -32700, message: "Parse error")
        }

        let id = json["id"]
        guard let method = json["method"] as? String else {
            return try? JSONRPCResponseBuilder.error(id: id, code: -32600, message: "Invalid Request")
        }
        let params = (json["params"] as? [String: Any]) ?? [:]

        // JSON-RPC notifications have no `id` and expect HTTP 202 with no body
        if id == nil {
            return nil
        }

        do {
            switch method {
            case "initialize":
                let requestedVersion = params["protocolVersion"] as? String
                let result: [String: Any] = [
                    "protocolVersion": requestedVersion ?? MCPConstants.protocolVersion,
                    "capabilities": [
                        "tools": ["listChanged": false]
                    ],
                    "serverInfo": [
                        "name": MCPConstants.serverName,
                        "version": MCPConstants.serverVersion
                    ]
                ]
                return try JSONRPCResponseBuilder.result(id: id!, result: result)

            case "ping":
                return try JSONRPCResponseBuilder.result(id: id!, result: [:])

            case "tools/list":
                let tools = Self.toolDefinitions.map { $0.toDictionary() }
                return try JSONRPCResponseBuilder.result(id: id!, result: ["tools": tools])

            case "tools/call":
                guard let name = params["name"] as? String else {
                    return try JSONRPCResponseBuilder.error(id: id, code: -32602, message: "Missing tool name")
                }
                let args = (params["arguments"] as? [String: Any]) ?? [:]
                let callResult = await callTool(name: name, arguments: args)
                return try JSONRPCResponseBuilder.result(id: id!, result: callResult.toDictionary())

            default:
                return try JSONRPCResponseBuilder.error(id: id, code: -32601, message: "Method not found: \(method)")
            }
        } catch {
            return try? JSONRPCResponseBuilder.error(id: id, code: -32603, message: error.localizedDescription)
        }
    }

    public func callTool(name: String, arguments: [String: Any]) async -> MCPToolCallResult {
        guard let repo = await repositoryProvider() else {
            return MCPToolCallResult(text: "WeChat Explorer 尚未就绪（请先选择账号、导入/提取密钥并同步快照）。", isError: true)
        }

        if name != "sync_snapshot",
           let status = try? await repo.syncSnapshotIfNeeded() {
            await onSyncCompleted?(status)
        }

        do {
            switch name {
            case "list_contacts":
                let query = arguments["query"] as? String
                let typeStr = (arguments["type"] as? String) ?? "all"
                let filter = ContactFilter(rawValue: typeStr) ?? .all
                let rawLimit = (arguments["limit"] as? Int) ?? 50
                let limit = min(max(rawLimit, 1), 200)
                let contacts = try await repo.listContacts(query: query, filter: filter, limit: limit)
                let payload = contacts.map { c -> [String: Any] in
                    [
                        "username": c.username,
                        "display_name": c.displayName,
                        "remark": c.remark,
                        "nick_name": c.nickName,
                        "alias": c.alias,
                        "is_group": c.isGroup,
                        "last_timestamp": c.lastTimestamp.map { Self.formatISO($0) } ?? NSNull(),
                        "summary": c.summary
                    ]
                }
                return MCPToolCallResult(text: try Self.prettyJSON(["count": payload.count, "contacts": payload]))

            case "get_messages":
                guard let contactRef = arguments["contact"] as? String, !contactRef.isEmpty else {
                    return MCPToolCallResult(text: "缺少必需参数：contact", isError: true)
                }
                let contact = try await repo.resolveContact(contactRef)
                let startDate = Self.parseDate(arguments["start_date"] as? String, endOfDay: false)
                let endDate = Self.parseDate(arguments["end_date"] as? String, endOfDay: true)
                let limit = min(max((arguments["limit"] as? Int) ?? 50, 1), 200)
                let offset = max((arguments["offset"] as? Int) ?? 0, 0)
                let messages = try await repo.fetchMessages(
                    chatUsername: contact.username,
                    startDate: startDate,
                    endDate: endDate,
                    limit: limit,
                    offset: offset,
                    newestFirst: false
                )
                return MCPToolCallResult(text: try Self.prettyJSON([
                    "contact": contact.displayName,
                    "username": contact.username,
                    "count": messages.count,
                    "messages": messages.map(Self.messageJSON)
                ]))

            case "search_messages":
                guard let query = arguments["query"] as? String, !query.isEmpty else {
                    return MCPToolCallResult(text: "缺少必需参数：query", isError: true)
                }
                var chatUsername: String?
                if let contactRef = arguments["contact"] as? String, !contactRef.isEmpty {
                    chatUsername = try await repo.resolveContact(contactRef).username
                }
                let startDate = Self.parseDate(arguments["start_date"] as? String, endOfDay: false)
                let endDate = Self.parseDate(arguments["end_date"] as? String, endOfDay: true)
                let limit = min(max((arguments["limit"] as? Int) ?? 30, 1), 100)
                let matches = try await repo.searchMessages(
                    query: query,
                    chatUsername: chatUsername,
                    startDate: startDate,
                    endDate: endDate,
                    limit: limit
                )
                return MCPToolCallResult(text: try Self.prettyJSON([
                    "query": query,
                    "count": matches.count,
                    "messages": matches.map(Self.messageJSON)
                ]))

            case "get_message_context":
                guard let contactRef = arguments["contact"] as? String, !contactRef.isEmpty else {
                    return MCPToolCallResult(text: "缺少必需参数：contact", isError: true)
                }
                guard let msgIdNum = arguments["message_id"] as? NSNumber else {
                    return MCPToolCallResult(text: "缺少必需参数：message_id", isError: true)
                }
                let contact = try await repo.resolveContact(contactRef)
                let before = min(max((arguments["before"] as? Int) ?? 10, 0), 50)
                let after = min(max((arguments["after"] as? Int) ?? 10, 0), 50)
                let messages = try await repo.getMessageContext(
                    chatUsername: contact.username,
                    messageLocalId: msgIdNum.int64Value,
                    before: before,
                    after: after
                )
                return MCPToolCallResult(text: try Self.prettyJSON([
                    "contact": contact.displayName,
                    "username": contact.username,
                    "target_message_id": msgIdNum.int64Value,
                    "count": messages.count,
                    "messages": messages.map(Self.messageJSON)
                ]))

            case "sync_snapshot":
                let status = try await repo.syncSnapshot()
                if let onSyncCompleted {
                    await onSyncCompleted(status)
                }
                return MCPToolCallResult(text: try Self.prettyJSON([
                    "account_id": status.accountId,
                    "synced_at": Self.formatISO(status.syncedAt),
                    "database_count": status.databaseCount
                ]))

            case "list_files":
                let query = arguments["query"] as? String
                var chatUsername: String?
                if let contactRef = arguments["contact"] as? String, !contactRef.isEmpty {
                    chatUsername = try await repo.resolveContact(contactRef).username
                }
                let startDate = Self.parseDate(arguments["start_date"] as? String, endOfDay: false)
                let endDate = Self.parseDate(arguments["end_date"] as? String, endOfDay: true)
                let limit = min(max((arguments["limit"] as? Int) ?? 30, 1), 100)
                let files = try await repo.listFileMessages(
                    query: query,
                    chatUsername: chatUsername,
                    startDate: startDate,
                    endDate: endDate,
                    limit: limit
                )
                var items: [[String: Any]] = []
                for msg in files {
                    let contactName = await repo.contactDisplayName(for: msg.chatUsername)
                    let file = msg.file
                    items.append([
                        "local_id": msg.localId,
                        "chat_username": msg.chatUsername,
                        "contact_name": contactName,
                        "timestamp": Self.formatISO(msg.timestamp),
                        "sender_name": msg.senderName,
                        "filename": file?.filename ?? msg.text,
                        "extension": file?.fileExtension ?? "",
                        "size_bytes": file?.sizeBytes ?? NSNull(),
                        "available_locally": (file?.localPath != nil)
                    ])
                }
                return MCPToolCallResult(text: try Self.prettyJSON([
                    "count": items.count,
                    "files": items
                ]))

            case "read_file":
                let offset = max((arguments["offset"] as? Int) ?? 0, 0)
                let maxChars = min(max((arguments["max_chars"] as? Int) ?? 32_000, 256), 100_000)

                if let contactRef = arguments["contact"] as? String, !contactRef.isEmpty,
                   let msgIdNum = arguments["message_id"] as? NSNumber {
                    let contact = try await repo.resolveContact(contactRef)
                    guard let msg = try await repo.fetchMessage(chatUsername: contact.username, localId: msgIdNum.int64Value) else {
                        return MCPToolCallResult(text: "未找到该消息（local_id: \(msgIdNum.int64Value)）", isError: true)
                    }
                    if msg.kind == .image {
                        guard let decoded = await repo.decodeImageData(for: msg, thumbnail: false) else {
                            let hasKey = await repo.hasImageAESKey()
                            let hint = hasKey ? "本地未缓存该图片文件。" : "尚未提取 V2 图片解密密钥，请先在 WeChat Explorer 中提取图片密钥。"
                            return MCPToolCallResult(text: hint, isError: true)
                        }
                        let mime = Self.mimeType(forImageExtension: decoded.fileExtension)
                        return MCPToolCallResult(
                            text: try Self.prettyJSON([
                                "type": "image",
                                "contact": contact.displayName,
                                "local_id": msg.localId,
                                "mime_type": mime,
                                "size_bytes": decoded.data.count
                            ]),
                            images: [MCPImageContent(data: decoded.data, mimeType: mime)]
                        )
                    }
                    if let localPath = msg.file?.localPath {
                        let extracted = try FileContentExtractor.extract(
                            fileURL: URL(fileURLWithPath: localPath),
                            allowedRootURL: repo.account.msgURL,
                            offset: offset,
                            maxChars: maxChars
                        )
                        return MCPToolCallResult(text: try Self.prettyJSON([
                            "filename": extracted.filename,
                            "mime_type": extracted.mimeType,
                            "size_bytes": extracted.fileSizeBytes,
                            "offset": extracted.offset,
                            "total_chars": extracted.totalCharacters,
                            "truncated": extracted.truncated,
                            "content": extracted.text
                        ]))
                    }
                    return MCPToolCallResult(text: "该文件未在本地缓存：\(msg.file?.filename ?? msg.displayText)", isError: true)
                }

                if let filename = arguments["filename"] as? String, !filename.isEmpty {
                    guard let fileURL = MediaLocator.locateFile(account: repo.account, filename: filename, timestamp: Date()) else {
                        return MCPToolCallResult(text: "未在本地微信目录中找到文件：\(filename)", isError: true)
                    }
                    let extracted = try FileContentExtractor.extract(
                        fileURL: fileURL,
                        allowedRootURL: repo.account.msgURL,
                        offset: offset,
                        maxChars: maxChars
                    )
                    return MCPToolCallResult(text: try Self.prettyJSON([
                        "filename": extracted.filename,
                        "mime_type": extracted.mimeType,
                        "size_bytes": extracted.fileSizeBytes,
                        "offset": extracted.offset,
                        "total_chars": extracted.totalCharacters,
                        "truncated": extracted.truncated,
                        "content": extracted.text
                    ]))
                }

                return MCPToolCallResult(text: "请提供 contact + message_id 或 filename 参数。", isError: true)

            default:
                return MCPToolCallResult(text: "未知工具：\(name)", isError: true)
            }
        } catch {
            return MCPToolCallResult(text: error.localizedDescription, isError: true)
        }
    }

    private static func messageJSON(_ msg: ChatMessage) -> [String: Any] {
        var dict: [String: Any] = [
            "local_id": msg.localId,
            "chat_username": msg.chatUsername,
            "timestamp": formatISO(msg.timestamp),
            "sender_id": msg.senderId,
            "sender_name": msg.senderName,
            "is_from_self": msg.isFromSelf,
            "type": msg.kind.rawValue,
            "content": msg.displayText
        ]
        if let quoted = msg.quoted {
            dict["quoted"] = [
                "sender": quoted.senderName,
                "content": quoted.content
            ]
        }
        if let link = msg.link {
            dict["link"] = [
                "title": link.title,
                "url": link.url
            ]
        }
        if let file = msg.file {
            dict["file"] = [
                "filename": file.filename,
                "extension": file.fileExtension,
                "size_bytes": (file.sizeBytes as Any?) ?? NSNull(),
                "available_locally": (file.localPath != nil)
            ]
        }
        if let image = msg.image {
            dict["image"] = [
                "available_locally": (image.localPath != nil || image.thumbnailPath != nil)
            ]
        }
        return dict
    }

    private static func mimeType(forImageExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "bmp": return "image/bmp"
        default: return "image/jpeg"
        }
    }

    private static func prettyJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func formatISO(_ date: Date) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return iso.string(from: date)
    }

    private static func parseDate(_ raw: String?, endOfDay: Bool) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: trimmed) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        if let d = df.date(from: trimmed) {
            return endOfDay ? Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: d) : d
        }
        return nil
    }
}

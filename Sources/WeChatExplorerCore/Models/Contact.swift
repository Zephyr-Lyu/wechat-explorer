import Foundation

public enum ContactFilter: String, CaseIterable, Sendable, Codable {
    case all
    case contact
    case group

    public var displayName: String {
        switch self {
        case .all: return "全部"
        case .contact: return "联系人"
        case .group: return "群聊"
        }
    }
}

public struct Contact: Identifiable, Hashable, Sendable, Codable {
    public var id: String { username }
    public let username: String
    public let nickName: String
    public let remark: String
    public let alias: String
    public let localType: Int
    public let isGroup: Bool
    public let lastTimestamp: Date?
    public let sortTimestamp: Int64
    public let summary: String
    public let unreadCount: Int
    public let messageCount: Int?

    public init(
        username: String,
        nickName: String = "",
        remark: String = "",
        alias: String = "",
        localType: Int = 1,
        isGroup: Bool? = nil,
        lastTimestamp: Date? = nil,
        sortTimestamp: Int64 = 0,
        summary: String = "",
        unreadCount: Int = 0,
        messageCount: Int? = nil
    ) {
        self.username = username
        self.nickName = nickName
        self.remark = remark
        self.alias = alias
        self.localType = localType
        self.isGroup = isGroup ?? username.hasSuffix("@chatroom")
        self.lastTimestamp = lastTimestamp
        self.sortTimestamp = sortTimestamp
        self.summary = summary
        self.unreadCount = unreadCount
        self.messageCount = messageCount
    }

    public var displayName: String {
        if !remark.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return remark
        }
        if !nickName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nickName
        }
        if !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alias
        }
        return username
    }

    public var monogram: String {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = name.first else { return "?" }
        return String(first).uppercased()
    }
}

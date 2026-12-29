import Foundation

public struct WeChatAccount: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let directoryName: String
    public let rootURL: URL
    public let dbStorageURL: URL
    public let msgURL: URL
    public let displayIdentifier: String
    public let lastModified: Date

    public init(
        id: String,
        directoryName: String,
        rootURL: URL,
        dbStorageURL: URL? = nil,
        msgURL: URL? = nil,
        displayIdentifier: String? = nil,
        lastModified: Date = Date()
    ) {
        self.id = id
        self.directoryName = directoryName
        self.rootURL = rootURL
        self.dbStorageURL = dbStorageURL ?? rootURL.appendingPathComponent("db_storage", isDirectory: true)
        self.msgURL = msgURL ?? rootURL.appendingPathComponent("msg", isDirectory: true)
        self.displayIdentifier = displayIdentifier ?? Self.deriveDisplayIdentifier(from: directoryName)
        self.lastModified = lastModified
    }

    public static func deriveDisplayIdentifier(from directoryName: String) -> String {
        // WeChat 4.x account dirs look like "wxid_example123456_ab12"
        if directoryName.hasPrefix("wxid_") {
            let parts = directoryName.split(separator: "_")
            if parts.count >= 3, parts.last?.count == 4 {
                return parts.dropLast().joined(separator: "_")
            }
        }
        return directoryName
    }
}

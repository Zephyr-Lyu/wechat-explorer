import Foundation

public struct SyncStatus: Hashable, Sendable, Codable {
    public let accountId: String
    public let syncedAt: Date
    public let databaseCount: Int
    public let snapshotURL: URL

    public init(
        accountId: String,
        syncedAt: Date = Date(),
        databaseCount: Int,
        snapshotURL: URL
    ) {
        self.accountId = accountId
        self.syncedAt = syncedAt
        self.databaseCount = databaseCount
        self.snapshotURL = snapshotURL
    }
}

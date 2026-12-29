import Darwin
import Foundation

public enum SnapshotError: LocalizedError, Sendable {
    case sourceMissing(URL)
    case copyFailed(String)

    public var errorDescription: String? {
        switch self {
        case .sourceMissing(let url):
            return "找不到微信数据库目录：\(url.path)"
        case .copyFailed(let message):
            return "创建 APFS 加密快照失败：\(message)"
        }
    }
}

/// Creates zero-copy APFS clones (`clonefile`) of WeChat's encrypted `.db`, `-wal`,
/// and `-shm` files so live WeChat is never locked and zero plaintext DBs ever hit disk.
public final class SnapshotManager: @unchecked Sendable {
    public static let defaultBaseURL: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches
            .appendingPathComponent("WeChatExplorer", isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
    }()

    private static let dbSubdirectories = ["contact", "session", "message", "head_image", "hardlink"]
    private static let allowedSuffixes = [".db", ".db-wal", ".db-shm"]

    public let baseURL: URL
    private let lock = NSLock()
    private var lastSyncedFingerprints: [String: String] = [:]

    public init(baseURL: URL = SnapshotManager.defaultBaseURL) {
        self.baseURL = baseURL
    }

    public func snapshotDirectory(for accountId: String) -> URL {
        baseURL.appendingPathComponent(accountId, isDirectory: true)
    }

    public func hasSnapshot(for accountId: String) -> Bool {
        let contactDB = snapshotDirectory(for: accountId)
            .appendingPathComponent("contact/contact.db")
        return FileManager.default.fileExists(atPath: contactDB.path)
    }

    public func snapshotDatabaseURL(accountId: String, relativePath: String) -> URL {
        snapshotDirectory(for: accountId)
            .appendingPathComponent(DatabaseKey.normalizePath(relativePath))
    }

    public func listSnapshotDatabases(accountId: String) -> [String] {
        let root = snapshotDirectory(for: accountId)
        let fm = FileManager.default
        var results: [String] = []
        for sub in Self.dbSubdirectories {
            let dir = root.appendingPathComponent(sub, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items where item.pathExtension == "db" {
                results.append("\(sub)/\(item.lastPathComponent)")
            }
        }
        return results.sorted()
    }

    /// Returns a lightweight fingerprint over all source `.db` and `.db-wal` files'
    /// relative paths, sizes, and modification timestamps.
    public func sourceFingerprint(for account: WeChatAccount) -> String {
        let fm = FileManager.default
        var entries: [String] = []
        for sub in Self.dbSubdirectories {
            let dir = account.dbStorageURL.appendingPathComponent(sub, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items {
                let name = item.lastPathComponent
                guard name.hasSuffix(".db") || name.hasSuffix(".db-wal") else { continue }
                let rel = "\(sub)/\(name)"
                let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let size = vals?.fileSize ?? -1
                let mtimeNanos = vals?.contentModificationDate.map { Int64(($0.timeIntervalSince1970 * 1_000_000_000).rounded()) } ?? -1
                entries.append("\(rel):\(size):\(mtimeNanos)")
            }
        }
        entries.sort()
        return entries.joined(separator: ";")
    }

    /// Re-syncs the APFS snapshot only if it is missing or any source `.db`/`.db-wal` file changed since the last sync.
    /// Returns the new `SyncStatus` if a refresh occurred, or `nil` when already up to date.
    public func syncIfNeeded(account: WeChatAccount) throws -> SyncStatus? {
        let currentFP = sourceFingerprint(for: account)
        let isFresh: Bool = lock.withLock {
            hasSnapshot(for: account.id) && lastSyncedFingerprints[account.id] == currentFP
        }
        if isFresh {
            return nil
        }
        return try sync(account: account)
    }

    public func sync(account: WeChatAccount) throws -> SyncStatus {
        let fm = FileManager.default
        guard fm.fileExists(atPath: account.dbStorageURL.path) else {
            throw SnapshotError.sourceMissing(account.dbStorageURL)
        }

        return try lock.withLock {
            let preFingerprint = sourceFingerprint(for: account)
            try fm.createDirectory(at: baseURL, withIntermediateDirectories: true)

            let activeDir = snapshotDirectory(for: account.id)
            let stagingDir = baseURL.appendingPathComponent("\(account.id).staging-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            var dbCount = 0
            do {
                for sub in Self.dbSubdirectories {
                    let srcSub = account.dbStorageURL.appendingPathComponent(sub, isDirectory: true)
                    guard fm.fileExists(atPath: srcSub.path) else { continue }
                    let dstSub = stagingDir.appendingPathComponent(sub, isDirectory: true)
                    try fm.createDirectory(at: dstSub, withIntermediateDirectories: true)

                    let items = try fm.contentsOfDirectory(
                        at: srcSub,
                        includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles]
                    )
                    for srcFile in items {
                        let name = srcFile.lastPathComponent
                        guard Self.allowedSuffixes.contains(where: { name.hasSuffix($0) }) else {
                            continue
                        }
                        let dstFile = dstSub.appendingPathComponent(name)
                        try cloneOrCopyFile(from: srcFile, to: dstFile)
                        if name.hasSuffix(".db") {
                            dbCount += 1
                        }
                    }
                }

                // Atomically swap staging into active snapshot directory
                if fm.fileExists(atPath: activeDir.path) {
                    let backupDir = baseURL.appendingPathComponent("\(account.id).old-\(UUID().uuidString)", isDirectory: true)
                    try fm.moveItem(at: activeDir, to: backupDir)
                    do {
                        try fm.moveItem(at: stagingDir, to: activeDir)
                        try? fm.removeItem(at: backupDir)
                    } catch {
                        try? fm.moveItem(at: backupDir, to: activeDir)
                        throw error
                    }
                } else {
                    try fm.moveItem(at: stagingDir, to: activeDir)
                }
            } catch {
                try? fm.removeItem(at: stagingDir)
                throw error
            }

            lastSyncedFingerprints[account.id] = preFingerprint
            return SyncStatus(
                accountId: account.id,
                syncedAt: Date(),
                databaseCount: dbCount,
                snapshotURL: activeDir
            )
        }
    }

    public func deleteSnapshot(for accountId: String) {
        lock.withLock {
            let dir = snapshotDirectory(for: accountId)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func cloneOrCopyFile(from src: URL, to dst: URL) throws {
        // Darwin clonefile(2) creates an instant APFS copy-on-write clone with zero extra disk usage
        let rc = src.path.withCString { srcPtr in
            dst.path.withCString { dstPtr in
                clonefile(srcPtr, dstPtr, 0)
            }
        }
        if rc == 0 {
            return
        }
        // Fallback to standard copy on non-APFS or cross-volume destinations
        do {
            try FileManager.default.copyItem(at: src, to: dst)
        } catch {
            throw SnapshotError.copyFailed("\(src.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

import Foundation

public enum AccountDiscovery {
    public static var defaultXWeChatFilesURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files", isDirectory: true)
    }

    public static func discoverAccounts(in rootURL: URL = defaultXWeChatFilesURL) -> [WeChatAccount] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var accounts: [WeChatAccount] = []
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard values?.isDirectory == true else { continue }
            let dbStorageURL = entry.appendingPathComponent("db_storage", isDirectory: true)
            let contactDB = dbStorageURL.appendingPathComponent("contact/contact.db")
            guard fm.fileExists(atPath: dbStorageURL.path) || fm.fileExists(atPath: contactDB.path) else {
                continue
            }

            let modifiedDate: Date
            if let attrs = try? fm.attributesOfItem(atPath: contactDB.path),
               let date = attrs[.modificationDate] as? Date {
                modifiedDate = date
            } else {
                modifiedDate = values?.contentModificationDate ?? Date.distantPast
            }

            let dirName = entry.lastPathComponent
            accounts.append(
                WeChatAccount(
                    id: dirName,
                    directoryName: dirName,
                    rootURL: entry,
                    dbStorageURL: dbStorageURL,
                    msgURL: entry.appendingPathComponent("msg", isDirectory: true),
                    lastModified: modifiedDate
                )
            )
        }

        return accounts.sorted { $0.lastModified > $1.lastModified }
    }
}

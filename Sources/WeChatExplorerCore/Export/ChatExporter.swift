import Foundation

public actor ChatExporter {
    private let repository: WeChatRepository

    public init(repository: WeChatRepository) {
        self.repository = repository
    }

    public func export(
        contacts: [Contact],
        options: ExportOptions,
        onProgress: (@Sendable (ExportProgress) async -> Void)? = nil
    ) async throws -> ExportResult {
        guard !contacts.isEmpty else {
            return ExportResult(
                exportedContacts: 0,
                totalMessages: 0,
                exportedAssets: 0,
                outputURL: options.destinationURL
            )
        }

        let fm = FileManager.default
        let now = Date()
        let dateStamp = Self.formatDate(now, pattern: "yyyyMMdd")
        let timeStamp = Self.formatDate(now, pattern: "yyyyMMdd_HHmmss")

        let rootOutputURL: URL
        if contacts.count == 1 {
            let folderName = "\(Self.sanitizeFilename(contacts[0].displayName))_\(dateStamp)"
            rootOutputURL = options.destinationURL.appendingPathComponent(folderName, isDirectory: true)
        } else {
            rootOutputURL = options.destinationURL.appendingPathComponent("WeChatExport_\(timeStamp)", isDirectory: true)
        }
        try fm.createDirectory(at: rootOutputURL, withIntermediateDirectories: true)

        var totalMessages = 0
        var totalAssets = 0

        for (index, contact) in contacts.enumerated() {
            var messages = try await repository.fetchMessages(
                chatUsername: contact.username,
                startDate: options.startDate,
                endDate: options.endDate,
                limit: 100_000,
                offset: 0,
                newestFirst: false
            )

            let contactDir: URL
            if contacts.count == 1 {
                contactDir = rootOutputURL
            } else {
                let subName = Self.uniqueFolderName(for: contact, inside: rootOutputURL)
                contactDir = rootOutputURL.appendingPathComponent(subName, isDirectory: true)
                try fm.createDirectory(at: contactDir, withIntermediateDirectories: true)
            }

            if options.includeAssets {
                let assetsDir = contactDir.appendingPathComponent("assets", isDirectory: true)
                var createdAssetsDir = false

                for i in messages.indices {
                    if messages[i].kind == .image,
                       let decoded = await repository.decodeImageData(for: messages[i], thumbnail: false) {
                        if !createdAssetsDir {
                            try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
                            createdAssetsDir = true
                        }
                        let filename = "msg_\(messages[i].localId).\(decoded.fileExtension)"
                        let dst = assetsDir.appendingPathComponent(filename)
                        try decoded.data.write(to: dst, options: .atomic)
                        messages[i].exportedAssetPath = "assets/\(filename)"
                        totalAssets += 1
                    } else if messages[i].kind == .file,
                              let localPath = messages[i].file?.localPath,
                              fm.fileExists(atPath: localPath) {
                        if !createdAssetsDir {
                            try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
                            createdAssetsDir = true
                        }
                        let originalName = messages[i].file?.filename ?? URL(fileURLWithPath: localPath).lastPathComponent
                        let safeName = Self.sanitizeFilename(originalName)
                        let dst = Self.uniqueFileURL(baseName: safeName, in: assetsDir)
                        try fm.copyItem(at: URL(fileURLWithPath: localPath), to: dst)
                        messages[i].exportedAssetPath = "assets/\(dst.lastPathComponent)"
                        totalAssets += 1
                    }
                }
            }

            let baseFileName = Self.sanitizeFilename(contact.displayName)
            if options.formats.contains(.markdown) {
                let md = MarkdownFormatter.format(
                    contact: contact,
                    messages: messages,
                    exportedAt: now,
                    startDate: options.startDate,
                    endDate: options.endDate
                )
                try Data(md.utf8).write(
                    to: contactDir.appendingPathComponent("\(baseFileName).md"),
                    options: .atomic
                )
            }
            if options.formats.contains(.json) {
                let jsonData = try JSONFormatter.format(
                    contact: contact,
                    messages: messages,
                    exportedAt: now
                )
                try jsonData.write(
                    to: contactDir.appendingPathComponent("\(baseFileName).json"),
                    options: .atomic
                )
            }
            if options.formats.contains(.csv) {
                let csvData = CSVFormatter.format(messages: messages)
                try csvData.write(
                    to: contactDir.appendingPathComponent("\(baseFileName).csv"),
                    options: .atomic
                )
            }

            totalMessages += messages.count
            if let onProgress {
                await onProgress(
                    ExportProgress(
                        currentContact: contact.displayName,
                        completedContacts: index + 1,
                        totalContacts: contacts.count,
                        exportedMessages: totalMessages
                    )
                )
            }
        }

        return ExportResult(
            exportedContacts: contacts.count,
            totalMessages: totalMessages,
            exportedAssets: totalAssets,
            outputURL: rootOutputURL
        )
    }

    public static func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\0")
        let parts = name.components(separatedBy: invalid)
        let joined = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "chat" : String(joined.prefix(80))
    }

    private static func uniqueFolderName(for contact: Contact, inside parent: URL) -> String {
        let base = sanitizeFilename(contact.displayName)
        let fm = FileManager.default
        if !fm.fileExists(atPath: parent.appendingPathComponent(base).path) {
            return base
        }
        let suffix = sanitizeFilename(String(contact.username.prefix(12)))
        return "\(base)_\(suffix)"
    }

    private static func uniqueFileURL(baseName: String, in directory: URL) -> URL {
        let fm = FileManager.default
        let candidate = directory.appendingPathComponent(baseName)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let ns = baseName as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        for idx in 1...1000 {
            let name = ext.isEmpty ? "\(stem)_\(idx)" : "\(stem)_\(idx).\(ext)"
            let url = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: url.path) {
                return url
            }
        }
        return directory.appendingPathComponent("\(UUID().uuidString)_\(baseName)")
    }

    private static func formatDate(_ date: Date, pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

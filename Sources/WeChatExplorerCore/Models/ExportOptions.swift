import Foundation

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable, Codable {
    case markdown
    case json
    case csv

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .markdown: return "Markdown (.md)"
        case .json: return "JSON (.json)"
        case .csv: return "CSV (.csv)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .json: return "json"
        case .csv: return "csv"
        }
    }
}

public struct ExportOptions: Sendable {
    public var formats: Set<ExportFormat>
    public var startDate: Date?
    public var endDate: Date?
    public var includeAssets: Bool
    public var destinationURL: URL

    public init(
        formats: Set<ExportFormat> = [.markdown],
        startDate: Date? = nil,
        endDate: Date? = nil,
        includeAssets: Bool = true,
        destinationURL: URL
    ) {
        self.formats = formats
        self.startDate = startDate
        self.endDate = endDate
        self.includeAssets = includeAssets
        self.destinationURL = destinationURL
    }
}

public struct ExportProgress: Sendable {
    public let currentContact: String
    public let completedContacts: Int
    public let totalContacts: Int
    public let exportedMessages: Int

    public init(
        currentContact: String,
        completedContacts: Int,
        totalContacts: Int,
        exportedMessages: Int
    ) {
        self.currentContact = currentContact
        self.completedContacts = completedContacts
        self.totalContacts = totalContacts
        self.exportedMessages = exportedMessages
    }
}

public struct ExportResult: Sendable {
    public let exportedContacts: Int
    public let totalMessages: Int
    public let exportedAssets: Int
    public let outputURL: URL

    public init(
        exportedContacts: Int,
        totalMessages: Int,
        exportedAssets: Int,
        outputURL: URL
    ) {
        self.exportedContacts = exportedContacts
        self.totalMessages = totalMessages
        self.exportedAssets = exportedAssets
        self.outputURL = outputURL
    }
}

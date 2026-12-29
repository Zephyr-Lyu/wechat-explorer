import Foundation

public enum MessageKind: String, Sendable, Codable, Hashable {
    case text
    case image
    case voice
    case video
    case emoji
    case link
    case file
    case quoted
    case forwarded
    case system
    case unknown
}

public struct QuotedMessage: Hashable, Sendable, Codable {
    public let senderName: String
    public let content: String
    public let type: Int?
    public let serverId: String?

    public init(senderName: String, content: String, type: Int? = nil, serverId: String? = nil) {
        self.senderName = senderName
        self.content = content
        self.type = type
        self.serverId = serverId
    }
}

public struct LinkAttachment: Hashable, Sendable, Codable {
    public let title: String
    public let description: String
    public let url: String
    public let sourceName: String?

    public init(title: String, description: String = "", url: String, sourceName: String? = nil) {
        self.title = title
        self.description = description
        self.url = url
        self.sourceName = sourceName
    }
}

public struct FileAttachment: Hashable, Sendable, Codable {
    public let filename: String
    public let fileExtension: String
    public let sizeBytes: Int64?
    public let localPath: String?

    public init(filename: String, fileExtension: String = "", sizeBytes: Int64? = nil, localPath: String? = nil) {
        self.filename = filename
        self.fileExtension = fileExtension
        self.sizeBytes = sizeBytes
        self.localPath = localPath
    }
}

public struct ImageAttachment: Hashable, Sendable, Codable {
    public let md5: String?
    public let localPath: String?
    public let thumbnailPath: String?
    public let decodedCacheURL: URL?

    public init(
        md5: String? = nil,
        localPath: String? = nil,
        thumbnailPath: String? = nil,
        decodedCacheURL: URL? = nil
    ) {
        self.md5 = md5
        self.localPath = localPath
        self.thumbnailPath = thumbnailPath
        self.decodedCacheURL = decodedCacheURL
    }
}

public struct ChatMessage: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let localId: Int64
    public let serverId: Int64
    public let chatUsername: String
    public let timestamp: Date
    public let senderId: String
    public let senderName: String
    public let isFromSelf: Bool
    public let kind: MessageKind
    public let text: String
    public let quoted: QuotedMessage?
    public let link: LinkAttachment?
    public let file: FileAttachment?
    public let image: ImageAttachment?
    public let voiceDurationSeconds: Double?
    public let voiceTranscript: String?
    public let rawType: Int64
    public let rawSubType: Int64
    public var exportedAssetPath: String?

    public init(
        id: String? = nil,
        localId: Int64,
        serverId: Int64 = 0,
        chatUsername: String,
        timestamp: Date,
        senderId: String,
        senderName: String,
        isFromSelf: Bool,
        kind: MessageKind,
        text: String,
        quoted: QuotedMessage? = nil,
        link: LinkAttachment? = nil,
        file: FileAttachment? = nil,
        image: ImageAttachment? = nil,
        voiceDurationSeconds: Double? = nil,
        voiceTranscript: String? = nil,
        rawType: Int64 = 1,
        rawSubType: Int64 = 0,
        exportedAssetPath: String? = nil
    ) {
        self.id = id ?? "\(chatUsername):\(localId)"
        self.localId = localId
        self.serverId = serverId
        self.chatUsername = chatUsername
        self.timestamp = timestamp
        self.senderId = senderId
        self.senderName = senderName
        self.isFromSelf = isFromSelf
        self.kind = kind
        self.text = text
        self.quoted = quoted
        self.link = link
        self.file = file
        self.image = image
        self.voiceDurationSeconds = voiceDurationSeconds
        self.voiceTranscript = voiceTranscript
        self.rawType = rawType
        self.rawSubType = rawSubType
        self.exportedAssetPath = exportedAssetPath
    }

    public var displayText: String {
        switch kind {
        case .text, .quoted, .system:
            return text
        case .image:
            return text.isEmpty ? "[图片]" : text
        case .voice:
            let dur = voiceDurationSeconds.map { "\(Int($0.rounded()))\"" } ?? ""
            let base = dur.isEmpty ? "[语音]" : "[语音 \(dur)]"
            if let transcript = voiceTranscript, !transcript.isEmpty {
                return "\(base) \(transcript)"
            }
            return base
        case .video:
            return "[视频]"
        case .emoji:
            return "[表情]"
        case .link:
            if let link {
                return "[链接] \(link.title)"
            }
            return text.isEmpty ? "[链接]" : text
        case .file:
            if let file {
                return "[文件] \(file.filename)"
            }
            return text.isEmpty ? "[文件]" : text
        case .forwarded:
            return text.isEmpty ? "[合并转发的聊天记录]" : text
        case .unknown:
            return text.isEmpty ? "[暂不支持的消息类型 \(rawType)]" : text
        }
    }
}

import Foundation

public enum JSONFormatter {
    private struct ExportDocument: Encodable {
        let contact: ContactInfo
        let exportedAt: String
        let messageCount: Int
        let messages: [MessageDTO]
    }

    private struct ContactInfo: Encodable {
        let username: String
        let displayName: String
        let nickName: String
        let remark: String
        let alias: String
        let isGroup: Bool
    }

    private struct MessageDTO: Encodable {
        let id: String
        let localId: Int64
        let serverId: Int64
        let timestamp: String
        let unixTimestamp: Int64
        let senderId: String
        let senderName: String
        let isFromSelf: Bool
        let type: String
        let content: String
        let quoted: QuotedMessage?
        let link: LinkAttachment?
        let file: FileAttachment?
        let voiceDurationSeconds: Double?
        let voiceTranscript: String?
        let assetPath: String?
    }

    public static func format(
        contact: Contact,
        messages: [ChatMessage],
        exportedAt: Date = Date()
    ) throws -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withTimeZone]

        let doc = ExportDocument(
            contact: ContactInfo(
                username: contact.username,
                displayName: contact.displayName,
                nickName: contact.nickName,
                remark: contact.remark,
                alias: contact.alias,
                isGroup: contact.isGroup
            ),
            exportedAt: iso.string(from: exportedAt),
            messageCount: messages.count,
            messages: messages.map { msg in
                MessageDTO(
                    id: msg.id,
                    localId: msg.localId,
                    serverId: msg.serverId,
                    timestamp: iso.string(from: msg.timestamp),
                    unixTimestamp: Int64(msg.timestamp.timeIntervalSince1970),
                    senderId: msg.senderId,
                    senderName: msg.senderName,
                    isFromSelf: msg.isFromSelf,
                    type: msg.kind.rawValue,
                    content: msg.displayText,
                    quoted: msg.quoted,
                    link: msg.link,
                    file: msg.file,
                    voiceDurationSeconds: msg.voiceDurationSeconds,
                    voiceTranscript: msg.voiceTranscript,
                    assetPath: msg.exportedAssetPath
                )
            }
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(doc)
    }
}

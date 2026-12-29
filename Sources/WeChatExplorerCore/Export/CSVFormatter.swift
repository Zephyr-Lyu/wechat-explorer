import Foundation

public enum CSVFormatter {
    public static func format(messages: [ChatMessage]) -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var rows: [String] = []
        rows.append("timestamp,sender_id,sender_name,is_from_self,type,content,quoted_content,link_url,asset_path")

        for msg in messages {
            let fields: [String] = [
                iso.string(from: msg.timestamp),
                msg.senderId,
                msg.senderName,
                msg.isFromSelf ? "true" : "false",
                msg.kind.rawValue,
                msg.displayText,
                msg.quoted?.content ?? "",
                msg.link?.url ?? "",
                msg.exportedAssetPath ?? ""
            ]
            rows.append(fields.map(escapeField).joined(separator: ","))
        }

        // UTF-8 BOM for clean opening in Excel & Numbers on macOS
        let content = "\u{FEFF}" + rows.joined(separator: "\r\n") + "\r\n"
        return Data(content.utf8)
    }

    private static func escapeField(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }
}

import Foundation

public enum MarkdownFormatter {
    public static func format(
        contact: Contact,
        messages: [ChatMessage],
        exportedAt: Date = Date(),
        startDate: Date? = nil,
        endDate: Date? = nil
    ) -> String {
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "zh_CN")
        dayFormatter.dateFormat = "yyyy-MM-dd"

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm:ss"

        let isoFormatter = DateFormatter()
        isoFormatter.locale = Locale(identifier: "en_US_POSIX")
        isoFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var lines: [String] = []
        lines.append("# \(contact.displayName)")
        lines.append("")
        lines.append("- 会话 ID：`\(contact.username)`")
        lines.append("- 类型：\(contact.isGroup ? "群聊" : "联系人")")
        lines.append("- 导出时间：\(isoFormatter.string(from: exportedAt))")
        if startDate != nil || endDate != nil {
            let startStr = startDate.map { dayFormatter.string(from: $0) } ?? "最早"
            let endStr = endDate.map { dayFormatter.string(from: $0) } ?? "最新"
            lines.append("- 时间范围：\(startStr) ~ \(endStr)")
        }
        lines.append("- 消息数量：\(messages.count)")
        lines.append("")
        lines.append("---")

        var currentDay = ""
        for message in messages {
            let day = dayFormatter.string(from: message.timestamp)
            if day != currentDay {
                currentDay = day
                lines.append("")
                lines.append("## \(day)")
                lines.append("")
            }

            let time = timeFormatter.string(from: message.timestamp)
            if message.kind == .system {
                lines.append("*\(time) · \(message.text)*")
                lines.append("")
                continue
            }

            lines.append("### \(message.senderName) · \(time)")
            lines.append("")

            switch message.kind {
            case .text:
                lines.append(message.text)

            case .quoted:
                if let quoted = message.quoted {
                    let quoteAuthor = quoted.senderName.isEmpty ? "" : "\(quoted.senderName)："
                    let quotedLines = quoted.content.components(separatedBy: .newlines)
                    for (idx, qLine) in quotedLines.enumerated() {
                        lines.append(idx == 0 ? "> \(quoteAuthor)\(qLine)" : "> \(qLine)")
                    }
                    lines.append("")
                }
                lines.append(message.text)

            case .image:
                if let assetPath = message.exportedAssetPath {
                    lines.append("![图片](\(assetPath))")
                } else {
                    lines.append("[图片]")
                }

            case .file:
                let name = message.file?.filename ?? message.text
                if let assetPath = message.exportedAssetPath {
                    lines.append("[文件: \(name)](\(assetPath))")
                } else {
                    lines.append("[文件: \(name)]")
                }

            case .link:
                if let link = message.link {
                    if !link.url.isEmpty {
                        lines.append("[\(link.title)](\(link.url))")
                    } else {
                        lines.append("[链接] \(link.title)")
                    }
                    if !link.description.isEmpty {
                        lines.append("> \(link.description)")
                    }
                } else {
                    lines.append(message.displayText)
                }

            case .voice:
                lines.append(message.displayText)

            case .video, .emoji, .forwarded, .system, .unknown:
                lines.append(message.displayText)
            }

            lines.append("")
        }

        return lines.joined(separator: "\n")
    }
}

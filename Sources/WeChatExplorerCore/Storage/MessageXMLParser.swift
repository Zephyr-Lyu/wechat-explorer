import Foundation

public struct ParsedMessagePayload: Sendable {
    public let senderPrefix: String?
    public let kind: MessageKind
    public let text: String
    public let quoted: QuotedMessage?
    public let link: LinkAttachment?
    public let file: FileAttachment?
    public let image: ImageAttachment?
    public let voiceDurationSeconds: Double?
    public let voiceTranscript: String?
    public let primaryType: Int64
    public let subType: Int64
}

public enum MessageXMLParser {
    public static func parse(
        rawContent: String,
        localType: Int64,
        isGroup: Bool
    ) -> ParsedMessagePayload {
        let primaryType = localType & 0xFFFFFFFF
        let subType = localType >> 32

        // Extract group sender prefix `<wxid>:\n<body>`
        var senderPrefix: String?
        var body = rawContent
        if isGroup && primaryType != 10000 && primaryType != 10002 {
            if let range = rawContent.range(of: ":\n") {
                let candidate = String(rawContent[..<range.lowerBound])
                if !candidate.isEmpty && candidate.count < 80 && !candidate.contains(" ") && !candidate.contains("<") {
                    senderPrefix = candidate
                    body = String(rawContent[range.upperBound...])
                }
            }
        }

        switch primaryType {
        case 1:
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .text,
                text: body,
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: subType
            )

        case 3:
            let md5 = extractXMLAttribute("md5", in: body)?.lowercased()
                ?? extractXMLAttribute("cdnthumbmd5", in: body)?.lowercased()
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .image,
                text: "[图片]",
                quoted: nil,
                link: nil,
                file: nil,
                image: ImageAttachment(md5: md5),
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: subType
            )

        case 34:
            let msString = extractXMLAttribute("voicelength", in: body)
            let seconds = msString.flatMap { Double($0) }.map { $0 / 1000.0 }
            let transcript = extractXMLTag("voicetrans", in: body)
                ?? extractXMLTag("text", in: body)
            let cleanTranscript = transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .voice,
                text: "",
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: seconds,
                voiceTranscript: (cleanTranscript?.isEmpty == false) ? cleanTranscript : nil,
                primaryType: primaryType,
                subType: subType
            )

        case 43:
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .video,
                text: "[视频]",
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: subType
            )

        case 47:
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .emoji,
                text: "[表情]",
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: subType
            )

        case 49:
            return parseAppMessage(
                body: body,
                senderPrefix: senderPrefix,
                primaryType: primaryType,
                subType: subType
            )

        case 10000, 10002:
            let cleaned = stripXMLTags(unescapeXML(body))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let display = cleaned.isEmpty ? "[系统消息]" : cleaned
            return ParsedMessagePayload(
                senderPrefix: nil,
                kind: .system,
                text: display,
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: subType
            )

        default:
            let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeText = text.hasPrefix("<") ? "[不支持的消息类型 \(primaryType)]" : text
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .unknown,
                text: safeText,
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: subType
            )
        }
    }

    private static func parseAppMessage(
        body: String,
        senderPrefix: String?,
        primaryType: Int64,
        subType: Int64
    ) -> ParsedMessagePayload {
        let appType = extractXMLTag("type", in: body)
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            ?? Int(subType)
        let title = extractXMLTag("title", in: body).map(unescapeXML)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let des = extractXMLTag("des", in: body).map(unescapeXML)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let url = extractXMLTag("url", in: body).map(unescapeXML)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        switch appType {
        case 57:
            // Quoted reply
            let referBlock = extractXMLTag("refermsg", in: body) ?? ""
            let refSender = extractXMLTag("displayname", in: referBlock).map(unescapeXML) ?? ""
            let refContentRaw = extractXMLTag("content", in: referBlock).map(unescapeXML) ?? ""
            let refType = extractXMLTag("type", in: referBlock).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let refSvrId = extractXMLTag("svrid", in: referBlock)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let refDisplay: String
            switch refType {
            case 3: refDisplay = "[图片]"
            case 34: refDisplay = "[语音]"
            case 43: refDisplay = "[视频]"
            case 47: refDisplay = "[表情]"
            default:
                let stripped = stripXMLTags(refContentRaw).trimmingCharacters(in: .whitespacesAndNewlines)
                refDisplay = stripped.isEmpty ? "[引用消息]" : stripped
            }
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .quoted,
                text: title,
                quoted: QuotedMessage(senderName: refSender, content: refDisplay, type: refType, serverId: refSvrId),
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )

        case 5:
            // Article / URL Link
            let sourceName = extractXMLTag("sourcedisplayname", in: body).map(unescapeXML)
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .link,
                text: title,
                quoted: nil,
                link: LinkAttachment(title: title.isEmpty ? url : title, description: des, url: url, sourceName: sourceName),
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )

        case 6:
            // File attachment
            let appAttach = extractXMLTag("appattach", in: body) ?? body
            let fileExt = extractXMLTag("fileext", in: appAttach)
                ?? (title as NSString).pathExtension
            let sizeBytes = extractXMLTag("totallen", in: appAttach)
                .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .file,
                text: title,
                quoted: nil,
                link: nil,
                file: FileAttachment(filename: title, fileExtension: fileExt, sizeBytes: sizeBytes),
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )

        case 19:
            // Forwarded chat record
            let summary = [title, des].filter { !$0.isEmpty }.joined(separator: "\n")
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .forwarded,
                text: summary.isEmpty ? "[合并转发的聊天记录]" : "[合并转发] \(summary)",
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )

        case 33, 36:
            // Mini-program
            let text = title.isEmpty ? "[小程序]" : "[小程序] \(title)"
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .link,
                text: text,
                quoted: nil,
                link: url.isEmpty ? nil : LinkAttachment(title: text, description: des, url: url),
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )

        case 2000:
            let fee = extractXMLTag("feedesc", in: body).map(unescapeXML) ?? title
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .system,
                text: fee.isEmpty ? "[微信转账]" : "[微信转账] \(fee)",
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )

        case 2001:
            let greeting = extractXMLTag("sendertitle", in: body).map(unescapeXML) ?? title
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .system,
                text: greeting.isEmpty ? "[微信红包]" : "[微信红包] \(greeting)",
                quoted: nil,
                link: nil,
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )

        default:
            let fallback = title.isEmpty ? "[卡片消息]" : title
            return ParsedMessagePayload(
                senderPrefix: senderPrefix,
                kind: .unknown,
                text: fallback,
                quoted: nil,
                link: url.isEmpty ? nil : LinkAttachment(title: fallback, description: des, url: url),
                file: nil,
                image: nil,
                voiceDurationSeconds: nil,
                voiceTranscript: nil,
                primaryType: primaryType,
                subType: Int64(appType)
            )
        }
    }

    /// Extracts deduplicated lowercase image hash candidates (`md5`, `cdnthumbmd5`) from image XML.
    public static func extractImageCandidateHashes(in xml: String) -> [String] {
        var results: [String] = []
        for attr in ["md5", "cdnthumbmd5"] {
            if let value = extractXMLAttribute(attr, in: xml)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
               !value.isEmpty,
               !results.contains(value) {
                results.append(value)
            }
        }
        return results
    }

    public static func extractXMLTag(_ tag: String, in xml: String) -> String? {
        guard let openRange = xml.range(of: "<\(tag)>") ?? xml.range(of: "<\(tag) ", options: []),
              let openEnd = xml[openRange.lowerBound...].range(of: ">") else {
            return nil
        }
        // Self-closing tag check
        let openTagText = xml[openRange.lowerBound..<openEnd.upperBound]
        if openTagText.hasSuffix("/>") {
            return ""
        }
        guard let closeRange = xml.range(of: "</\(tag)>", range: openEnd.upperBound..<xml.endIndex) else {
            return nil
        }
        let inner = String(xml[openEnd.upperBound..<closeRange.lowerBound])
        return unwrapCDATA(inner)
    }

    public static func extractXMLAttribute(_ attribute: String, in xml: String) -> String? {
        let patterns = ["\(attribute)=\"", "\(attribute) = \""]
        for pattern in patterns {
            if let start = xml.range(of: pattern) {
                if let end = xml.range(of: "\"", range: start.upperBound..<xml.endIndex) {
                    return String(xml[start.upperBound..<end.lowerBound])
                }
            }
        }
        return nil
    }

    private static func unwrapCDATA(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<![CDATA[") && trimmed.hasSuffix("]]>") {
            let start = trimmed.index(trimmed.startIndex, offsetBy: 9)
            let end = trimmed.index(trimmed.endIndex, offsetBy: -3)
            return String(trimmed[start..<end])
        }
        return value
    }

    public static func unescapeXML(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#x0A;", with: "\n")
            .replacingOccurrences(of: "&#x0D;", with: "\r")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    public static func stripXMLTags(_ string: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]+>", options: []) else {
            return string
        }
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        return regex.stringByReplacingMatches(in: string, options: [], range: range, withTemplate: "")
    }
}

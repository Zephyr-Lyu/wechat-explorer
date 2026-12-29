import Foundation
import PDFKit

public struct ExtractedFileContent: Sendable {
    public let filename: String
    public let mimeType: String
    public let text: String
    public let offset: Int
    public let totalCharacters: Int
    public let truncated: Bool
    public let fileSizeBytes: Int64
    public let filePath: String

    public init(
        filename: String,
        mimeType: String,
        text: String,
        offset: Int,
        totalCharacters: Int,
        truncated: Bool,
        fileSizeBytes: Int64,
        filePath: String
    ) {
        self.filename = filename
        self.mimeType = mimeType
        self.text = text
        self.offset = offset
        self.totalCharacters = totalCharacters
        self.truncated = truncated
        self.fileSizeBytes = fileSizeBytes
        self.filePath = filePath
    }
}

public enum FileExtractError: LocalizedError, Sendable {
    case fileNotFound(String)
    case outsideAllowedDirectory
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let name):
            return "未在本地找到文件：\(name)"
        case .outsideAllowedDirectory:
            return "拒绝访问微信附件目录以外的文件。"
        case .unsupportedFormat(let ext):
            return "暂不支持直接读取 .\(ext) 文件正文。"
        }
    }
}

/// Pure local read-only text extractor for files received in WeChat 4.x.
public enum FileContentExtractor {
    private static let plainTextExtensions: Set<String> = [
        "txt", "md", "markdown", "json", "jsonl", "csv", "tsv", "xml",
        "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "log",
        "html", "htm", "css", "scss", "js", "mjs", "cjs", "ts", "tsx", "jsx",
        "swift", "py", "rb", "go", "rs", "java", "kt", "c", "cc", "cpp", "h", "hpp",
        "m", "mm", "sql", "sh", "bash", "zsh", "ps1", "bat", "cmd", "plist"
    ]

    public static func extract(
        fileURL: URL,
        allowedRootURL: URL,
        offset: Int = 0,
        maxChars: Int = 32_000
    ) throws -> ExtractedFileContent {
        let canonicalRoot = allowedRootURL.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalTarget = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalTarget.hasPrefix(rootPrefix) else {
            throw FileExtractError.outsideAllowedDirectory
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: canonicalTarget) else {
            throw FileExtractError.fileNotFound(fileURL.lastPathComponent)
        }

        let attrs = (try? fm.attributesOfItem(atPath: canonicalTarget)) ?? [:]
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let ext = fileURL.pathExtension.lowercased()
        let filename = fileURL.lastPathComponent

        let (mimeType, fullText): (String, String)
        if ext == "pdf" {
            mimeType = "application/pdf"
            fullText = extractPDF(url: URL(fileURLWithPath: canonicalTarget))
        } else if ext == "docx" {
            mimeType = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            fullText = extractOfficeXML(url: URL(fileURLWithPath: canonicalTarget), entries: ["word/document.xml"])
        } else if ext == "pptx" {
            mimeType = "application/vnd.openxmlformats-officedocument.presentationml.presentation"
            fullText = extractPPTX(url: URL(fileURLWithPath: canonicalTarget))
        } else if ext == "xlsx" {
            mimeType = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            fullText = extractOfficeXML(url: URL(fileURLWithPath: canonicalTarget), entries: ["xl/sharedStrings.xml"])
        } else if ext == "doc" || ext == "rtf" {
            mimeType = ext == "doc" ? "application/msword" : "application/rtf"
            fullText = runCommand("/usr/bin/textutil", arguments: ["-convert", "txt", "-stdout", canonicalTarget])
        } else if ext == "zip" {
            mimeType = "application/zip"
            fullText = runCommand("/usr/bin/unzip", arguments: ["-l", canonicalTarget])
        } else if plainTextExtensions.contains(ext) || ext.isEmpty {
            mimeType = "text/plain"
            fullText = readTextWithEncodingFallback(url: URL(fileURLWithPath: canonicalTarget))
        } else {
            throw FileExtractError.unsupportedFormat(ext)
        }

        let safeOffset = max(0, min(offset, fullText.count))
        let safeMax = min(max(maxChars, 256), 100_000)
        let startIdx = fullText.index(fullText.startIndex, offsetBy: safeOffset)
        let remaining = fullText.distance(from: startIdx, to: fullText.endIndex)
        let sliceLen = min(safeMax, remaining)
        let endIdx = fullText.index(startIdx, offsetBy: sliceLen)
        let slice = String(fullText[startIdx..<endIdx])
        let truncated = endIdx < fullText.endIndex

        return ExtractedFileContent(
            filename: filename,
            mimeType: mimeType,
            text: slice,
            offset: safeOffset,
            totalCharacters: fullText.count,
            truncated: truncated,
            fileSizeBytes: fileSize,
            filePath: canonicalTarget
        )
    }

    private static func extractPDF(url: URL) -> String {
        guard let doc = PDFDocument(url: url) else {
            return "[无法解析 PDF 文档]"
        }
        var pages: [String] = []
        for idx in 0..<doc.pageCount {
            if let text = doc.page(at: idx)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                pages.append("--- 第 \(idx + 1) 页 ---\n\(text)")
            }
        }
        return pages.isEmpty ? "[PDF 不包含可提取文本（可能是扫描件）]" : pages.joined(separator: "\n\n")
    }

    private static func extractPPTX(url: URL) -> String {
        let listing = runCommand("/usr/bin/unzip", arguments: ["-Z1", url.path])
        let slides = listing
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if slides.isEmpty {
            return "[PPTX 中未找到幻灯片文本]"
        }
        return extractOfficeXML(url: url, entries: slides)
    }

    private static func extractOfficeXML(url: URL, entries: [String]) -> String {
        var sections: [String] = []
        for entry in entries {
            let xml = runCommand("/usr/bin/unzip", arguments: ["-p", url.path, entry])
            if xml.isEmpty { continue }
            let spaced = xml
                .replacingOccurrences(of: "</w:p>", with: "\n")
                .replacingOccurrences(of: "</a:p>", with: "\n")
                .replacingOccurrences(of: "</si>", with: "\n")
                .replacingOccurrences(of: "</t>", with: " ")
            let plain = MessageXMLParser.unescapeXML(MessageXMLParser.stripXMLTags(spaced))
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            if !plain.isEmpty {
                sections.append(plain)
            }
        }
        return sections.joined(separator: "\n\n")
    }

    private static func readTextWithEncodingFallback(url: URL) -> String {
        if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            return utf8
        }
        guard let data = try? Data(contentsOf: url) else { return "" }
        // Try GB18030 for common Chinese Windows scripts/logs
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let text = String(data: data, encoding: gb18030) {
            return text
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func runCommand(_ path: String, arguments: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return ""
        }
    }
}

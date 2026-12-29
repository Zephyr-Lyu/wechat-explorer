import Foundation

public enum MCPConstants {
    public static let protocolVersion = "2025-03-26"
    public static let serverName = "wechat-explorer"
    public static let serverVersion = "1.0.0"
}

public enum JSONRPCID: Codable, Hashable, Sendable {
    case string(String)
    case int(Int64)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else {
            throw DecodingError.typeMismatch(
                JSONRPCID.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected string or integer JSON-RPC id")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        }
    }
}

public struct MCPToolDefinition: @unchecked Sendable {
    public let name: String
    public let description: String
    public let inputSchema: [String: Any]

    public func toDictionary() -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": inputSchema
        ]
    }
}

public struct MCPImageContent: Sendable {
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }

    public func toDictionary() -> [String: Any] {
        [
            "type": "image",
            "data": data.base64EncodedString(),
            "mimeType": mimeType
        ]
    }
}

public struct MCPToolCallResult: Sendable {
    public let text: String
    public let images: [MCPImageContent]
    public let isError: Bool

    public init(text: String, images: [MCPImageContent] = [], isError: Bool = false) {
        self.text = text
        self.images = images
        self.isError = isError
    }

    public func toDictionary() -> [String: Any] {
        var content: [[String: Any]] = [
            [
                "type": "text",
                "text": text
            ]
        ]
        for img in images {
            content.append(img.toDictionary())
        }
        return [
            "content": content,
            "isError": isError
        ]
    }
}

public enum JSONRPCResponseBuilder {
    public static func result(id: Any, result: [String: Any]) throws -> Data {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
    }

    public static func error(id: Any?, code: Int, message: String) throws -> Data {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": [
                "code": code,
                "message": message
            ]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
    }
}

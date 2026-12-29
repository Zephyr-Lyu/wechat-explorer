import Foundation
import Network

public enum MCPServerError: LocalizedError, Sendable {
    case invalidPort(UInt16)
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "无效的端口号：\(port)"
        case .listenerFailed(let msg):
            return "启动 MCP HTTP 服务失败：\(msg)"
        }
    }
}

/// Zero-dependency Streamable HTTP MCP server bound strictly to `127.0.0.1`.
/// Supports BOTH the legacy static Bearer Token and standard OAuth 2.1 (Auth Code + PKCE S256).
public final class MCPHTTPServer: @unchecked Sendable {
    private static let maxBodyBytes = 10 * 1024 * 1024 // 10 MB

    private let handler: MCPToolHandler
    private let tokenProvider: @Sendable () -> String
    private let oauthManager: MCPOAuthManager?
    private let queue = DispatchQueue(label: "com.zephyr.wechat-explorer.mcp-http", qos: .userInitiated)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var _boundPort: UInt16 = 0
    private var _isRunning = false

    public var isRunning: Bool {
        stateLock.withLock { _isRunning }
    }

    public var boundPort: UInt16 {
        stateLock.withLock { _boundPort }
    }

    public init(
        handler: MCPToolHandler,
        tokenProvider: @escaping @Sendable () -> String,
        oauthManager: MCPOAuthManager? = nil
    ) {
        self.handler = handler
        self.tokenProvider = tokenProvider
        self.oauthManager = oauthManager
    }

    /// Starts listening on `127.0.0.1:<port>` (pass `0` for an ephemeral free port in tests).
    public func start(port: UInt16) async throws -> UInt16 {
        stop()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener = try NWListener(using: params)
        self.stateLock.withLock {
            self.listener = listener
        }

        let actualPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let resolvedPort = listener.port?.rawValue ?? port
                    self?.stateLock.withLock {
                        self?._boundPort = resolvedPort
                        self?._isRunning = true
                    }
                    if resumed.setIfUnset() {
                        continuation.resume(returning: resolvedPort)
                    }
                case .failed(let error):
                    self?.stateLock.withLock {
                        self?._isRunning = false
                        self?._boundPort = 0
                    }
                    if resumed.setIfUnset() {
                        continuation.resume(throwing: MCPServerError.listenerFailed(error.localizedDescription))
                    }
                case .cancelled:
                    self?.stateLock.withLock {
                        self?._isRunning = false
                        self?._boundPort = 0
                    }
                    if resumed.setIfUnset() {
                        continuation.resume(throwing: MCPServerError.listenerFailed("服务已取消"))
                    }
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            listener.start(queue: queue)
        }

        return actualPort
    }

    public func stop() {
        let currentListener = stateLock.withLock { () -> NWListener? in
            let l = self.listener
            self.listener = nil
            self._isRunning = false
            self._boundPort = 0
            return l
        }
        currentListener?.cancel()
    }

    public static func clientConfigJSON(port: UInt16, token: String) -> String {
        let config: [String: Any] = [
            "mcpServers": [
                "wechat-explorer": [
                    "url": "http://127.0.0.1:\(port)/mcp",
                    "headers": [
                        "Authorization": "Bearer \(token)"
                    ]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        let buffer = ConnectionBuffer()
        receiveNextChunk(connection: connection, buffer: buffer)
    }

    private func receiveNextChunk(connection: NWConnection, buffer: ConnectionBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let content, !content.isEmpty {
                buffer.data.append(content)
            }

            if buffer.data.count > Self.maxBodyBytes + 65_536 {
                let tooLarge = Self.httpResponse(status: 413, statusText: "Payload Too Large", body: Data("Payload Too Large".utf8), contentType: "text/plain")
                connection.send(content: tooLarge, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            if let request = Self.parseHTTPRequest(from: buffer.data) {
                Task {
                    let responseData = await self.route(request)
                    connection.send(content: responseData, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
                return
            }

            if isComplete || error != nil {
                let bad = Self.httpResponse(status: 400, statusText: "Bad Request", body: Data("Bad Request".utf8), contentType: "text/plain")
                connection.send(content: bad, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            self.receiveNextChunk(connection: connection, buffer: buffer)
        }
    }

    // MARK: - Routing

    private func route(_ request: HTTPRequest) async -> Data {
        let corsHeaders: [String: String] = [
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
            "Access-Control-Allow-Headers": "Authorization, Content-Type, MCP-Session-Id, MCP-Protocol-Version"
        ]

        if request.method == "OPTIONS" {
            return Self.httpResponse(status: 204, statusText: "No Content", body: Data(), extraHeaders: corsHeaders)
        }

        let path = request.rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.rawTarget
        let query = Self.parseQueryItems(from: request.rawTarget)
        let baseURL = resolveBaseURL(headers: request.headers)

        // Public OAuth 2.1 Discovery & Flow endpoints (unauthenticated by design)
        if let oauth = oauthManager {
            // RFC 9728: Protected Resource Metadata
            if request.method == "GET" && (
                path == "/.well-known/oauth-protected-resource"
                || path == "/.well-known/oauth-protected-resource/mcp"
            ) {
                let metadata: [String: Any] = [
                    "resource": "\(baseURL)/mcp",
                    "authorization_servers": [baseURL],
                    "bearer_methods_supported": ["header"],
                    "scopes_supported": [MCPOAuthManager.defaultScope]
                ]
                let body = (try? JSONSerialization.data(withJSONObject: metadata, options: [.withoutEscapingSlashes])) ?? Data()
                return Self.httpResponse(status: 200, statusText: "OK", body: body, extraHeaders: corsHeaders)
            }

            // RFC 8414: Authorization Server Metadata (+ OpenID alias)
            if request.method == "GET" && (
                path == "/.well-known/oauth-authorization-server"
                || path == "/.well-known/oauth-authorization-server/mcp"
                || path == "/.well-known/openid-configuration"
            ) {
                let metadata: [String: Any] = [
                    "issuer": baseURL,
                    "authorization_endpoint": "\(baseURL)/oauth/authorize",
                    "token_endpoint": "\(baseURL)/oauth/token",
                    "response_types_supported": ["code"],
                    "response_modes_supported": ["query"],
                    "grant_types_supported": ["authorization_code", "refresh_token"],
                    "token_endpoint_auth_methods_supported": ["client_secret_basic", "client_secret_post"],
                    "code_challenge_methods_supported": ["S256"],
                    "scopes_supported": [MCPOAuthManager.defaultScope]
                ]
                let body = (try? JSONSerialization.data(withJSONObject: metadata, options: [.withoutEscapingSlashes])) ?? Data()
                return Self.httpResponse(status: 200, statusText: "OK", body: body, extraHeaders: corsHeaders)
            }

            // OAuth Authorization Endpoint (GET displays form, POST validates passcode & redirects)
            if path == "/oauth/authorize" {
                if request.method == "GET" {
                    return handleAuthorizeGET(query: query, oauth: oauth)
                } else if request.method == "POST" {
                    return handleAuthorizePOST(body: request.body, oauth: oauth)
                }
            }

            // OAuth Token Endpoint
            if path == "/oauth/token" && request.method == "POST" {
                return handleTokenPOST(request: request, oauth: oauth, corsHeaders: corsHeaders)
            }
        }

        // Authenticate /mcp and /health via EITHER static Bearer Token OR valid OAuth access_token
        let staticToken = tokenProvider()
        let providedToken = Self.extractBearerToken(from: request.headers["authorization"] ?? "")
        let isAuthorized: Bool
        if let providedToken {
            let staticOK = !staticToken.isEmpty && MCPOAuthCrypto.constantTimeEqual(providedToken, staticToken)
            let oauthOK = oauthManager?.isValidAccessToken(providedToken) ?? false
            isAuthorized = staticOK || oauthOK
        } else {
            isAuthorized = false
        }

        guard isAuthorized else {
            var headers = corsHeaders
            if oauthManager != nil {
                headers["WWW-Authenticate"] = "Bearer resource_metadata=\"\(baseURL)/.well-known/oauth-protected-resource/mcp\""
            } else {
                headers["WWW-Authenticate"] = "Bearer"
            }
            let errBody = (try? JSONSerialization.data(withJSONObject: ["error": "Unauthorized"])) ?? Data()
            return Self.httpResponse(status: 401, statusText: "Unauthorized", body: errBody, extraHeaders: headers)
        }

        if path == "/health" && request.method == "GET" {
            let body = (try? JSONSerialization.data(withJSONObject: ["status": "ok", "server": MCPConstants.serverName])) ?? Data()
            return Self.httpResponse(status: 200, statusText: "OK", body: body, extraHeaders: corsHeaders)
        }

        guard path == "/mcp" else {
            let body = (try? JSONSerialization.data(withJSONObject: ["error": "Not Found"])) ?? Data()
            return Self.httpResponse(status: 404, statusText: "Not Found", body: body, extraHeaders: corsHeaders)
        }

        switch request.method {
        case "POST":
            let sessionId = request.headers["mcp-session-id"] ?? UUID().uuidString.lowercased()
            var respHeaders = corsHeaders
            respHeaders["MCP-Session-Id"] = sessionId
            if let responseBody = await handler.handleJSONRPC(request.body) {
                return Self.httpResponse(status: 200, statusText: "OK", body: responseBody, extraHeaders: respHeaders)
            } else {
                return Self.httpResponse(status: 202, statusText: "Accepted", body: Data(), extraHeaders: respHeaders)
            }

        case "DELETE":
            return Self.httpResponse(status: 204, statusText: "No Content", body: Data(), extraHeaders: corsHeaders)

        case "GET":
            var respHeaders = corsHeaders
            respHeaders["Allow"] = "POST, DELETE"
            let body = (try? JSONSerialization.data(withJSONObject: ["error": "Method Not Allowed"])) ?? Data()
            return Self.httpResponse(status: 405, statusText: "Method Not Allowed", body: body, extraHeaders: respHeaders)

        default:
            var respHeaders = corsHeaders
            respHeaders["Allow"] = "POST, DELETE"
            let body = (try? JSONSerialization.data(withJSONObject: ["error": "Method Not Allowed"])) ?? Data()
            return Self.httpResponse(status: 405, statusText: "Method Not Allowed", body: body, extraHeaders: respHeaders)
        }
    }

    // MARK: - OAuth Handlers

    private func handleAuthorizeGET(query: [String: String], oauth: MCPOAuthManager) -> Data {
        let validation = oauth.validateAuthorizeRequest(
            clientId: query["client_id"],
            redirectURI: query["redirect_uri"],
            responseType: query["response_type"],
            codeChallenge: query["code_challenge"],
            codeChallengeMethod: query["code_challenge_method"],
            scope: query["scope"]
        )

        let state = query["state"] ?? ""
        switch validation {
        case .fatalError(let message):
            let html = MCPOAuthManager.renderErrorPage(title: "无法授权", message: message)
            return Self.httpResponse(status: 400, statusText: "Bad Request", body: html, contentType: "text/html; charset=utf-8", extraHeaders: ["Cache-Control": "no-store"])

        case .redirectError(let redirectURI, let error, let description):
            return redirectResponse(to: redirectURI, params: [
                ("error", error),
                ("error_description", description),
                ("state", state)
            ])

        case .valid(let clientId, let redirectURI, let codeChallenge, let scope):
            let csrf = oauth.issueCSRFToken()
            let html = MCPOAuthManager.renderAuthorizePage(
                clientId: clientId,
                redirectURI: redirectURI,
                state: state,
                codeChallenge: codeChallenge,
                codeChallengeMethod: "S256",
                scope: scope,
                csrfToken: csrf
            )
            return Self.httpResponse(status: 200, statusText: "OK", body: html, contentType: "text/html; charset=utf-8", extraHeaders: ["Cache-Control": "no-store"])
        }
    }

    private func handleAuthorizePOST(body: Data, oauth: MCPOAuthManager) -> Data {
        let form = Self.parseFormURLEncoded(body)
        let state = form["state"] ?? ""

        let validation = oauth.validateAuthorizeRequest(
            clientId: form["client_id"],
            redirectURI: form["redirect_uri"],
            responseType: "code",
            codeChallenge: form["code_challenge"],
            codeChallengeMethod: form["code_challenge_method"],
            scope: form["scope"]
        )

        switch validation {
        case .fatalError(let message):
            let html = MCPOAuthManager.renderErrorPage(title: "无法授权", message: message)
            return Self.httpResponse(status: 400, statusText: "Bad Request", body: html, contentType: "text/html; charset=utf-8", extraHeaders: ["Cache-Control": "no-store"])

        case .redirectError(let redirectURI, let error, let description):
            return redirectResponse(to: redirectURI, params: [
                ("error", error),
                ("error_description", description),
                ("state", state)
            ])

        case .valid(let clientId, let redirectURI, let codeChallenge, let scope):
            guard oauth.consumeCSRFToken(form["csrf_token"]) else {
                let csrf = oauth.issueCSRFToken()
                let html = MCPOAuthManager.renderAuthorizePage(
                    clientId: clientId,
                    redirectURI: redirectURI,
                    state: state,
                    codeChallenge: codeChallenge,
                    codeChallengeMethod: "S256",
                    scope: scope,
                    csrfToken: csrf,
                    errorMessage: "页面已过期，请重新输入口令"
                )
                return Self.httpResponse(status: 403, statusText: "Forbidden", body: html, contentType: "text/html; charset=utf-8", extraHeaders: ["Cache-Control": "no-store"])
            }

            if form["action"] == "deny" {
                return redirectResponse(to: redirectURI, params: [
                    ("error", "access_denied"),
                    ("state", state)
                ])
            }

            guard oauth.verifyPasscode(form["passcode"]) else {
                let csrf = oauth.issueCSRFToken()
                let html = MCPOAuthManager.renderAuthorizePage(
                    clientId: clientId,
                    redirectURI: redirectURI,
                    state: state,
                    codeChallenge: codeChallenge,
                    codeChallengeMethod: "S256",
                    scope: scope,
                    csrfToken: csrf,
                    errorMessage: "口令不正确"
                )
                return Self.httpResponse(status: 403, statusText: "Forbidden", body: html, contentType: "text/html; charset=utf-8", extraHeaders: ["Cache-Control": "no-store"])
            }

            let code = oauth.issueAuthorizationCode(
                clientId: clientId,
                redirectURI: redirectURI,
                codeChallenge: codeChallenge,
                scope: scope
            )
            return redirectResponse(to: redirectURI, params: [
                ("code", code),
                ("state", state)
            ])
        }
    }

    private func handleTokenPOST(request: HTTPRequest, oauth: MCPOAuthManager, corsHeaders: [String: String]) -> Data {
        var params: [String: String]
        let contentType = (request.headers["content-type"] ?? "").lowercased()
        if contentType.contains("application/json"),
           let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            var dict: [String: String] = [:]
            for (k, v) in json {
                dict[k] = String(describing: v)
            }
            params = dict
        } else {
            params = Self.parseFormURLEncoded(request.body)
        }

        // Support BOTH client_secret_basic (Authorization: Basic ...) and client_secret_post
        var clientId = params["client_id"]
        var clientSecret = params["client_secret"]
        if let basic = Self.parseBasicAuth(header: request.headers["authorization"] ?? "") {
            clientId = basic.clientId
            clientSecret = basic.clientSecret
        }

        var respHeaders = corsHeaders
        respHeaders["Cache-Control"] = "no-store"
        respHeaders["Pragma"] = "no-cache"

        let grantType = params["grant_type"] ?? ""
        let result: Result<MCPOAuthTokenResponse, MCPOAuthError>
        switch grantType {
        case "authorization_code":
            result = oauth.exchangeAuthorizationCode(
                clientId: clientId,
                clientSecret: clientSecret,
                code: params["code"],
                redirectURI: params["redirect_uri"],
                codeVerifier: params["code_verifier"]
            )
        case "refresh_token":
            result = oauth.refreshAccessToken(
                clientId: clientId,
                clientSecret: clientSecret,
                refreshToken: params["refresh_token"]
            )
        default:
            result = .failure(MCPOAuthError(httpStatus: 400, error: "unsupported_grant_type", description: "Unsupported grant_type"))
        }

        switch result {
        case .success(let tokenResponse):
            let body = (try? JSONEncoder().encode(tokenResponse)) ?? Data()
            return Self.httpResponse(status: 200, statusText: "OK", body: body, extraHeaders: respHeaders)
        case .failure(let oauthError):
            let statusText = oauthError.httpStatus == 401 ? "Unauthorized" : "Bad Request"
            return Self.httpResponse(status: oauthError.httpStatus, statusText: statusText, body: oauthError.jsonData, extraHeaders: respHeaders)
        }
    }

    private func redirectResponse(to baseURI: String, params: [(String, String)]) -> Data {
        var components = URLComponents(string: baseURI)
        var items = components?.queryItems ?? []
        for (name, value) in params where !value.isEmpty {
            items.append(URLQueryItem(name: name, value: value))
        }
        components?.queryItems = items.isEmpty ? nil : items
        let location = components?.string ?? baseURI
        return Self.httpResponse(
            status: 302,
            statusText: "Found",
            body: Data(),
            contentType: "text/plain",
            extraHeaders: [
                "Location": location,
                "Cache-Control": "no-store"
            ]
        )
    }

    // MARK: - Proxy / URL / Encoding Helpers

    private func resolveBaseURL(headers: [String: String]) -> String {
        let host: String
        if let fwdHost = headers["x-forwarded-host"]?.split(separator: ",").first?.trimmingCharacters(in: .whitespaces), !fwdHost.isEmpty {
            host = fwdHost
        } else if let h = headers["host"]?.trimmingCharacters(in: .whitespaces), !h.isEmpty {
            host = h
        } else {
            host = "127.0.0.1:\(boundPort)"
        }

        let scheme: String
        if let fwdProto = headers["x-forwarded-proto"]?.split(separator: ",").first?.trimmingCharacters(in: .whitespaces).lowercased(),
           (fwdProto == "https" || fwdProto == "http") {
            scheme = fwdProto
        } else if let cfVisitor = headers["cf-visitor"]?.lowercased(), cfVisitor.contains("https") {
            scheme = "https"
        } else if host.hasPrefix("127.0.0.1") || host.hasPrefix("localhost") || host.hasPrefix("[::1]") {
            scheme = "http"
        } else {
            scheme = "https"
        }

        return "\(scheme)://\(host)"
    }

    private struct HTTPRequest {
        let method: String
        let rawTarget: String
        let headers: [String: String]
        let body: Data
    }

    private static func parseHTTPRequest(from data: Data) -> HTTPRequest? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerRange = data.range(of: separator) else {
            return nil
        }
        let headerData = data[..<headerRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return nil
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let bodyStart = headerRange.upperBound
        let rawBody = data.subdata(in: bodyStart..<data.count)

        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            guard let decoded = decodeChunkedBody(rawBody) else {
                return nil // Wait for more chunks
            }
            return HTTPRequest(method: method, rawTarget: rawTarget, headers: headers, body: decoded)
        }

        let contentLength = headers["content-length"].flatMap { Int($0) } ?? 0
        guard contentLength >= 0, contentLength <= maxBodyBytes else {
            return nil
        }
        guard rawBody.count >= contentLength else {
            return nil
        }
        let body = rawBody.prefix(contentLength)
        return HTTPRequest(method: method, rawTarget: rawTarget, headers: headers, body: Data(body))
    }

    static func decodeChunkedBody(_ raw: Data) -> Data? {
        var result = Data()
        var index = raw.startIndex
        let crlf = Data([0x0D, 0x0A])

        while index < raw.endIndex {
            guard let lineEnd = raw.range(of: crlf, in: index..<raw.endIndex) else {
                return nil
            }
            let sizeLineData = raw[index..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeLineData, encoding: .utf8) else {
                return nil
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                return nil
            }
            index = lineEnd.upperBound
            if chunkSize == 0 {
                // Terminating 0-size chunk must be followed by \r\n (or trailers + \r\n\r\n)
                guard raw.distance(from: index, to: raw.endIndex) >= 2 else {
                    return nil
                }
                return result
            }
            guard raw.distance(from: index, to: raw.endIndex) >= chunkSize + 2 else {
                return nil
            }
            let chunkEnd = raw.index(index, offsetBy: chunkSize)
            result.append(raw[index..<chunkEnd])
            if result.count > maxBodyBytes {
                return nil
            }
            index = raw.index(chunkEnd, offsetBy: 2)
        }
        return nil
    }

    private static func parseQueryItems(from rawTarget: String) -> [String: String] {
        guard let qIndex = rawTarget.firstIndex(of: "?") else { return [:] }
        let queryString = String(rawTarget[rawTarget.index(after: qIndex)...])
        return parseFormURLEncoded(Data(queryString.utf8))
    }

    private static func parseFormURLEncoded(_ data: Data) -> [String: String] {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in text.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = parts.first else { continue }
            let rawValue = parts.count > 1 ? String(parts[1]) : ""
            let key = String(rawKey).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(rawKey)
            let value = rawValue.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawValue
            result[key] = value
        }
        return result
    }

    private static func extractBearerToken(from header: String) -> String? {
        let prefix = "Bearer "
        guard header.count > prefix.count,
              header.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else {
            return nil
        }
        let token = String(header.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    private static func parseBasicAuth(header: String) -> (clientId: String, clientSecret: String)? {
        let prefix = "Basic "
        guard header.count > prefix.count,
              header.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else {
            return nil
        }
        let b64 = String(header.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        guard let decoded = Data(base64Encoded: b64),
              let rawString = String(data: decoded, encoding: .utf8),
              let colon = rawString.firstIndex(of: ":") else {
            return nil
        }
        let rawId = String(rawString[..<colon])
        let rawSecret = String(rawString[rawString.index(after: colon)...])
        // RFC 6749 §2.3.1 allows form-urlencoded escaping inside Basic Auth
        let id = rawId.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawId
        let secret = rawSecret.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawSecret
        return (id, secret)
    }

    private static func httpResponse(
        status: Int,
        statusText: String,
        body: Data,
        contentType: String = "application/json",
        extraHeaders: [String: String] = [:]
    ) -> Data {
        var headerLines = [
            "HTTP/1.1 \(status) \(statusText)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Connection: close"
        ]
        for (key, value) in extraHeaders {
            headerLines.append("\(key): \(value)")
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var response = Data(headerString.utf8)
        response.append(body)
        return response
    }

    private final class ConnectionBuffer: @unchecked Sendable {
        var data = Data()
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false

        func setIfUnset() -> Bool {
            lock.withLock {
                if flag { return false }
                flag = true
                return true
            }
        }
    }
}

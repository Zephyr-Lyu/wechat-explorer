import CryptoKit
import Foundation
import Security

public struct MCPOAuthCredentials: Codable, Hashable, Sendable {
    public var clientId: String
    public var clientSecret: String
    public var passcode: String
    public var allowedRedirectURIs: [String]

    public init(
        clientId: String,
        clientSecret: String,
        passcode: String,
        allowedRedirectURIs: [String] = []
    ) {
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.passcode = passcode
        self.allowedRedirectURIs = allowedRedirectURIs
    }

    public static func generateDefault() -> MCPOAuthCredentials {
        let idSuffix = MCPOAuthCrypto.randomHex(byteCount: 4)
        let secret = MCPOAuthCrypto.randomBase64URL(byteCount: 32)
        let passcode = MCPOAuthCrypto.randomPasscode(length: 8)
        return MCPOAuthCredentials(
            clientId: "wechat-explorer-\(idSuffix)",
            clientSecret: secret,
            passcode: passcode,
            allowedRedirectURIs: []
        )
    }
}

public struct MCPOAuthTokenRecord: Codable, Hashable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let clientId: String
    public let scope: String
    public let accessExpiresAt: Date
    public let refreshExpiresAt: Date

    public init(
        accessToken: String,
        refreshToken: String,
        clientId: String,
        scope: String,
        accessExpiresAt: Date,
        refreshExpiresAt: Date
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.clientId = clientId
        self.scope = scope
        self.accessExpiresAt = accessExpiresAt
        self.refreshExpiresAt = refreshExpiresAt
    }
}

public struct MCPOAuthTokenResponse: Encodable, Sendable {
    public let access_token: String
    public let token_type: String
    public let expires_in: Int
    public let refresh_token: String
    public let scope: String
}

public struct MCPOAuthError: Error, Sendable {
    public let httpStatus: Int
    public let error: String
    public let description: String

    public init(httpStatus: Int, error: String, description: String) {
        self.httpStatus = httpStatus
        self.error = error
        self.description = description
    }

    public var jsonData: Data {
        let obj: [String: String] = [
            "error": error,
            "error_description": description
        ]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data()
    }
}

public enum AuthorizeValidationResult: Sendable {
    case valid(clientId: String, redirectURI: String, codeChallenge: String, scope: String)
    /// Fatal validation failure — MUST NOT redirect to `redirect_uri`.
    case fatalError(String)
    /// Client & redirect_uri are verified — safe to redirect with OAuth error parameters.
    case redirectError(redirectURI: String, error: String, description: String)
}

public enum MCPOAuthCrypto {
    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        // Should never happen on macOS, but avoid crashing
        return Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    public static func randomHex(byteCount: Int) -> String {
        randomBytes(count: byteCount).hexString
    }

    public static func randomBase64URL(byteCount: Int) -> String {
        base64URLEncode(randomBytes(count: byteCount))
    }

    public static func randomPasscode(length: Int = 8) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let bytes = randomBytes(count: length)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func computePKCEChallengeS256(verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    public static func verifyPKCE(verifier: String, expectedChallenge: String) -> Bool {
        guard verifier.count >= 43 && verifier.count <= 128 else {
            return false
        }
        let computed = computePKCEChallengeS256(verifier: verifier)
        return constantTimeEqual(computed, expectedChallenge)
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= (x ^ y) }
        return diff == 0
    }
}

public final class MCPOAuthManager: @unchecked Sendable {
    public static let defaultScope = "mcp:read"
    private static let accessTokenTTL: TimeInterval = 3600 // 1 hour
    private static let refreshTokenTTL: TimeInterval = 30 * 24 * 3600 // 30 days
    private static let authCodeTTL: TimeInterval = 300 // 5 minutes
    private static let csrfTTL: TimeInterval = 600 // 10 minutes

    private struct AuthCodeRecord {
        let code: String
        let clientId: String
        let redirectURI: String
        let codeChallenge: String
        let scope: String
        let expiresAt: Date
    }

    private let lock = NSLock()
    private let keyStore: KeyStoreProtocol?
    private var _credentials: MCPOAuthCredentials
    private var authCodes: [String: AuthCodeRecord] = [:]
    private var csrfTokens: [String: Date] = [:]
    private var tokens: [MCPOAuthTokenRecord] = []

    public init(credentials: MCPOAuthCredentials, keyStore: KeyStoreProtocol? = nil) {
        self._credentials = credentials
        self.keyStore = keyStore
        if let saved = try? keyStore?.loadOAuthTokens() {
            let now = Date()
            self.tokens = saved.filter { $0.refreshExpiresAt > now }
        }
    }

    public convenience init(keyStore: KeyStoreProtocol) throws {
        let creds = try keyStore.loadOrCreateOAuthCredentials()
        self.init(credentials: creds, keyStore: keyStore)
    }

    public var credentials: MCPOAuthCredentials {
        lock.withLock { _credentials }
    }

    public func activeSessionCount() -> Int {
        lock.withLock {
            let now = Date()
            return tokens.filter { $0.refreshExpiresAt > now }.count
        }
    }

    public func updateCredentials(_ newCredentials: MCPOAuthCredentials) {
        lock.withLock {
            _credentials = newCredentials
            try? keyStore?.saveOAuthCredentials(newCredentials)
        }
    }

    public func updateAllowedRedirectURIs(_ uris: [String]) -> MCPOAuthCredentials {
        lock.withLock {
            let cleaned = uris
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            _credentials.allowedRedirectURIs = cleaned
            try? keyStore?.saveOAuthCredentials(_credentials)
            return _credentials
        }
    }

    public func regenerateClientSecret() -> MCPOAuthCredentials {
        lock.withLock {
            _credentials.clientSecret = MCPOAuthCrypto.randomBase64URL(byteCount: 32)
            try? keyStore?.saveOAuthCredentials(_credentials)
            return _credentials
        }
    }

    public func regeneratePasscode() -> MCPOAuthCredentials {
        lock.withLock {
            _credentials.passcode = MCPOAuthCrypto.randomPasscode(length: 8)
            try? keyStore?.saveOAuthCredentials(_credentials)
            return _credentials
        }
    }

    public func revokeAllTokens() {
        lock.withLock {
            tokens.removeAll()
            authCodes.removeAll()
            try? keyStore?.saveOAuthTokens([])
        }
    }

    public func isValidAccessToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        return lock.withLock {
            let now = Date()
            var matched = false
            for record in tokens where record.accessExpiresAt > now {
                if MCPOAuthCrypto.constantTimeEqual(record.accessToken, token) {
                    matched = true
                }
            }
            return matched
        }
    }

    public func validateAuthorizeRequest(
        clientId: String?,
        redirectURI: String?,
        responseType: String?,
        codeChallenge: String?,
        codeChallengeMethod: String?,
        scope: String?
    ) -> AuthorizeValidationResult {
        let creds = credentials

        guard let clientId, !clientId.isEmpty,
              MCPOAuthCrypto.constantTimeEqual(clientId, creds.clientId) else {
            return .fatalError("无效的 client_id。")
        }

        guard let redirectURI, !redirectURI.isEmpty,
              Self.isValidRedirectURI(redirectURI) else {
            return .fatalError("无效的 redirect_uri（仅支持 https:// 或本机 http:// 回调地址）。")
        }

        guard responseType == "code" else {
            return .redirectError(redirectURI: redirectURI, error: "unsupported_response_type", description: "Only response_type=code is supported")
        }

        guard let codeChallenge, !codeChallenge.isEmpty else {
            return .redirectError(redirectURI: redirectURI, error: "invalid_request", description: "Missing PKCE code_challenge")
        }

        guard codeChallengeMethod == "S256" else {
            return .redirectError(redirectURI: redirectURI, error: "invalid_request", description: "Only PKCE code_challenge_method=S256 is supported")
        }

        let resolvedScope = (scope?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultScope
        return .valid(clientId: clientId, redirectURI: redirectURI, codeChallenge: codeChallenge, scope: resolvedScope)
    }

    private static func isValidRedirectURI(_ raw: String) -> Bool {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http" {
            return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        }
        return false
    }

    public func issueCSRFToken() -> String {
        lock.withLock {
            let now = Date()
            csrfTokens = csrfTokens.filter { $0.value > now }
            let token = MCPOAuthCrypto.randomBase64URL(byteCount: 24)
            csrfTokens[token] = now.addingTimeInterval(Self.csrfTTL)
            return token
        }
    }

    public func consumeCSRFToken(_ token: String?) -> Bool {
        guard let token, !token.isEmpty else { return false }
        return lock.withLock {
            let now = Date()
            guard let expiresAt = csrfTokens.removeValue(forKey: token) else {
                return false
            }
            return expiresAt > now
        }
    }

    public func verifyPasscode(_ input: String?) -> Bool {
        guard let trimmed = input?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        return lock.withLock {
            MCPOAuthCrypto.constantTimeEqual(trimmed.uppercased(), _credentials.passcode.uppercased())
        }
    }

    public func issueAuthorizationCode(
        clientId: String,
        redirectURI: String,
        codeChallenge: String,
        scope: String
    ) -> String {
        lock.withLock {
            let now = Date()
            authCodes = authCodes.filter { $0.value.expiresAt > now }
            let code = MCPOAuthCrypto.randomBase64URL(byteCount: 32)
            authCodes[code] = AuthCodeRecord(
                code: code,
                clientId: clientId,
                redirectURI: redirectURI,
                codeChallenge: codeChallenge,
                scope: scope,
                expiresAt: now.addingTimeInterval(Self.authCodeTTL)
            )
            return code
        }
    }

    public func exchangeAuthorizationCode(
        clientId: String?,
        clientSecret: String?,
        code: String?,
        redirectURI: String?,
        codeVerifier: String?
    ) -> Result<MCPOAuthTokenResponse, MCPOAuthError> {
        lock.withLock {
            guard verifyClientLocked(clientId: clientId, clientSecret: clientSecret) else {
                return .failure(MCPOAuthError(httpStatus: 401, error: "invalid_client", description: "Invalid client credentials"))
            }
            guard let code, !code.isEmpty else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_request", description: "Missing authorization code"))
            }
            // Atomic single-use removal
            guard let record = authCodes.removeValue(forKey: code) else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "Authorization code is invalid or already used"))
            }
            let now = Date()
            guard record.expiresAt > now else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "Authorization code has expired"))
            }
            guard MCPOAuthCrypto.constantTimeEqual(record.clientId, _credentials.clientId) else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "Code was issued to a different client"))
            }
            guard let redirectURI, redirectURI == record.redirectURI else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "redirect_uri mismatch"))
            }
            guard let codeVerifier, MCPOAuthCrypto.verifyPKCE(verifier: codeVerifier, expectedChallenge: record.codeChallenge) else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "Invalid PKCE code_verifier"))
            }

            let response = issueTokenPairLocked(clientId: record.clientId, scope: record.scope, now: now)
            return .success(response)
        }
    }

    public func refreshAccessToken(
        clientId: String?,
        clientSecret: String?,
        refreshToken: String?
    ) -> Result<MCPOAuthTokenResponse, MCPOAuthError> {
        lock.withLock {
            guard verifyClientLocked(clientId: clientId, clientSecret: clientSecret) else {
                return .failure(MCPOAuthError(httpStatus: 401, error: "invalid_client", description: "Invalid client credentials"))
            }
            guard let refreshToken, !refreshToken.isEmpty else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_request", description: "Missing refresh_token"))
            }
            let now = Date()
            guard let idx = tokens.firstIndex(where: { MCPOAuthCrypto.constantTimeEqual($0.refreshToken, refreshToken) }) else {
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "Invalid refresh_token"))
            }
            let old = tokens.remove(at: idx)
            guard old.refreshExpiresAt > now else {
                try? keyStore?.saveOAuthTokens(tokens)
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "refresh_token expired"))
            }
            guard MCPOAuthCrypto.constantTimeEqual(old.clientId, _credentials.clientId) else {
                try? keyStore?.saveOAuthTokens(tokens)
                return .failure(MCPOAuthError(httpStatus: 400, error: "invalid_grant", description: "Client mismatch"))
            }

            let response = issueTokenPairLocked(clientId: old.clientId, scope: old.scope, now: now)
            return .success(response)
        }
    }

    private func verifyClientLocked(clientId: String?, clientSecret: String?) -> Bool {
        guard let clientId, let clientSecret, !clientId.isEmpty, !clientSecret.isEmpty else {
            return false
        }
        return MCPOAuthCrypto.constantTimeEqual(clientId, _credentials.clientId)
            && MCPOAuthCrypto.constantTimeEqual(clientSecret, _credentials.clientSecret)
    }

    private func issueTokenPairLocked(clientId: String, scope: String, now: Date) -> MCPOAuthTokenResponse {
        // Prune expired entries
        tokens.removeAll { $0.refreshExpiresAt <= now }
        let record = MCPOAuthTokenRecord(
            accessToken: MCPOAuthCrypto.randomBase64URL(byteCount: 32),
            refreshToken: MCPOAuthCrypto.randomBase64URL(byteCount: 32),
            clientId: clientId,
            scope: scope,
            accessExpiresAt: now.addingTimeInterval(Self.accessTokenTTL),
            refreshExpiresAt: now.addingTimeInterval(Self.refreshTokenTTL)
        )
        tokens.append(record)
        try? keyStore?.saveOAuthTokens(tokens)
        return MCPOAuthTokenResponse(
            access_token: record.accessToken,
            token_type: "Bearer",
            expires_in: Int(Self.accessTokenTTL),
            refresh_token: record.refreshToken,
            scope: scope
        )
    }

    // MARK: - Self-Contained Authorize Confirmation HTML

    public static func renderAuthorizePage(
        clientId: String,
        redirectURI: String,
        state: String,
        codeChallenge: String,
        codeChallengeMethod: String,
        scope: String,
        csrfToken: String,
        errorMessage: String? = nil
    ) -> Data {
        let escClientId = htmlEscape(clientId)
        let escRedirect = htmlEscape(redirectURI)
        let escRedirectHost = htmlEscape(URL(string: redirectURI)?.host ?? redirectURI)
        let escState = htmlEscape(state)
        let escChallenge = htmlEscape(codeChallenge)
        let escMethod = htmlEscape(codeChallengeMethod)
        let escScope = htmlEscape(scope)
        let escCSRF = htmlEscape(csrfToken)

        let errorHTML: String
        if let errorMessage, !errorMessage.isEmpty {
            errorHTML = "<div class=\"err\">\(htmlEscape(errorMessage))</div>"
        } else {
            errorHTML = ""
        }

        let html = """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>WeChat Explorer · 授权</title>
        <style>
        :root { color-scheme: light dark; --bg:#f5f5f7; --card:#ffffff; --fg:#1d1d1f; --muted:#6e6e73; --line:rgba(0,0,0,.09); --input:rgba(0,0,0,.04); --btn:#1d1d1f; --btn-fg:#ffffff; --err:#d93025; }
        @media (prefers-color-scheme: dark) {
          :root { --bg:#161618; --card:#1f1f22; --fg:#f5f5f7; --muted:#98989d; --line:rgba(255,255,255,.10); --input:rgba(255,255,255,.06); --btn:#f5f5f7; --btn-fg:#161618; --err:#ff6961; }
        }
        * { box-sizing:border-box; margin:0; padding:0; }
        body { font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif; background:var(--bg); color:var(--fg); min-height:100vh; display:flex; align-items:center; justify-content:center; padding:24px; }
        .card { width:100%; max-width:360px; background:var(--card); border:1px solid var(--line); border-radius:16px; padding:28px 24px 24px; }
        h1 { font-size:18px; font-weight:600; letter-spacing:-.02em; margin-bottom:4px; }
        .sub { font-size:12.5px; color:var(--muted); margin-bottom:18px; }
        .meta { border:1px solid var(--line); border-radius:10px; background:var(--input); margin-bottom:16px; overflow:hidden; }
        .row { display:flex; justify-content:space-between; gap:12px; padding:9px 12px; font-size:12px; border-bottom:1px solid var(--line); }
        .row:last-child { border-bottom:none; }
        .row .k { color:var(--muted); flex-shrink:0; }
        .row .v { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:11.5px; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
        label { display:block; font-size:12px; color:var(--muted); margin-bottom:6px; }
        input[type=password] { width:100%; padding:10px 12px; border-radius:9px; border:1px solid var(--line); background:var(--input); color:var(--fg); font-size:14px; font-family:ui-monospace,SFMono-Regular,Menlo,monospace; letter-spacing:.12em; outline:none; margin-bottom:14px; }
        input[type=password]:focus { border-color:var(--fg); }
        .err { font-size:12px; color:var(--err); margin-bottom:12px; }
        .actions { display:flex; gap:10px; }
        button { flex:1; padding:10px 12px; border-radius:9px; font-size:13px; font-weight:500; cursor:pointer; border:1px solid var(--line); background:transparent; color:var(--fg); }
        button.primary { background:var(--btn); color:var(--btn-fg); border-color:transparent; }
        </style>
        </head>
        <body>
        <main class="card">
          <h1>WeChat Explorer</h1>
          <p class="sub">MCP 只读访问授权</p>
          <div class="meta">
            <div class="row"><span class="k">客户端</span><span class="v">\(escClientId)</span></div>
            <div class="row"><span class="k">回调</span><span class="v">\(escRedirectHost)</span></div>
            <div class="row"><span class="k">权限</span><span class="v">\(escScope)</span></div>
          </div>
          \(errorHTML)
          <form method="POST" action="/oauth/authorize">
            <input type="hidden" name="client_id" value="\(escClientId)">
            <input type="hidden" name="redirect_uri" value="\(escRedirect)">
            <input type="hidden" name="state" value="\(escState)">
            <input type="hidden" name="code_challenge" value="\(escChallenge)">
            <input type="hidden" name="code_challenge_method" value="\(escMethod)">
            <input type="hidden" name="scope" value="\(escScope)">
            <input type="hidden" name="csrf_token" value="\(escCSRF)">
            <label for="passcode">授权口令</label>
            <input id="passcode" name="passcode" type="password" autocomplete="off" autofocus required>
            <div class="actions">
              <button type="submit" name="action" value="deny" formnovalidate>拒绝</button>
              <button type="submit" name="action" value="approve" class="primary">授权</button>
            </div>
          </form>
        </main>
        </body>
        </html>
        """
        return Data(html.utf8)
    }

    public static func renderErrorPage(title: String, message: String) -> Data {
        let html = """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(htmlEscape(title))</title>
        <style>
        :root { color-scheme: light dark; --bg:#f5f5f7; --card:#fff; --fg:#1d1d1f; --muted:#6e6e73; --line:rgba(0,0,0,.09); }
        @media (prefers-color-scheme: dark) { :root { --bg:#161618; --card:#1f1f22; --fg:#f5f5f7; --muted:#98989d; --line:rgba(255,255,255,.1); } }
        body { font-family:-apple-system,BlinkMacSystemFont,sans-serif; background:var(--bg); color:var(--fg); min-height:100vh; display:flex; align-items:center; justify-content:center; padding:24px; margin:0; }
        .card { max-width:360px; width:100%; background:var(--card); border:1px solid var(--line); border-radius:16px; padding:26px 24px; }
        h1 { font-size:17px; font-weight:600; margin:0 0 8px; }
        p { font-size:13px; color:var(--muted); line-height:1.5; margin:0; }
        </style>
        </head>
        <body><main class="card"><h1>\(htmlEscape(title))</h1><p>\(htmlEscape(message))</p></main></body>
        </html>
        """
        return Data(html.utf8)
    }

    private static func htmlEscape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}

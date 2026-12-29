import Foundation
import Testing
@testable import WeChatExplorerCore

@Suite("MCP OAuth 2.1 & Discovery Tests")
struct MCPOAuthTests {
    private static func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let str = pairs.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(str.utf8)
    }

    private static func extractInputValue(name: String, from html: String) -> String? {
        let marker = "name=\"\(name)\" value=\""
        guard let start = html.range(of: marker),
              let end = html.range(of: "\"", range: start.upperBound..<html.endIndex) else {
            return nil
        }
        return String(html[start.upperBound..<end.lowerBound])
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    @Test("Full OAuth 2.1 flow with PKCE S256, RFC 9728/8414 discovery, proxy headers, Basic & POST auth, refresh rotation, and static token compatibility")
    func fullOAuthFlow() async throws {
        let keyStore = InMemoryKeyStore()
        let staticToken = "legacy-static-bearer-token-999"
        let redirectURI = "https://oauth-redirect.googleusercontent.com/r/gemini-mcp"
        let creds = MCPOAuthCredentials(
            clientId: "wechat-test-client",
            clientSecret: "super-secret-value-with/slash+plus",
            passcode: "AB12CD34"
        )
        try keyStore.saveOAuthCredentials(creds)
        let oauthManager = try MCPOAuthManager(keyStore: keyStore)

        let handler = MCPToolHandler(repositoryProvider: { nil })
        let server = MCPHTTPServer(handler: handler, tokenProvider: { staticToken }, oauthManager: oauthManager)
        let port = try await server.start(port: 0)
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        let base = "http://127.0.0.1:\(port)"
        let proxyHost = "demo-tunnel.trycloudflare.com"

        // 1. Unauthenticated /mcp returns 401 with RFC 9728 WWW-Authenticate header honoring X-Forwarded-Proto & X-Forwarded-Host
        var unauthReq = URLRequest(url: URL(string: "\(base)/mcp")!)
        unauthReq.httpMethod = "POST"
        unauthReq.setValue("https", forHTTPHeaderField: "X-Forwarded-Proto")
        unauthReq.setValue(proxyHost, forHTTPHeaderField: "X-Forwarded-Host")
        unauthReq.httpBody = Data("{}".utf8)
        let (_, unauthRespRaw) = try await session.data(for: unauthReq)
        let unauthResp = try #require(unauthRespRaw as? HTTPURLResponse)
        #expect(unauthResp.statusCode == 401)
        let wwwAuth = unauthResp.value(forHTTPHeaderField: "WWW-Authenticate") ?? ""
        #expect(wwwAuth.contains("resource_metadata=\"https://\(proxyHost)/.well-known/oauth-protected-resource/mcp\""))

        // 2. RFC 9728 Protected Resource Metadata (both root & /mcp alias)
        for path in ["/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"] {
            var req = URLRequest(url: URL(string: "\(base)\(path)")!)
            req.setValue("https", forHTTPHeaderField: "X-Forwarded-Proto")
            req.setValue(proxyHost, forHTTPHeaderField: "X-Forwarded-Host")
            let (data, respRaw) = try await session.data(for: req)
            #expect((respRaw as? HTTPURLResponse)?.statusCode == 200)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["resource"] as? String == "https://\(proxyHost)/mcp")
            #expect(json["authorization_servers"] as? [String] == ["https://\(proxyHost)"])
        }

        // 3. RFC 8414 Authorization Server Metadata
        var asReq = URLRequest(url: URL(string: "\(base)/.well-known/oauth-authorization-server")!)
        asReq.setValue("https", forHTTPHeaderField: "X-Forwarded-Proto")
        asReq.setValue(proxyHost, forHTTPHeaderField: "X-Forwarded-Host")
        let (asData, asRespRaw) = try await session.data(for: asReq)
        #expect((asRespRaw as? HTTPURLResponse)?.statusCode == 200)
        let asJSON = try #require(try JSONSerialization.jsonObject(with: asData) as? [String: Any])
        #expect(asJSON["authorization_endpoint"] as? String == "https://\(proxyHost)/oauth/authorize")
        #expect(asJSON["token_endpoint"] as? String == "https://\(proxyHost)/oauth/token")
        #expect((asJSON["code_challenge_methods_supported"] as? [String])?.contains("S256") == true)
        #expect((asJSON["grant_types_supported"] as? [String])?.contains("authorization_code") == true)
        #expect((asJSON["grant_types_supported"] as? [String])?.contains("refresh_token") == true)

        // 4. Reject non-HTTPS / malformed redirect_uri (must NOT redirect!)
        for invalidURI in ["http://evil.example/cb", "javascript:alert(1)"] {
            var badRedirComp = URLComponents(string: "\(base)/oauth/authorize")!
            badRedirComp.queryItems = [
                URLQueryItem(name: "client_id", value: creds.clientId),
                URLQueryItem(name: "redirect_uri", value: invalidURI),
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "code_challenge", value: "abc"),
                URLQueryItem(name: "code_challenge_method", value: "S256")
            ]
            let (_, badRedirResp) = try await session.data(from: badRedirComp.url!)
            #expect((badRedirResp as? HTTPURLResponse)?.statusCode == 400)
        }

        // 5. Valid GET /oauth/authorize renders HTML confirmation page with CSRF
        let codeVerifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let codeChallenge = MCPOAuthCrypto.computePKCEChallengeS256(verifier: codeVerifier)
        let stateVal = "xyz-state-42"

        var authComp = URLComponents(string: "\(base)/oauth/authorize")!
        authComp.queryItems = [
            URLQueryItem(name: "client_id", value: creds.clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: stateVal),
            URLQueryItem(name: "scope", value: "mcp:read")
        ]
        let (authHTMLData, authRespRaw) = try await session.data(from: authComp.url!)
        #expect((authRespRaw as? HTTPURLResponse)?.statusCode == 200)
        let authHTML = String(decoding: authHTMLData, as: UTF8.self)
        let csrf1 = try #require(Self.extractInputValue(name: "csrf_token", from: authHTML))

        // 6. Wrong passcode -> 403 inline error & fresh CSRF
        var wrongPost = URLRequest(url: URL(string: "\(base)/oauth/authorize")!)
        wrongPost.httpMethod = "POST"
        wrongPost.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        wrongPost.httpBody = Self.formEncode([
            ("client_id", creds.clientId),
            ("redirect_uri", redirectURI),
            ("state", stateVal),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
            ("scope", "mcp:read"),
            ("csrf_token", csrf1),
            ("passcode", "WRONGCODE"),
            ("action", "approve")
        ])
        let (wrongData, wrongRespRaw) = try await session.data(for: wrongPost)
        #expect((wrongRespRaw as? HTTPURLResponse)?.statusCode == 403)
        let csrf2 = try #require(Self.extractInputValue(name: "csrf_token", from: String(decoding: wrongData, as: UTF8.self)))

        // 7. Deny -> 302 access_denied
        var denyPost = URLRequest(url: URL(string: "\(base)/oauth/authorize")!)
        denyPost.httpMethod = "POST"
        denyPost.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        denyPost.httpBody = Self.formEncode([
            ("client_id", creds.clientId),
            ("redirect_uri", redirectURI),
            ("state", stateVal),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
            ("scope", "mcp:read"),
            ("csrf_token", csrf2),
            ("action", "deny")
        ])
        let (_, denyRespRaw) = try await session.data(for: denyPost)
        let denyResp = try #require(denyRespRaw as? HTTPURLResponse)
        #expect(denyResp.statusCode == 302)
        #expect((denyResp.value(forHTTPHeaderField: "Location") ?? "").contains("error=access_denied"))

        // 8. Approve with correct passcode -> 302 with code & state
        let (freshHTMLData, _) = try await session.data(from: authComp.url!)
        let csrf3 = try #require(Self.extractInputValue(name: "csrf_token", from: String(decoding: freshHTMLData, as: UTF8.self)))
        var okPost = URLRequest(url: URL(string: "\(base)/oauth/authorize")!)
        okPost.httpMethod = "POST"
        okPost.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        okPost.httpBody = Self.formEncode([
            ("client_id", creds.clientId),
            ("redirect_uri", redirectURI),
            ("state", stateVal),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
            ("scope", "mcp:read"),
            ("csrf_token", csrf3),
            ("passcode", creds.passcode.lowercased()),
            ("action", "approve")
        ])
        let (_, okRespRaw) = try await session.data(for: okPost)
        let okResp = try #require(okRespRaw as? HTTPURLResponse)
        #expect(okResp.statusCode == 302)
        let loc = try #require(okResp.value(forHTTPHeaderField: "Location"))
        let locItems = URLComponents(string: loc)?.queryItems ?? []
        let code = try #require(locItems.first(where: { $0.name == "code" })?.value)
        #expect(locItems.first(where: { $0.name == "state" })?.value == stateVal)

        // 9. Wrong PKCE verifier rejected (must not invalidate? actually single-use atomic code consumption rejects replay too!)
        // Get a second code for basic auth PKCE failure check
        let (html4, _) = try await session.data(from: authComp.url!)
        let csrf4 = try #require(Self.extractInputValue(name: "csrf_token", from: String(decoding: html4, as: UTF8.self)))
        var okPost2 = okPost
        okPost2.httpBody = Self.formEncode([
            ("client_id", creds.clientId),
            ("redirect_uri", redirectURI),
            ("state", stateVal),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
            ("scope", "mcp:read"),
            ("csrf_token", csrf4),
            ("passcode", creds.passcode),
            ("action", "approve")
        ])
        let (_, okResp2Raw) = try await session.data(for: okPost2)
        let code2 = try #require(URLComponents(string: (okResp2Raw as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") ?? "")?.queryItems?.first(where: { $0.name == "code" })?.value)

        // Wrong verifier via client_secret_post -> 400
        var badTokReq = URLRequest(url: URL(string: "\(base)/oauth/token")!)
        badTokReq.httpMethod = "POST"
        badTokReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        badTokReq.httpBody = Self.formEncode([
            ("grant_type", "authorization_code"),
            ("code", code2),
            ("redirect_uri", redirectURI),
            ("code_verifier", String(repeating: "x", count: 48)),
            ("client_id", creds.clientId),
            ("client_secret", creds.clientSecret)
        ])
        let (_, badTokResp) = try await session.data(for: badTokReq)
        #expect((badTokResp as? HTTPURLResponse)?.statusCode == 400)

        // 10. Exchange valid code via client_secret_basic (with RFC 6749 percent-encoded secret)
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encId = creds.clientId.addingPercentEncoding(withAllowedCharacters: allowed)!
        let encSec = creds.clientSecret.addingPercentEncoding(withAllowedCharacters: allowed)!
        let basicB64 = Data("\(encId):\(encSec)".utf8).base64EncodedString()

        var tokReq = URLRequest(url: URL(string: "\(base)/oauth/token")!)
        tokReq.httpMethod = "POST"
        tokReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokReq.setValue("Basic \(basicB64)", forHTTPHeaderField: "Authorization")
        tokReq.httpBody = Self.formEncode([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("code_verifier", codeVerifier)
        ])
        let (tokData, tokRespRaw) = try await session.data(for: tokReq)
        #expect((tokRespRaw as? HTTPURLResponse)?.statusCode == 200)
        let tokJSON = try #require(try JSONSerialization.jsonObject(with: tokData) as? [String: Any])
        let accessToken = try #require(tokJSON["access_token"] as? String)
        let refreshToken = try #require(tokJSON["refresh_token"] as? String)

        // 11. Single-use code replay rejected -> 400
        let (_, replayResp) = try await session.data(for: tokReq)
        #expect((replayResp as? HTTPURLResponse)?.statusCode == 400)

        // 12. /mcp accepts BOTH OAuth access_token AND legacy static Bearer token
        for bearer in [accessToken, staticToken] {
            var mcpReq = URLRequest(url: URL(string: "\(base)/mcp")!)
            mcpReq.httpMethod = "POST"
            mcpReq.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            mcpReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            mcpReq.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "ping"])
            let (_, respRaw) = try await session.data(for: mcpReq)
            #expect((respRaw as? HTTPURLResponse)?.statusCode == 200)
        }

        // 13. refresh_token rotation via client_secret_post
        var refReq = URLRequest(url: URL(string: "\(base)/oauth/token")!)
        refReq.httpMethod = "POST"
        refReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        refReq.httpBody = Self.formEncode([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", creds.clientId),
            ("client_secret", creds.clientSecret)
        ])
        let (refData, refRespRaw) = try await session.data(for: refReq)
        #expect((refRespRaw as? HTTPURLResponse)?.statusCode == 200)
        let refJSON = try #require(try JSONSerialization.jsonObject(with: refData) as? [String: Any])
        let newAccess = try #require(refJSON["access_token"] as? String)
        #expect(newAccess != accessToken)

        // Old refresh_token is now revoked
        let (_, oldRefResp) = try await session.data(for: refReq)
        #expect((oldRefResp as? HTTPURLResponse)?.statusCode == 400)
    }

    @Test("Decodes HTTP Transfer-Encoding chunked body")
    func chunkedDecoder() {
        let raw = Data("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8)
        let decoded = MCPHTTPServer.decodeChunkedBody(raw)
        #expect(decoded == Data("hello world".utf8))
        // Incomplete stream returns nil
        #expect(MCPHTTPServer.decodeChunkedBody(Data("5\r\nhel".utf8)) == nil)
    }

    @Test("Parses trycloudflare.com URL from cloudflared output")
    func parseCloudflaredURL() {
        let banner = """
        2026-12-20T12:00:00Z INF +--------------------------------------------------------------------------------------------+
        2026-12-20T12:00:00Z INF |  Your quick Tunnel has been created! Visit it at (it may take some time to be reachable):  |
        2026-12-20T12:00:00Z INF |  https://alpha-beta-gamma-123.trycloudflare.com                                            |
        2026-12-20T12:00:00Z INF +--------------------------------------------------------------------------------------------+
        """
        #expect(CloudflaredTunnelManager.parseTunnelURL(from: banner) == "https://alpha-beta-gamma-123.trycloudflare.com")
        #expect(CloudflaredTunnelManager.parseTunnelURL(from: "Starting tunnel...") == nil)
    }
}

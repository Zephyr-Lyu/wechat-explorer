import Foundation
import Security

public protocol KeyStoreProtocol: Sendable {
    func saveKeyBundle(_ bundle: KeyBundle, forAccount accountId: String) throws
    func loadKeyBundle(forAccount accountId: String) throws -> KeyBundle?
    func deleteKeyBundle(forAccount accountId: String) throws
    func loadOrCreateMCPToken() throws -> String
    func regenerateMCPToken() throws -> String
    func loadOrCreateOAuthCredentials() throws -> MCPOAuthCredentials
    func saveOAuthCredentials(_ credentials: MCPOAuthCredentials) throws
    func loadOAuthTokens() throws -> [MCPOAuthTokenRecord]
    func saveOAuthTokens(_ tokens: [MCPOAuthTokenRecord]) throws
}

public enum KeychainError: LocalizedError, Sendable {
    case unexpectedStatus(OSStatus)
    case randomGenerationFailed(OSStatus)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain 操作失败：\(message)"
        case .randomGenerationFailed(let status):
            return "随机密钥生成失败（OSStatus \(status)）"
        case .encodingFailed:
            return "密钥数据编码失败"
        }
    }
}

public final class KeychainStore: KeyStoreProtocol, @unchecked Sendable {
    public static let shared = KeychainStore()

    private let service: String
    private let mcpTokenAccount = "mcp-bearer-token"
    private let oauthCredentialsAccount = "mcp-oauth-credentials"
    private let oauthTokensAccount = "mcp-oauth-tokens"

    public init(service: String = "com.zephyr.wechat-explorer") {
        self.service = service
    }

    public func saveKeyBundle(_ bundle: KeyBundle, forAccount accountId: String) throws {
        let data = try JSONEncoder().encode(bundle)
        try setData(data, account: keyBundleAccount(accountId))
    }

    public func loadKeyBundle(forAccount accountId: String) throws -> KeyBundle? {
        guard let data = try getData(account: keyBundleAccount(accountId)) else {
            return nil
        }
        return try JSONDecoder().decode(KeyBundle.self, from: data)
    }

    public func deleteKeyBundle(forAccount accountId: String) throws {
        try deleteData(account: keyBundleAccount(accountId))
    }

    public func loadOrCreateMCPToken() throws -> String {
        if let data = try getData(account: mcpTokenAccount),
           let token = String(data: data, encoding: .utf8),
           !token.isEmpty {
            return token
        }
        return try regenerateMCPToken()
    }

    public func regenerateMCPToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw KeychainError.randomGenerationFailed(status)
        }
        let token = Data(bytes).hexString
        guard let data = token.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }
        try setData(data, account: mcpTokenAccount)
        return token
    }

    public func loadOrCreateOAuthCredentials() throws -> MCPOAuthCredentials {
        if let data = try getData(account: oauthCredentialsAccount),
           let creds = try? JSONDecoder().decode(MCPOAuthCredentials.self, from: data),
           !creds.clientId.isEmpty,
           !creds.clientSecret.isEmpty {
            return creds
        }
        let generated = MCPOAuthCredentials.generateDefault()
        try saveOAuthCredentials(generated)
        return generated
    }

    public func saveOAuthCredentials(_ credentials: MCPOAuthCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        try setData(data, account: oauthCredentialsAccount)
    }

    public func loadOAuthTokens() throws -> [MCPOAuthTokenRecord] {
        guard let data = try getData(account: oauthTokensAccount),
              let records = try? JSONDecoder().decode([MCPOAuthTokenRecord].self, from: data) else {
            return []
        }
        return records
    }

    public func saveOAuthTokens(_ tokens: [MCPOAuthTokenRecord]) throws {
        let data = try JSONEncoder().encode(tokens)
        try setData(data, account: oauthTokensAccount)
    }

    private func keyBundleAccount(_ accountId: String) -> String {
        "key-bundle:\(accountId)"
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func setData(_ data: Data, account: String) throws {
        let query = baseQuery(account: account)
        let existingStatus = SecItemCopyMatching(query as CFDictionary, nil)
        if existingStatus == errSecSuccess {
            let attributes: [String: Any] = [
                kSecValueData as String: data
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(updateStatus)
            }
        } else if existingStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else {
            throw KeychainError.unexpectedStatus(existingStatus)
        }
    }

    private func getData(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        return result as? Data
    }

    private func deleteData(account: String) throws {
        let query = baseQuery(account: account)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

/// Deterministic in-memory keystore for unit tests.
public final class InMemoryKeyStore: KeyStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var bundles: [String: KeyBundle] = [:]
    private var mcpToken: String?
    private var oauthCredentials: MCPOAuthCredentials?
    private var oauthTokens: [MCPOAuthTokenRecord] = []

    public init() {}

    public func saveKeyBundle(_ bundle: KeyBundle, forAccount accountId: String) throws {
        lock.withLock {
            bundles[accountId] = bundle
        }
    }

    public func loadKeyBundle(forAccount accountId: String) throws -> KeyBundle? {
        lock.withLock {
            bundles[accountId]
        }
    }

    public func deleteKeyBundle(forAccount accountId: String) throws {
        _ = lock.withLock {
            bundles.removeValue(forKey: accountId)
        }
    }

    public func loadOrCreateMCPToken() throws -> String {
        lock.withLock {
            if let mcpToken { return mcpToken }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            mcpToken = token
            return token
        }
    }

    public func regenerateMCPToken() throws -> String {
        lock.withLock {
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            mcpToken = token
            return token
        }
    }

    public func loadOrCreateOAuthCredentials() throws -> MCPOAuthCredentials {
        lock.withLock {
            if let oauthCredentials { return oauthCredentials }
            let generated = MCPOAuthCredentials.generateDefault()
            oauthCredentials = generated
            return generated
        }
    }

    public func saveOAuthCredentials(_ credentials: MCPOAuthCredentials) throws {
        lock.withLock {
            oauthCredentials = credentials
        }
    }

    public func loadOAuthTokens() throws -> [MCPOAuthTokenRecord] {
        lock.withLock { oauthTokens }
    }

    public func saveOAuthTokens(_ tokens: [MCPOAuthTokenRecord]) throws {
        lock.withLock {
            oauthTokens = tokens
        }
    }
}

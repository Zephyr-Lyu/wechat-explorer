import Foundation

public enum ExtractionPhase: Sendable {
    case idle
    case checkingWeChat
    case cloningShadowApp
    case signingShadowApp
    case waitingForLogin
    case scanningMemory(found: Int, total: Int)
    case verifyingKeys
    case completed(KeyBundle)
    case failed(String)

    public var statusMessage: String {
        switch self {
        case .idle:
            return "就绪"
        case .checkingWeChat:
            return "检查微信状态…"
        case .cloningShadowApp:
            return "准备临时副本…"
        case .signingShadowApp:
            return "配置临时签名…"
        case .waitingForLogin:
            return "请在弹出的微信窗口中登录"
        case .scanningMemory(let found, let total):
            return "派生密钥 (\(found)/\(total))…"
        case .verifyingKeys:
            return "保存至 Keychain…"
        case .completed:
            return "已完成"
        case .failed(let reason):
            return reason
        }
    }

    public var isRunning: Bool {
        switch self {
        case .checkingWeChat, .cloningShadowApp, .signingShadowApp,
             .waitingForLogin, .scanningMemory, .verifyingKeys:
            return true
        case .idle, .completed, .failed:
            return false
        }
    }
}

public actor KeyExtractionService {
    private let shadowManager: ShadowAppManager
    private let lldbExtractor: LLDBPassphraseExtractor
    private let keyStore: KeyStoreProtocol
    private var isCancelled = false
    private var leakedURLsToClean: [URL] = []

    public init(
        shadowManager: ShadowAppManager = ShadowAppManager(),
        lldbExtractor: LLDBPassphraseExtractor = LLDBPassphraseExtractor(),
        keyStore: KeyStoreProtocol = KeychainStore.shared
    ) {
        self.shadowManager = shadowManager
        self.lldbExtractor = lldbExtractor
        self.keyStore = keyStore
    }

    public func cancel() {
        isCancelled = true
        lldbExtractor.cancel()
        shadowManager.cleanupShadowApp()
        cleanupLeakedDocumentsDirs()
    }

    private func recordPreexistingShadowDirs() {
        let docsURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
        let candidates = ["app_data", "xwechat_files"].map {
            docsURL.appendingPathComponent($0, isDirectory: true)
        }
        leakedURLsToClean = candidates.filter {
            !FileManager.default.fileExists(atPath: $0.path)
        }
    }

    private func cleanupLeakedDocumentsDirs() {
        let fm = FileManager.default
        for url in leakedURLsToClean {
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }
        leakedURLsToClean.removeAll()
    }

    public func extractKeys(
        for account: WeChatAccount,
        onPhase: @escaping @Sendable (ExtractionPhase) async -> Void
    ) async -> KeyBundle? {
        isCancelled = false
        recordPreexistingShadowDirs()
        defer {
            lldbExtractor.cancel()
            shadowManager.cleanupShadowApp()
            cleanupLeakedDocumentsDirs()
        }

        await onPhase(.checkingWeChat)
        if shadowManager.isOfficialWeChatRunning() {
            await onPhase(.failed("检测到原版微信正在运行。请先完全退出微信（⌘Q）后再重试自动提取，或直接导入 keys.json。"))
            return nil
        }

        let targetDBs = MachMemoryScanner.discoverDatabaseSalts(in: account.dbStorageURL)
        guard !targetDBs.isEmpty else {
            await onPhase(.failed("未在账号目录找到微信 4.x 数据库文件（db_storage）。"))
            return nil
        }

        do {
            try checkCancelled()
            await onPhase(.cloningShadowApp)
            try shadowManager.prepareShadowApp()

            try checkCancelled()
            await onPhase(.signingShadowApp)
            try shadowManager.signShadowApp()

            try checkCancelled()
            await onPhase(.waitingForLogin)
            let captured = try await lldbExtractor.capture(
                shadowAppURL: shadowManager.shadowAppURL,
                targetDatabases: targetDBs,
                attachURL: account.msgURL.appendingPathComponent("attach", isDirectory: true),
                timeoutSeconds: 180
            )

            try checkCancelled()
            await onPhase(.verifyingKeys)

            let derivedKeys: [String: DatabaseKey]
            let passphraseHex: String?
            if let passphrase = captured.passphrase {
                passphraseHex = passphrase.hexString
                derivedKeys = SQLCipherVerifier.deriveAllKeys(passphrase: passphrase, databases: targetDBs)
                await onPhase(.scanningMemory(found: derivedKeys.count, total: targetDBs.count))
            } else {
                passphraseHex = nil
                derivedKeys = captured.matchedRawKeys
            }

            guard !derivedKeys.isEmpty else {
                await onPhase(.failed("已捕获候选密钥，但未能校验通过任何数据库文件。请重试或导入 keys.json。"))
                return nil
            }

            let offlineImageKey = captured.imageAESKeyHex == nil
                ? WeChatImageDecoder.deriveOfflineV2ImageKey(for: account)
                : nil
            let bundle = KeyBundle(
                accountId: account.id,
                databaseKeys: derivedKeys,
                passphraseHex: passphraseHex,
                imageAESKeyHex: captured.imageAESKeyHex ?? offlineImageKey?.aesKeyHex,
                imageXORKey: captured.imageXORKey ?? offlineImageKey?.xorKey,
                updatedAt: Date()
            )
            try keyStore.saveKeyBundle(bundle, forAccount: account.id)
            await onPhase(.completed(bundle))
            return bundle
        } catch is CancellationError {
            await onPhase(.idle)
            return nil
        } catch {
            await onPhase(.failed("\(error.localizedDescription)\n你也可以在下方直接导入 keys.json。"))
            return nil
        }
    }

    /// Derives the V2 image AES-128-ECB key offline from WeChat 4.x `kvcomm/*.statistic` files
    /// and merges it into an existing `KeyBundle` without restarting WeChat or launching LLDB.
    public func extractImageKeyOnly(
        for account: WeChatAccount,
        existingBundle: KeyBundle,
        onPhase: @escaping @Sendable (ExtractionPhase) async -> Void
    ) async -> KeyBundle? {
        await onPhase(.verifyingKeys)
        guard let derived = WeChatImageDecoder.deriveOfflineV2ImageKey(for: account) else {
            await onPhase(.failed("未找到可用的图片密钥缓存（kvcomm）或本地图片样本，请先在微信中点开任意一张图片后再试。"))
            return nil
        }

        do {
            var updated = existingBundle
            updated.imageAESKeyHex = derived.aesKeyHex
            updated.imageXORKey = derived.xorKey
            updated.updatedAt = Date()
            try keyStore.saveKeyBundle(updated, forAccount: account.id)
            await onPhase(.completed(updated))
            return updated
        } catch {
            await onPhase(.failed(error.localizedDescription))
            return nil
        }
    }

    private func checkCancelled() throws {
        if isCancelled || Task.isCancelled {
            throw CancellationError()
        }
    }
}

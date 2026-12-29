import AppKit
import Foundation
import Observation
import WeChatExplorerCore

@Observable
@MainActor
public final class AppState {
    public static let shared = AppState()

    // Account & Keys
    public var accounts: [WeChatAccount] = []
    public var selectedAccountId: String?
    public var currentKeyBundle: KeyBundle?
    public var extractionPhase: ExtractionPhase = .idle

    // Sync & Repository
    public var syncStatus: SyncStatus?
    public var isSyncing = false
    public var contacts: [Contact] = []
    public var isLoadingContacts = false

    // Sidebar Filtering & Selection (supports single & multi-select)
    public var contactFilter: ContactFilter = .all
    public var contactSearchQuery = ""
    public var selectedContactIDs: Set<String> = []

    // Message Timeline Preview
    public var messages: [ChatMessage] = []
    public var isLoadingMessages = false
    public var hasMoreMessages = false
    public var isMessageSearchVisible = false
    public var messageSearchQuery = ""
    public var isDateFilterEnabled = false
    public var filterStartDate: Date = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    public var filterEndDate: Date = Date()
    public var previewImage: DecodedImage?

    // Export Sheet
    public var isExportSheetPresented = false
    public var exportTargets: [Contact] = []
    public var exportDestinationURL: URL {
        didSet {
            UserDefaults.standard.set(exportDestinationURL.path, forKey: "exportDestinationPath")
        }
    }

    // MCP Server, OAuth 2.1 & Cloudflared Tunnel
    public var isMCPRunning = false
    public var mcpPort: UInt16 = 19840
    public var mcpToken: String = ""
    public var autoStartCloudflared: Bool = false {
        didSet {
            UserDefaults.standard.set(autoStartCloudflared, forKey: "autoStartCloudflared")
        }
    }
    public var tunnelState: TunnelState = .stopped
    public var oauthClientId: String = ""
    public var oauthClientSecret: String = ""
    public var oauthPasscode: String = ""
    public var oauthRedirectURIsText: String = ""
    public enum SettingsTab: String, CaseIterable, Identifiable {
        case general = "通用"
        case mcp = "MCP"
        case oauth = "OAuth 与隧道"
        public var id: String { rawValue }
    }

    public var oauthActiveSessionCount: Int = 0
    public var isSettingsPresented = false
    public var settingsTab: SettingsTab = .general

    public func openSettings(tab: SettingsTab = .general) {
        settingsTab = tab
        isSettingsPresented = true
    }

    public var publicMCPEndpoint: String? {
        if case .running(let url) = tunnelState {
            return "\(url)/mcp"
        }
        return nil
    }

    // Feedback
    public var errorMessage: String?

    private let keyStore: KeyStoreProtocol = KeychainStore.shared
    private let snapshotManager = SnapshotManager()
    private let extractionService = KeyExtractionService()
    private let mcpTokenBox = LockedTokenBox()
    private var repository: WeChatRepository?
    private var mcpServer: MCPHTTPServer?
    private var oauthManager: MCPOAuthManager?
    private let tunnelManager = CloudflaredTunnelManager()
    private var searchDebounceTask: Task<Void, Never>?
    private let messagePageSize = 150

    private final class LockedTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        func get() -> String { lock.withLock { value } }
        func set(_ newValue: String) { lock.withLock { value = newValue } }
    }

    public var activeAccount: WeChatAccount? {
        guard let selectedAccountId else { return accounts.first }
        return accounts.first(where: { $0.id == selectedAccountId }) ?? accounts.first
    }

    public var filteredContacts: [Contact] {
        let q = contactSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return contacts.filter { c in
            switch contactFilter {
            case .all: break
            case .contact: if c.isGroup { return false }
            case .group: if !c.isGroup { return false }
            }
            if q.isEmpty { return true }
            return c.displayName.lowercased().contains(q)
                || c.nickName.lowercased().contains(q)
                || c.remark.lowercased().contains(q)
                || c.alias.lowercased().contains(q)
                || c.username.lowercased().contains(q)
        }
    }

    public var selectedContacts: [Contact] {
        let lookup = Dictionary(uniqueKeysWithValues: contacts.map { ($0.username, $0) })
        return selectedContactIDs.compactMap { lookup[$0] }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    public var singleSelectedContact: Contact? {
        guard selectedContactIDs.count == 1, let id = selectedContactIDs.first else { return nil }
        return contacts.first(where: { $0.username == id })
    }

    public var hasKeys: Bool {
        currentKeyBundle != nil
    }

    public var hasImageAESKey: Bool {
        currentKeyBundle?.imageAESKeyData != nil
    }

    public var isExtractingImageKey = false
    public var imageKeyStatusMessage: String?

    public var currentRepository: WeChatRepository? {
        repository
    }

    private init() {
        let savedPort = UserDefaults.standard.integer(forKey: "mcpPort")
        if savedPort >= 1024 && savedPort <= 65535 {
            self.mcpPort = UInt16(savedPort)
        }
        self.autoStartCloudflared = UserDefaults.standard.bool(forKey: "autoStartCloudflared")
        let defaultDownloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        if let savedPath = UserDefaults.standard.string(forKey: "exportDestinationPath"),
           !savedPath.isEmpty,
           FileManager.default.fileExists(atPath: savedPath) {
            self.exportDestinationURL = URL(fileURLWithPath: savedPath, isDirectory: true)
        } else {
            self.exportDestinationURL = defaultDownloads
        }
        bootstrap()
    }

    public func bootstrap() {
        accounts = AccountDiscovery.discoverAccounts()
        if selectedAccountId == nil {
            selectedAccountId = accounts.first?.id
        }
        do {
            mcpToken = try keyStore.loadOrCreateMCPToken()
            mcpTokenBox.set(mcpToken)
            let manager = try MCPOAuthManager(keyStore: keyStore)
            oauthManager = manager
            syncOAuthDisplayState(from: manager)
        } catch {
            errorMessage = error.localizedDescription
        }
        loadActiveAccountState()
    }

    public func selectAccount(_ accountId: String) {
        guard selectedAccountId != accountId else { return }
        selectedAccountId = accountId
        selectedContactIDs = []
        messages = []
        contacts = []
        syncStatus = nil
        extractionPhase = .idle
        loadActiveAccountState()
    }

    private func loadActiveAccountState() {
        guard let account = activeAccount else {
            currentKeyBundle = nil
            repository = nil
            return
        }
        do {
            currentKeyBundle = try keyStore.loadKeyBundle(forAccount: account.id)
        } catch {
            currentKeyBundle = nil
            errorMessage = error.localizedDescription
        }

        if let bundle = currentKeyBundle {
            let repo = WeChatRepository(account: account, snapshotManager: snapshotManager, keyBundle: bundle)
            self.repository = repo
            if bundle.imageAESKeyData == nil {
                Task.detached(priority: .utility) { [weak self, account, bundle, repo] in
                    guard let derived = WeChatImageDecoder.deriveOfflineV2ImageKey(for: account) else { return }
                    var updated = bundle
                    updated.imageAESKeyHex = derived.aesKeyHex
                    updated.imageXORKey = derived.xorKey
                    updated.updatedAt = Date()
                    await repo.updateKeyBundle(updated)
                    await MainActor.run { [weak self] in
                        guard let self, self.activeAccount?.id == account.id else { return }
                        try? self.keyStore.saveKeyBundle(updated, forAccount: account.id)
                        self.currentKeyBundle = updated
                    }
                }
            }
            if snapshotManager.hasSnapshot(for: account.id) {
                let sourceHardlink = account.dbStorageURL.appendingPathComponent("hardlink/hardlink.db")
                let snapHardlink = snapshotManager.snapshotDatabaseURL(accountId: account.id, relativePath: "hardlink/hardlink.db")
                let needsHardlinkSync = FileManager.default.fileExists(atPath: sourceHardlink.path)
                    && !FileManager.default.fileExists(atPath: snapHardlink.path)
                if needsHardlinkSync {
                    Task { await syncSnapshot() }
                } else {
                    let dbCount = snapshotManager.listSnapshotDatabases(accountId: account.id).count
                    syncStatus = SyncStatus(
                        accountId: account.id,
                        syncedAt: Date(),
                        databaseCount: dbCount,
                        snapshotURL: snapshotManager.snapshotDirectory(for: account.id)
                    )
                    Task { await loadContacts() }
                }
            } else {
                Task { await syncSnapshot() }
            }
        } else {
            self.repository = nil
        }
    }

    // MARK: - Key Extraction & Import

    public func startAutoKeyExtraction() {
        guard let account = activeAccount else {
            errorMessage = "未检测到本地微信 4.x 账号目录。"
            return
        }
        extractionPhase = .checkingWeChat
        Task {
            let result = await extractionService.extractKeys(for: account) { [weak self] phase in
                await MainActor.run {
                    self?.extractionPhase = phase
                }
            }
            if let bundle = result {
                self.currentKeyBundle = bundle
                self.repository = WeChatRepository(
                    account: account,
                    snapshotManager: self.snapshotManager,
                    keyBundle: bundle
                )
                await self.syncSnapshot()
            }
        }
    }

    public func cancelKeyExtraction() {
        Task {
            await extractionService.cancel()
            extractionPhase = .idle
        }
    }

    public func importKeysJSON(from url: URL) {
        guard let account = activeAccount else {
            errorMessage = "未检测到本地微信 4.x 账号目录。"
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let bundle = try KeyBundle.parseJSON(data, accountId: account.id, dbStorageURL: account.dbStorageURL)
            try keyStore.saveKeyBundle(bundle, forAccount: account.id)
            currentKeyBundle = bundle
            extractionPhase = .completed(bundle)
            repository = WeChatRepository(account: account, snapshotManager: snapshotManager, keyBundle: bundle)
            Task { await syncSnapshot() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func clearCurrentKeys() {
        guard let account = activeAccount else { return }
        try? keyStore.deleteKeyBundle(forAccount: account.id)
        currentKeyBundle = nil
        repository = nil
        contacts = []
        messages = []
        selectedContactIDs = []
        extractionPhase = .idle
    }

    public func startImageKeyExtraction() {
        guard let account = activeAccount, let existing = currentKeyBundle, !isExtractingImageKey else {
            return
        }
        isExtractingImageKey = true
        imageKeyStatusMessage = "准备提取图片密钥…"
        Task {
            let updated = await extractionService.extractImageKeyOnly(for: account, existingBundle: existing) { [weak self] phase in
                await MainActor.run {
                    self?.imageKeyStatusMessage = phase.statusMessage
                    if case .failed(let msg) = phase {
                        self?.errorMessage = msg
                    }
                }
            }
            self.isExtractingImageKey = false
            self.imageKeyStatusMessage = nil
            if let updated {
                self.currentKeyBundle = updated
                await self.repository?.updateKeyBundle(updated)
                if let contact = self.singleSelectedContact {
                    await self.loadMessages(for: contact, appendOlder: false)
                }
            }
        }
    }

    // MARK: - Sync & Data Loading

    public func syncSnapshot() async {
        guard let repo = repository else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let status = try await repo.syncSnapshot()
            syncStatus = status
            await loadContacts()
            if let contact = singleSelectedContact {
                await loadMessages(for: contact, appendOlder: false)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func loadContacts() async {
        guard let repo = repository else { return }
        isLoadingContacts = true
        defer { isLoadingContacts = false }
        do {
            contacts = try await repo.listContacts(query: nil, filter: .all, limit: 2000)
            // Open directly into the most recent conversation instead of an empty screen
            if selectedContactIDs.isEmpty, let first = contacts.first {
                selectedContactIDs = [first.username]
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func resetTimelineFilters() {
        searchDebounceTask?.cancel()
        messageSearchQuery = ""
        isMessageSearchVisible = false
        isDateFilterEnabled = false
    }

    public func scheduleMessageReload(for contact: Contact) {
        searchDebounceTask?.cancel()
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            await self?.loadMessages(for: contact, appendOlder: false)
        }
    }

    public func loadMessages(for contact: Contact, appendOlder: Bool) async {
        guard let repo = repository else { return }
        isLoadingMessages = true
        defer { isLoadingMessages = false }

        let start = isDateFilterEnabled ? Calendar.current.startOfDay(for: filterStartDate) : nil
        let end = isDateFilterEnabled
            ? Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: Calendar.current.startOfDay(for: filterEndDate))
            : nil
        let trimmedQuery = messageSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            if !trimmedQuery.isEmpty {
                let matches = try await repo.searchMessages(
                    query: trimmedQuery,
                    chatUsername: contact.username,
                    startDate: start,
                    endDate: end,
                    limit: 300
                )
                messages = matches.reversed()
                hasMoreMessages = false
            } else {
                let offset = appendOlder ? messages.count : 0
                let batch = try await repo.fetchMessages(
                    chatUsername: contact.username,
                    startDate: start,
                    endDate: end,
                    limit: messagePageSize,
                    offset: offset,
                    newestFirst: false
                )
                if appendOlder {
                    let existingIds = Set(messages.map(\.id))
                    let uniqueOlder = batch.filter { !existingIds.contains($0.id) }
                    messages = uniqueOlder + messages
                } else {
                    messages = batch
                }
                hasMoreMessages = batch.count >= messagePageSize
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func decodeImage(for message: ChatMessage, thumbnail: Bool) async -> DecodedImage? {
        guard let repo = repository else { return nil }
        return await repo.decodeImageData(for: message, thumbnail: thumbnail)
    }

    // MARK: - Export

    public func presentExport(for contacts: [Contact]) {
        guard !contacts.isEmpty else { return }
        exportTargets = contacts
        isExportSheetPresented = true
    }

    public func runExport(
        options: ExportOptions,
        onProgress: @escaping @Sendable (ExportProgress) async -> Void
    ) async throws -> ExportResult {
        guard let repo = repository else {
            throw RepositoryError.snapshotMissing
        }
        let exporter = ChatExporter(repository: repo)
        return try await exporter.export(contacts: exportTargets, options: options, onProgress: onProgress)
    }

    // MARK: - MCP Server

    public func toggleMCPServer() {
        if isMCPRunning {
            stopMCPServer()
        } else {
            Task { await startMCPServer() }
        }
    }

    public func startMCPServer() async {
        guard !isMCPRunning else { return }
        if mcpToken.isEmpty {
            mcpToken = (try? keyStore.loadOrCreateMCPToken()) ?? UUID().uuidString
        }
        mcpTokenBox.set(mcpToken)
        UserDefaults.standard.set(Int(mcpPort), forKey: "mcpPort")

        let handler = MCPToolHandler(
            repositoryProvider: { [weak self] in
                await MainActor.run { self?.repository }
            },
            onSyncCompleted: { [weak self] status in
                await MainActor.run {
                    self?.syncStatus = status
                }
            }
        )
        let tokenBox = mcpTokenBox
        if oauthManager == nil {
            oauthManager = try? MCPOAuthManager(keyStore: keyStore)
            if let manager = oauthManager {
                syncOAuthDisplayState(from: manager)
            }
        }
        let server = MCPHTTPServer(
            handler: handler,
            tokenProvider: { tokenBox.get() },
            oauthManager: oauthManager
        )
        do {
            let bound = try await server.start(port: mcpPort)
            self.mcpServer = server
            self.mcpPort = bound
            self.isMCPRunning = true
            if autoStartCloudflared {
                startTunnel(port: bound)
            }
        } catch {
            self.errorMessage = error.localizedDescription
            self.isMCPRunning = false
        }
    }

    public func stopMCPServer() {
        stopTunnel()
        mcpServer?.stop()
        mcpServer = nil
        isMCPRunning = false
    }

    public func setAutoStartCloudflared(_ enabled: Bool) {
        autoStartCloudflared = enabled
        guard isMCPRunning else { return }
        if enabled {
            startTunnel(port: mcpPort)
        } else {
            stopTunnel()
        }
    }

    private func startTunnel(port: UInt16) {
        tunnelManager.start(localPort: port) { [weak self] state in
            Task { @MainActor in
                self?.tunnelState = state
            }
        }
    }

    private func stopTunnel() {
        tunnelManager.stop()
        tunnelState = .stopped
    }

    public func regenerateMCPToken() {
        do {
            mcpToken = try keyStore.regenerateMCPToken()
            mcpTokenBox.set(mcpToken)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func saveOAuthRedirectURIs(_ text: String) {
        oauthRedirectURIsText = text
        guard let oauthManager else { return }
        let uris = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        _ = oauthManager.updateAllowedRedirectURIs(uris)
    }

    public func regenerateOAuthClientSecret() {
        guard let oauthManager else { return }
        _ = oauthManager.regenerateClientSecret()
        syncOAuthDisplayState(from: oauthManager)
    }

    public func regenerateOAuthPasscode() {
        guard let oauthManager else { return }
        _ = oauthManager.regeneratePasscode()
        syncOAuthDisplayState(from: oauthManager)
    }

    public func revokeAllOAuthTokens() {
        guard let oauthManager else { return }
        oauthManager.revokeAllTokens()
        syncOAuthDisplayState(from: oauthManager)
    }

    public func refreshOAuthSessionCount() {
        guard let oauthManager else { return }
        oauthActiveSessionCount = oauthManager.activeSessionCount()
    }

    private func syncOAuthDisplayState(from manager: MCPOAuthManager) {
        let creds = manager.credentials
        oauthClientId = creds.clientId
        oauthClientSecret = creds.clientSecret
        oauthPasscode = creds.passcode
        oauthRedirectURIsText = creds.allowedRedirectURIs.joined(separator: "\n")
        oauthActiveSessionCount = manager.activeSessionCount()
    }

    public func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

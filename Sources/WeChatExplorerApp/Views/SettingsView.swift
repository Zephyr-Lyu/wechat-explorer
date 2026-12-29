import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WeChatExplorerCore

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var portText = ""
    @State private var isEditingPort = false
    @State private var revealToken = false
    @State private var revealSecret = false
    @State private var revealPasscode = false
    @State private var copiedKey: String?
    @State private var isImportJSONPresented = false

    private static let syncTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 152)
                .frame(maxHeight: .infinity)
                .background(DesignTokens.subtleFill)

            Rectangle()
                .fill(DesignTokens.hairline)
                .frame(width: 0.5)

            VStack(spacing: 0) {
                headerBar
                HairlineDivider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch appState.settingsTab {
                        case .general:
                            generalPane
                        case .mcp:
                            mcpPane
                        case .oauth:
                            oauthPane
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 600, height: 430)
        .onAppear {
            portText = String(appState.mcpPort)
            appState.refreshOAuthSessionCount()
        }
        .fileImporter(
            isPresented: $isImportJSONPresented,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                appState.importKeysJSON(from: url)
            }
        }
    }

    // MARK: - Chrome

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("设置")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 18)
                .padding(.bottom, 10)

            ForEach(AppState.SettingsTab.allCases) { tab in
                let isSelected = appState.settingsTab == tab
                Button {
                    appState.settingsTab = tab
                    if tab == .oauth {
                        appState.refreshOAuthSessionCount()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: iconName(for: tab))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .frame(width: 18)
                        Text(tab.rawValue)
                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? DesignTokens.activePillFill : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
            }

            Spacer()
        }
    }

    private var headerBar: some View {
        HStack {
            Text(appState.settingsTab.rawValue)
                .font(.system(size: 14, weight: .semibold))
            Spacer()
            Button("完成") {
                commitPortIfNeeded()
                dismiss()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .frame(height: 48)
    }

    private func iconName(for tab: AppState.SettingsTab) -> String {
        switch tab {
        case .general: return "slider.horizontal.3"
        case .mcp: return "bolt.horizontal.fill"
        case .oauth: return "lock.shield.fill"
        }
    }

    // MARK: - General Tab

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionBlock(title: "账号与快照") {
                HStack(spacing: 10) {
                    Text("微信账号")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if appState.accounts.count > 1 {
                        Picker(
                            "",
                            selection: Binding(
                                get: { appState.activeAccount?.id ?? "" },
                                set: { appState.selectAccount($0) }
                            )
                        ) {
                            ForEach(appState.accounts) { account in
                                Text(account.displayIdentifier).tag(account.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 220)
                    } else {
                        Text(appState.activeAccount?.displayIdentifier ?? "未检测到")
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                HairlineDivider()

                HStack(spacing: 10) {
                    Text("最近同步")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let syncedAt = appState.syncStatus?.syncedAt {
                        Text(Self.syncTimeFormatter.string(from: syncedAt))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("未同步")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        Task { await appState.syncSnapshot() }
                    } label: {
                        HStack(spacing: 4) {
                            if appState.isSyncing {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11))
                            }
                            Text("同步")
                                .font(.system(size: 12))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.hasKeys || appState.isSyncing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }

            sectionBlock(title: "密钥") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("数据库密钥")
                            .font(.system(size: 12.5))
                        statusBadge(ready: appState.hasKeys, readyText: "已就绪", pendingText: "未提取")
                    }
                    Spacer()
                    Button("导入 keys.json…") {
                        isImportJSONPresented = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("重新提取", role: .destructive) {
                        dismiss()
                        appState.clearCurrentKeys()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                HairlineDivider()

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("图片解密密钥")
                            .font(.system(size: 12.5))
                        if appState.isExtractingImageKey {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(appState.imageKeyStatusMessage ?? "提取中…")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } else {
                            statusBadge(ready: appState.hasImageAESKey, readyText: "已就绪", pendingText: "未提取")
                        }
                    }
                    Spacer()
                    if appState.isExtractingImageKey {
                        Button("取消") {
                            appState.cancelKeyExtraction()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if appState.hasImageAESKey {
                        Button("重新提取") {
                            appState.startImageKeyExtraction()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button("提取图片密钥") {
                            appState.startImageKeyExtraction()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            sectionBlock(title: "导出") {
                HStack(spacing: 10) {
                    Text("默认位置")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(appState.exportDestinationURL.compactDisplayPath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("更改…") {
                        pickExportFolder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - MCP Tab

    private var mcpPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Circle()
                    .fill(appState.isMCPRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text("MCP 服务")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("127.0.0.1")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer()
                Toggle(
                    "启用 MCP 服务",
                    isOn: Binding(
                        get: { appState.isMCPRunning },
                        set: { shouldRun in
                            if shouldRun {
                                commitPortIfNeeded()
                                Task { await appState.startMCPServer() }
                            } else {
                                appState.stopMCPServer()
                            }
                        }
                    )
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(DesignTokens.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DesignTokens.hairline, lineWidth: 0.5)
            )

            sectionBlock(title: "本地连接") {
                HStack {
                    Text("端口")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if appState.isMCPRunning || !isEditingPort {
                        Button {
                            if !appState.isMCPRunning {
                                portText = String(appState.mcpPort)
                                isEditingPort = true
                            }
                        } label: {
                            Text("\(appState.mcpPort)")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    appState.isMCPRunning ? Color.clear : DesignTokens.hoverFill,
                                    in: RoundedRectangle(cornerRadius: 5)
                                )
                        }
                        .buttonStyle(.plain)
                    } else {
                        TextField("19840", text: $portText)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 72)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(DesignTokens.hoverFill, in: RoundedRectangle(cornerRadius: 5))
                            .onSubmit {
                                commitPortIfNeeded()
                            }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                HairlineDivider()

                HStack(spacing: 6) {
                    Text("本地端点")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("http://127.0.0.1:\(appState.mcpPort)/mcp")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    IconActionButton(
                        systemName: copiedKey == "endpoint" ? "checkmark" : "doc.on.doc",
                        helpText: "复制端点",
                        isActive: copiedKey == "endpoint"
                    ) {
                        copy("http://127.0.0.1:\(appState.mcpPort)/mcp", key: "endpoint")
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 7)

                HairlineDivider()

                secretRow(
                    title: "Token",
                    value: appState.mcpToken,
                    revealed: $revealToken,
                    copyId: "token",
                    onRegenerate: { appState.regenerateMCPToken() }
                )
            }

            Button {
                let json = MCPHTTPServer.clientConfigJSON(port: appState.mcpPort, token: appState.mcpToken)
                copy(json, key: "config")
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedKey == "config" ? "checkmark" : "square.on.square")
                        .font(.system(size: 12))
                    Text(copiedKey == "config" ? "已复制配置" : "复制客户端配置")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
    }

    // MARK: - OAuth & Tunnel Tab

    private var oauthPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionBlock(title: "Cloudflare 隧道") {
                HStack(spacing: 8) {
                    Text("随 MCP 自动启动")
                        .font(.system(size: 12.5))
                    if case .starting = appState.tunnelState {
                        ProgressView()
                            .controlSize(.mini)
                    } else if case .running = appState.tunnelState {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                    }
                    Spacer()
                    Toggle(
                        "随 MCP 自动启动",
                        isOn: Binding(
                            get: { appState.autoStartCloudflared },
                            set: { appState.setAutoStartCloudflared($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if let publicEndpoint = appState.publicMCPEndpoint {
                    HairlineDivider()
                    HStack(spacing: 6) {
                        Text(publicEndpoint)
                            .font(.system(size: 11.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        IconActionButton(
                            systemName: copiedKey == "puburl" ? "checkmark" : "doc.on.doc",
                            helpText: "复制公网端点",
                            isActive: copiedKey == "puburl"
                        ) {
                            copy(publicEndpoint, key: "puburl")
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 8)
                    .padding(.vertical, 7)
                } else if case .failed(let msg) = appState.tunnelState {
                    HairlineDivider()
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
            }

            sectionBlock(title: "OAuth 2.1") {
                HStack(spacing: 6) {
                    Text("Client ID")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(appState.oauthClientId)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    IconActionButton(
                        systemName: copiedKey == "cid" ? "checkmark" : "doc.on.doc",
                        helpText: "复制 Client ID",
                        isActive: copiedKey == "cid"
                    ) {
                        copy(appState.oauthClientId, key: "cid")
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 7)

                HairlineDivider()

                secretRow(
                    title: "Client Secret",
                    value: appState.oauthClientSecret,
                    revealed: $revealSecret,
                    copyId: "csecret",
                    onRegenerate: { appState.regenerateOAuthClientSecret() }
                )

                HairlineDivider()

                secretRow(
                    title: "授权口令",
                    value: appState.oauthPasscode,
                    revealed: $revealPasscode,
                    copyId: "passcode",
                    onRegenerate: { appState.regenerateOAuthPasscode() }
                )
            }

            if appState.oauthActiveSessionCount > 0 {
                HStack {
                    Text("已授权 \(appState.oauthActiveSessionCount) 个会话")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("全部撤销", role: .destructive) {
                        appState.revokeAllOAuthTokens()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 2)
            }
        }
    }

    // MARK: - Components

    private func sectionBlock<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                content()
            }
            .background(DesignTokens.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(DesignTokens.hairline, lineWidth: 0.5)
            )
        }
    }

    private func statusBadge(ready: Bool, readyText: String, pendingText: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(ready ? Color.green : Color.orange)
                .frame(width: 6, height: 6)
            Text(ready ? readyText : pendingText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private func secretRow(
        title: String,
        value: String,
        revealed: Binding<Bool>,
        copyId: String,
        onRegenerate: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 2) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(revealed.wrappedValue ? value : String(repeating: "•", count: 14))
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180, alignment: .trailing)
            IconActionButton(
                systemName: revealed.wrappedValue ? "eye.slash" : "eye",
                helpText: revealed.wrappedValue ? "隐藏" : "显示"
            ) {
                revealed.wrappedValue.toggle()
            }
            IconActionButton(
                systemName: copiedKey == copyId ? "checkmark" : "doc.on.doc",
                helpText: "复制",
                isActive: copiedKey == copyId
            ) {
                copy(value, key: copyId)
            }
            IconActionButton(
                systemName: "arrow.clockwise",
                helpText: "重置",
                action: onRegenerate
            )
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
    }

    private func commitPortIfNeeded() {
        if let parsed = UInt16(portText), parsed >= 1024 {
            appState.mcpPort = parsed
        }
        isEditingPort = false
    }

    private func pickExportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = appState.exportDestinationURL
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            appState.exportDestinationURL = url
        }
    }

    private func copy(_ text: String, key: String) {
        appState.copyToPasteboard(text)
        copiedKey = key
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedKey == key {
                copiedKey = nil
            }
        }
    }
}

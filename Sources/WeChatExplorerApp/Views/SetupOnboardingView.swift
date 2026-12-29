import SwiftUI
import UniformTypeIdentifiers
import WeChatExplorerCore

struct SetupOnboardingView: View {
    @Environment(AppState.self) private var appState
    @State private var isFileImporterPresented = false
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 26) {
            Spacer()

            VStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(DesignTokens.subtleFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(DesignTokens.hairline, lineWidth: 0.75)
                        )
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.primary.opacity(0.75))
                }
                .frame(width: 68, height: 68)

                Text("WeChat Explorer")
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.4)
            }

            if appState.accounts.isEmpty {
                VStack(spacing: 12) {
                    Text("未检测到微信数据")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Button("重新扫描") {
                        appState.bootstrap()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            } else {
                VStack(spacing: 18) {
                    if appState.accounts.count > 1 {
                        Picker(
                            "",
                            selection: Binding(
                                get: { appState.selectedAccountId ?? appState.accounts.first?.id ?? "" },
                                set: { appState.selectAccount($0) }
                            )
                        ) {
                            ForEach(appState.accounts) { account in
                                Text(account.displayIdentifier).tag(account.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                    } else if let account = appState.activeAccount {
                        Text(account.displayIdentifier)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(DesignTokens.subtleFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(DesignTokens.hairline, lineWidth: 0.5))
                    }

                    if appState.extractionPhase.isRunning {
                        VStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(appState.extractionPhase.statusMessage)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                            Button("取消") {
                                appState.cancelKeyExtraction()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 2)
                        }
                        .padding(.vertical, 8)
                    } else {
                        if case .failed(let message) = appState.extractionPhase {
                            Text(message)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 360)
                        }

                        VStack(spacing: 10) {
                            Button {
                                appState.startAutoKeyExtraction()
                            } label: {
                                Label("自动提取密钥", systemImage: "key")
                                    .frame(width: 196)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)

                            Button("导入 keys.json") {
                                isFileImporterPresented = true
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 28)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isDropTargeted ? DesignTokens.hoverFill : DesignTokens.subtleFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.accentColor.opacity(0.6) : DesignTokens.hairline,
                            style: StrokeStyle(lineWidth: isDropTargeted ? 1.2 : 0.6, dash: isDropTargeted ? [5, 4] : [])
                        )
                )
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    guard let provider = providers.first else { return false }
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        Task { @MainActor in
                            appState.importKeysJSON(from: url)
                        }
                    }
                    return true
                }
            }

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                appState.importKeysJSON(from: url)
            }
        }
    }
}

import AppKit
import SwiftUI

struct MenuBarView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("MCP · 127.0.0.1:\(appState.mcpPort)")
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)

        Divider()

        Button("打开窗口") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        if let publicEndpoint = appState.publicMCPEndpoint {
            Button("复制公网 MCP 地址") {
                appState.copyToPasteboard(publicEndpoint)
            }
        }

        Button("同步") {
            Task { await appState.syncSnapshot() }
        }
        .disabled(appState.isSyncing)

        Button("停止 MCP") {
            appState.stopMCPServer()
        }

        Divider()

        Button("退出") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

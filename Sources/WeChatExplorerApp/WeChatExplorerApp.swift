import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return !MainActor.assumeIsolated { AppState.shared.isMCPRunning }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppState.shared.stopMCPServer()
        }
    }
}

@main
struct WeChatExplorerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState.shared

    var body: some Scene {
        Window("WeChat Explorer", id: "main") {
            MainContentView()
                .environment(appState)
                .frame(minWidth: 880, minHeight: 580)
        }
        .defaultSize(width: 1120, height: 740)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    appState.openSettings(tab: .general)
                }
                .keyboardShortcut(",", modifiers: [.command])
                .disabled(!appState.hasKeys)
            }
            CommandGroup(after: .textEditing) {
                Button("查找消息") {
                    if appState.singleSelectedContact != nil {
                        appState.isMessageSearchVisible.toggle()
                    }
                }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(appState.singleSelectedContact == nil)
            }
            CommandMenu("会话") {
                Button("同步") {
                    Task { await appState.syncSnapshot() }
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!appState.hasKeys || appState.isSyncing)

                Button("导出") {
                    appState.presentExport(for: appState.selectedContacts)
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(appState.selectedContactIDs.isEmpty)
            }
        }

        MenuBarExtra(
            "WeChat Explorer",
            systemImage: "bubble.left.and.text.bubble.right",
            isInserted: Binding(
                get: { appState.isMCPRunning },
                set: { _ in }
            )
        ) {
            MenuBarView()
                .environment(appState)
        }
    }
}

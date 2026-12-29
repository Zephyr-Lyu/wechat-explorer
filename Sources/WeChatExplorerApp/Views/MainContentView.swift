import SwiftUI
import WeChatExplorerCore

struct MainContentView: View {
    @Environment(AppState.self) private var appState
    @State private var showDateFilterPopover = false

    var body: some View {
        @Bindable var state = appState

        Group {
            if appState.hasKeys {
                NavigationSplitView {
                    ContactSidebarView()
                        .navigationSplitViewColumnWidth(min: 256, ideal: 292, max: 356)
                } detail: {
                    detailPane
                        .toolbar {
                            detailToolbar
                        }
                }
            } else {
                SetupOnboardingView()
            }
        }
        .sheet(isPresented: $state.isExportSheetPresented) {
            ExportSheetView()
                .environment(appState)
        }
        .sheet(isPresented: $state.isSettingsPresented) {
            SettingsView()
                .environment(appState)
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { appState.errorMessage != nil },
                set: { if !$0 { appState.errorMessage = nil } }
            )
        ) {
            Button("确定", role: .cancel) {
                appState.errorMessage = nil
            }
        } message: {
            Text(appState.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if let contact = appState.singleSelectedContact {
            MessageTimelineView(contact: contact)
        } else if appState.selectedContactIDs.count > 1 {
            BatchSelectionView()
        } else {
            VStack(spacing: 10) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.tertiary)
                Text("选择会话")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                appState.openSettings(tab: .mcp)
            } label: {
                HStack(spacing: 5.5) {
                    Circle()
                        .fill(appState.isMCPRunning ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6.5, height: 6.5)
                    Text("MCP")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 6)
            }
            .help("MCP 设置")

            Button {
                appState.presentExport(for: appState.selectedContacts)
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .disabled(appState.selectedContactIDs.isEmpty)
            .help("导出 (⌘E)")

            if let contact = appState.singleSelectedContact {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        appState.isMessageSearchVisible.toggle()
                        if !appState.isMessageSearchVisible && !appState.messageSearchQuery.isEmpty {
                            appState.messageSearchQuery = ""
                            Task { await appState.loadMessages(for: contact, appendOlder: false) }
                        }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(
                            (appState.isMessageSearchVisible || !appState.messageSearchQuery.isEmpty)
                                ? Color.accentColor
                                : Color.primary
                        )
                }
                .help("查找 (⌘F)")

                Button {
                    showDateFilterPopover.toggle()
                } label: {
                    Image(systemName: appState.isDateFilterEnabled ? "calendar.badge.checkmark" : "calendar")
                        .foregroundStyle(appState.isDateFilterEnabled ? Color.accentColor : Color.primary)
                }
                .help("日期筛选")
                .popover(isPresented: $showDateFilterPopover, arrowEdge: .bottom) {
                    dateFilterPopover(for: contact)
                }
            }
        }

        ToolbarItem(placement: .principal) {
            if let contact = appState.singleSelectedContact {
                HStack(spacing: 8) {
                    ContactAvatar(
                        username: contact.username,
                        monogram: contact.monogram,
                        isGroup: contact.isGroup,
                        size: 22
                    )
                    Text(contact.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: 320)
            } else if appState.selectedContactIDs.count > 1 {
                Text("已选 \(appState.selectedContactIDs.count) 个会话")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 10)
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                appState.openSettings(tab: .general)
            } label: {
                Image(systemName: "gearshape")
            }
            .help("设置 (⌘,)")
        }
    }

    private func dateFilterPopover(for contact: Contact) -> some View {
        @Bindable var state = appState

        return VStack(alignment: .leading, spacing: 12) {
            DatePicker("起始", selection: $state.filterStartDate, displayedComponents: .date)
                .datePickerStyle(.field)
            DatePicker("结束", selection: $state.filterEndDate, displayedComponents: .date)
                .datePickerStyle(.field)
            HairlineDivider()
            HStack {
                if appState.isDateFilterEnabled {
                    Button("清除") {
                        appState.isDateFilterEnabled = false
                        showDateFilterPopover = false
                        Task { await appState.loadMessages(for: contact, appendOlder: false) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("应用") {
                    appState.isDateFilterEnabled = true
                    showDateFilterPopover = false
                    Task { await appState.loadMessages(for: contact, appendOlder: false) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 230)
    }
}

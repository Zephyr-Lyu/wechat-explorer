import SwiftUI
import WeChatExplorerCore

struct ContactSidebarView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState

        VStack(spacing: 0) {
            // Top recessed search + slim filter tabs (iMessage style)
            VStack(spacing: 9) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.tertiary)
                    TextField("搜索", text: $state.contactSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    if !appState.contactSearchQuery.isEmpty {
                        Button {
                            appState.contactSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(DesignTokens.subtleFill, in: Capsule())
                .overlay(Capsule().strokeBorder(DesignTokens.hairline, lineWidth: 0.5))

                HStack(spacing: 2) {
                    ForEach(ContactFilter.allCases, id: \.self) { filter in
                        let isSelected = appState.contactFilter == filter
                        Button {
                            appState.contactFilter = filter
                        } label: {
                            Text(filter.displayName)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? DesignTokens.activePillFill : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(DesignTokens.subtleFill, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Contact List
            if appState.isLoadingContacts && appState.contacts.isEmpty {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                Spacer()
            } else if appState.filteredContacts.isEmpty {
                Spacer()
                Text("无结果")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.tertiary)
                Spacer()
            } else {
                List(appState.filteredContacts, selection: $state.selectedContactIDs) { contact in
                    ContactRow(contact: contact)
                        .tag(contact.username)
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        .contextMenu {
                            Button("导出…") {
                                appState.presentExport(for: [contact])
                            }
                            Button("复制 ID") {
                                appState.copyToPasteboard(contact.username)
                            }
                        }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }

            HairlineDivider()

            footerBar
                .frame(height: 38)
                .padding(.horizontal, 12)
        }
    }

    @ViewBuilder
    private var footerBar: some View {
        if appState.selectedContactIDs.count > 1 {
            HStack(spacing: 8) {
                Text("已选 \(appState.selectedContactIDs.count) 项")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") {
                    appState.selectedContactIDs = []
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

                Button("导出") {
                    appState.presentExport(for: appState.selectedContacts)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        } else {
            HStack(spacing: 6) {
                Button {
                    appState.openSettings(tab: .general)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 11.5))
                        Text(appState.activeAccount?.displayIdentifier ?? "账号")
                            .font(.system(size: 11.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 160, alignment: .leading)
                .help("打开设置")

                Spacer()

                if appState.isExtractingImageKey {
                    ProgressView()
                        .controlSize(.mini)
                        .help(appState.imageKeyStatusMessage ?? "正在提取图片密钥")
                } else if let syncedAt = appState.syncStatus?.syncedAt, !appState.isSyncing {
                    Text(Self.syncTimeFormatter.string(from: syncedAt))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                if appState.isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 24, height: 24)
                } else {
                    IconActionButton(systemName: "arrow.clockwise", helpText: "同步 (⌘R)") {
                        Task { await appState.syncSnapshot() }
                    }
                }

                IconActionButton(systemName: "gearshape", helpText: "设置 (⌘,)") {
                    appState.openSettings(tab: .general)
                }
            }
        }
    }

    private static let syncTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()
}

private struct ContactRow: View {
    let contact: Contact

    var body: some View {
        HStack(spacing: 11) {
            ContactAvatar(
                username: contact.username,
                monogram: contact.monogram,
                isGroup: contact.isGroup,
                size: 36
            )

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(contact.displayName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let date = contact.lastTimestamp {
                        Text(Self.shortDate(date))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if !contact.summary.isEmpty {
                    Text(contact.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !contact.alias.isEmpty {
                    Text(contact.alias)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
    }

    private static func shortDate(_ date: Date) -> String {
        let cal = Calendar.current
        let df = DateFormatter()
        if cal.isDateInToday(date) {
            df.dateFormat = "HH:mm"
        } else if cal.isDate(date, equalTo: Date(), toGranularity: .year) {
            df.dateFormat = "M/d"
        } else {
            df.dateFormat = "yy/M/d"
        }
        return df.string(from: date)
    }
}

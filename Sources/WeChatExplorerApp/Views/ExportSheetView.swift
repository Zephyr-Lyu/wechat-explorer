import AppKit
import SwiftUI
import WeChatExplorerCore

struct ExportSheetView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    enum RangePreset: String, CaseIterable, Identifiable {
        case all = "全部"
        case last30 = "30 天"
        case thisYear = "今年"
        case custom = "自定义"
        var id: String { rawValue }
    }

    @State private var selectedFormats: Set<ExportFormat> = [.markdown]
    @State private var rangePreset: RangePreset = .all
    @State private var startDate: Date = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var endDate: Date = Date()
    @State private var includeAssets = true

    @State private var isExporting = false
    @State private var progress: ExportProgress?
    @State private var result: ExportResult?
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(titleText)
                .font(.system(size: 16, weight: .semibold))
                .tracking(-0.2)

            if let result {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.green)
                        Text("\(result.totalMessages) 条消息 · \(result.exportedAssets) 个附件")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    Text(result.outputURL.compactDisplayPath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DesignTokens.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DesignTokens.hairline, lineWidth: 0.5)
                )

                HStack {
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button("完成") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    // Formats
                    VStack(alignment: .leading, spacing: 8) {
                        Text("格式")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            ForEach(ExportFormat.allCases) { format in
                                formatPill(format)
                            }
                        }
                    }

                    // Range
                    VStack(alignment: .leading, spacing: 8) {
                        Text("时间")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 2) {
                            ForEach(RangePreset.allCases) { preset in
                                let active = rangePreset == preset
                                Button {
                                    withAnimation(.easeOut(duration: 0.14)) {
                                        rangePreset = preset
                                    }
                                } label: {
                                    Text(preset.rawValue)
                                        .font(.system(size: 12, weight: active ? .semibold : .regular))
                                        .foregroundStyle(active ? Color.primary : Color.secondary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(active ? DesignTokens.activePillFill : Color.clear)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2)
                        .background(DesignTokens.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        if rangePreset == .custom {
                            HStack(spacing: 12) {
                                DatePicker("", selection: $startDate, displayedComponents: .date)
                                    .labelsHidden()
                                Text("–")
                                    .foregroundStyle(.tertiary)
                                DatePicker("", selection: $endDate, displayedComponents: .date)
                                    .labelsHidden()
                                Spacer()
                            }
                            .padding(.top, 2)
                        }
                    }

                    HairlineDivider()

                    // Assets toggle
                    HStack {
                        Text("附带图片与文件")
                            .font(.system(size: 13))
                        Spacer()
                        Toggle("附带图片与文件", isOn: $includeAssets)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .controlSize(.small)
                    }

                    // Destination row
                    HStack(spacing: 10) {
                        Text("位置")
                            .font(.system(size: 13))
                        Spacer()
                        Text(appState.exportDestinationURL.compactDisplayPath)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 210, alignment: .trailing)
                        Button("更改…") {
                            chooseDestination()
                        }
                        .controlSize(.small)
                    }
                }

                if let progress, isExporting {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(
                            value: Double(progress.completedContacts),
                            total: Double(max(progress.totalContacts, 1))
                        )
                        Text("\(progress.currentContact) · \(progress.completedContacts)/\(progress.totalContacts)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let exportError {
                    Text(exportError)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }

                HStack {
                    Button("取消") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isExporting)

                    Spacer()

                    Button("导出") {
                        startExport()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isExporting || selectedFormats.isEmpty)
                }
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private var titleText: String {
        if appState.exportTargets.count == 1 {
            return "导出 · \(appState.exportTargets[0].displayName)"
        }
        return "批量导出 · \(appState.exportTargets.count) 个会话"
    }

    private func formatPill(_ format: ExportFormat) -> some View {
        let isSelected = selectedFormats.contains(format)
        let label: String = {
            switch format {
            case .markdown: return "Markdown"
            case .json: return "JSON"
            case .csv: return "CSV"
            }
        }()

        return Button {
            if isSelected {
                if selectedFormats.count > 1 {
                    selectedFormats.remove(format)
                }
            } else {
                selectedFormats.insert(format)
            }
        } label: {
            HStack(spacing: 5) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                }
                Text(label)
                    .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
            }
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? DesignTokens.activePillFill : DesignTokens.subtleFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? Color.primary.opacity(0.22) : DesignTokens.hairline, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.directoryURL = appState.exportDestinationURL

        if panel.runModal() == .OK, let url = panel.url {
            appState.exportDestinationURL = url
        }
    }

    private func startExport() {
        let cal = Calendar.current
        let now = Date()
        let start: Date?
        let end: Date?

        switch rangePreset {
        case .all:
            start = nil
            end = nil
        case .last30:
            start = cal.date(byAdding: .day, value: -30, to: now)
            end = now
        case .thisYear:
            start = cal.date(from: cal.dateComponents([.year], from: now))
            end = now
        case .custom:
            start = cal.startOfDay(for: startDate)
            end = cal.date(byAdding: DateComponents(day: 1, second: -1), to: cal.startOfDay(for: endDate))
        }

        let options = ExportOptions(
            formats: selectedFormats,
            startDate: start,
            endDate: end,
            includeAssets: includeAssets,
            destinationURL: appState.exportDestinationURL
        )

        isExporting = true
        exportError = nil
        Task {
            do {
                let exportResult = try await appState.runExport(options: options) { p in
                    await MainActor.run {
                        self.progress = p
                    }
                }
                self.result = exportResult
            } catch {
                self.exportError = error.localizedDescription
            }
            self.isExporting = false
        }
    }
}

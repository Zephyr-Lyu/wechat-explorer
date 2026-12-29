import AppKit
import SwiftUI
import WeChatExplorerCore

struct MessageTimelineView: View {
    @Environment(AppState.self) private var appState
    let contact: Contact
    @State private var fullscreenImage: NSImage?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        @Bindable var state = appState

        VStack(spacing: 0) {
            if appState.isMessageSearchVisible || appState.isDateFilterEnabled {
                filterStrip
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                HairlineDivider()
            }

            if appState.isLoadingMessages && appState.messages.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if appState.messages.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: appState.messageSearchQuery.isEmpty ? "tray" : "magnifyingglass")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(appState.messageSearchQuery.isEmpty ? "暂无消息" : "无匹配消息")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if appState.hasMoreMessages {
                            Button {
                                Task { await appState.loadMessages(for: contact, appendOlder: true) }
                            } label: {
                                if appState.isLoadingMessages {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .frame(width: 56)
                                } else {
                                    Text("加载更早")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(DesignTokens.subtleFill, in: Capsule())
                            .disabled(appState.isLoadingMessages)
                            .padding(.bottom, 10)
                        }

                        let chunks = Self.buildTimeChunks(appState.messages)
                        ForEach(chunks) { chunk in
                            Text(Self.formatChunkHeader(chunk.timestamp))
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.top, 16)
                                .padding(.bottom, 10)

                            ForEach(Array(chunk.messages.enumerated()), id: \.element.id) { index, msg in
                                let prev = index > 0 ? chunk.messages[index - 1] : nil
                                let showSenderLabel = contact.isGroup && !msg.isFromSelf && msg.kind != .system && prev?.senderId != msg.senderId
                                let topGap: CGFloat = (prev != nil && prev?.senderId == msg.senderId && prev?.isFromSelf == msg.isFromSelf) ? 3 : 10

                                iMessageBubbleRow(
                                    message: msg,
                                    showSenderName: showSenderLabel,
                                    onOpenImage: { nsImage in fullscreenImage = nsImage }
                                )
                                .padding(.top, index == 0 ? 0 : topGap)
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 20)
                    .frame(maxWidth: DesignTokens.readingMaxWidth)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: contact.username) {
            appState.resetTimelineFilters()
            await appState.loadMessages(for: contact, appendOlder: false)
        }
        .onChange(of: appState.isMessageSearchVisible) { _, visible in
            if visible {
                isSearchFocused = true
            }
        }
        .sheet(isPresented: Binding(
            get: { fullscreenImage != nil },
            set: { if !$0 { fullscreenImage = nil } }
        )) {
            if let img = fullscreenImage {
                ZStack(alignment: .topTrailing) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 900, maxHeight: 700)
                        .padding(24)

                    Button {
                        fullscreenImage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .padding(14)
                }
            }
        }
    }

    private var filterStrip: some View {
        @Bindable var state = appState

        return HStack(spacing: 8) {
            if appState.isMessageSearchVisible {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                    TextField("查找消息…", text: $state.messageSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .focused($isSearchFocused)
                        .onChange(of: appState.messageSearchQuery) { _, _ in
                            appState.scheduleMessageReload(for: contact)
                        }
                        .onExitCommand {
                            withAnimation(.easeOut(duration: 0.14)) {
                                appState.isMessageSearchVisible = false
                                if !appState.messageSearchQuery.isEmpty {
                                    appState.messageSearchQuery = ""
                                    Task { await appState.loadMessages(for: contact, appendOlder: false) }
                                }
                            }
                        }
                    if !appState.messageSearchQuery.isEmpty {
                        Button {
                            appState.messageSearchQuery = ""
                            Task { await appState.loadMessages(for: contact, appendOlder: false) }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(DesignTokens.hairline, lineWidth: 0.6))
            }

            if appState.isDateFilterEnabled {
                HStack(spacing: 5) {
                    Image(systemName: "calendar")
                        .font(.system(size: 10.5))
                    Text("\(Self.shortDay(appState.filterStartDate)) – \(Self.shortDay(appState.filterEndDate))")
                        .font(.system(size: 11).monospacedDigit())
                    Button {
                        appState.isDateFilterEnabled = false
                        Task { await appState.loadMessages(for: contact, appendOlder: false) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(DesignTokens.hairline, lineWidth: 0.6))
            }
        }
    }

    // MARK: - Time Chunking (iMessage centered timestamps)

    struct TimeChunk: Identifiable {
        let id: String
        let timestamp: Date
        let messages: [ChatMessage]
    }

    private static let shortDayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy/M/d"
        return df
    }()

    private static func shortDay(_ date: Date) -> String {
        shortDayFormatter.string(from: date)
    }

    private static func formatChunkHeader(_ date: Date) -> String {
        let cal = Calendar.current
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(date) {
            df.dateFormat = "今天 HH:mm"
        } else if cal.isDateInYesterday(date) {
            df.dateFormat = "昨天 HH:mm"
        } else if cal.isDate(date, equalTo: Date(), toGranularity: .year) {
            df.dateFormat = "M月d日 E HH:mm"
        } else {
            df.dateFormat = "yyyy年M月d日 HH:mm"
        }
        return df.string(from: date)
    }

    private static func buildTimeChunks(_ items: [ChatMessage]) -> [TimeChunk] {
        var chunks: [TimeChunk] = []
        var current: [ChatMessage] = []
        let cal = Calendar.current

        for msg in items {
            if let last = current.last {
                let sameDay = cal.isDate(last.timestamp, inSameDayAs: msg.timestamp)
                let gap = msg.timestamp.timeIntervalSince(last.timestamp)
                if !sameDay || gap > 300 {
                    chunks.append(TimeChunk(id: current[0].id, timestamp: current[0].timestamp, messages: current))
                    current = [msg]
                    continue
                }
            }
            current.append(msg)
        }
        if let first = current.first {
            chunks.append(TimeChunk(id: first.id, timestamp: first.timestamp, messages: current))
        }
        return chunks
    }
}

private struct iMessageBubbleRow: View {
    @Environment(AppState.self) private var appState
    let message: ChatMessage
    let showSenderName: Bool
    let onOpenImage: (NSImage) -> Void

    @State private var isHovering = false
    @State private var didCopy = false
    @State private var thumbnail: NSImage?
    @State private var didAttemptDecode = false

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    var body: some View {
        if message.kind == .system {
            Text(message.text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
        } else {
            HStack(alignment: .bottom, spacing: 8) {
                if message.isFromSelf {
                    Spacer(minLength: 80)
                    if isHovering {
                        hoverActions
                    }
                    bubbleStack(alignment: .trailing)
                } else {
                    bubbleStack(alignment: .leading)
                    if isHovering {
                        hoverActions
                    }
                    Spacer(minLength: 80)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
        }
    }

    private var hoverActions: some View {
        HStack(spacing: 4) {
            Text(Self.timeFormatter.string(from: message.timestamp))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
            Button {
                appState.copyToPasteboard(message.displayText)
                didCopy = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    didCopy = false
                }
            } label: {
                Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10.5))
                    .foregroundStyle(didCopy ? Color.green : Color.secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("复制")
        }
        .padding(.bottom, 4)
    }

    private func bubbleStack(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 3) {
            if showSenderName {
                Text(message.senderName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 12)
            }
            messageContent
        }
    }

    @ViewBuilder
    private var messageContent: some View {
        switch message.kind {
        case .text:
            Text(message.text)
                .font(.system(size: 13.5))
                .lineSpacing(2.5)
                .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                .textSelection(.enabled)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                )

        case .quoted:
            VStack(alignment: message.isFromSelf ? .trailing : .leading, spacing: 3) {
                if let quoted = message.quoted {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: 2)
                        VStack(alignment: .leading, spacing: 1) {
                            if !quoted.senderName.isEmpty {
                                Text(quoted.senderName)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Text(quoted.content)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(DesignTokens.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                Text(message.text)
                    .font(.system(size: 13.5))
                    .lineSpacing(2.5)
                    .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                    )
            }

        case .image:
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 280, maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(DesignTokens.hairline, lineWidth: 0.5)
                        )
                        .onTapGesture {
                            Task {
                                if let full = await appState.decodeImage(for: message, thumbnail: false),
                                   let nsImage = NSImage(data: full.data) {
                                    onOpenImage(nsImage)
                                } else {
                                    onOpenImage(thumbnail)
                                }
                            }
                        }
                } else if (message.image?.localPath != nil || message.image?.thumbnailPath != nil) && !appState.hasImageAESKey {
                    Button {
                        appState.openSettings(tab: .general)
                    } label: {
                        HStack(spacing: 7) {
                            if appState.isExtractingImageKey {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "lock.open")
                                    .font(.system(size: 12))
                            }
                            Text(appState.isExtractingImageKey ? "提取中…" : "图片 · 提取密钥")
                                .font(.system(size: 12.5))
                        }
                        .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    Label("图片", systemImage: "photo")
                        .font(.system(size: 12.5))
                        .foregroundStyle(message.isFromSelf ? Color.white.opacity(0.9) : Color.secondary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                        )
                }
            }
            .task(id: "\(message.id)-\(appState.hasImageAESKey)") {
                if thumbnail != nil { return }
                guard message.image?.localPath != nil || message.image?.thumbnailPath != nil else { return }
                didAttemptDecode = true
                if let decoded = await appState.decodeImage(for: message, thumbnail: true),
                   let nsImg = NSImage(data: decoded.data) {
                    thumbnail = nsImg
                }
            }

        case .file:
            Button {
                if let path = message.file?.localPath {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.file?.filename ?? message.text)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                            .lineLimit(2)
                        if let bytes = message.file?.sizeBytes, bytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(message.isFromSelf ? Color.white.opacity(0.75) : Color.secondary)
                        }
                    }
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(message.isFromSelf ? Color.white.opacity(0.22) : Color.primary.opacity(0.08))
                        Image(systemName: "doc.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(message.isFromSelf ? Color.white : Color.secondary)
                    }
                    .frame(width: 32, height: 38)
                    if message.file?.localPath != nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(message.isFromSelf ? Color.white.opacity(0.7) : Color.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                )
            }
            .buttonStyle(.plain)
            .help(message.file?.localPath != nil ? "在 Finder 中显示" : "未在本地缓存")

        case .link:
            if let link = message.link {
                Link(destination: URL(string: link.url) ?? URL(string: "https://apple.com")!) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(link.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                            .lineLimit(2)
                        if !link.description.isEmpty {
                            Text(link.description)
                                .font(.system(size: 11.5))
                                .foregroundStyle(message.isFromSelf ? Color.white.opacity(0.8) : Color.secondary)
                                .lineLimit(2)
                        }
                        if let host = URL(string: link.url)?.host, !host.isEmpty {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text(host)
                                    .font(.system(size: 11))
                            }
                            .foregroundStyle(message.isFromSelf ? Color.white.opacity(0.75) : Color.secondary)
                            .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .frame(maxWidth: 340, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Text(message.displayText)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

        case .voice:
            VStack(alignment: message.isFromSelf ? .trailing : .leading, spacing: 4) {
                Label(
                    message.voiceDurationSeconds.map { "\(Int($0.rounded()))″" } ?? "语音",
                    systemImage: "waveform"
                )
                .font(.system(size: 12.5).monospacedDigit())
                .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                )

                if let transcript = message.voiceTranscript, !transcript.isEmpty {
                    Text(transcript)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .textSelection(.enabled)
                }
            }

        case .video:
            Label("视频", systemImage: "play.rectangle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                )

        case .emoji:
            Label("表情", systemImage: "face.smiling")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(DesignTokens.subtleFill, in: Capsule())

        case .forwarded, .system, .unknown:
            Text(message.displayText)
                .font(.system(size: 13))
                .foregroundStyle(message.isFromSelf ? Color.white : Color.primary)
                .textSelection(.enabled)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(message.isFromSelf ? DesignTokens.outgoingBubble : DesignTokens.incomingBubble)
                )
        }
    }
}

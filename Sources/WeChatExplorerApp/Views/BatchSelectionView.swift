import SwiftUI

struct BatchSelectionView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(spacing: 22) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(appState.selectedContacts.prefix(10).enumerated()), id: \.element.id) { index, contact in
                    if index > 0 {
                        HairlineDivider()
                    }
                    HStack(spacing: 10) {
                        ContactAvatar(
                            username: contact.username,
                            monogram: contact.monogram,
                            isGroup: contact.isGroup,
                            size: 26
                        )
                        Text(contact.displayName)
                            .font(.system(size: 13))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                if appState.selectedContacts.count > 10 {
                    HairlineDivider()
                    Text("+\(appState.selectedContacts.count - 10)")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 7)
                }
            }
            .frame(width: 300)
            .background(DesignTokens.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DesignTokens.hairline, lineWidth: 0.5)
            )

            HStack(spacing: 12) {
                Button("取消") {
                    appState.selectedContactIDs = []
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button("导出 \(appState.selectedContacts.count) 个会话") {
                    appState.presentExport(for: appState.selectedContacts)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

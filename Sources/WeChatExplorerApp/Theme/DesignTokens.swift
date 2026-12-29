import SwiftUI

enum DesignTokens {
    static let hairline = Color.primary.opacity(0.08)
    static let subtleFill = Color.primary.opacity(0.045)
    static let hoverFill = Color.primary.opacity(0.07)
    static let activePillFill = Color.primary.opacity(0.11)
    static let incomingBubble = Color.primary.opacity(0.095)
    static let outgoingBubble = Color.accentColor
    static let readingMaxWidth: CGFloat = 820

    private static let avatarPalette: [Color] = [
        Color(red: 0.42, green: 0.47, blue: 0.56), // muted slate blue
        Color(red: 0.46, green: 0.50, blue: 0.47), // sage gray
        Color(red: 0.54, green: 0.48, blue: 0.45), // warm taupe
        Color(red: 0.48, green: 0.45, blue: 0.58), // dusty lavender
        Color(red: 0.52, green: 0.46, blue: 0.50), // muted mauve
        Color(red: 0.42, green: 0.49, blue: 0.52)  // cool teal gray
    ]

    static func avatarTint(for key: String) -> Color {
        var hash: UInt64 = 5381
        for byte in key.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let idx = Int(hash % UInt64(avatarPalette.count))
        return avatarPalette[idx]
    }
}

struct HairlineDivider: View {
    var body: some View {
        Rectangle()
            .fill(DesignTokens.hairline)
            .frame(height: 0.5)
    }
}

/// Soft iMessage-style circular avatar with subtle top-to-bottom muted gradient.
struct ContactAvatar: View {
    let username: String
    let monogram: String
    let isGroup: Bool
    var size: CGFloat = 36

    var body: some View {
        let tint = DesignTokens.avatarTint(for: username)
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [tint.opacity(0.65), tint.opacity(0.38)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            if isGroup {
                Image(systemName: "person.2.fill")
                    .font(.system(size: size * 0.36, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
            } else {
                Text(monogram)
                    .font(.system(size: size * 0.40, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.95))
            }
        }
        .frame(width: size, height: size)
    }
}

struct IconActionButton: View {
    let systemName: String
    var helpText: String = ""
    var isActive: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovering ? DesignTokens.hoverFill : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
    }
}

extension URL {
    var compactDisplayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            let tail = path.dropFirst(home.count)
            return tail.isEmpty ? "~" : "~\(tail)"
        }
        return path
    }
}

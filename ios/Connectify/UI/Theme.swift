import ConnectifyCore
import SwiftUI

enum Theme {
    /// The colours a person can pick for their name and their initials.
    static let palette = ["#2f80ed", "#27ae60", "#eb5757", "#f2994a", "#9b51e0", "#00a8a8", "#d6336c", "#5c6bc0"]

    static func color(hex: String?) -> Color? {
        guard let hex, hex.hasPrefix("#"), hex.count == 7, let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    /// The chosen colour, or one that is always the same for the same person.
    static func color(for user: User) -> Color {
        color(hex: user.accentColor) ?? color(seed: user.id)
    }

    static func color(seed: String) -> Color {
        let sum = seed.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return color(hex: palette[sum % palette.count]) ?? .accentColor
    }

    /// The logo's two colours. The magenta always carries white on top.
    static let brand = Color(red: 0xA3 / 255, green: 0x15 / 255, blue: 0x8F / 255)
    static let pink = Color(red: 0xF8 / 255, green: 0xB8 / 255, blue: 0xEC / 255)
    /// Behind something of mine that is chosen: a reaction, a member picked for a group.
    static let pinkSurface = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.36, green: 0.12, blue: 0.32, alpha: 1) : UIColor(red: 0.98, green: 0.84, blue: 0.95, alpha: 1) })

    static let outgoingBubble = Color("BubbleOutgoing")
    static let incomingBubble = Color("BubbleIncoming")
    static let chatBackground = Color("ChatBackground")
}

extension View {
    /// A short notice that goes away by itself.
    func notice(_ text: Binding<String?>) -> some View {
        overlay(alignment: .top) {
            if let message = text.wrappedValue {
                Text(message)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .floating(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.top, 8)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: message) {
                        try? await Task.sleep(for: .seconds(4))
                        withAnimation { text.wrappedValue = nil }
                    }
                    .onTapGesture { withAnimation { text.wrappedValue = nil } }
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        .animation(.spring(duration: 0.3), value: text.wrappedValue)
    }
}

/// A button that runs something asynchronous and shows that it is busy meanwhile.
struct BusyButton<Label: View>: View {
    var role: ButtonRole?
    let action: () async -> Void
    @ViewBuilder let label: () -> Label
    @State private var busy = false

    var body: some View {
        Button(role: role) {
            guard !busy else { return }
            busy = true
            Task {
                await action()
                busy = false
            }
        } label: {
            ZStack {
                label().opacity(busy ? 0 : 1)
                if busy { ProgressView() }
            }
        }
        .disabled(busy)
    }
}

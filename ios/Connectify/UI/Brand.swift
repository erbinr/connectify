import SwiftUI

/// The logo as a drawing: two bubbles that meet, and what they share lets the background through.
/// `apart` goes from 0 (met) to 1 (each on its side), so they can come together on screen.
struct BrandMark: View, Animatable {
    var apart: CGFloat = 0
    var mine: Color = .white
    var theirs: Color = Theme.pink

    nonisolated var animatableData: CGFloat {
        get { apart }
        set { apart = newValue }
    }

    var body: some View {
        Canvas { context, size in
            // The drawing lives in a 274 × 285 box, the logo's own proportions.
            let scale = min(size.width / 274, size.height / 285)
            let fit = CGAffineTransform(translationX: (size.width - 274 * scale) / 2, y: (size.height - 285 * scale) / 2).scaledBy(x: scale, y: scale)
            let first = Self.first.applying(CGAffineTransform(translationX: -170 * apart, y: -40 * apart).concatenating(fit))
            let second = Self.second.applying(CGAffineTransform(translationX: 170 * apart, y: 40 * apart).concatenating(fit))
            context.fill(first.subtracting(second), with: .color(mine))
            context.fill(second.subtracting(first), with: .color(theirs))
        }
        .aspectRatio(274 / 285, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private static let first = bubble(CGRect(x: 0, y: 0, width: 188, height: 150), tail: [CGPoint(x: 24, y: 130), CGPoint(x: 11, y: 192), CGPoint(x: 80, y: 146)])
    private static let second = bubble(CGRect(x: 86, y: 94, width: 188, height: 150), tail: [CGPoint(x: 250, y: 224), CGPoint(x: 263, y: 285), CGPoint(x: 194, y: 240)])

    private static func bubble(_ body: CGRect, tail: [CGPoint]) -> Path {
        var point = Path()
        point.addLines(tail)
        point.closeSubpath()
        return Path(roundedRect: body, cornerRadius: 54).union(point)
    }
}

/// Three dots that breathe while somebody writes.
struct TypingDots: View {
    var color: Color = .secondary
    var size: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: size * 0.6) {
                ForEach(0..<3, id: \.self) { index in
                    let wave = still ? 0.5 : (sin(time * 6 - Double(index) * 0.9) + 1) / 2
                    Circle().fill(color)
                        .frame(width: size, height: size)
                        .opacity(0.35 + 0.65 * wave)
                        .offset(y: -size * 0.35 * wave)
                }
            }
        }
        .accessibilityLabel("Escribiendo")
    }
}

/// Gives under the finger and comes back.
struct PressStyle: ButtonStyle {
    var scale: CGFloat = 0.95

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

extension View {
    /// Controls that float over the content: glass where the system has it, blur before that.
    @ViewBuilder func floating(in shape: some Shape) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }
}

import SwiftUI
import UIKit

extension View {
    /// A short notice that goes away by itself. It lives in a window of its own, above the sheets:
    /// most of what can go wrong happens inside one.
    func notice(_ text: Binding<String?>) -> some View {
        background(NoticeAnchor(text: text.wrappedValue) { text.wrappedValue = nil })
    }
}

@MainActor
@Observable
private final class NoticeState {
    var text: String?
}

/// Finds the scene and keeps the window. Touches go through it to the app below.
private struct NoticeAnchor: UIViewRepresentable {
    let text: String?
    let clear: () -> Void

    @MainActor
    final class Coordinator {
        let state = NoticeState()
        var window: UIWindow?
        var timer: Task<Void, Never>?
        var shown: String?

        func show(_ text: String?, near view: UIView, clear: @escaping () -> Void) {
            guard text != shown else { return }
            shown = text
            timer?.cancel()
            if let text {
                if window == nil, let scene = view.window?.windowScene ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                    let host = UIHostingController(rootView: NoticeOverlay(state: state))
                    host.view.backgroundColor = .clear
                    let made = UIWindow(windowScene: scene)
                    made.windowLevel = .alert + 1
                    made.isUserInteractionEnabled = false
                    made.rootViewController = host
                    window = made
                }
                window?.isHidden = false
                UIAccessibility.post(notification: .announcement, argument: text)
                timer = Task {
                    // One turn later, so that the window is up and the notice slides in.
                    await Task.yield()
                    state.text = text
                    try? await Task.sleep(for: .seconds(4))
                    if !Task.isCancelled { clear() }
                }
            } else {
                state.text = nil
                timer = Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    if !Task.isCancelled { window?.isHidden = true }
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.show(text, near: view, clear: clear) }
}

private struct NoticeOverlay: View {
    let state: NoticeState

    var body: some View {
        VStack {
            if let text = state.text {
                Text(text)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .floating(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.top, 8)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.spring(duration: 0.3), value: state.text)
    }
}

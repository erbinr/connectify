import SwiftUI
import UIKit

/// Keeps what is being read in its place while older messages come in above it.
///
/// SwiftUI keeps the distance to the top, so a page inserted above pushes the text down and the
/// person ends up somewhere else. This moves the scroll by exactly what the content grew, in the
/// same pass, so nothing is seen to move. The finger or the momentum go on as they were.
@MainActor
final class ScrollKeeper {
    fileprivate weak var scroll: UIScrollView?
    private var observation: NSKeyValueObservation?
    private var holding = false

    /// Call right before the older messages are added.
    func hold() {
        guard let scroll else { return }
        // At the end the list already stays there by itself.
        let toEnd = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.maxY
        guard toEnd > 40 else { return }
        holding = true
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            holding = false
        }
    }

    fileprivate func attach(_ found: UIScrollView) {
        guard scroll !== found else { return }
        scroll = found
        observation = found.observe(\.contentSize, options: [.old, .new]) { [weak self] scroll, change in
            guard let old = change.oldValue, let new = change.newValue, old.height != new.height else { return }
            MainActor.assumeIsolated {
                guard let self, self.holding else { return }
                scroll.contentOffset.y += new.height - old.height
            }
        }
    }
}

/// Goes inside the scrolling content, only to find the scroll view it is in.
struct ScrollFinder: UIViewRepresentable {
    let keeper: ScrollKeeper

    func makeUIView(context: Context) -> Probe { Probe(keeper: keeper) }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        let keeper: ScrollKeeper

        init(keeper: ScrollKeeper) {
            self.keeper = keeper
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            var view = superview
            while let current = view, !(current is UIScrollView) { view = current.superview }
            if window != nil, let found = view as? UIScrollView { keeper.attach(found) }
        }
    }
}

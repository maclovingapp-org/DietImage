import AppKit
import SwiftUI

/// Which horizontal edges of a scrolling table have more content beyond them.
struct HorizontalOverflow: Equatable {
    var leading = false
    var trailing = false
}

enum OverflowMetrics {
    /// The soft edge where a table continues beyond its viewport.
    static let fadeWidth: CGFloat = 20
    /// Offsets closer than this to an edge count as being at that edge.
    static let tolerance: CGFloat = 1
}

extension View {
    /// Shows a short fade at each horizontal edge of the table in this view while
    /// more columns lie beyond it. The fade is tied to the table's real scroll
    /// offset, ignores the pointer and stays out of the accessibility order.
    func horizontalOverflowFades(background: Color) -> some View {
        modifier(HorizontalOverflowFades(background: background))
    }
}

private struct HorizontalOverflowFades: ViewModifier {
    let background: Color
    @State private var overflow = HorizontalOverflow()
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content
            .background(ScrollOffsetObserver(overflow: $overflow))
            .overlay {
                GeometryReader { proxy in
                    // Narrow viewports get a narrower fade so most of the table stays readable.
                    let width = min(OverflowMetrics.fadeWidth, proxy.size.width * 0.08)
                    // The observer reports physical left/right; map them to logical edges.
                    let showsLeft = layoutDirection == .leftToRight ? overflow.leading : overflow.trailing
                    let showsRight = layoutDirection == .leftToRight ? overflow.trailing : overflow.leading
                    HStack(spacing: 0) {
                        fade(towards: .leading, width: width).opacity(showsLeft ? 1 : 0)
                        Spacer(minLength: 0)
                        fade(towards: .trailing, width: width).opacity(showsRight ? 1 : 0)
                    }
                    .environment(\.layoutDirection, .leftToRight)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }

    private func fade(towards edge: HorizontalEdge, width: CGFloat) -> some View {
        LinearGradient(colors: [background.opacity(0), background],
                       startPoint: edge == .leading ? .trailing : .leading,
                       endPoint: edge == .leading ? .leading : .trailing)
            .frame(width: width)
    }
}

/// Finds the scroll view of the table it sits behind and reports which edges
/// have hidden content: `offset > tolerance` on the left and
/// `offset < maximumOffset - tolerance` on the right, with
/// `maximumOffset = max(0, contentWidth - viewportWidth)` and the offset clamped
/// for elastic overscroll.
private struct ScrollOffsetObserver: NSViewRepresentable {
    @Binding var overflow: HorizontalOverflow

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = { newValue in
            if overflow != newValue { overflow = newValue }
        }
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.onChange = { newValue in
            if overflow != newValue { overflow = newValue }
        }
        view.attachIfNeeded()
    }

    final class ProbeView: NSView {
        var onChange: ((HorizontalOverflow) -> Void)?
        private weak var scrollView: NSScrollView?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
        }

        override func layout() {
            super.layout()
            attachIfNeeded()
            report()
        }

        func attachIfNeeded() {
            guard scrollView == nil, let window else { return }
            // The table's scroll view is a sibling in AppKit's hierarchy: pick the
            // one that covers this probe's frame.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scrollView == nil, let root = window.contentView else { return }
                let frame = self.convert(self.bounds, to: nil)
                let candidate = Self.scrollViews(in: root).first { view in
                    view.documentView is NSTableView && view.convert(view.bounds, to: nil).intersects(frame.insetBy(dx: 4, dy: 4))
                }
                guard let candidate else { return }
                self.observe(candidate)
            }
        }

        private static func scrollViews(in view: NSView) -> [NSScrollView] {
            var found: [NSScrollView] = []
            for child in view.subviews {
                if let scroll = child as? NSScrollView { found.append(scroll) }
                found += scrollViews(in: child)
            }
            return found
        }

        private func observe(_ scroll: NSScrollView) {
            scrollView = scroll
            scroll.contentView.postsBoundsChangedNotifications = true
            scroll.documentView?.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView,
                                                queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.report() } })
            if let document = scroll.documentView {
                observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: document,
                                                    queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.report() } })
            }
            report()
        }

        private func report() {
            guard let scroll = scrollView, let document = scroll.documentView else { return }
            let viewport = scroll.contentView.bounds.width
            let maximum = max(0, document.frame.width - viewport)
            let offset = min(max(0, scroll.contentView.bounds.origin.x), maximum)
            onChange?(HorizontalOverflow(leading: offset > OverflowMetrics.tolerance,
                                         trailing: offset < maximum - OverflowMetrics.tolerance))
        }

        isolated deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

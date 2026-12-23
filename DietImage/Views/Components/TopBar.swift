import AppKit
import SwiftUI

/// Sizes of the window's frame, shared by the sidebar, the card and the bar.
enum Metrics {
    static let barControlHeight: CGFloat = 36
    /// The translucent margin around the container card.
    static let containerMargin: CGFloat = 12
    static let containerRadius: CGFloat = 12
    static let sidebarWidth: CGFloat = 228
    /// Sidebar content starts below the window's traffic lights.
    static let trafficLightsInset: CGFloat = 46
    static let sidebarRowHeight: CGFloat = 28
    /// Label height inside a `.glassProminent` capsule that makes the capsule
    /// `barControlHeight` tall (the style adds its own vertical padding).
    static let prominentLabelHeight: CGFloat = 27
    /// The inspector: a flat panel inside the card, inset like the bar's controls.
    static let panelRadius: CGFloat = 18
    static let panelInset: CGFloat = 14
    /// Space between the queue and the inspector panel; it holds the resize handle.
    static let panelGap: CGFloat = 10
    /// The inspector's content needs 380 pt: the comparison picker's four
    /// segments take 347 pt, plus 16 pt padding on each side.
    static let inspectorWidth: ClosedRange<CGFloat> = 380...520
    static let inspectorDefaultWidth: CGFloat = 380
    /// The narrowest queue beside the inspector. Narrower than its columns: the
    /// table then scrolls sideways, with edge fades, so the inspector never covers it.
    static let queueMinWidth: CGFloat = 440
    /// The card's minimum width: the queue, or the queue beside the default inspector.
    static func cardMinWidth(showsInspector: Bool) -> CGFloat {
        showsInspector ? queueMinWidth + panelGap + inspectorDefaultWidth + panelInset : 740
    }
}

/// The translucent material behind the whole window: the sidebar and the margins
/// around the container are this one surface.
struct WindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Lets a window's content run under a transparent title bar, keeping the real
/// traffic lights and window behavior. Used by Settings, whose scene can't take
/// `.windowStyle(.hiddenTitleBar)`.
struct TransparentTitleBar: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowHook() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class WindowHook: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
        }
    }
}

/// The bar across the top of the container card. The system toolbar can only
/// sit against the window's top edge, so the bar is drawn here, with real Liquid
/// Glass controls.
struct TopBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) { content }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
    }
}

/// A Liquid Glass capsule that holds one or more bar buttons.
struct BarGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 3)
            .frame(height: Metrics.barControlHeight)
            .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// A button inside a `BarGroup`: the label color on the glass, a soft wash on hover.
struct BarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .padding(.horizontal, 8)
            .frame(minWidth: 32, minHeight: Metrics.barControlHeight - 6)
            .foregroundStyle(.primary)
            .opacity(isEnabled ? 1 : 0.35)
            .background(isEnabled && (configuration.isPressed || isHovered) ? Theme.hoverFill : .clear,
                        in: Capsule())
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
    }
}

/// An icon-only bar button.
struct BarIconButton: View {
    var title: String
    var symbol: String
    var help: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .accessibilityLabel(title)
        }
        .buttonStyle(BarButtonStyle())
        .help(help)
    }
}

/// A bar button that opens a menu: an icon, an optional title and a small chevron.
struct BarMenu<Items: View>: View {
    var title: String
    var symbol: String
    var help: String
    var showsTitle = true
    @ViewBuilder var items: Items

    var body: some View {
        Menu {
            items
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                if showsTitle { Text(title).lineLimit(1) }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(title)
        }
        .menuStyle(.button)
        .buttonStyle(BarButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }
}

/// The search field: a glass capsule with a magnifier, plain text and a clear button.
struct BarSearchField: View {
    @Binding var text: String
    var prompt: String
    var focus: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.body)
                .focused(focus)
                .accessibilityIdentifier("toolbar.search")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Metrics.barControlHeight)
        .frame(minWidth: 170, idealWidth: 260, maxWidth: 300)
        .glassEffect(.regular, in: .capsule)
    }
}

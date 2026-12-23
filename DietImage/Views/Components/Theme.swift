import AppKit
import DietImageKit
import SwiftUI

/// Diet Image uses the Mac's own colors: the user's accent color and the
/// system's status colors, so it follows the user's appearance and accent
/// settings. State is never conveyed by color alone.
enum Theme {
    static let accent = Color.accentColor
    /// Positive byte savings and finished work.
    static let success = Color(nsColor: .systemGreen)
    /// Warnings, lossy mode and destructive-risk explanations.
    static let warning = Color(nsColor: .systemOrange)
    /// Real failures and irreversible actions only.
    static let failure = Color(nsColor: .systemRed)
    /// Neutral canvas behind image previews.
    static let neutralCanvas = Color(nsColor: .windowBackgroundColor)
    /// The wash behind a hovered or pressed row or bar button. One value, so hover
    /// looks the same in the sidebar and the top bar, in light and dark.
    static let hoverFill = Color(nsColor: .quaternaryLabelColor)
    /// A side panel inside the card: flat, because glass would cast a shadow onto it.
    static let panelFill = Color(nsColor: .quaternaryLabelColor).opacity(0.6)

    static func color(for kind: StateKind) -> Color {
        switch kind {
        case .completed: success
        case .alreadyOptimal: accent
        case .warning, .skipped: warning
        case .failed: failure
        case .cancelled, .waiting: .secondary
        case .analyzing, .optimizing, .writing: accent
        }
    }
}

/// A status or savings color that turns into the label color on an emphasized
/// selection (white text on the accent), so it stays legible on a selected row.
struct StatusStyle: ShapeStyle {
    let color: Color

    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        environment.backgroundProminence == .increased ? AnyShapeStyle(HierarchicalShapeStyle.primary) : AnyShapeStyle(color)
    }
}

extension ShapeStyle where Self == StatusStyle {
    static func status(_ color: Color) -> StatusStyle { StatusStyle(color: color) }
}

extension View {
    /// Liquid Glass capsule that falls back to a solid material when the user
    /// enabled Reduce Transparency.
    /// Used only for small floating chips (status capsule, toast, zoom controls),
    /// never for content.
    func studioGlass(in shape: some Shape = Capsule()) -> some View {
        modifier(StudioGlassModifier(shape: AnyShape(shape)))
    }
}

private struct StudioGlassModifier: ViewModifier {
    let shape: AnyShape
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(shape.stroke(Color.primary.opacity(0.15), lineWidth: 1))
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

/// Motion that respects Reduce Motion.
struct StudioMotion {
    static func spring(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.86)
    }
}

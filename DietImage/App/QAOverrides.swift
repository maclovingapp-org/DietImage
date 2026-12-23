import AppKit
import SwiftUI

#if DEBUG
/// Debug-only visual QA hooks so accessibility display modes can be inspected
/// inside Diet Image without changing the Mac's system-wide settings.
///   -DietImageQAReduceTransparency YES
///   -DietImageQAReduceMotion YES
///   -DietImageQAIncreaseContrast YES     (also applies the high-contrast NSAppearance)
///   -DietImageQADark YES                  (with IncreaseContrast: high-contrast dark)
struct QAOverrides: ViewModifier {
    private let defaults = UserDefaults.standard

    func body(content: Content) -> some View {
        content
            .environment(\._accessibilityReduceTransparency,
                         defaults.bool(forKey: "DietImageQAReduceTransparency") ? true : NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
            .environment(\._accessibilityReduceMotion,
                         defaults.bool(forKey: "DietImageQAReduceMotion") ? true : NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            .environment(\._colorSchemeContrast,
                         defaults.bool(forKey: "DietImageQAIncreaseContrast") ? .increased
                            : (NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .increased : .standard))
    }

    @MainActor static func applyAppearance() {
        let defaults = UserDefaults.standard
        let dark = defaults.bool(forKey: "DietImageQADark")
        if defaults.bool(forKey: "DietImageQAIncreaseContrast") {
            NSApp.appearance = NSAppearance(named: dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
        } else if dark {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}
#endif

extension View {
    /// No-op in Release builds.
    func qaOverrides() -> some View {
        #if DEBUG
        modifier(QAOverrides())
        #else
        self
        #endif
    }
}

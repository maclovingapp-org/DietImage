import DietImageKit
import MaclovingKit
import SwiftUI

@main
struct DietImageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Diet Image", id: WindowID.main) {
            MainWindowView()
                .environment(appDelegate.model)
                .modifier(PreferredAppearance(settings: appDelegate.model.settings))
                .qaOverrides()
        }
        // About 35% less area than the old 1200 × 720, at the layout's minimum width
        // (sidebar plus every queue column; see Metrics.cardMinWidth).
        .defaultSize(width: 980, height: 580)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            DietImageCommands(model: appDelegate.model)
            // About Diet Image (the Macloving About window), Check for Updates…, Get Beta Updates,
            // Report a Problem…
            MaclovingCommands(macloving: appDelegate.model.macloving)
        }

        Settings {
            SettingsView()
                .environment(appDelegate.model)
                .modifier(PreferredAppearance(settings: appDelegate.model.settings))
                .qaOverrides()
        }
        .windowResizability(.contentMinSize)

        Window("Acknowledgements", id: WindowID.acknowledgements) {
            AcknowledgementsView()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)

        Window("Recovery", id: WindowID.recovery) {
            RecoveryBrowserView()
                .environment(appDelegate.model)
        }
        .defaultSize(width: 720, height: 480)
        .restorationBehavior(.disabled)

        Window("Diet Image Help", id: WindowID.help) {
            HelpView()
                .environment(appDelegate.model)
        }
        .defaultSize(width: 680, height: 620)
        .restorationBehavior(.disabled)
    }
}

enum WindowID {
    static let main = "main"
    static let acknowledgements = "acknowledgements"
    static let recovery = "recovery"
    static let help = "help"
}

/// Applies the Appearance setting. Read in this small modifier rather than in
/// the App body, so changing any setting doesn't re-evaluate every scene.
private struct PreferredAppearance: ViewModifier {
    let settings: SettingsStore

    func body(content: Content) -> some View {
        content.preferredColorScheme(settings.settings.appearance.colorScheme)
    }
}

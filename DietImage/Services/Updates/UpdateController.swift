import Foundation
import DietImageKit
import MaclovingKit
import Observation

/// Updates come from Macloving: MaclovingKit runs Sparkle 2 against
/// https://macloving.app/api/v1/apps/dietimage/appcast.xml (the kit sets the
/// feed; Info.plist carries only `SUPublicEDKey`). This mirrors Diet Image's
/// update preferences into Sparkle and gives the views one place to read them.
@MainActor
@Observable
final class UpdateController {
    @ObservationIgnored private let updates: MaclovingUpdates
    private let settings: SettingsStore

    init(updates: MaclovingUpdates, settings: SettingsStore) {
        self.updates = updates
        self.settings = settings
        applyPreferences()
    }

    var statusText: String { "Updates from macloving.app" }

    var canCheckForUpdates: Bool { updates.canCheckForUpdates }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updates.checkForUpdates()
    }

    /// Mirrors the user's preferences into Sparkle. UI test runs never check.
    func applyPreferences() {
        let updater = updates.controller.updater
        updater.automaticallyChecksForUpdates = settings.settings.automaticallyCheckForUpdates && !UITestSupport.isActive
        updater.automaticallyDownloadsUpdates = settings.settings.automaticallyDownloadUpdates
    }

    var lastCheckDate: Date? { updates.controller.updater.lastUpdateCheckDate }
}

import Foundation
import DietImageKit
import Observation
import SwiftUI

enum AppearanceChoice: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum DockAttention: String, Codable, CaseIterable, Identifiable {
    case none
    case badge
    case badgeAndBounce

    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .none: "Nothing"
        case .badge: "Show remaining count on the Dock icon"
        case .badgeAndBounce: "Show count and bounce when a batch finishes in the background"
        }
    }
}

enum QueueBehavior: String, Codable, CaseIterable, Identifiable {
    case append
    case clearFinishedOnAdd

    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .append: "Keep finished items when adding more"
        case .clearFinishedOnAdd: "Clear finished items when adding a new batch"
        }
    }
}

/// A file-size limit as the user typed it. KB and MB are decimal (1,000 and
/// 1,000,000 bytes), matching the sizes Finder and the queue show.
struct TargetSizeSetting: Codable, Equatable {
    enum Unit: String, Codable, CaseIterable, Identifiable {
        case kilobytes, megabytes
        var id: String { rawValue }
        var title: String { self == .kilobytes ? "KB" : "MB" }
        var bytes: Double { self == .kilobytes ? 1_000 : 1_000_000 }
    }

    var isEnabled = false
    var value: Double = 500
    var unit: Unit = .kilobytes

    /// At least 1 KB; nil when the value isn't usable.
    var bytes: Int64? {
        let total = value * unit.bytes
        guard total.isFinite, total >= 1_000, total < 1e12 else { return nil }
        return Int64(total.rounded())
    }

    var title: String {
        let number = value.formatted(.number.precision(.fractionLength(0...2)))
        return "\(number) \(unit.title)"
    }
}

/// The output format choice offered in the toolbar and in Settings.
enum OutputFormatChoice: Hashable, Identifiable {
    case original
    case format(ImageFormat)
    case automatic

    var id: String {
        switch self {
        case .original: "original"
        case .format(let format): format.rawValue
        case .automatic: "automatic"
        }
    }

    var title: String {
        switch self {
        case .original: "Original Format"
        case .format(let format): format == .jpeg ? "JPG" : format.displayName
        case .automatic: "Automatic"
        }
    }

    /// The choices in the Size & Format sheet.
    static let common: [OutputFormatChoice] = [.original, .format(.jpeg), .format(.png), .format(.webp), .format(.jxl), .automatic]
}

/// Every persisted preference. Stored as one JSON value in UserDefaults so the
/// whole configuration can be restored or reset atomically.
struct AppSettings: Codable, Equatable {
    var selectedPresetID = OptimizationPreset.balanced.id
    var customSettings = OptimizationPreset.customDefaults.settings
    /// Per-format levels used by the Custom preset. Optional so settings saved
    /// before it existed still decode.
    var formatCompression: FormatCompression?
    var savedPresets: [OptimizationPreset] = []
    var outputMode: OutputMode = .replaceSafely
    var suffix = ".min"
    var collision: CollisionPolicy = .keepBothWithNumber
    var exportFolderBookmark: Data?
    var exportFolderPath: String?
    var preservation = PreservationOptions()
    var recoveryLocation: RecoveryLocation = .recoveryStore
    var retention = RecoveryRetention()
    var metadata = MetadataPolicy.standard
    var effort: EffortLevel = .normal
    var disabledEngines: Set<String> = []
    var conversionTarget: ImageFormat?
    /// Compare output formats per image. Optional so older settings decode.
    var automaticFormat: Bool?
    /// Fit every image under a file size. Optional so older settings decode.
    var targetSize: TargetSizeSetting?
    var startAutomatically = true
    var queueBehavior: QueueBehavior = .append
    var dockAttention: DockAttention = .badgeAndBounce
    var appearance: AppearanceChoice = .system
    var scanOptions = ScanOptions()
    var concurrentScans = 2
    var manualJobLimit: Int?
    var respectLowPowerMode = true
    var detailedEngineLogs = false
    var redactPathsInLogs = true
    var warnBeforeRepeatedLossy = true
    var onboardingCompleted = false
    var automaticallyCheckForUpdates = true
    var automaticallyDownloadUpdates = false
    var rememberAddedFolders = false
    var showLossyConfirmation = true

    static let defaultsKey = "DietImage.Settings.v1"
}

@MainActor
@Observable
final class SettingsStore {
    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            scheduleSave()
        }
    }

    private let defaults: UserDefaults
    /// Saves are coalesced: sliders and text fields change settings many times a
    /// second, and each save encodes and writes the whole value.
    @ObservationIgnored private var pendingSave: Task<Void, Never>?

    init(defaults: UserDefaults = UITestSupport.preferences()) {
        self.defaults = defaults
        if let data = defaults.data(forKey: AppSettings.defaultsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = decoded
        } else {
            settings = AppSettings()
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Writes any pending change immediately (called when the app quits).
    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        do {
            defaults.set(try JSONEncoder().encode(settings), forKey: AppSettings.defaultsKey)
        } catch {
            Log.queue.error("Settings couldn't be saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Presets

    var allPresets: [OptimizationPreset] {
        var presets = OptimizationPreset.builtIns
        var custom = OptimizationPreset.customDefaults
        custom.settings = settings.customSettings
        custom.settings.perFormat = formatLevels
        presets.append(custom)
        presets.append(contentsOf: settings.savedPresets)
        return presets
    }

    var selectedPreset: OptimizationPreset {
        allPresets.first { $0.id == settings.selectedPresetID } ?? .balanced
    }

    /// The Custom preset's level for each format. Custom setups saved before
    /// per-format levels existed keep their behavior: their quality values for
    /// every format if they allowed lossy compression, otherwise Lossless.
    var formatLevels: FormatCompression {
        settings.formatCompression
            ?? FormatCompression(all: settings.customSettings.allowsLossy ? .custom : .lossless)
    }

    /// The level the selected preset applies to `format`.
    func effectiveLevel(for format: ImageFormat) -> CompressionLevel {
        let preset = selectedPreset
        switch preset.kind {
        case .lossless: return .lossless
        case .balanced: return .balanced
        case .smallest: return .smallest
        case .custom:
            return preset.settings.perFormat?[format] ?? (preset.settings.allowsLossy ? .custom : .lossless)
        }
    }

    /// Changes one format's level. Starting from what the selected preset does
    /// today, the result becomes the Custom preset, or the matching built-in
    /// preset when every format ends up at the same built-in level.
    func setLevel(_ level: CompressionLevel, for format: ImageFormat) {
        var levels = FormatCompression()
        for other in FormatCompression.configurableFormats { levels[other] = effectiveLevel(for: other) }
        levels[format] = level
        settings.formatCompression = levels
        switch levels.uniformLevel {
        case .lossless: settings.selectedPresetID = OptimizationPreset.lossless.id
        case .balanced: settings.selectedPresetID = OptimizationPreset.balanced.id
        case .smallest: settings.selectedPresetID = OptimizationPreset.smallest.id
        default: settings.selectedPresetID = OptimizationPreset.customDefaults.id
        }
    }

    var isLossySelected: Bool { selectedPreset.isLossy }

    var globalOptions: GlobalOptimizationOptions {
        // Originals keep their format when replaced, so format changes only
        // apply to Save Beside and Export.
        let replacing = settings.outputMode == .replaceSafely
        return GlobalOptimizationOptions(effort: settings.effort, metadata: settings.metadata,
                                         disabledEngines: settings.disabledEngines,
                                         conversionTarget: replacing ? nil : settings.conversionTarget,
                                         automaticFormat: !replacing && settings.automaticFormat == true,
                                         targetBytes: targetBytes)
    }

    /// The active file-size limit, if any.
    var targetBytes: Int64? {
        guard let target = settings.targetSize, target.isEnabled else { return nil }
        return target.bytes
    }

    var outputFormat: OutputFormatChoice {
        get {
            if settings.automaticFormat == true { return .automatic }
            return settings.conversionTarget.map { .format($0) } ?? .original
        }
        set {
            switch newValue {
            case .original:
                settings.conversionTarget = nil
                settings.automaticFormat = nil
            case .format(let format):
                settings.conversionTarget = format
                settings.automaticFormat = nil
            case .automatic:
                settings.conversionTarget = nil
                settings.automaticFormat = true
            }
            // A new format can't replace the original, so save beside it instead.
            if newValue != .original && settings.outputMode == .replaceSafely {
                settings.outputMode = .saveBeside
            }
        }
    }

    /// Toolbar caption for the size and format, e.g. "Max 500 KB · WebP".
    var sizeAndFormatSummary: String? {
        var parts: [String] = []
        if targetBytes != nil, let target = settings.targetSize { parts.append("Max \(target.title)") }
        if settings.outputMode != .replaceSafely, outputFormat != .original { parts.append(outputFormat.title) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    func resolvedSettings(for preset: OptimizationPreset? = nil) -> OptimizationSettings {
        PresetResolver.resolve(preset ?? selectedPreset, options: globalOptions)
    }

    func saveCurrentCustomAsPreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var saved = settings.customSettings
        saved.perFormat = formatLevels
        let preset = OptimizationPreset(id: "saved-" + UUID().uuidString, name: trimmed, kind: .custom,
                                        settings: saved)
        settings.savedPresets.append(preset)
        settings.selectedPresetID = preset.id
    }

    func deleteSavedPreset(_ id: String) {
        settings.savedPresets.removeAll { $0.id == id }
        if settings.selectedPresetID == id { settings.selectedPresetID = OptimizationPreset.balanced.id }
    }

    /// One-line description used by the empty state and toolbar help.
    var outputSummary: String {
        "\(selectedPreset.name) preset · \(settings.outputMode.shortTitle) · \(settings.outputMode.originalsStatement)"
    }

    func restoreRecommendedOptimizationDefaults() {
        settings.effort = .normal
        settings.disabledEngines = []
        settings.manualJobLimit = nil
        settings.respectLowPowerMode = true
    }

    func restoreAllSettings() {
        let onboarding = settings.onboardingCompleted
        settings = AppSettings()
        settings.onboardingCompleted = onboarding
    }
}

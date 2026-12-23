import DietImageKit
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, optimization, quality, metadata, files, integrations, updates, advanced, acknowledgements

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .optimization: "Optimization"
        case .quality: "Quality"
        case .metadata: "Metadata & Privacy"
        case .files: "Files & Recovery"
        case .integrations: "Integrations"
        case .updates: "Updates"
        case .advanced: "Advanced"
        case .acknowledgements: "Acknowledgements"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .optimization: "gearshape.2"
        case .quality: "dial.medium"
        case .metadata: "hand.raised"
        case .files: "externaldrive.badge.timemachine"
        case .integrations: "puzzlepiece.extension"
        case .updates: "arrow.triangle.2.circlepath"
        case .advanced: "wrench.and.screwdriver"
        case .acknowledgements: "info.circle"
        }
    }

    /// Words users might search for; kept close to the controls in each pane.
    var keywords: [String] {
        switch self {
        case .general: ["preset", "default", "start", "automatic", "queue", "dock", "badge", "bounce", "appearance",
                        "dark", "light", "animation", "motion", "remember"]
        case .optimization: ["engine", "effort", "fast", "normal", "extra", "maximum", "concurrency", "parallel",
                             "low power", "battery", "jpegtran", "mozjpeg", "png", "gif", "webp", "zopfli", "restore"]
        case .quality: ["compression", "level", "format", "balanced", "smallest", "lossy", "lossless", "jpeg", "png", "gif", "webp", "avif", "heic", "svg", "quality",
                        "progressive", "chroma", "subsampling", "dither", "animation", "similarity", "ssim", "precision",
                        "custom", "preset"]
        case .metadata: ["metadata", "privacy", "gps", "location", "exif", "camera", "thumbnail", "comment", "copyright",
                         "author", "orientation", "color", "profile", "icc", "chunk", "extended attributes", "tags",
                         "gain map", "hdr"]
        case .files: ["output", "replace", "beside", "export", "suffix", "collision", "permission", "tag", "date",
                      "hardlink", "recovery", "trash", "retention", "folder", "bookmark", "revoke"]
        case .integrations: ["finder", "quick action", "share", "services", "cli", "command line", "terminal",
                             "shortcuts", "intents", "applescript", "automation"]
        case .updates: ["update", "sparkle", "channel", "preview", "stable", "version", "download"]
        case .advanced: ["scan", "concurrent", "jobs", "thermal", "memory", "logs", "redact", "cache", "diagnostics",
                         "reset", "hidden", "symlink", "package", "depth"]
        case .acknowledgements: ["about", "license", "acknowledgements", "privacy", "credits", "open source"]
        }
    }

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return true }
        // Every typed word must match the title or a keyword ("gps location" finds
        // Metadata). Keywords are never matched inside the query itself, so
        // "update" doesn't match Files through its "date" keyword.
        let title = title.lowercased()
        return needle.split(separator: " ").allSatisfy { word in
            title.contains(word) || keywords.contains { $0.contains(word) }
        }
    }
}

/// Settings: a persistent category list with search on the left, and the
/// selected page on the right under a compact, leading page title. Native
/// window and controls; no sidebar toggle and no blank header band.
struct SettingsView: View {
    @State private var selection: SettingsSection = UITestSupport.requestedSettingsPane
        .flatMap(SettingsSection.init(rawValue:)) ?? .general
    @State private var search = ""

    private enum Layout {
        static let sidebarWidth: CGFloat = 220
        static let pageInset: CGFloat = 20
        /// Forms keep a readable width instead of stretching with the window.
        static let readableWidth: CGFloat = 680
    }

    var body: some View {
        let sections = SettingsSection.allCases.filter { $0.matches(search) }
        HStack(spacing: 0) {
            sidebar(sections)
                .frame(width: Layout.sidebarWidth)
            Divider()
            page
        }
        .ignoresSafeArea()
        .background(TransparentTitleBar())
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .onChange(of: search) { _, _ in
            if !selection.matches(search), let first = sections.first { selection = first }
        }
        .frame(minWidth: 760, minHeight: 540)
        // .contain keeps descendants' own identifiers; otherwise the container's
        // identifier replaces theirs (every button reported this one).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings")
    }

    private func sidebar(_ sections: [SettingsSection]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NativeSearchField(text: $search, prompt: "Search settings", identifier: "settings.search")
            ScrollView {
                VStack(alignment: .leading, spacing: NavigationMetrics.rowSpacing) {
                    ForEach(sections) { section in
                        NavigationRow(title: section.title, symbol: section.symbol, isSelected: selection == section) {
                            selection = section
                        }
                        .accessibilityIdentifier("settings.\(section.rawValue)")
                    }
                }
                .padding(.bottom, NavigationMetrics.outerInset)
            }
            .scrollIndicators(.never)
            .overlay {
                if sections.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .padding(.horizontal, NavigationMetrics.outerInset)
        .padding(.top, Metrics.trafficLightsInset)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(WindowMaterial())
        // Up and Down move between categories, as in a native source list.
        .focusable()
        .focusEffectDisabled()
        .onMoveCommand { direction in
            guard let index = sections.firstIndex(of: selection) else { return }
            switch direction {
            case .up where index > 0: selection = sections[index - 1]
            case .down where index < sections.count - 1: selection = sections[index + 1]
            default: break
            }
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(selection.title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, Layout.pageInset)
                .padding(.top, Metrics.trafficLightsInset)
            Group {
                switch selection {
                case .general: GeneralSettingsPane()
                case .optimization: OptimizationSettingsPane()
                case .quality: QualitySettingsPane()
                case .metadata: MetadataSettingsPane()
                case .files: FilesSettingsPane()
                case .integrations: IntegrationsSettingsPane()
                case .updates: UpdatesSettingsPane()
                case .advanced: AdvancedSettingsPane()
                case .acknowledgements: AcknowledgementsSettingsPane()
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: Layout.readableWidth, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

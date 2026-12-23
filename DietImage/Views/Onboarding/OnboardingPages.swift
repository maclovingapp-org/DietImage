import DietImageKit
import MaclovingOnboarding
import SwiftUI

/// Diet Image's first-run pages for the shared Macloving onboarding template.
/// The template draws the window, the app's icon, the keyboard (Return, Esc,
/// ⌘[), VoiceOver and Help ▸ Welcome to Diet Image; these are only the pages:
/// what the app does, the two choices worth making up front, and how to start.
enum DietImageOnboarding {
    @MainActor
    static func show(model: AppModel) {
        MaclovingOnboarding.show(pages: { pages(model: model) }) { _ in
            model.settings.settings.onboardingCompleted = true
        }
    }

    /// First launch only; people who finished the earlier welcome guide don't see it again.
    @MainActor
    static func showIfNeeded(model: AppModel) {
        guard !model.settings.settings.onboardingCompleted else { return }
        show(model: model)
    }

    @MainActor @OnboardingBuilder
    static func pages(model: AppModel) -> [OnboardingPage] {
        OnboardingPage.welcome(
            title: MaclovingOnboarding.welcomeTitle,
            message: "Diet Image makes images smaller without changing how they look. Everything happens on this Mac, and nothing is uploaded.",
            items: [
                OnboardingItem(symbol: "checkmark.seal", title: "Every result is checked",
                               detail: "A file is replaced only by a smaller one that opens correctly."),
                OnboardingItem(symbol: "photo.stack", title: "The formats you use",
                               detail: "JPEG, PNG, GIF, SVG, WebP, AVIF, HEIC, TIFF and JPEG XL.")
            ]
        )
        OnboardingPage.custom(id: "originals", title: "What happens to your originals?",
                              message: "You can change this later from the toolbar.",
                              symbol: OnboardingSymbol("doc.on.doc")) {
            OriginalsChoice(settings: model.settings)
        }
        OnboardingPage.custom(id: "metadata", title: "Photo details",
                              message: "Photos can carry where and how they were taken. Choose what to keep.",
                              symbol: OnboardingSymbol("hand.raised")) {
            MetadataChoice(settings: model.settings)
        }
        OnboardingPage.done(
            title: "You’re ready",
            message: "Drop images or folders on the window, or press ⌘O to choose them.",
            items: [
                OnboardingItem(symbol: "cursorarrow.click.2", title: "From Finder",
                               detail: "Select images, then Quick Actions ▸ Optimize with Diet Image."),
                OnboardingItem(symbol: "square.and.arrow.up", title: "From other apps",
                               detail: "Share ▸ Diet Image sends images to the queue."),
                OnboardingItem(symbol: "slider.horizontal.3", title: "Settings",
                               detail: "Quality, metadata and the command line tool are in Settings.")
            ],
            finishTitle: "Start Using Diet Image"
        )
    }
}

/// The three ways to save results, as a native radio group with what each one does.
private struct OriginalsChoice: View {
    let settings: SettingsStore

    var body: some View {
        @Bindable var settings = settings
        VStack(alignment: .leading, spacing: 10) {
            Picker("Originals", selection: $settings.settings.outputMode) {
                ForEach(OutputMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityIdentifier("onboarding.originals")
            Text(settings.settings.outputMode.consequence)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 420, alignment: .leading)
    }
}

/// The three metadata policies, as a native radio group.
private struct MetadataChoice: View {
    let settings: SettingsStore

    private struct Option: Identifiable {
        let id: String
        let title: String
        let detail: String
        let policy: MetadataPolicy
    }

    private let options = [
        Option(id: "standard", title: "Remove descriptive details",
               detail: "Removes location, camera details, thumbnails, comments and copyright. Keeps orientation and color.",
               policy: .standard),
        Option(id: "privacy", title: "Remove location and camera only",
               detail: "Keeps authorship, comments and color information.", policy: .privacy),
        Option(id: "keepAll", title: "Keep everything", detail: "Only the image data is made smaller.", policy: .keepAll)
    ]

    var body: some View {
        let current = options.first { $0.policy == settings.settings.metadata } ?? options[0]
        VStack(alignment: .leading, spacing: 10) {
            Picker("Photo details", selection: Binding(get: { current.id }, set: { id in
                if let option = options.first(where: { $0.id == id }) { settings.settings.metadata = option.policy }
            })) {
                ForEach(options) { option in Text(option.title).tag(option.id) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityIdentifier("onboarding.metadata")
            Text(current.detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 420, alignment: .leading)
    }
}

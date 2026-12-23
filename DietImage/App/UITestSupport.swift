import AppKit
import CoreGraphics
import Foundation
import ImageIO
import MaclovingAbout
import MaclovingOnboarding
import SwiftUI
import DietImageKit
import UniformTypeIdentifiers

/// Debug-only hooks used by DietImageUITests. They are compiled out of
/// Release builds.
///   -DietImageUITesting YES          isolated, reset preferences
///   -DietImageUITestingSkipOnboarding YES
///   -DietImageUITestingFixtures YES  generate demo images inside the app's own container and add them
///   -DietImageUITestingWindowWidth N resize the main window to N points once it is on screen
///   -DietImageUITestingInspect YES   select the first fixture and open the inspector (visual QA)
///   -DietImageUITestingLongNames YES add a fixture with a long name in deep folders (visual QA)
///   -DietImageUITestingProblems YES  add a file that fails to optimize (visual QA)
///   -DietImageUITestingMany N        add N extra small images (visual QA: large counts)
///   -DietImageUITestingInspect all   select every fixture instead of the first (visual QA)
///   -DietImageUITestingInspect failed  select the failed fixture (visual QA)
///   -DietImageQAOpen name            open sizeAndFormat, settings, help, recovery, acknowledgements or about
///   -DietImageQASettingsPane name    the Settings pane to show first (visual QA)
enum UITestSupport {
    static var isActive: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "DietImageUITesting")
        #else
        false
        #endif
    }

    /// Preferences used by `SettingsStore`: an isolated, freshly reset domain in UI tests.
    static func preferences() -> UserDefaults {
        guard isActive, let suite = UserDefaults(suiteName: "com.macloving.dietimage.uitests") else { return .standard }
        suite.removePersistentDomain(forName: "com.macloving.dietimage.uitests")
        if UserDefaults.standard.bool(forKey: "DietImageUITestingSkipOnboarding") {
            var settings = AppSettings()
            settings.onboardingCompleted = true
            if let data = try? JSONEncoder().encode(settings) { suite.set(data, forKey: AppSettings.defaultsKey) }
        }
        return suite
    }

    /// Every UI test starts from the default window sizes and empty history:
    /// AppKit saves frames in the app's own defaults, so a test that resizes a
    /// window would otherwise change the next test's layout.
    static func forgetWindowFrames() {
        #if DEBUG
        guard isActive else { return }
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("NSWindow Frame") {
            defaults.removeObject(forKey: key)
        }
        // AppPaths points at "DietImage-UITests" folders in this mode; start empty.
        for folder in [AppPaths.applicationSupport, AppPaths.caches] where folder.lastPathComponent == "DietImage-UITests" {
            try? FileManager.default.removeItem(at: folder)
        }
        #endif
    }

    /// Resizes the main window the way a user drag would (same geometry-change
    /// path), which XCUITest can't do reliably by dragging a window corner.
    @MainActor
    static func resizeMainWindowIfRequested() {
        #if DEBUG
        let width = UserDefaults.standard.double(forKey: "DietImageUITestingWindowWidth")
        guard isActive, width > 0 else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard let window = NSApp.windows.first(where: { $0.title == "Diet Image" && $0.isVisible }) else { return }
            var frame = window.frame
            frame.size.width = width
            window.setFrame(frame, display: true)
        }
        #endif
    }

    @MainActor
    static func addFixturesIfRequested(to queue: QueueStore) {
        #if DEBUG
        guard isActive, UserDefaults.standard.bool(forKey: "DietImageUITestingFixtures") else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: "UITestFixtures-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (index, (name, type)) in [("screenshot.png", UTType.png), ("photo.jpg", UTType.jpeg), ("banner.png", UTType.png),
                                      ("diagram.tiff", UTType.tiff)].enumerated() {
            let url = folder.appending(path: name)
            if write(image(seed: index), to: url, type: type) { urls.append(url) }
        }
        let svg = folder.appending(path: "logo.svg")
        try? ##"<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><!-- demo --><rect x="0.000" y="0.000" width="64" height="64" fill="#FF0000"/></svg>"##
            .write(to: svg, atomically: true, encoding: .utf8)
        urls.append(svg)
        // Visual QA: a long name and a deep folder, to check truncation.
        if UserDefaults.standard.bool(forKey: "DietImageUITestingLongNames") {
            let deep = folder.appending(path: "Client Projects/Spring Campaign 2026/Final Exports for Web and Print")
            try? FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
            let long = deep.appending(path: "homepage-hero-banner-retina-version-final-approved-by-marketing-v12.png")
            if write(image(seed: 7), to: long, type: .png) { urls.append(long) }
        }
        if UserDefaults.standard.bool(forKey: "DietImageUITestingProblems") {
            let broken = folder.appending(path: "corrupted-export.png")
            try? Data("not really a PNG".utf8).write(to: broken)
            urls.append(broken)
        }
        let many = UserDefaults.standard.integer(forKey: "DietImageUITestingMany")
        if many > 0 {
            let bulk = folder.appending(path: "Bulk")
            try? FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
            for index in 0..<many {
                let url = bulk.appending(path: "icon-\(index).svg")
                try? ##"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"><rect width="8" height="8"/></svg>"##
                    .write(to: url, atomically: true, encoding: .utf8)
                urls.append(url)
            }
        }
        queue.add(urls)
        #endif
    }

    @MainActor
    static func inspectFirstItemIfRequested(model: AppModel) {
        #if DEBUG
        guard isActive, let mode = UserDefaults.standard.string(forKey: "DietImageUITestingInspect") else { return }
        Task { @MainActor in
            for _ in 0..<150 {
                let items = model.queue.items
                if !items.isEmpty, items.allSatisfy(\.state.isTerminal) {
                    switch mode {
                    case "all": model.ui.selection = Set(items.map(\.id))
                    case "failed": model.ui.selection = Set(items.filter { $0.kind == .failed }.prefix(1).map(\.id))
                    default: model.ui.selection = [items[0].id]
                    }
                    model.ui.showInspector = true
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        #endif
    }

    /// Opens one sheet or window after launch, for screenshots of every surface.
    @MainActor
    static func openRequestedSurface(model: AppModel, openWindow: OpenWindowAction, openSettings: OpenSettingsAction) {
        #if DEBUG
        guard isActive, let name = UserDefaults.standard.string(forKey: "DietImageQAOpen") else { return }
        switch name {
        case "sizeAndFormat": model.ui.showSizeAndFormat = true
        case "settings": openSettings()
        case "help": openWindow(id: WindowID.help)
        case "recovery": openWindow(id: WindowID.recovery)
        case "acknowledgements": openWindow(id: WindowID.acknowledgements)
        case "about": MaclovingAbout.show()
        case "onboardingSnapshots":
            // Every onboarding page, light and dark, for the owner's review. The
            // folder is printed so the files can be collected from the sandbox.
            let folder = FileManager.default.temporaryDirectory.appending(path: "OnboardingReview")
            let files = (try? MaclovingOnboarding.writeSnapshots(to: folder) { DietImageOnboarding.pages(model: model) }) ?? []
            print("ONBOARDING-SNAPSHOTS \(folder.path) \(files.count)")
            NSApp.terminate(nil)
        default: break
        }
        #endif
    }

    /// The Settings pane to show first in visual QA.
    static var requestedSettingsPane: String? {
        #if DEBUG
        isActive ? UserDefaults.standard.string(forKey: "DietImageQASettingsPane") : nil
        #else
        nil
        #endif
    }

    private static func image(seed: Int) -> CGImage {
        let width = 480, height = 320
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for block in 0..<12 {
            let hue = Double((block * 37 + seed * 11) % 100) / 100
            context.setFillColor(CGColor(srgbRed: hue, green: 1 - hue, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: (block % 4) * 120 + 8, y: (block / 4) * 100 + 10, width: 100, height: 80))
        }
        return context.makeImage()!
    }

    private static func write(_ image: CGImage, to url: URL, type: UTType) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { return false }
        let properties: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.95] : [:]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }
}

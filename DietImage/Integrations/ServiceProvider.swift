import AppKit
import DietImageKit

/// Handles the "Optimize with Diet Image" service declared in Info.plist
/// (NSServices). Finder shows it for selected images and folders.
final class ServiceProvider: NSObject {
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    @objc func optimizeFiles(_ pasteboard: NSPasteboard, userData: String?,
                             error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "Diet Image didn't receive any files." as NSString
            return
        }
        model.queue.add(urls)
        model.openWindow(WindowID.main)
        NSApp.activate()
    }
}

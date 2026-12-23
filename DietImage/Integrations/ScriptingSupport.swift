import AppKit
import Foundation
import DietImageKit

/// AppleScript support built on Cocoa Scripting (public API). See
/// `DietImage.sdef` for the dictionary.
enum ScriptingSupport {
    static weak var model: AppModel?

    @MainActor
    static func statusText(_ queue: QueueStore) -> String {
        let summary = queue.liveSummary
        var parts = ["\(summary.finished) of \(summary.total) finished"]
        if summary.active > 0 { parts.append("\(summary.active) optimizing") }
        if summary.failed > 0 { parts.append("\(summary.failed) failed") }
        if summary.savedBytes > 0 {
            parts.append("saved \(Formatting.bytes(summary.savedBytes)) (\(Formatting.percent(summary.fractionSaved)))")
        }
        switch queue.runState {
        case .running: parts.append("running")
        case .paused: parts.append("paused")
        case .idle: parts.append("idle")
        }
        return parts.joined(separator: ", ")
    }
}

@objc(OptimizeScriptCommand)
nonisolated final class OptimizeScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        let parameter = directParameter
        var urls: [URL] = []
        if let list = parameter as? [URL] { urls = list }
        else if let single = parameter as? URL { urls = [single] }
        else if let list = parameter as? [Any] { urls = list.compactMap { $0 as? URL } }
        let count = urls.count
        MainActor.assumeIsolated {
            guard let model = ScriptingSupport.model else { return }
            model.queue.add(urls)
        }
        return count
    }
}

@objc(StartScriptCommand)
nonisolated final class StartScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated { ScriptingSupport.model?.queue.start() }
        return nil
    }
}

@objc(StopScriptCommand)
nonisolated final class StopScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated { ScriptingSupport.model?.queue.stopAll() }
        return nil
    }
}

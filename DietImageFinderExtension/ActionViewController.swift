import AppKit
import SwiftUI

/// Finder Quick Action "Optimize with Diet Image". It shows a brief status
/// and hands the selected files to Diet Image, which optimizes them with the
/// current preset and output behavior.
final class ActionViewController: NSViewController {
    private let status = HandoffStatus()

    override func loadView() {
        view = NSHostingView(rootView: HandoffView(status: status))
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 120)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        Task { await handOff(items) }
    }

    private func handOff(_ items: [NSExtensionItem]) async {
        let urls = await ExtensionHandoff.collectURLs(from: items)
        guard !urls.isEmpty else {
            status.message = "No images were selected."
            try? await Task.sleep(for: .seconds(1.5))
            extensionContext?.cancelRequest(withError: CocoaError(.fileReadUnsupportedScheme))
            return
        }
        do {
            try await ExtensionHandoff.openInApp(urls)
            status.message = "Sent \(urls.count) item\(urls.count == 1 ? "" : "s") to Diet Image."
            try? await Task.sleep(for: .seconds(0.6))
            extensionContext?.completeRequest(returningItems: nil)
        } catch {
            status.message = "Diet Image couldn't be opened: \(error.localizedDescription)"
            try? await Task.sleep(for: .seconds(2))
            extensionContext?.cancelRequest(withError: error)
        }
    }
}

@Observable
final class HandoffStatus {
    var message = "Sending to Diet Image…"
}

struct HandoffView: View {
    let status: HandoffStatus

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.title)
                .foregroundStyle(.teal)
            Text(status.message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 320)
    }
}

import AppKit
import SwiftUI

/// Share extension: receives images from apps with a Share menu and adds them
/// to Diet Image's queue. Items that arrive only as data (no file) are saved
/// as files in this extension's private temporary folder first.
final class ShareViewController: NSViewController {
    private let model = ShareModel()

    override func loadView() {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        model.itemCount = items.reduce(0) { $0 + ($1.attachments?.count ?? 0) }
        view = NSHostingView(rootView: ShareView(model: model, send: { [weak self] in self?.send() },
                                                 cancel: { [weak self] in self?.cancel() }))
        view.frame = NSRect(x: 0, y: 0, width: 360, height: 200)
    }

    private func send() {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        model.isWorking = true
        Task {
            let urls = await ExtensionHandoff.collectURLs(from: items)
            guard !urls.isEmpty else {
                model.message = "No supported images were shared."
                model.isWorking = false
                return
            }
            do {
                try await ExtensionHandoff.openInApp(urls)
                extensionContext?.completeRequest(returningItems: nil)
            } catch {
                model.message = "Diet Image couldn't be opened: \(error.localizedDescription)"
                model.isWorking = false
            }
        }
    }

    private func cancel() {
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }
}

@Observable
final class ShareModel {
    var itemCount = 0
    var isWorking = false
    var message: String?
}

struct ShareView: View {
    let model: ShareModel
    let send: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.right.and.arrow.up.left").font(.title2).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Optimize with Diet Image").font(.headline)
                    Text("\(model.itemCount) item\(model.itemCount == 1 ? "" : "s") · processed entirely on this Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Images are added to Diet Image's queue and optimized with your current preset and output behavior.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Add to Diet Image", action: send)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isWorking)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

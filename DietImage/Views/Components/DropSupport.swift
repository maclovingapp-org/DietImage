import SwiftUI

/// Edge-to-edge drop affordance that keeps the queue visible underneath.
/// Shown while files are dragged over the window (see MainWindowView's
/// `dropDestination`); what was added or skipped is reported after the drop.
struct DropOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.accent, lineWidth: 3)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.accent.opacity(0.06)))
                .padding(6)
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.to.line.compact")
                    .font(.title3.weight(.semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Drop to add images and folders").font(.headline)
                    Text("Folders are searched for images, including subfolders.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .studioGlass()
            .padding(.top, 28)
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

import AppKit
import DietImageKit
import SwiftUI
import UniformTypeIdentifiers

/// The batch queue: a native, sortable, multi-selection table. Each row
/// observes only its own item, so one item's progress never re-renders others.
struct QueueTableView: View {
    @Environment(AppModel.self) private var model
    @State private var sortOrder: [KeyPathComparator<QueueItem>] = []
    @State private var rows: [QueueItem] = []
    /// Clicking rows must move keyboard focus into the table; otherwise arrow
    /// keys, ⌘A and Delete keep going to the sidebar.
    @FocusState private var isFocused: Bool

    /// Everything the visible rows depend on. Rows are recomputed in onChange,
    /// outside body, so the table body never observes every row's state: one
    /// item finishing doesn't re-filter, re-sort and re-diff the whole queue.
    private struct RowsKey: Equatable {
        var structure: Int
        var state: Int
        var filter: QueueFilter
        var search: String
        var sort: QueueSortKey
        var ascending: Bool
    }

    private var rowsKey: RowsKey {
        let ui = model.ui
        let search = ui.search.trimmingCharacters(in: .whitespaces)
        // Default order with no filter or search doesn't depend on item state,
        // so the throttled state revision is only read (and observed) when it matters.
        let dependsOnState = ui.filter != .all || !search.isEmpty || ui.sortKey != .queueOrder || !ui.sortAscending
        return RowsKey(structure: model.queue.structureRevision, state: dependsOnState ? model.queue.stateRevision : 0,
                       filter: ui.filter, search: search, sort: ui.sortKey, ascending: ui.sortAscending)
    }

    var body: some View {
        @Bindable var ui = model.ui
        Table(of: QueueItem.self, selection: $ui.selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.fileName) { item in
                NameCell(item: item, model: model)
                    .queueCell()
            }
            .width(min: 170, ideal: 260)

            TableColumn("Format", value: \.formatSortKey) { item in
                FormatCell(item: item)
                    .queueCell()
            }
            .width(min: 76, ideal: 90, max: 150)

            TableColumn("Original", value: \.originalSize) { item in
                Text(Formatting.bytes(item.result?.originalSize ?? item.originalSize))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .queueCell()
            }
            .width(min: 70, ideal: 84, max: 110)

            TableColumn("Result", value: \.resultSortKey) { item in
                Group {
                    if let size = item.resultSize {
                        Text(Formatting.bytes(size)).monospacedDigit()
                    } else {
                        Text("–").foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .queueCell()
            }
            .width(min: 70, ideal: 84, max: 110)

            TableColumn("Saved", value: \.fractionSaved) { item in
                SavingsText(item: item)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .queueCell()
            }
            .width(min: 72, ideal: 90, max: 130)

            TableColumn("Status", value: \.statusSortKey) { item in
                StatusLabel(item: item)
                    .queueCell()
            }
            .width(min: 110, ideal: 130)
        } rows: {
            ForEach(rows) { item in
                TableRow(item)
                    .itemProvider { NSItemProvider(contentsOf: item.primaryURL) }
            }
        }
        // No stripes: they ran on through the empty space below the last row.
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: QueueItem.ID.self) { ids in
            QueueContextMenu(ids: ids, model: model)
        } primaryAction: { ids in
            model.ui.selection = ids
            model.ui.showInspector = true
        }
        .focused($isFocused)
        .onChange(of: model.ui.selection) { _, selection in
            if !selection.isEmpty && !isFocused { isFocused = true }
        }
        .onChange(of: rowsKey, initial: true) { _, key in
            rows = model.queue.visibleItems(filter: key.filter, search: key.search, sort: key.sort, ascending: key.ascending)
        }
        .onChange(of: sortOrder) { _, newValue in
            applySort(newValue.first)
        }
        .onKeyPress(.space) {
            model.quickLook()
            return .handled
        }
        // Delete / Forward Delete in the focused table (and Edit ▸ Delete) remove
        // the selection, so ⌘A then Delete clears the queue. The key events go to
        // the AppKit table view, which SwiftUI's onKeyPress never sees.
        .onDeleteCommand {
            let ids = model.ui.selection
            guard !ids.isEmpty else { return }
            model.ui.selection = []
            model.queue.remove(ids)
        }
        .onCopyCommand {
            model.ui.selection.compactMap { model.queue.item($0) }.map { NSItemProvider(contentsOf: $0.primaryURL) ?? NSItemProvider() }
        }
        .onPasteCommand(of: [.fileURL]) { _ in
            model.paste()
        }
        .overlay {
            // Say why the table is empty when a filter or search hides every item.
            if rows.isEmpty, !model.queue.items.isEmpty {
                let search = model.ui.search.trimmingCharacters(in: .whitespaces)
                if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ContentUnavailableView("No \(model.ui.filter.title)", systemImage: model.ui.filter.symbolName,
                                           description: Text("Nothing in the queue matches this filter."))
                }
            }
        }
        // When the queue is narrower than its columns (for example beside the
        // inspector) the table scrolls sideways; soft edges show where more columns are.
        .horizontalOverflowFades(background: Color(nsColor: .controlBackgroundColor))
        .accessibilityIdentifier("queue.table")
        .accessibilityLabel("Image queue")
    }

    private func applySort(_ comparator: KeyPathComparator<QueueItem>?) {
        guard let comparator else {
            model.ui.sortKey = .queueOrder
            model.ui.sortAscending = true
            return
        }
        let path = comparator.keyPath as PartialKeyPath<QueueItem>
        let key: QueueSortKey
        if path == \QueueItem.fileName { key = .name }
        else if path == \QueueItem.formatSortKey { key = .format }
        else if path == \QueueItem.originalSize { key = .originalSize }
        else if path == \QueueItem.resultSortKey { key = .resultSize }
        else if path == \QueueItem.fractionSaved { key = .savings }
        else if path == \QueueItem.statusSortKey { key = .status }
        else { key = .queueOrder }
        model.ui.sortKey = key
        model.ui.sortAscending = comparator.order == .forward
    }
}

private extension View {
    /// Every cell has the same fixed height, so a row's height never depends on
    /// its content. Otherwise each cell update (analysis arriving, a status
    /// change) makes AppKit re-measure row heights across the table, which
    /// dominated main-thread time while 1,000 items were being inserted.
    func queueCell() -> some View {
        frame(height: 40)
    }
}

extension QueueItem {
    var formatSortKey: String { format?.displayName ?? "~" }
    var resultSortKey: Int64 { resultSize ?? .max }
    var statusSortKey: Int { kind.sortRank }
}

/// Cells and the context menu take the model explicitly: AppKit hosts them in
/// their own hosting views, where an environment lookup can run before the
/// environment arrives (a SwiftUI assertion crash while filtering rows).
private struct NameCell: View {
    let item: QueueItem
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            ThumbnailView(url: item.primaryURL, revision: item.revision, side: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.parentDisplay)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.fileName), in \(item.parentDisplay)")
            Spacer(minLength: 4)
            // Same symbol Safari uses to show a download in Finder; quiet so it
            // doesn't compete with the file name on every row.
            Button {
                model.reveal([item.id])
            } label: {
                Image(systemName: "magnifyingglass")
                    .imageScale(.small)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help("Show in Finder (⌃⌘R)")
            .accessibilityLabel("Show \(item.fileName) in Finder")
        }
        .padding(.vertical, 3)
    }
}

private struct FormatCell: View {
    let item: QueueItem

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(item.format?.displayName ?? item.url.pathExtension.uppercased())
                    .font(.body.weight(.medium))
                if let result = item.result, result.outputFormat != result.analysis.format {
                    Image(systemName: "arrow.right").font(.subheadline).foregroundStyle(.secondary)
                    Text(result.outputFormat.displayName).font(.body.weight(.medium))
                }
            }
            if let analysis = item.analysis, analysis.pixelWidth > 0 {
                Text(analysis.dimensionsDescription + (analysis.frameCount > 1 ? " · \(analysis.frameCount) frames" : ""))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct QueueContextMenu: View {
    let ids: Set<UUID>
    let model: AppModel

    private var items: [QueueItem] { ids.compactMap { model.queue.item($0) } }

    var body: some View {
        let queue = model.queue
        Button("Quick Look") {
            model.ui.selection = ids
            model.quickLook()
        }
        Button("Reveal in Finder") { model.reveal(ids) }
        Button("Show in Inspector") {
            model.ui.selection = ids
            model.ui.showInspector = true
        }
        Divider()
        Button("Copy") { model.copyFiles(ids) }
        Button("Copy File Path") {
            model.ui.selection = ids
            model.copyPaths()
        }
        Button("Copy Optimized Image") {
            model.ui.selection = ids
            model.copyOptimizedImage()
        }
        .disabled(ids.count != 1)
        Button("Copy as Data URL") {
            model.ui.selection = ids
            model.copyDataURL()
        }
        .disabled(ids.count != 1)
        Divider()
        if items.contains(where: { $0.state.isProcessing || $0.kind == .waiting }) {
            Button("Stop") { queue.stop(ids) }
        }
        if items.contains(where: { $0.state.canRetry }) {
            Button("Retry") { queue.retry(ids) }
        }
        if items.contains(where: { $0.state.isTerminal }) {
            Button("Optimize Again") { queue.optimizeAgain(ids) }
        }
        if queue.canRevert(ids) {
            Button("Revert to Original") {
                model.ui.selection = ids
                model.revertSelected()
            }
        }
        Menu("Move") {
            Button("To Top") { queue.move(ids, .top) }
            Button("Up") { queue.move(ids, .up) }
            Button("Down") { queue.move(ids, .down) }
            Button("To Bottom") { queue.move(ids, .bottom) }
        }
        Divider()
        Button("Remove from Queue") {
            model.ui.selection.subtract(ids)
            queue.remove(ids)
        }
    }
}

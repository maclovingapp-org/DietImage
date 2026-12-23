import AppKit
import DietImageKit
import QuickLook
import SwiftUI

struct MainWindowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false

    /// The sidebar on the window's translucent material, beside one rounded card
    /// that holds the queue and its top bar. Drawn directly (no split view or
    /// system toolbar) because both would pin the bar to the window's edge and give
    /// the sidebar its own surface and divider. Kept separate from the sheets and
    /// alerts in `body` so the type checker can handle it.
    private var windowContent: some View {
        @Bindable var ui = model.ui
        let shape = RoundedRectangle(cornerRadius: Metrics.containerRadius, style: .continuous)
        return HStack(spacing: 0) {
            SidebarView()
                .frame(width: Metrics.sidebarWidth)
            VStack(spacing: 0) {
                MainTopBar()
                ContentSplit()
            }
            // Every queue column stays visible, with or without the inspector.
            .frame(minWidth: Metrics.cardMinWidth(showsInspector: ui.showInspector), maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .clipShape(shape)
            .shadow(color: .black.opacity(0.02), radius: 5, y: 1)
            .padding([.top, .trailing, .bottom], Metrics.containerMargin)
        }
        .ignoresSafeArea()
        // Everything outside the card is translucent.
        .containerBackground(for: .window) { WindowMaterial() }
        .frame(minHeight: 420)
        // File URLs (images and folders) arrive with sandbox access when the drop
        // completes. The drag pasteboard is never read while the drag is still in
        // progress, which broke drops from Finder.
        .dropDestination(for: URL.self, action: addDroppedItems, isTargeted: setDropTargeted)
        .overlay {
            if isDropTargeted { DropOverlay() }
        }
        .animation(StudioMotion.spring(reduceMotion: reduceMotion), value: isDropTargeted)
        // The selection's URLs are only gathered while a preview is open, so the
        // window body doesn't depend on the selected rows' state.
        .quickLookPreview($ui.quickLookURL, in: ui.quickLookURL == nil ? [] : model.selectedItems.map(\.primaryURL))
        .background { SelectionStatusTracker(model: model) }
    }

    var body: some View {
        @Bindable var ui = model.ui
        @Bindable var queue = model.queue
        windowContent
        .sheet(isPresented: $ui.showSizeAndFormat) {
            SizeAndFormatSheet()
                .environment(model)
        }
        .sheet(item: $queue.permissionIssue) { issue in
            PermissionRecoverySheet(issue: issue)
                .environment(model)
        }
        .alert("This folder contains a lot of images", isPresented: Binding(
            get: { queue.largeFolderPrompt != nil }, set: { if !$0 { queue.answerLargeFolderPrompt(continueScanning: false) } }
        ), presenting: queue.largeFolderPrompt) { _ in
            Button("Continue Adding") { queue.answerLargeFolderPrompt(continueScanning: true) }
            Button("Stop Scanning", role: .cancel) { queue.answerLargeFolderPrompt(continueScanning: false) }
        } message: { prompt in
            Text("“\(prompt.folderName)” already has \(Formatting.count(prompt.count)) candidate images and scanning isn't finished. Large batches take a while; you can pause at any time.")
        }
        .alert("Compress lossily again?", isPresented: Binding(
            get: { queue.lossyRepeatPrompt != nil }, set: { if !$0 { queue.lossyRepeatPrompt = nil } }
        ), presenting: queue.lossyRepeatPrompt) { prompt in
            Button("Compress Again") { queue.confirmLossyRepeat(prompt, proceed: true) }
            Button("Cancel", role: .cancel) { queue.confirmLossyRepeat(prompt, proceed: false) }
        } message: { prompt in
            Text("\(prompt.itemIDs.count) image(s) were already compressed lossily in this session. Each lossy pass loses more detail. To try different settings, revert to the original first.")
        }
        .alert("Copy a large data URL?", isPresented: Binding(
            get: { ui.dataURLConfirmation != nil }, set: { if !$0 { ui.dataURLConfirmation = nil } }
        ), presenting: ui.dataURLConfirmation) { _ in
            Button("Copy Anyway") { model.copyDataURL(confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text("The image is \(Formatting.bytes(Int64(confirmation.byteCount))); as Base64 it grows by about a third. Large data URLs slow down pages and stylesheets.")
        }
        .alert(item: $ui.alert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message))
        }
        .onChange(of: queue.needsExportFolder) { _, needs in
            if needs { model.chooseExportFolder { model.queue.start() } }
        }
        // Say what was skipped when adding (duplicates, unsupported, unreadable)
        // instead of silently ignoring it.
        .onChange(of: queue.lastAddSummary) { _, summary in
            if let summary, summary.hasSkips { ui.toast = summary.message }
        }
        .overlay(alignment: .bottom) {
            if let toast = ui.toast {
                ToastView(text: toast)
                    .padding(.bottom, 56)
                    .task(id: toast) {
                        // Long enough to read a two-part message.
                        try? await Task.sleep(for: .seconds(toast.count > 40 ? 4 : 2))
                        if ui.toast == toast { ui.toast = nil }
                    }
            }
        }
        .onAppear {
            model.openWindowAction = openWindow
            UITestSupport.openRequestedSurface(model: model, openWindow: openWindow, openSettings: openSettings)
            DietImageOnboarding.showIfNeeded(model: model)
            PerformanceDiagnostics.mainWindowAppeared()
        }
    }


    private func addDroppedItems(_ urls: [URL], at location: CGPoint) -> Bool {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return false }
        model.queue.add(files)
        return true
    }

    private func setDropTargeted(_ targeted: Bool) {
        isDropTargeted = targeted
    }
}

/// The queue beside the optional inspector. The inspector is the window profile's
/// side panel: a flat, rounded fill inside the card, inset like the bar's controls,
/// keeping the width range the system inspector column had.
private struct ContentSplit: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The width the person chose. The panel shows it clamped to the room the
    /// queue leaves, so a narrower window never loses the choice.
    @State private var preferredWidth = Metrics.inspectorDefaultWidth
    @State private var dragStartWidth: CGFloat?
    @State private var availableWidth: CGFloat = .infinity

    /// The inspector never takes width the queue needs to show every column.
    private func clamped(_ width: CGFloat) -> CGFloat {
        // Before the first layout pass there's no width yet; don't clamp to it.
        guard availableWidth > 0, availableWidth.isFinite else {
            return min(Metrics.inspectorWidth.upperBound, max(Metrics.inspectorWidth.lowerBound, width))
        }
        let room = availableWidth - Metrics.queueMinWidth - Metrics.panelGap - Metrics.panelInset
        let upper = max(Metrics.inspectorWidth.lowerBound, min(Metrics.inspectorWidth.upperBound, room))
        return min(upper, max(Metrics.inspectorWidth.lowerBound, width))
    }

    var body: some View {
        let panel = RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
        let inspectorWidth = clamped(preferredWidth)
        HStack(spacing: 0) {
            ContentArea()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.ui.showInspector {
                InspectorView()
                    .frame(width: inspectorWidth)
                    .frame(maxHeight: .infinity)
                    .background(Theme.panelFill, in: panel)
                    .clipShape(panel)
                    // The handle fills the gap before the panel. As an overlay it gets
                    // the pointer; as a clear view in the stack the drag never arrived.
                    .overlay(alignment: .leading) {
                        resizeHandle.offset(x: -Metrics.panelGap)
                    }
                    .padding(.leading, Metrics.panelGap)
                    .padding([.trailing, .bottom], Metrics.panelInset)
                    // The panel slides in from the trailing edge while the queue
                    // narrows to make room; with Reduce Motion it only fades.
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        // Scoped to the inspector toggle: every caller (bar button, ⌥⌘I, double-click)
        // gets the same motion, and nothing else in the window animates with it.
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .snappy(duration: 0.28), value: model.ui.showInspector)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
    }

    private var resizeHandle: some View {
        Color.clear
            .frame(width: Metrics.panelGap)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { drag in
                    let start = dragStartWidth ?? clamped(preferredWidth)
                    dragStartWidth = start
                    preferredWidth = clamped(start - drag.translation.width)
                }
                .onEnded { _ in dragStartWidth = nil })
            .accessibilityHidden(true)
    }
}

private struct ContentArea: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.queue.isEmpty {
                EmptyStateView()
            } else if model.queue.items.isEmpty {
                ScanningProgressView()
            } else {
                QueueTableView()
            }
        }
        // No implicit animation here: animating the empty state → table swap
        // would also animate hundreds of row insertions during large adds.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !model.queue.isEmpty { SummaryBar() }
        }
    }
}

private struct ScanningProgressView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let found = model.queue.scans.reduce(0) { $0 + $1.filesFound }
        VStack(spacing: 12) {
            ProgressView()
            Text("Looking for images…").font(.headline)
            Text("\(Formatting.count(found)) found so far").monospacedDigit().foregroundStyle(.secondary)
            Button("Stop Scanning") { model.queue.cancelScans() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.body.weight(.medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .studioGlass()
            .accessibilityAddTraits(.isStaticText)
            .onAppear { AccessibilityNotification.Announcement(text).post() }
    }
}

/// Keeps `AppModel.selectionStatus` current: recomputed when the selection or
/// the queue changes (state changes arrive throttled), outside any view body.
private struct SelectionStatusTracker: View {
    let model: AppModel

    private struct Key: Equatable {
        var selection: Set<UUID>
        var structure: Int
        var state: Int
    }

    var body: some View {
        Color.clear
            .onChange(of: Key(selection: model.ui.selection, structure: model.queue.structureRevision,
                              state: model.queue.stateRevision), initial: true) {
                model.refreshSelectionStatus()
            }
    }
}

import DietImageKit
import SwiftUI

/// The source list, drawn directly on the window's translucent material: always
/// visible, with no surface or divider of its own.
struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: NavigationMetrics.rowSpacing) {
                NavigationHeading(title: "Queue")
                ForEach(QueueFilter.allCases) { filter in
                    NavigationRow(title: filter.title, symbol: filter.symbolName, count: model.queue.count(for: filter),
                                  isSelected: model.ui.sidebarSelection == .filter(filter)) {
                        model.ui.sidebarSelection = .filter(filter)
                    }
                    .accessibilityIdentifier("sidebar.\(filter.rawValue)")
                }

                if !model.folders.folders.isEmpty {
                    NavigationHeading(title: "Authorized Folders").padding(.top, NavigationMetrics.sectionGap)
                    ForEach(model.folders.folders) { folder in
                        NavigationRow(title: folder.name, symbol: folder.isStale ? "folder.badge.questionmark" : "folder",
                                      iconColor: folder.isStale ? Theme.warning : nil, isSelected: false) {
                            add(folder)
                        }
                        .help(folder.isStale ? "Access expired. Choose the folder again in Settings ▸ Files & Recovery."
                              : Formatting.abbreviatePath(folder.displayPath))
                    }
                }
            }
            .padding(.horizontal, NavigationMetrics.outerInset)
            .padding(.top, Metrics.trafficLightsInset)
            .padding(.bottom, NavigationMetrics.outerInset)
        }
        .scrollIndicators(.never)
    }

    /// Remembered folders are actions, not destinations: choosing one adds it
    /// to the queue and returns the sidebar to All Items.
    private func add(_ folder: AuthorizedFolder) {
        model.ui.sidebarSelection = .filter(.all)
        Task {
            if let url = await model.folders.beginAccess(folder) {
                model.queue.add([url])
            } else {
                model.ui.alert = AppAlert(title: "Access to “\(folder.name)” expired",
                                          message: "Choose the folder again in Settings ▸ Files & Recovery to restore access.")
            }
        }
    }
}

import DietImageKit
import SwiftUI

/// The compact Macloving navigation scale, shared by the main sidebar and the
/// Settings category list: 13 pt labels, 14 pt symbols in an 18 pt column, an
/// 8 pt icon-to-label gap, 28 pt rows with 8 pt corners, 12 pt outer inset,
/// and 11 pt semibold headings and counts.
enum NavigationMetrics {
    static let rowHeight: CGFloat = 28
    static let rowCorner: CGFloat = 8
    static let iconSize: CGFloat = 14
    static let iconColumn: CGFloat = 18
    static let iconGap: CGFloat = 8
    static let rowPadding: CGFloat = 10
    static let outerInset: CGFloat = 12
    static let rowSpacing: CGFloat = 2
    static let sectionGap: CGFloat = 14
}

/// A section heading in a navigation list.
struct NavigationHeading: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, NavigationMetrics.rowPadding)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One navigation row: symbol, label and an optional count. The selected row
/// sits on regular (untinted) glass; hover shows the shared hover fill. The
/// whole row is the button.
struct NavigationRow: View {
    let title: String
    let symbol: String
    var iconColor: Color?
    var count: Int?
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: NavigationMetrics.rowCorner, style: .continuous)
        Button(action: action) {
            HStack(spacing: NavigationMetrics.iconGap) {
                Image(systemName: symbol)
                    .font(.system(size: NavigationMetrics.iconSize))
                    .foregroundStyle(iconColor ?? (isSelected ? Color.accentColor : Color.secondary))
                    .frame(width: NavigationMetrics.iconColumn)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let count, count > 0 {
                    Text(Formatting.count(count))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, NavigationMetrics.rowPadding)
            .frame(height: NavigationMetrics.rowHeight)
            .background {
                if isSelected {
                    shape.fill(.clear).glassEffect(.regular.interactive(), in: shape)
                } else if isHovered {
                    shape.fill(Theme.hoverFill)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

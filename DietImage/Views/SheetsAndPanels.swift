import AppKit
import DietImageKit
import SwiftUI

/// Explains a macOS access refusal and offers the narrowest fix. Full Disk
/// Access is never suggested.
struct PermissionRecoverySheet: View {
    let issue: PermissionIssue
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.system(size: 34))
                    .foregroundStyle(Theme.warning)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }

            explanationBlock(heading: "What Diet Image tried", text: attempted)
            explanationBlock(heading: "Why macOS blocked it", text: reason)
            explanationBlock(heading: "The access needed", text: needed)

            VStack(alignment: .leading, spacing: 6) {
                Text("If the folder is protected (Desktop, Documents, Downloads or a removable volume):")
                    .font(.body.weight(.medium))
                Text("Open System Settings ▸ Privacy & Security ▸ Files & Folders, find Diet Image, and allow the matching location. You can turn it off there at any time to revoke access.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Label("Full Disk Access is not needed for Diet Image.", systemImage: "checkmark.shield")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))

            Text("Remembered folders can be removed any time in Settings ▸ Files & Recovery.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack {
                Button("Open Files & Folders Settings") { openFilesAndFoldersSettings() }
                Spacer()
                Button("Not Now", role: .cancel) {
                    model.queue.permissionIssue = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(primaryTitle) {
                    let current = issue
                    dismiss()
                    model.resolvePermission(current)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("permission.choose")
            }
        }
        .padding(24)
        .frame(width: 520)
        .accessibilityIdentifier("permissionSheet")
    }

    private func explanationBlock(heading: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(heading).font(.body.weight(.semibold))
            Text(text).font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var name: String { issue.location.lastPathComponent }

    private var title: String {
        switch issue.kind {
        case .folderWriteAccess: "Diet Image needs permission to save beside your originals"
        case .readAccess: "Diet Image can't open “\(name)”"
        case .exportFolder: "Diet Image can't write to the export folder"
        }
    }

    private var attempted: String {
        switch issue.kind {
        case .folderWriteAccess: "Create optimized copies (such as photo.min.jpg) inside “\(name)” for \(issue.itemIDs.count) image(s)."
        case .readAccess: "Read “\(name)” to optimize it."
        case .exportFolder: "Write optimized copies into “\(name)”."
        }
    }

    private var reason: String {
        switch issue.kind {
        case .folderWriteAccess:
            "You gave Diet Image the individual files, not their folder. The App Sandbox only lets Diet Image create new files in folders you choose."
        case .readAccess:
            "Access granted when the file was added is no longer valid, for example because it moved or Diet Image relaunched."
        case .exportFolder:
            "The saved permission for the export folder expired or the folder moved."
        }
    }

    private var needed: String {
        switch issue.kind {
        case .folderWriteAccess: "Access to “\(name)” only. Choose that folder in the next panel."
        case .readAccess: "Access to this one file. Choose it again in the next panel."
        case .exportFolder: "Access to the export folder only. Choose it again in the next panel."
        }
    }

    private var primaryTitle: String {
        issue.kind == .readAccess ? "Choose File…" : "Choose “\(name)”…"
    }

    private func openFilesAndFoldersSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }
}

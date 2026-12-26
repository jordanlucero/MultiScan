//
//  SchemaRecoveryView.swift
//  MultiScan
//
//  Shown instead of the app when the store can't be used: container creation failed, or the data was written by a newer app version.
//

import SwiftUI

// MARK: - Recovery View

struct SchemaRecoveryView: View {
    let state: RecoveryState
    /// Deletes the store. Returns whether that worked.
    let onReset: () -> Bool

    @State private var showResetConfirmation = false
    /// The store, or part of it, couldn't be deleted. The screen says so and the button stays, to try again.
    @State private var resetFailed = false
    /// The store was deleted. The container is created once per process, so nothing more can happen in this one: the screen says so, instead of staying exactly as it was — which read as "nothing happened".
    @State private var didReset = false

    var body: some View {
        if didReset {
            resetConfirmation
        } else {
            recovery
        }
    }

    private var resetConfirmation: some View {
        VStack(spacing: 24) {
            RecoveryHeader(iconName: "checkmark.circle", iconColor: .green, title: "Data Reset")
            #if os(macOS)
            Text("Quit and reopen MultiScan to continue.")
                .foregroundStyle(.secondary)
            Button("Quit MultiScan") { NSApp.terminate(nil) }
                .buttonStyle(.borderedProminent)
            #else
            Text("Close and reopen MultiScan to continue.")
                .foregroundStyle(.secondary)
            #endif
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .scrollingWhenTall()
    }

    private var recovery: some View {
        VStack(spacing: 32) {
            // Icon and title
            RecoveryHeader(iconName: state.iconName, iconColor: state.iconColor, title: state.title)

            // Description of what went wrong
            RecoveryDescription(description: state.description, technicalDetail: state.technicalDetail)

            // Action buttons
            RecoveryActions(state: state) {
                showResetConfirmation = true
            }

            if resetFailed {
                Text("MultiScan couldn’t delete all of the data on this device. Please close and reopen MultiScan and try again.")
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .confirmationDialog(
            Text("Reset All Data?"),
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All Data", role: .destructive) {
                didReset = onReset()
                resetFailed = !didReset
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.resetMessage(syncEnabled: SchemaVersioning.isICloudSyncEnabled, hasBeenMirrored: SchemaVersioning.hasBeenMirrored()))
        }
        .scrollingWhenTall()
    }

    /// What a reset deletes and what it doesn't. Only this device's store goes: what is in iCloud and on other devices stays, and with sync on it comes back at the next launch.
    /// - Parameters:
    ///   - syncEnabled: the setting, because it is what the next launch goes by.
    ///   - hasBeenMirrored: whether there can be anything in iCloud (`SchemaVersioning.hasBeenMirrored`).
    static func resetMessage(syncEnabled: Bool, hasBeenMirrored: Bool) -> LocalizedStringResource {
        if syncEnabled {
            "This will delete all projects and pages on this device. Projects in iCloud and on your other devices are not deleted, and will download again when you reopen MultiScan. Anything that hasn’t been uploaded to iCloud can’t be recovered."
        } else if hasBeenMirrored {
            "This will delete all projects and pages on this device. Projects in iCloud and on your other devices are not deleted. Anything that hasn’t been uploaded to iCloud can’t be recovered."
        } else {
            "This will permanently delete all your projects and pages. This can’t be undone."
        }
    }
}

private extension View {
    /// Centered as long as it fits the screen, and scrolling when it doesn't: at a large text size, or on an iPhone held sideways. It is the only screen the app has then, so its text and buttons must be within reach. On the Mac the window is never smaller than its content.
    @ViewBuilder
    func scrollingWhenTall() -> some View {
        #if os(iOS)
        ScrollView {
            frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        #else
        self
        #endif
    }
}

// MARK: - Header Section

struct RecoveryHeader: View {
    let iconName: String
    let iconColor: Color
    let title: LocalizedStringResource

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: iconName)
                .font(.system(size: 56))
                .foregroundStyle(iconColor)

            Text(title)
                .font(.title)
                .fontWeight(.bold)
                .multilineTextAlignment(.center)
        }
    }
}

// MARK: - Description Section

struct RecoveryDescription: View {
    let description: LocalizedStringResource
    let technicalDetail: String?

    var body: some View {
        VStack(spacing: 12) {
            Text(description)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let technicalDetail {
                Text(technicalDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

// MARK: - Action Section

struct RecoveryActions: View {
    let state: RecoveryState
    let onRequestReset: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            // Incompatible data: updating the app is the way out. A failed load has no in-process retry (the container is created once per launch), so it offers only the secondary actions.
            if case .incompatible = state {
                Link(destination: URL(string: "itms-apps://apps.apple.com/updates")!) {
                    Label {
                        Text("Open App Store")
                    } icon: {
                        Image(systemName: "arrow.down.circle")
                    }
                }
                .buttonStyle(.borderedProminent)
            }

            // Secondary actions: side by side, or one above the other when large text needs the width.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { secondaryActions }
                VStack(spacing: 12) { secondaryActions }
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private var secondaryActions: some View {
        Button(role: .destructive) {
            onRequestReset()
        } label: {
            Label {
                Text("Reset All Data")
            } icon: {
                Image(systemName: "trash")
            }
        }

        Link(destination: URL(string: "https://github.com/jordanlucero/MultiScan/issues")!) {
            Label {
                Text("Report Issue")
            } icon: {
                Image(systemName: "exclamationmark.bubble")
            }
        }
    }
}

// MARK: - Recovery State

/// Represents what went wrong and determines the UI shown.
enum RecoveryState {
    /// Data was written by a newer app version.
    case incompatible(version: Int)

    /// Container failed to load for other reasons.
    case failed(error: String)

    var iconName: String {
        switch self {
        case .incompatible:
            return "arrow.down.app.dashed"
        case .failed:
            return "exclamationmark.triangle"
        }
    }

    var iconColor: Color {
        switch self {
        case .incompatible:
            return .orange
        case .failed:
            return .red
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .incompatible:
            return "Update Required"
        case .failed:
            return "Unable to Load Data"
        }
    }

    var description: LocalizedStringResource {
        switch self {
        case .incompatible:
            return "Your projects were last modified by a newer version of MultiScan. Please update the app on this device."
        case .failed:
            return "MultiScan was unable to load your projects due to an unexpected error."
        }
    }

    var technicalDetail: String? {
        switch self {
        case .incompatible(let version):
            return String(localized: "Data from version: \(version), Supported: \(SchemaVersioning.currentVersion)")
        case .failed(let error):
            return error
        }
    }
}

// MARK: - Previews

#Preview("Incompatible Data") {
    SchemaRecoveryView(state: .incompatible(version: 999), onReset: { true })
}

#Preview("Load Failed") {
    SchemaRecoveryView(state: .failed(error: "NSError Code=123456 \"Example error.\""), onReset: { false })
}

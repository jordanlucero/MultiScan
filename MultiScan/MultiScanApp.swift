//
//  MultiScanApp.swift
//  MultiScan
//
//  Created by Jordan Lucero on 5/23/25.
//

import SwiftUI
import SwiftData
import AppIntents

// MARK: - Focused Values

/// Scene-scoped values the menu bar commands (`MultiScanCommands`) read from whichever review view has focus. `@Entry` synthesizes the key type and the `get`/`set` accessors — don't use `FocusedValueKey` conformances here.
///
/// A `FocusedValues` entry always defaults to `nil`, so every one of these must be declared with an `Optional` type and no initializer.
extension FocusedValues {
    /// The focused review view's navigation model (project, current page, page order, undo).
    @Entry var navigationState: NavigationState?

    /// The focused page's text editing controller (Format menu, save-before-export).
    @Entry var pageTextController: PageTextController?

    /// The focused view's zoom bridge (View menu, ⌘+/⌘−/⌘0).
    @Entry var imageZoomController: ImageZoomController?

    // Sheet/panel toggles driven by menu commands.
    @Entry var showExportPanel: Binding<Bool>?
    @Entry var showAddFromPhotos: Binding<Bool>?
    @Entry var showAddFromFiles: Binding<Bool>?
    @Entry var showFindNavigator: Binding<Bool>?
    @Entry var showDeletePageConfirmation: Binding<Bool>?
    @Entry var showArtworkCapture: Binding<Bool>?
    @Entry var showDigest: Binding<Bool>?
    @Entry var showPageNumbering: Binding<Bool>?
    #if DEBUG
    @Entry var showFootnotes: Binding<Bool>?
    #endif
    /// iOS only: the Progress popover. (On the Mac progress has a window of its own, which the command opens directly.)
    @Entry var showProgress: Binding<Bool>?

    /// What the focused review view can do for a page: Smart Separate (page or project), rejoin, read the text again (Edit and File menus).
    @Entry var pageActions: PageActions?

    /// Home's selection of projects and what the menu bar can do with it (select all, export, combine, delete). Set while Home is the window in front; `nil` in a project.
    @Entry var homeSelection: HomeSelectionCommands?
}

// MARK: - App Entry Point

@main
struct MultiScanApp: App {
    /// Set when the store can't be used: container creation failed, or the data was written by a newer app version. Shows `SchemaRecoveryView` instead of the app.
    @State private var recoveryState: RecoveryState?

    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Build the container first so the load-state check sees the real outcome.
        // The SwiftData + CloudKit setup, schema initialization, and versioning are documented in AppModelContainer and SchemaVersioning.
        _ = AppModelContainer.shared
        _recoveryState = State(initialValue: Self.initialRecoveryState())

        // App Intents: entity queries and intents resolve these through `@Dependency`.
        // (`add(dependency:)` takes a Sendable autoclosure, so the main-actor singletons are read here first.)
        let router = AppRouter.shared
        let store = ProjectStore.shared
        AppDependencyManager.shared.add(dependency: router)
        AppDependencyManager.shared.add(dependency: store)

        // TextKit 2: artwork captures and tables in page text are rendered by registered view providers.
        InlineAttachmentViewProviders.registerAll()

        // Spotlight: reconcile after saves / remote changes.
        if !AppModelContainer.isHostingTestsOrCanvas {
            SpotlightIndexer.installTriggers()
            // Exported files left over from earlier runs.
            Task(priority: .utility) { await ExportFile.removeStaleInBackground() }
        }
    }

    private static func initialRecoveryState() -> RecoveryState? {
        if let error = AppModelContainer.creationError {
            return .failed(error: error)
        }
        if case .newerThanApp(let version) = AppModelContainer.preLoadCheckResult {
            return .incompatible(version: version)
        }
        return nil
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let recoveryState {
                    SchemaRecoveryView(state: recoveryState, onReset: AppModelContainer.resetStore)
                } else {
                    ContentView()
                }
            }
            #if os(macOS)
            .windowToolbarFullScreenVisibility(.onHover)
            #endif
            .task {
                // Post-load validation and self-healing. Skipped when already in recovery (and under test, where the store is a throwaway).
                guard recoveryState == nil, !AppModelContainer.isHostingTestsOrCanvas else { return }
                // Once per process, not once per window: this task runs again for every window that opens.
                guard AppModelContainer.claimPostLoadMaintenance() else { return }
                if let newerVersion = await AppModelContainer.performPostLoadMaintenance() {
                    recoveryState = .incompatible(version: newerVersion)
                } else {
                    // After validation and self-healing: imports this device was in the middle of carry on.
                    ProjectImportPipeline.shared.resumeInterruptedImports()
                }
            }
            .environment(AppRouter.shared)
            .onChange(of: scenePhase) { _, phase in
                // Foregrounding is the reliable moment to pick up changes synced while inactive.
                if phase == .active, !AppModelContainer.isHostingTestsOrCanvas {
                    Task { await SpotlightIndexer.shared.scheduleReconcile() }
                }
            }
        }
        .modelContainer(AppModelContainer.shared)
        .commands {
            MultiScanCommands()
        }

        #if os(macOS)
        // ⚠️ WORKAROUND: custom Window instead of the native `Settings` scene — see SettingsView.swift.
        Window("MultiScan Settings", id: "settings") {
            SettingsView()
                .frame(width: 650, height: 400)
        }
        .windowResizability(.contentSize)
        .commandsRemoved()

        // Review progress for whichever project is in front, in a small floating window: View ▸ Show Progress, or drag the Progress popover off the toolbar. See ProgressWindow.swift.
        UtilityWindow("Progress", id: ProgressWindow.id) {
            ProgressWindowView()
        }
        .windowResizability(.contentSize)
        // ⚠️ The scene's own View-menu item comes out as a disabled "Show Window" (macOS 27.3): `ProgressWindowCommand` stands in for it.
        .commandsRemoved()
        #endif
    }
}

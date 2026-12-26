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

/// Scene-scoped values the menu bar commands (`MultiScanCommands`) read from whichever review view has focus. `@Entry` synthesizes the key type and the `get`/`set` accessors — don't use `FocusedValueKey` conformances here. (`focusSearch`, a closure, has one, in `MultiScanCommands.swift`.)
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
    #if DEBUG
    @Entry var showFootnotes: Binding<Bool>?
    #endif
    /// iOS only: the Progress popover. (On the Mac progress has a window of its own, which the command opens directly.)
    @Entry var showProgress: Binding<Bool>?

    /// What the focused review view can do for a page: separate, rejoin, read the text again (Scan menu), and open Project Options (File menu).
    @Entry var pageActions: PageActions?

    /// Home's selection of projects and what the menu bar can do with it (select all, export, read in Digest, combine, delete). Set while Home is the window in front; `nil` in a project.
    @Entry var homeSelection: HomeSelectionCommands?
}

// MARK: - App Entry Point

@main
struct MultiScanApp: App {
    /// Set when the store couldn't be used at launch: container creation failed, or the data was written by a newer app version. (Newer data can also turn up later: `RootView`.)
    private let launchProblem: RecoveryState?

    @Environment(\.scenePhase) private var scenePhase

    #if os(macOS)
    /// Asks before the app quits with changes that can't be saved.
    @NSApplicationDelegateAdaptor private var quitGuard: QuitGuard
    #endif

    init() {
        // Build the container first so the load-state check sees the real outcome.
        // The SwiftData + CloudKit setup, schema initialization, and versioning are documented in AppModelContainer and SchemaVersioning.
        _ = AppModelContainer.shared
        launchProblem = Self.problemAtLaunch()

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
            // Which projects are still coming down from iCloud, and what a download brought.
            CloudSyncMonitor.shared.start()
            StoreSaveStatus.shared.follow(AppModelContainer.shared.mainContext)
            // Copies of scans that an import left behind when the app ended in the middle of it. Called here, before anything can be imported.
            ImportScratch.removeLeftovers()
            // Exported files left over from earlier runs.
            Task(priority: .utility) { await ExportFile.removeStaleInBackground() }
        }
    }

    private static func problemAtLaunch() -> RecoveryState? {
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
            RootView(launchProblem: launchProblem)
            #if os(macOS)
            .windowToolbarFullScreenVisibility(.onHover)
            #endif
            .task {
                // Post-load validation and self-healing. Skipped when already in recovery (and under test, where the store is a throwaway).
                guard launchProblem == nil, !AppModelContainer.isHostingTestsOrCanvas else { return }
                // Once per process, not once per window: this task runs again for every window that opens.
                guard AppModelContainer.claimPostLoadMaintenance() else { return }
                await AppModelContainer.performPostLoadMaintenance()
                // After validation and self-healing: imports this device was in the middle of carry on.
                guard AppModelContainer.isStoreUsable else { return }
                ProjectImportPipeline.shared.resumeInterruptedImports()
            }
            .environment(AppRouter.shared)
            .onChange(of: scenePhase) { _, phase in
                // Foregrounding is the reliable moment to pick up changes synced while inactive.
                if phase == .active, !AppModelContainer.isHostingTestsOrCanvas {
                    AppModelContainer.checkForNewerData()
                    Task { await SpotlightIndexer.shared.scheduleReconcile() }
                }
            }
        }
        .modelContainer(AppModelContainer.shared)
        #if os(macOS)
        // Without this a new window is 900 × 450, SwiftUI's own default: nothing in `ContentView` asks for a size. This is the whole window, title bar included, and fits a 14-inch MacBook Pro with the Dock showing. On a smaller screen macOS shrinks it to the space there is (measured on macOS 27.4), so it needs no check of the display. A window that is restored keeps the size it had.
        .defaultSize(width: 1130, height: 846)
        #endif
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

        // File ▸ Project Options…: a window for each project, by its `uuid`. See ProjectOptionsView.swift. Never opened by itself, neither at launch nor among the windows that come back.
        WindowGroup("Project Options", id: ProjectOptionsWindow.id, for: UUID.self) { $projectID in
            ProjectOptionsWindowView(projectID: projectID)
                .frame(width: 680, height: 480)
        }
        .modelContainer(AppModelContainer.shared)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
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

// MARK: - Root View

/// What a window shows: the app, or `SchemaRecoveryView` when the store can't be used. A view of its own so that every window follows `LibraryStatus`: data from a newer version can arrive from iCloud at any time, and the review view has to go away the moment it does.
private struct RootView: View {
    let launchProblem: RecoveryState?

    private let library = LibraryStatus.shared

    var body: some View {
        if let problem = launchProblem ?? library.newerVersion.map({ .incompatible(version: $0) }) {
            SchemaRecoveryView(state: problem, onReset: AppModelContainer.resetStore)
        } else {
            ContentView()
        }
    }
}

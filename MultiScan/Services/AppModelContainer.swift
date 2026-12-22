//
//  AppModelContainer.swift
//  MultiScan
//
//  Process-wide SwiftData container. Lives outside the SwiftUI environment so App Intents, entity queries, and the Spotlight indexer can reach the same store the UI uses.
//

import Foundation
import SwiftData
import CoreData

enum AppModelContainer {
    /// Message captured when container creation failed. `MultiScanApp` shows recovery UI when set.
    static var creationError: String?

    /// Result of the pre-load schema version check (UserDefaults-based, survives DB corruption).
    static var preLoadCheckResult: PreLoadCheckResult = .compatible

    /// Whether `shared` is the user's library and this build may use it. `false` when the store couldn't be loaded (`shared` is then an empty in-memory stand-in) and when it was written by a newer build. The recovery screen keeps the *interface* away from the store in those cases; this is for everything that reaches the store from outside the view tree — App Intents, the Spotlight reconcile — which would otherwise create projects that vanish at quit, or take an empty stand-in to mean every project was deleted and wipe the index.
    private(set) static var isStoreUsable = true

    /// Where the on-disk store is (or would be). Recorded before the container is created, because `shared` is an in-memory stand-in when creation fails — and that is exactly when "Reset All Data" has to find the real store.
    private(set) static var storeURL: URL?

    /// Unit tests run inside the app (`TEST_HOST`). For what tests alone need (Apple Vision as the engine, whatever this machine's settings say); the guard on side effects is `isHostingTestsOrCanvas`.
    nonisolated static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil

    /// Xcode's canvas — previews and `#Playground`s (the Apple Intelligence playgrounds) — runs this app's own executable as its host, so `App.main()` and `MultiScanApp.init` run there too. Before this check the host opened the user's real library, with CloudKit mirroring when sync is on, beside the MultiScan that may be running at the same time, and kept it open for as long as the canvas was up.
    ///
    /// The host has the Debug build's bundle identifier and path, and it shows up as a running app with no window and a menu bar without File or Edit. Opening one of its menus crashed inside AppKit, building the menu's window (macOS 27.3; the crash report names `PreviewShellMac` and has `libPlaygrounds.dylib` loaded). That is Xcode's process and nothing here can prevent it. This check only keeps the host away from the user's data. Opening MultiScan from the Dock or Spotlight while the canvas is up brings this process forward instead of starting the app, which is how its menus come to be clicked: close the canvas, or run from Xcode (⌘R), which starts an instance of its own.
    nonisolated static let isRunningInCanvas = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != nil
        || ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PLAYGROUNDS"] != nil

    /// This process is the app hosting something else, either a test bundle or Xcode's canvas. The launch sequence must not touch the user's real store, Spotlight index, share inbox, import journal, or shortcut parameters. Checked by every side effect that reaches outside the process.
    nonisolated static let isHostingTestsOrCanvas = isRunningTests || isRunningInCanvas

    /// The one container for the process. Created lazily on first access; `MultiScanApp.init` touches it first so the load-state check observes the real outcome.
    static let shared: ModelContainer = {
        if isHostingTestsOrCanvas {
            return previewContainer()
        }

        // Pre-load version check — runs BEFORE the container so it survives database corruption.
        let preLoadResult = SchemaValidationService.checkPreLoadCompatibility()
        preLoadCheckResult = preLoadResult

        if case .newerThanApp(let version) = preLoadResult {
            print("⚠️ Schema Warning: Data was written by schema version \(version), " +
                  "but this app only supports version \(SchemaVersioning.currentVersion)")
            isStoreUsable = false
        }

        // iCloud sync is opt-in (Settings > Import and Storage) and fixed for the process lifetime.
        let iCloudSyncEnabled = SchemaVersioning.isICloudSyncEnabled
        print(iCloudSyncEnabled ? "☁️ iCloud sync ENABLED" : "☁️ iCloud sync DISABLED")

        // ⚠️ `groupContainer: .none` is load-bearing. The default (`.automatic`) relocates the store into the App Group container as soon as the app has an app-group entitlement (it does, for the share extension's inbox) — away from the user's existing data.
        let modelConfiguration = ModelConfiguration(
            isStoredInMemoryOnly: false,
            groupContainer: .none,
            cloudKitDatabase: iCloudSyncEnabled
                ? .private("iCloud.co.jservices.MultiScan")
                : .none
        )
        storeURL = modelConfiguration.url

        // A store this build is too old for is not opened at all: the "Update Required" screen is all that shows, and nothing — not a migration to this build's older model, not CloudKit mirroring, not an intent — gets to touch the newer data. (`storeURL` is recorded above, so Reset All Data still finds it.)
        if case .newerThanApp = preLoadResult {
            return previewContainer()
        }

        #if DEBUG
        if iCloudSyncEnabled {
            initializeCloudKitSchemaIfRequested(configuration: modelConfiguration)
        }
        #endif

        do {
            let container = try ModelContainer(
                for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
                configurations: modelConfiguration
            )
            SchemaValidationService.recordSuccessfulLoad()
            return container
        } catch {
            // Don't crash: remember the error (recovery UI) and fall back to an in-memory container.
            creationError = String(localized: "Failed to load data: \(error.localizedDescription)")
            isStoreUsable = false
            print("ModelContainer creation failed: \(error)")
            return previewContainer()
        }
    }()

    // MARK: - Post-load maintenance

    /// Runs once the UI is up: validates the store against `SchemaMetadata` (catching data CloudKit synced from a newer build), self-heals minor integrity issues, backfills identity/plain-text columns, refreshes App Shortcuts, and brings the Spotlight index up to date.
    /// - Returns: the newer schema version found in the store, if any — the caller shows the "Update Required" screen.
    static func performPostLoadMaintenance() async -> Int? {
        let context = shared.mainContext

        let issues = await SchemaValidationService.validatePostLoad(context: context)

        for issue in issues {
            if case .newerSchemaVersion(let stored, _) = issue {
                // Data from a newer build has synced in. From here on the store is off limits to intents and the indexer, and the pre-load gate remembers it — so the next launch stops before the store is opened, not after another round of loading, mounting the interface and draining the share inbox.
                isStoreUsable = false
                SchemaValidationService.recordNewerVersion(stored)
                return stored
            }
        }

        if issues.contains(where: { !$0.isCritical }) {
            let unfixable = SchemaValidationService.attemptSelfHeal(issues: issues, context: context)
            if !unfixable.isEmpty {
                print("Some integrity issues could not be auto-fixed: \(unfixable.map { $0.description })")
            }
        }

        await ProjectMaintenance.backfillIdentityAndPlainText(context: context)
        MultiScanShortcuts.updateAppShortcutParameters()
        await SpotlightIndexer.shared.scheduleReconcile()
        return nil
    }

    /// Deletes the on-disk store and clears the version gate. The user must relaunch afterwards.
    ///
    /// Goes by `storeURL`, never by `shared.configurations`: after a failed load `shared` is the in-memory fallback, whose URL is `/dev/null`.
    static func resetStore() {
        _ = shared // makes sure the store's location has been worked out
        if let storeURL {
            SchemaValidationService.resetDatabase(containerURL: storeURL)
        }
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: SchemaVersioning.userDefaultsKey)

        // What was kept *about* the deleted projects goes with them: imports to resume, the notes on projects and pages waiting to be repaired — and the Spotlight index, which holds every page's text and was otherwise only cleared if a later reconcile happened to run. (The reconcile that follows `reindexAll` does nothing while the store is unusable; the index is simply emptied.)
        ImportJournal.removeAll(from: defaults)
        defaults.removeObject(forKey: SchemaValidationService.documentQuarantineKey)
        defaults.removeObject(forKey: SchemaValidationService.orphanQuarantineKey)
        if !isHostingTestsOrCanvas {
            Task { await SpotlightIndexer.shared.reindexAll() }
        }
    }

    // MARK: - Once per process

    private static var hasStartedPostLoadMaintenance = false

    /// `true` the first time it is asked, `false` ever after. The post-load pass (validation, self-healing, picking interrupted imports up again) is launched from the root view's `.task`, which runs for **every window** — a second window, or the window reopened from the Dock while an import carries on — and none of it may run twice: healing page numbers under a running import, or "resuming" an import that never stopped.
    static func claimPostLoadMaintenance() -> Bool {
        guard !hasStartedPostLoadMaintenance else { return false }
        hasStartedPostLoadMaintenance = true
        return true
    }

    #if DEBUG
    /// Pushes the current model layer to the CloudKit **development** environment, and validates it for CloudKit compatibility along the way.
    ///
    /// **Opt-in via the `-initializeCloudKitSchema` launch argument.** It uploads a representative record for every type and field and then deletes them, which is slow and blocks other CloudKit operations; Apple's guidance is not to run it on ordinary launches. Run it after changing the model, then promote the development schema in the CloudKit Console.
    private static func initializeCloudKitSchemaIfRequested(configuration: ModelConfiguration) {
        guard ProcessInfo.processInfo.arguments.contains("-initializeCloudKitSchema") else { return }

        do {
            // The container must be deallocated before SwiftData opens the same store.
            try autoreleasepool {
                let description = NSPersistentStoreDescription(url: configuration.url)
                description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(
                    containerIdentifier: "iCloud.co.jservices.MultiScan"
                )
                // Synchronous load so the store is ready before initializing the schema.
                description.shouldAddStoreAsynchronously = false

                guard let model = NSManagedObjectModel.makeManagedObjectModel(
                    for: [Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self]
                ) else {
                    print("⚠️ CloudKit schema init: could not build the managed object model")
                    return
                }

                let container = NSPersistentCloudKitContainer(name: "MultiScan", managedObjectModel: model)
                container.persistentStoreDescriptions = [description]

                var loadError: Error?
                container.loadPersistentStores { _, error in loadError = error }
                if let loadError { throw loadError }

                try container.initializeCloudKitSchema()

                if let store = container.persistentStoreCoordinator.persistentStores.first {
                    try container.persistentStoreCoordinator.remove(store)
                }
            }
            print("☁️ CloudKit development schema initialized — promote it in the CloudKit Console")
        } catch {
            // Never block launch on this: it's a development tool, and the model validation error it throws is exactly what we want to read in the console.
            print("⚠️ CloudKit schema init failed: \(error)")
        }
    }
    #endif
}

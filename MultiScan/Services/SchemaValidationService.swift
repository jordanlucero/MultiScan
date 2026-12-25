//
//  SchemaValidationService.swift
//  MultiScan
//
//  Validates data integrity and performs self-healing for minor issues.
//
//
//  This service ensures data consistency and handles schema version checking:
//  1. Pre-load checks (before ModelContainer creation)
//  2. Post-load validation (after container loads successfully)
//  3. Integrity validation (document/page consistency)
//  4. Self-healing for minor fixable issues
//
//  Minor issues are automatically fixed without user intervention:
//  - totalPages mismatch → recalculate from actual page count
//  - pageNumber gaps → renumber sequentially
//
//  Critical issues require user action:
//  - Data from newer app version (can't safely modify)
//  - Corrupted database file
//

import Foundation
import SwiftData
import CoreData

// MARK: - Validation Service

/// Service for schema version checking and data integrity validation. Main-actor isolated (the default): it works on the main model context.
enum SchemaValidationService {

    // MARK: - Pre-Load Checks

    /// Checks schema compatibility BEFORE attempting to load the ModelContainer.
    ///
    /// This check uses UserDefaults, which survives database corruption.
    /// Call this before creating the ModelContainer to catch incompatibilities early.
    ///
    /// - Returns: Result indicating compatibility status
    static func checkPreLoadCompatibility() -> PreLoadCheckResult {
        let storedVersion = UserDefaults.standard.integer(forKey: SchemaVersioning.userDefaultsKey)
        // 0 means a fresh install or pre-versioning data; both load normally and rely on the post-load integrity pass.
        if storedVersion > SchemaVersioning.currentVersion {
            return .newerThanApp(storedVersion: storedVersion)
        }
        return .compatible
    }

    /// Records the current schema version after successful container load.
    ///
    /// **Raises the stored version only, never lowers it.** This is the gate that's meant to survive database corruption, so it must not erase evidence that the store has seen a newer app. It used to write its own version unconditionally: a build at 2 overwrote a stored 3, so "Update Required" appeared exactly once, and the next launch let the older build write over the newer data.
    static func recordSuccessfulLoad() {
        let defaults = UserDefaults.standard
        let stored = defaults.integer(forKey: SchemaVersioning.userDefaultsKey)
        guard SchemaVersioning.currentVersion > stored else { return }
        defaults.set(SchemaVersioning.currentVersion, forKey: SchemaVersioning.userDefaultsKey)
    }

    /// Records that the store holds data from schema `version`, found after loading (it arrived over iCloud). Raises the pre-load gate so the next launch stops *before* opening the store. Like `recordSuccessfulLoad`, it only ever raises.
    static func recordNewerVersion(_ version: Int, defaults: UserDefaults = .standard) {
        guard version > defaults.integer(forKey: SchemaVersioning.userDefaultsKey) else { return }
        defaults.set(version, forKey: SchemaVersioning.userDefaultsKey)
    }

    // MARK: - Post-Load Validation

    /// Validates the container after successful load.
    ///
    /// Checks the SchemaMetadata records and runs integrity validation.
    /// Returns the issues found; minor ones are auto-fixed by `attemptSelfHeal`.
    /// - Parameters:
    ///   - syncEnabled: whether iCloud sync is on (the default reads the setting). With sync on, repairs wait — see `mayHeal`. With sync off in a store that has been in iCloud, there are none — see `repairsAreOnHold`.
    ///   - defaults: where the "first seen wrong" notes are kept, and where `CloudSyncMonitor` records the last finished download; tests pass their own suite.
    ///   - now: the moment of the check; tests pass later ones to let time go by.
    ///   - isImporting: whether a project is being imported into; tests pass their own answer.
    static func validatePostLoad(
        context: ModelContext,
        syncEnabled: Bool = SchemaVersioning.isICloudSyncEnabled,
        defaults: UserDefaults = .standard,
        now: Date = Date(),
        isImporting: @MainActor (Document) -> Bool = ProjectImportPipeline.shared.isImporting
    ) async -> [IntegrityIssue] {
        await checkSchemaMetadata(context: context) + validateAllDocuments(context: context, syncEnabled: syncEnabled, defaults: defaults, now: now, isImporting: isImporting)
    }

    /// The newest schema version any device has noted in the store, if this build is too old for it.
    ///
    /// Read through a context of its own: a device that was updated changes the record it already had, and the main context may still hold that record as it was before the download.
    static func newerSchemaVersion(in container: ModelContainer) -> Int? {
        let current = SchemaVersioning.currentVersion
        var descriptor = FetchDescriptor<SchemaMetadata>(
            predicate: #Predicate { $0.schemaVersion > current },
            sortBy: [SortDescriptor(\.schemaVersion, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return (try? ModelContext(container).fetch(descriptor))?.first?.schemaVersion
    }

    /// The other devices whose last launch, as far as iCloud has said, was with an older version of the app, and not longer ago than `date`. By `SchemaMetadata.deviceID`.
    ///
    /// A possibility and not a fact: a device that was erased, or had the app deleted, left its record behind, and one that was updated since may not have said so yet.
    static func devicesOnOlderVersion(in container: ModelContainer, usedSince date: Date) -> Set<String> {
        let records = (try? ModelContext(container).fetch(FetchDescriptor<SchemaMetadata>())) ?? []
        let current = SchemaVersioning.currentVersion
        let older = records.filter { $0.schemaVersion < current && $0.lastSuccessfulLoad >= date && !$0.deviceID.isEmpty }
        // One device can have two records; the newer one is right.
        let upToDate = records.filter { $0.schemaVersion >= current }
        return Set(older.map(\.deviceID)).subtracting(upToDate.map(\.deviceID)).subtracting([SchemaMetadata.currentDeviceID])
    }

    /// Notes in the store that this device uses it with this version of the app, and saves.
    ///
    /// **The first thing written at launch.** 1.6 on another device goes by this record and nothing else, and only when it starts: a page saved here in the current format that reaches it without the record is shown as blank there, and saved over. The rest of the launch pass can take a while, with the projects open to editing, and the app can be ended in the middle of it. (A new project's import writes it as well: a shortcut can make one before there is a window, and with it a launch pass.)
    /// - Returns: whether it could be saved.
    @discardableResult
    static func recordThisDevice(in context: ModelContext) -> Bool {
        let currentDeviceID = SchemaMetadata.currentDeviceID
        let records = (try? context.fetch(FetchDescriptor<SchemaMetadata>())) ?? []
        if let record = records.first(where: { $0.deviceID == currentDeviceID }) {
            record.recordSuccessfulLoad()
        } else {
            // A fresh install, a new device, or pre-versioning data
            context.insert(SchemaMetadata())
        }
        return context.saveOrReport()
    }

    /// Checks ALL metadata records for newer schema versions, as another device may have synced newer data.
    private static func checkSchemaMetadata(context: ModelContext) -> [IntegrityIssue] {
        let records = (try? context.fetch(FetchDescriptor<SchemaMetadata>())) ?? []
        guard let newer = records.first(where: { $0.schemaVersion > SchemaVersioning.currentVersion }) else { return [] }
        return [.newerSchemaVersion(stored: newer.schemaVersion, current: SchemaVersioning.currentVersion)]
    }

    // MARK: - Integrity Validation

    /// Validates all documents in the database.
    ///
    /// ⚠️ **With iCloud sync on, a project's issues are only reported — and so only repaired — once they are known not to be a download in progress** (`mayHeal`). CloudKit delivers a project's pages a batch at a time and in no particular order, so a project that is still arriving has "gaps" in its page numbers and fewer pages than `totalPages`: exactly what a damaged one looks like. Renumbering it would write new page numbers that sync back to the device that has the whole project, where they collide with the real ones and scramble the page order for good. Same reasoning as the orphan-page quarantine below.
    ///
    /// A project that is being imported into is passed over: it says how many pages it will have before they are in, and the import puts both numbers right when it ends. (The Start New Project shortcut can start one before the first window, and with it this pass, exists.)
    private static func validateAllDocuments(context: ModelContext, syncEnabled: Bool, defaults: UserDefaults, now: Date, isImporting: @MainActor (Document) -> Bool) async -> [IntegrityIssue] {
        guard !repairsAreOnHold(syncEnabled: syncEnabled, defaults: defaults) else {
            // The waiting starts over when sync is on again: nothing can arrive until then.
            defaults.removeObject(forKey: documentQuarantineKey)
            defaults.removeObject(forKey: orphanQuarantineKey)
            return []
        }
        var issues: [IntegrityIssue] = []

        let descriptor = FetchDescriptor<Document>()
        guard let documents = try? context.fetch(descriptor) else {
            return issues
        }

        let noted = defaults.data(forKey: documentQuarantineKey)
            .flatMap { try? JSONDecoder().decode([String: QuarantineNote].self, from: $0) } ?? [:]
        // Only projects that are still waiting are carried over: a note for one that is fine again, was repaired, or is gone must not count toward a later deadline.
        var stillWaiting: [String: QuarantineNote] = [:]
        let lastCloudImport = defaults.object(forKey: CloudSyncMonitor.lastSuccessfulImportKey) as? Date

        // The store's rows say which projects are in order, which is nearly always all of them. Read off the main actor, and not used while something isn't saved yet: it wouldn't be in them.
        let rows = context.hasChanges ? nil : await PageRow.loadRowsByProject(in: context.container)

        for document in documents {
            // The interface gets a turn between projects (this is the main actor, just after launch) — so a project can be deleted before its turn comes, here or by a change from iCloud, and a deleted model must not be read.
            await Task.yield()
            guard document.existsInStore, !isImporting(document) else { continue }

            // Only ever a reason to pass a project over: one that looks wrong is looked at as it is now.
            if let uuid = document.uuid, let numbers = rows?[uuid]?.map(\.pageNumber), document.totalPages == numbers.count, Self.isSequential(numbers) { continue }

            // Held for the whole look at this project, so that everything below reads the pages' small columns and not their whole rows — see `Document.lightweightPages()`.
            let pages = document.lightweightPages()
            let documentIssues = validateDocument(document, pages: pages)
            guard !documentIssues.isEmpty else { continue }

            if syncEnabled {
                // The note needs a key that survives relaunch. The backfill before this pass gave every project a uuid; one that arrived since then is looked at at the next launch.
                guard let key = document.uuid?.uuidString else { continue }
                let isAwaiting = document.isAwaitingCloudData
                let pageCount = pages.count
                // The clock runs only while nothing about the project moves. A page arriving, or the project becoming complete, starts it over: that is a download making progress, not a project that is stuck.
                var note = noted[key]
                if note?.isAwaiting != isAwaiting || note?.pageCount != pageCount { note = nil }

                guard mayHeal(isAwaitingCloudData: isAwaiting, firstFlagged: note?.since, lastCloudImport: lastCloudImport, now: now, syncEnabled: true) else {
                    stillWaiting[key] = note ?? QuarantineNote(since: now, pageCount: pageCount, isAwaiting: isAwaiting)
                    continue
                }
            }
            issues.append(contentsOf: documentIssues)
        }

        if stillWaiting.isEmpty {
            defaults.removeObject(forKey: documentQuarantineKey)
        } else {
            defaults.set(try? JSONEncoder().encode(stillWaiting), forKey: documentQuarantineKey)
        }

        // Check for orphan pages (pages with no document)
        let orphanIssues = await checkForOrphanPages(context: context, defaults: defaults)
        issues.append(contentsOf: orphanIssues)

        return issues
    }

    /// Whether page numbers are 1, 2, 3… without a gap or a double, in whatever order they come.
    private static func isSequential(_ numbers: [Int]) -> Bool {
        numbers.sorted().elementsEqual(1..<(numbers.count + 1))
    }

    /// Validates a single document's integrity.
    /// - Parameter pages: the project's pages when the caller already has them; only their page numbers are read.
    static func validateDocument(_ document: Document, pages: [Page]? = nil) -> [IntegrityIssue] {
        var issues: [IntegrityIssue] = []

        let pages = pages ?? document.lightweightPages()
        let actualCount = pages.count

        // Check totalPages matches actual count
        if document.totalPages != actualCount {
            issues.append(.totalPagesMismatch(
                documentID: document.persistentModelID,
                documentName: document.name,
                stored: document.totalPages,
                actual: actualCount
            ))
        }

        // Check page numbering is sequential (1, 2, 3, ...)
        let pageNumbers = pages.map { $0.pageNumber }.sorted()
        let expectedNumbers = actualCount > 0 ? Array(1...actualCount) : []

        if pageNumbers != expectedNumbers {
            issues.append(.pageNumberingIssue(
                documentID: document.persistentModelID,
                documentName: document.name,
                found: pageNumbers,
                expected: expectedNumbers
            ))
        }

        return issues
    }

    /// UserDefaults key holding the JSON-encoded `[document uuid string: QuarantineNote]`.
    static let documentQuarantineKey = "multiScanDocumentIntegrityQuarantine"

    /// What is remembered, between launches, about a project whose page numbers or page count looked wrong and wasn't repaired yet.
    struct QuarantineNote: Codable, Equatable {
        /// When it was first seen in this state.
        var since: Date
        /// How many of its pages were here then.
        var pageCount: Int
        /// Whether it looked like a download in progress (as opposed to complete but misnumbered).
        var isAwaiting: Bool
    }

    /// Whether nothing in the store may be repaired: sync is off, but the store has been a copy of what is in iCloud and will be again when sync is turned back on.
    ///
    /// Sync can be turned off halfway through a download. What is missing then stays missing, and looks exactly like damage. A repair would delete the pages whose project hadn't come yet and number the pages of a partial project 1, 2, 3…, and all of it would be uploaded, to every device, when sync is turned on again. No amount of waiting helps here, because nothing can arrive while sync is off.
    static func repairsAreOnHold(syncEnabled: Bool, defaults: UserDefaults = .standard) -> Bool {
        !syncEnabled && SchemaVersioning.hasBeenMirrored(defaults: defaults)
    }

    /// How long a project may sit incomplete, without a single page arriving, before it is taken for what is there rather than for a download.
    private static let stalledDownloadWindow: TimeInterval = 7 * 24 * 60 * 60

    /// Whether a project whose page numbers or page count look wrong may be repaired now. `firstFlagged` is when it was first seen in its present state (same pages, still arriving or not) — `nil` the first time.
    ///
    /// - **Sync off, and never on in this store**: always. Nothing else writes the store, so what is there is what there is. (A store that has been in iCloud doesn't get here: `repairsAreOnHold`.)
    /// - **Sync on, the project is complete**: once it has stayed wrong for the quarantine window **and iCloud has finished a download on this device since it was first seen wrong**. A reorder or a deletion made on another device arrives as several record changes, and a launch that lands between them sees duplicate or missing numbers that the next changes put right — but only if they get the chance: this check runs at launch, before that session's download, so a day on the clock alone says nothing about whether the rest ever had the opportunity to arrive. Failing a download, a week (a device where sync is switched on but never runs — nobody signed in — has no half-delivered changes to wait for).
    /// - **Sync on, the project is still arriving** (fewer pages here than it says it has, or a separated page without its scan): it isn't damaged, it is incomplete — so not while it could still be a download. It stops being one when a week has gone by without a page arriving *and* iCloud has finished a download on this device at least a day into that week (`lastCloudImport`, recorded by `CloudSyncMonitor`): sync was working, and the pages still didn't come. A device that was simply offline has no such download to show, and its project is left alone. Without this, a project that had really lost pages would say "still downloading" forever.
    static func mayHeal(
        isAwaitingCloudData: Bool,
        firstFlagged: Date?,
        lastCloudImport: Date? = nil,
        now: Date = Date(),
        syncEnabled: Bool
    ) -> Bool {
        guard syncEnabled else { return true }
        guard let firstFlagged else { return false }
        let waited = now.timeIntervalSince(firstFlagged)
        guard isAwaitingCloudData else {
            guard waited >= orphanQuarantineWindow else { return false }
            if let lastCloudImport, lastCloudImport > firstFlagged { return true }
            return waited >= stalledDownloadWindow
        }
        guard waited >= stalledDownloadWindow, let lastCloudImport else { return false }
        return lastCloudImport.timeIntervalSince(firstFlagged) >= orphanQuarantineWindow
    }

    /// Checks for pages that have no associated document.
    ///
    /// Reporting an orphan does **not** mean it's safe to delete — see `deleteQuarantinedOrphanPages(context:)` for why.
    private static func checkForOrphanPages(context: ModelContext, defaults: UserDefaults) async -> [IntegrityIssue] {
        var issues: [IntegrityIssue] = []

        let orphans = orphanPages(in: context)
        if orphans.isEmpty {
            // Nothing orphaned right now, so drop every quarantine record. Without this, a page that was briefly orphaned during one launch's sync would keep its first-seen date and, if it ever looked orphaned again past the window, be deleted on sight — the exact accumulation the grace period exists to prevent. The heal pass below only runs when an orphan issue is reported, so this is the only place that can clear it.
            defaults.removeObject(forKey: orphanQuarantineKey)
        } else {
            issues.append(.orphanPages(count: orphans.count))
        }

        return issues
    }

    // MARK: - Self-Healing

    /// Attempts to fix minor integrity issues automatically.
    ///
    /// **Each repair has to come out the same on every device.** Two devices can see the same damage and both repair it before they hear from each other; then the changes are sent, record by record. So what is written here follows from what is in the store and nothing else: no random values, and pages in `inPageOrder()`.
    ///
    /// - Parameters:
    ///   - issues: The issues to attempt to fix
    ///   - context: The model context for making changes
    /// - Returns: Array of issues that could NOT be fixed (require user action)
    static func attemptSelfHeal(
        issues: [IntegrityIssue],
        context: ModelContext,
        syncEnabled: Bool = SchemaVersioning.isICloudSyncEnabled,
        defaults: UserDefaults = .standard,
        now: Date = Date(),
        isImporting: @MainActor (Document) -> Bool = ProjectImportPipeline.shared.isImporting
    ) -> [IntegrityIssue] {
        var unfixable: [IntegrityIssue] = []
        // Time has passed since the issues were found, and an import may have started.
        func repairable(_ id: PersistentIdentifier) -> Document? {
            findDocument(id: id, context: context).flatMap { isImporting($0) ? nil : $0 }
        }

        for issue in issues {
            switch issue {
            case .totalPagesMismatch(let documentID, let documentName, _, _):
                // Fix: Update totalPages to match actual count, as it is now
                if let document = repairable(documentID) {
                    let actual = document.lightweightPages().count
                    document.totalPages = actual
                    print("SchemaValidation: Fixed totalPages for '\(documentName)' → \(actual)")
                }

            case .pageNumberingIssue(let documentID, let documentName, _, _):
                // Fix: Renumber pages sequentially
                if let document = repairable(documentID) {
                    renumberPages(in: document)
                    print("SchemaValidation: Renumbered pages for '\(documentName)'")
                }

            case .orphanPages:
                // Fix: quarantine now, delete only after the grace period (see below).
                let deleted = deleteQuarantinedOrphanPages(context: context, syncEnabled: syncEnabled, defaults: defaults, now: now)
                if deleted > 0 {
                    print("SchemaValidation: Deleted \(deleted) orphan pages past the quarantine window")
                }

            case .newerSchemaVersion:
                // Cannot fix - this requires user action (update the app)
                unfixable.append(issue)
            }
        }

        // Save all fixes
        context.saveOrReport()

        return unfixable
    }

    // MARK: - Helper Methods

    /// Resolves the exact document an issue was reported against.
    ///
    /// Deliberately by identifier, not by name: names aren't unique (with sync on, two devices both creating "Untitled" is routine), and the lookup by name this replaced could rewrite the page count or renumber the pages of a healthy project that shared a damaged one's name.
    ///
    /// A fetch, not `context.model(for:)`: the validation pass lets the interface run between projects, so the project an issue names can have been deleted by the time it is repaired — and `model(for:)` hands back an object for an identifier whether or not its row still exists.
    private static func findDocument(id: PersistentIdentifier, context: ModelContext) -> Document? {
        var descriptor = FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private static func renumberPages(in document: Document) {
        let pages = document.sortedPages
        let numbersDiffer = Set(pages.map(\.pageNumber)).count == pages.count
        var newNumbers: [Int: Int] = [:]
        for (index, page) in pages.enumerated() where page.pageNumber != index + 1 {
            newNumbers[page.pageNumber] = index + 1
            page.pageNumber = index + 1
        }
        // The export cache knows its entries by the number, and one that doesn't fit is read past by every export from then on. Two pages that had one number can't be told apart in it, so then it stays as it is, and is never taken for current.
        if numbersDiffer, !newNumbers.isEmpty { TextExportCacheService.renumberEntries(newNumbers, in: document) }
    }

    // MARK: - Orphan Page Quarantine

    /// UserDefaults key holding `[orphanKey(of:): first seen orphaned]`.
    static let orphanQuarantineKey = "multiScanOrphanPageQuarantine"

    /// What an orphaned page is noted under, the same at every launch: its uuid, or its place in this store.
    ///
    /// A page from before 2.0 has no uuid, and it can't be given one here. Its identity is worked out from its project's (`ProjectMaintenance.assignIdentities`), so that it is the same on every device, and the project is what is missing. (A made-up one was sent to the other devices and replaced theirs.)
    private static func orphanKey(of page: Page) -> String? {
        if let uuid = page.uuid { return uuid.uuidString }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(page.persistentModelID)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// How long a page must stay orphaned before deletion, when iCloud sync is on.
    ///
    /// Note that CloudKit mirrors `Page` and `Document` as separate record types and iCloud "doesn't guarantee atomic processing of relationship changes," hence this.
    private static let orphanQuarantineWindow: TimeInterval = 24 * 60 * 60

    /// The pages with no project. Fetched as such: the launch pass used to load every page of the library to find them.
    private static func orphanPages(in context: ModelContext) -> [Page] {
        let descriptor = FetchDescriptor<Page>(predicate: #Predicate { $0.document == nil })
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Quarantines currently-orphaned pages and deletes only those that are known not to be a download in progress.
    ///
    /// In a store that never synced that is at once; in one that did, with sync off now, never (`repairsAreOnHold`). **With sync on, time alone is not enough** — a deletion is unrecoverable and goes to every device, so it follows the rule for a project that has stopped arriving (`mayHeal`): a week orphaned, *and* iCloud finished a download on this device at least a day into that week. This pass runs at launch, before the session's download; "orphaned since yesterday" was true of every page of a large project whose download two short sessions hadn't finished. And while any orphan is new this launch, records are still coming in: nothing is deleted on that pass.
    ///
    /// - Returns: the number of pages actually deleted.
    @discardableResult
    static func deleteQuarantinedOrphanPages(
        context: ModelContext,
        syncEnabled: Bool = SchemaVersioning.isICloudSyncEnabled,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) -> Int {
        guard !repairsAreOnHold(syncEnabled: syncEnabled, defaults: defaults) else { return 0 }
        let orphans = orphanPages(in: context)

        var quarantine = (defaults.dictionary(forKey: orphanQuarantineKey) as? [String: Date]) ?? [:]
        let lastCloudImport = defaults.object(forKey: CloudSyncMonitor.lastSuccessfulImportKey) as? Date
        let hasNewOrphans = orphans.contains { page in
            guard let key = orphanKey(of: page) else { return true }
            return quarantine[key] == nil
        }
        var stillOrphaned: Set<String> = []
        var deleted = 0

        for page in orphans {
            guard let key = orphanKey(of: page) else { continue }
            stillOrphaned.insert(key)

            let firstSeen = quarantine[key] ?? now
            quarantine[key] = firstSeen

            let mayDelete = !syncEnabled || (!hasNewOrphans
                && mayHeal(isAwaitingCloudData: true, firstFlagged: firstSeen, lastCloudImport: lastCloudImport, now: now, syncEnabled: true))
            if mayDelete {
                context.delete(page)
                quarantine.removeValue(forKey: key)
                stillOrphaned.remove(key)
                deleted += 1
            }
        }

        // Drop entries for pages that got reattached (or were deleted) — otherwise a page that is briefly orphaned on several separate launches would accumulate toward the deadline.
        quarantine = quarantine.filter { stillOrphaned.contains($0.key) }
        defaults.set(quarantine, forKey: orphanQuarantineKey)

        return deleted
    }

    // MARK: - Database Reset

    /// Deletes the store at `storeURL` with everything that belongs to it, and clears the version gate. When something couldn't be deleted the gate stays as it is: the data may still be there, and may still be from a newer version.
    ///
    /// Only this device's copy goes. Deleting a store is not deleting the records in it, so nothing is sent to iCloud, and with sync on the next launch downloads what is there.
    ///
    /// This is a destructive operation - use only as a last resort recovery option. The app must be relaunched afterwards.
    ///
    /// A SwiftData store is more than its SQLite file: the write-ahead log and shared-memory index sit beside it (`<store>-wal`, `<store>-shm` — a suffix on the name, not a path extension), and every `@Attribute(.externalStorage)` blob — which is to say every scan — is a file under `.<name>_SUPPORT/_EXTERNAL_DATA`. With iCloud sync there is also `<name>_ckAssets`, where Core Data keeps the scans it is sending and receiving. A log left behind beside a new, empty database can be replayed into it; the blobs left behind are the user's pages, still on disk after "Delete All Data".
    ///
    /// - Parameter storeURL: URL of the SQLite database file
    /// - Returns: True if nothing of the store is left
    static func resetDatabase(containerURL storeURL: URL, defaults: UserDefaults = .standard) -> Bool {
        let fileManager = FileManager.default

        // Core Data's own way first: it takes the file locks, so it is safe while this process (or the share extension) still has the store open, and it removes the external blobs with it. It truncates the SQLite files rather than removing them.
        do {
            let coordinator = NSPersistentStoreCoordinator(managedObjectModel: NSManagedObjectModel())
            try coordinator.destroyPersistentStore(at: storeURL, type: .sqlite, options: nil)
        } catch {
            print("SchemaValidation: destroyPersistentStore failed: \(error)")
        }

        // Then whatever is left, by name.
        var success = true
        for url in storeFiles(for: storeURL) where fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                print("SchemaValidation: Failed to delete \(url.lastPathComponent): \(error)")
                success = false
            }
        }

        // Also clear UserDefaults versioning
        if success { defaults.removeObject(forKey: SchemaVersioning.userDefaultsKey) }

        return success
    }

    /// Every file and folder a store at `storeURL` consists of: the database, its `-wal` and `-shm` companions, the support folder holding externally stored blobs, and the folder for CloudKit's assets.
    static func storeFiles(for storeURL: URL) -> [URL] {
        let directory = storeURL.deletingLastPathComponent()
        let fileName = storeURL.lastPathComponent
        let baseName = storeURL.deletingPathExtension().lastPathComponent
        return [
            storeURL,
            directory.appendingPathComponent(fileName + "-wal"),
            directory.appendingPathComponent(fileName + "-shm"),
            directory.appendingPathComponent(".\(baseName)_SUPPORT", isDirectory: true),
            directory.appendingPathComponent("\(baseName)_ckAssets", isDirectory: true),
        ]
    }
}

// MARK: - Integrity Issues

/// Types of integrity issues that can be detected.
enum IntegrityIssue {
    /// Document's totalPages doesn't match actual page count.
    case totalPagesMismatch(documentID: PersistentIdentifier, documentName: String, stored: Int, actual: Int)

    /// Pages are not numbered sequentially (gaps or duplicates).
    case pageNumberingIssue(documentID: PersistentIdentifier, documentName: String, found: [Int], expected: [Int])

    /// Pages exist without an associated document.
    case orphanPages(count: Int)

    /// Data was written by a newer schema version.
    case newerSchemaVersion(stored: Int, current: Int)

    /// Whether this issue requires user action (cannot be auto-fixed).
    var isCritical: Bool {
        switch self {
        case .newerSchemaVersion:
            return true
        case .totalPagesMismatch, .pageNumberingIssue, .orphanPages:
            return false
        }
    }

    /// Human-readable description of the issue.
    var description: String {
        switch self {
        case .totalPagesMismatch(_, let name, let stored, let actual):
            return "Document '\(name)' has totalPages=\(stored) but actually has \(actual) pages"
        case .pageNumberingIssue(_, let name, let found, let expected):
            return "Document '\(name)' has page numbers \(found) but expected \(expected)"
        case .orphanPages(let count):
            return "\(count) pages found without a parent document"
        case .newerSchemaVersion(let stored, let current):
            return "Data was created by app version with schema \(stored), but this app only supports schema \(current)"
        }
    }
}

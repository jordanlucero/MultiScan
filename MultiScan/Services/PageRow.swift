//
//  PageRow.swift
//  MultiScan
//
//  What the store has about a page in its small columns, as a plain value. For whoever looks at many pages to find out something small about them: which ones changed, how many there are, what they are called.
//
//  A `Page` is the wrong thing to ask for that. SwiftData loads a page's whole row, and the row holds the thumbnail and two transcripts. `FetchDescriptor.propertiesToFetch` is meant for exactly this, but on macOS 27.4 it doesn't reach the SQL: every column is read all the same. Measured with 10,000 pages in 100 projects: 1,200 ms and several hundred megabytes to learn one date per page, against 21 ms here. The Spotlight pass did that after every pause in typing.
//
//  What is read here is what has been **saved**. Changes that are only in a context yet aren't in it, and nothing here can be changed or be deleted under someone's hands. Where the objects themselves are needed, there is `Document.lightweightPages()`.
//
//  ## WORKAROUND — REMOVE once `propertiesToFetch` works
//  The columns are read with Core Data, from the same file, by a second, read-only stack beside SwiftData's. Apple describes that arrangement in "Adopting SwiftData for a Core Data app". `StoreColumns` below is all there is of it, and `isUsed` is the switch.
//
//  Without it, and wherever the file can't be opened that way (the in-memory stores of tests and previews have none), the rows come from an ordinary SwiftData fetch with `propertiesToFetch`. That is the code that stays: the results are the same (`PageRowTests` compares the two), only slower.
//
//  To see whether it can go: run with `-com.apple.CoreData.SQLDebug 1` and `-readsPageColumnsWithCoreData NO`. The `SELECT … FROM ZPAGE` of a Spotlight pass must not name `ZTHUMBNAILDATA`. Then delete `StoreColumns`, the switch, and the lines marked WORKAROUND.
//

import CoreData
import Foundation
import SwiftData
import Synchronization

nonisolated struct PageRow: Hashable, Sendable, NumberedPage {
    var uuid: UUID?
    var pageNumber = 0
    var isDone = false
    var lastModified = Date.distantPast
    var plainTextUpdatedAt: Date?
    var originalFileName: String?
    var sectionTitle: String?
    var recognitionStateRaw = 0
    var printedNumber: String?
    var printedNumberOriginRaw = 0

    var printedNumberOrigin: PrintedNumberOrigin {
        PrintedNumberOrigin(rawValue: printedNumberOriginRaw) ?? .detected
    }

    // MARK: Asking for them

    /// The saved pages of one project, in no order. `nil` when the store can't be asked, which isn't the same as a project without pages.
    /// - Parameter readsColumns: WORKAROUND, for the tests: whether Core Data may be asked.
    static func rows(ofProject id: PersistentIdentifier, uuid: UUID?, in container: ModelContainer, readsColumns: Bool = StoreColumns.isUsed) -> [PageRow]? {
        // WORKAROUND. By the project's own identity: Core Data doesn't know SwiftData's identifiers.
        if readsColumns, let uuid, let columns = StoreColumns.of(container), let rows = columns.rows(ofProject: uuid) { return rows }

        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id))
        descriptor.propertiesToFetch = fetchedProperties
        return (try? context.fetch(descriptor))?.map(PageRow.init)
    }

    /// The same off the calling actor, for a caller on the main actor that can wait.
    @concurrent
    static func loadRows(ofProject id: PersistentIdentifier, uuid: UUID?, in container: ModelContainer) async -> [PageRow]? {
        rows(ofProject: id, uuid: uuid, in: container)
    }

    /// The saved pages of the whole library by their project's `uuid`, in no order. `nil` when the store can't be asked. Pages without a project, and those of a project that has no identity yet (`ProjectMaintenance`), are left out.
    /// - Parameter readsColumns: WORKAROUND, for the tests: whether Core Data may be asked.
    static func rowsByProject(in container: ModelContainer, readsColumns: Bool = StoreColumns.isUsed) -> [UUID: [PageRow]]? {
        // WORKAROUND.
        if readsColumns, let columns = StoreColumns.of(container), let rows = columns.rowsByProject() { return rows }

        let context = ModelContext(container)
        guard let documents = try? context.fetch(FetchDescriptor<Document>()) else { return nil }
        var result: [UUID: [PageRow]] = [:]
        for document in documents {
            guard let uuid = document.uuid else { continue }
            var descriptor = FetchDescriptor<Page>(predicate: Page.isPage(ofProject: document.persistentModelID))
            descriptor.propertiesToFetch = fetchedProperties
            guard let pages = try? context.fetch(descriptor) else { return nil }
            result[uuid, default: []] += pages.map(PageRow.init)
        }
        return result
    }

    /// The same off the calling actor.
    @concurrent
    static func loadRowsByProject(in container: ModelContainer) async -> [UUID: [PageRow]]? {
        rowsByProject(in: container)
    }

    private static var fetchedProperties: [PartialKeyPath<Page>] {
        [\.uuid, \.pageNumber, \.isDone, \.lastModified, \.plainTextUpdatedAt, \.originalFileName, \.sectionTitle, \.recognitionStateRaw, \.printedNumber, \.printedNumberOriginRaw]
    }
}

nonisolated extension PageRow {
    init(_ page: Page) {
        self.init(
            uuid: page.uuid, pageNumber: page.pageNumber, isDone: page.isDone, lastModified: page.lastModified,
            plainTextUpdatedAt: page.plainTextUpdatedAt, originalFileName: page.originalFileName, sectionTitle: page.sectionTitle,
            recognitionStateRaw: page.recognitionStateRaw, printedNumber: page.printedNumber, printedNumberOriginRaw: page.printedNumberOriginRaw
        )
    }
}

nonisolated extension Sequence<PageRow> {
    /// By page number, and two with the same number by identity: what `Sequence<Page>.inPageOrder()` does. (Its last resort, the date a page was made, isn't among the columns. Pages without an identity have none only until the launch pass has given them one.)
    func inPageOrder() -> [PageRow] {
        sorted { $0.pageNumber != $1.pageNumber ? $0.pageNumber < $1.pageNumber : ($0.uuid?.uuidString ?? "") < ($1.uuid?.uuidString ?? "") }
    }
}

// MARK: - Which pages belong to a project

nonisolated extension Page {
    /// The pages of one project. **Every fetch that asks for a project's pages uses this**, on its own or as the pattern for a longer condition.
    ///
    /// ⚠️ Not `$0.document?.persistentModelID == id`, which means the same and reads better. SwiftData makes a `CASE` of it, which the store's index on the project can't answer, so that each project's fetch went through every page of the library: 12 ms for one of a hundred projects, and 4 like this (macOS 27.4). And not `document!` without the check for `nil`: with a page in the context that has no project and isn't saved yet, that fetch throws.
    static func isPage(ofProject id: PersistentIdentifier) -> Predicate<Page> {
        #Predicate { $0.document != nil && $0.document!.persistentModelID == id }
    }
}

nonisolated extension SharedScan {
    /// The shared scans of one project. Written like `Page.isPage(ofProject:)`, for the same reason.
    static func isScan(ofProject id: PersistentIdentifier) -> Predicate<SharedScan> {
        #Predicate { $0.document != nil && $0.document!.persistentModelID == id }
    }
}

// MARK: - Reading columns with Core Data

/// WORKAROUND: see the top of the file.
///
/// Read-only, and never handed out: what leaves here are values. A fetch of dictionaries goes to the file every time and keeps nothing, so there is nothing to refresh after a save, and no second set of objects in memory. Each call has a context of its own, on the caller's thread.
nonisolated final class StoreColumns: Sendable {
    /// Whether the columns are read this way. On, unless the app is launched with `-readsPageColumnsWithCoreData NO`.
    static let isUsed = UserDefaults.standard.object(forKey: "readsPageColumnsWithCoreData") as? Bool ?? true

    private static let opened = Mutex<[URL: StoreColumns?]>([:])

    private let coordinator: NSPersistentStoreCoordinator

    /// The reader for the container's file, or `nil` when it has none, or one that can't be opened. A file that couldn't be opened isn't tried again.
    static func of(_ container: ModelContainer) -> StoreColumns? {
        guard container.configurations.count == 1, let configuration = container.configurations.first, !configuration.isStoredInMemoryOnly, configuration.url.path != "/dev/null" else { return nil }
        let url = configuration.url
        return opened.withLock { opened in
            if let known = opened[url] { return known }
            let columns = StoreColumns(url: url)
            opened[url] = .some(columns)
            return columns
        }
    }

    private init?(url: URL) {
        guard FileManager.default.fileExists(atPath: url.path),
              let model = NSManagedObjectModel.makeManagedObjectModel(for: [Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self]) else { return nil }
        coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        do {
            // History tracking is said to be on because it is (SwiftData always keeps it). Without the option Core Data complains in the log each time. No migration: this only reads what SwiftData has opened already.
            _ = try coordinator.addPersistentStore(type: .sqlite, at: url, options: [
                NSReadOnlyPersistentStoreOption: true,
                NSPersistentHistoryTrackingKey: true,
                NSMigratePersistentStoresAutomaticallyOption: false
            ])
        } catch {
            print("The store can't be read by columns: \(error.localizedDescription)")
            return nil
        }
    }

    func rows(ofProject uuid: UUID) -> [PageRow]? {
        fetch(ofProject: uuid)?.map(\.row)
    }

    func rowsByProject() -> [UUID: [PageRow]]? {
        guard let all = fetch(ofProject: nil) else { return nil }
        var result: [UUID: [PageRow]] = [:]
        for (project, row) in all {
            guard let project else { continue }
            result[project, default: []].append(row)
        }
        return result
    }

    private static let project = "document.uuid"
    private static let columns = ["uuid", "pageNumber", "isDone", "lastModified", "plainTextUpdatedAt", "originalFileName", "sectionTitle", "recognitionStateRaw", "printedNumber", "printedNumberOriginRaw", project]

    /// The pages of one project, or of all of them.
    private func fetch(ofProject uuid: UUID?) -> [(project: UUID?, row: PageRow)]? {
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.undoManager = nil
        return context.performAndWait {
            let request = NSFetchRequest<NSDictionary>(entityName: "Page")
            request.resultType = .dictionaryResultType
            request.propertiesToFetch = Self.columns
            request.predicate = uuid.map { NSPredicate(format: "document.uuid == %@", $0 as CVarArg) } ?? NSPredicate(format: "document != nil")
            guard let found = try? context.fetch(request) else { return nil }
            return found.map { values in
                (values[Self.project] as? UUID, PageRow(
                    uuid: values["uuid"] as? UUID,
                    pageNumber: values["pageNumber"] as? Int ?? 0,
                    isDone: values["isDone"] as? Bool ?? false,
                    lastModified: values["lastModified"] as? Date ?? .distantPast,
                    plainTextUpdatedAt: values["plainTextUpdatedAt"] as? Date,
                    originalFileName: values["originalFileName"] as? String,
                    sectionTitle: values["sectionTitle"] as? String,
                    recognitionStateRaw: values["recognitionStateRaw"] as? Int ?? 0,
                    printedNumber: values["printedNumber"] as? String,
                    printedNumberOriginRaw: values["printedNumberOriginRaw"] as? Int ?? 0
                ))
            }
        }
    }
}

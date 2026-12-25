//
//  ProjectLibrary.swift
//  MultiScan
//
//  The projects there are, and the figures Home shows about each, for the views. In place of a `@Query` over `Document`.
//
//  ## Why there is no `@Query<Document>`
//  A query that a view reads has every view run again that reads *any* property of *any* project, after *every* save, whatever was saved (macOS 27.4). With one on Home, and one in `ContentView` that only watched for deleted projects, each page an import had read made every card on Home look through its project's pages again: the main thread was busy for 9.9 of 10 seconds. In an open project, each pause in typing drew the whole review view three to four times. It makes no difference which view the query is in, so moving it into a small one of its own doesn't help.
//
//  Without a query, a change made on the main context has the views run again that read what was changed, and no others. That is Observation, and all that this device's own changes need. What remains is done here: `projects` is fetched again when a save says that a project was added or deleted, and only then.
//
//  ## What a query does that a fetch doesn't
//  **A change from iCloud reaches the views only through a query.** It goes into the store behind the objects' backs. A fetch brings the objects up to date, and tells nobody: a project renamed on an iPad went on showing its old name (tried on macOS 27.4, with a second context as the other device). So `CloudChangeFollower` keeps a query alive while iCloud is downloading. ⚠️ Don't take it away because it looks unused, and don't make it live all the time: that is the first section again. A query only tells of what is saved while it is there, and a download can be over before it is, so at the end of each the views are told once more, without one (`downloadEnded`).
//
//  ## The figures
//  How many pages are reviewed, and which page was changed last, are questions to the store and not to the pages (`ProjectFigures`). They are kept, so that a card that is drawn again asks nothing. A project whose own save says so is asked about at once; after a change from anywhere else, all of those on screen are, away from the main thread.
//

import CoreData
import Foundation
import Observation
import SwiftData
import SwiftUI

// MARK: - Figures

/// What Home says about a project's pages. One object per project, so that a change to one project draws one card.
@Observable
final class ProjectFigures {
    nonisolated struct Values: Equatable, Sendable {
        var reviewedPageCount = 0
        /// The page that was changed last: its picture is the card's.
        var newestPage: PersistentIdentifier?
        var newestPageDate: Date?
    }

    fileprivate(set) var values: Values

    /// Something may have changed since `values` was found out. They are looked up again the next time a card asks.
    @ObservationIgnored fileprivate var isOutOfDate = false
    /// Counts the times `values` was found out on the main context, which is always as new as can be. An answer from the background that was on its way meanwhile is older.
    @ObservationIgnored fileprivate var generation = 0

    fileprivate init(_ values: Values) {
        self.values = values
    }

    /// When the project or any of its pages was last changed: `Document.lastModifiedDate`, without asking the store.
    func lastModifiedDate(of document: Document) -> Date {
        [values.newestPageDate, document.lastModified, document.createdAt].compactMap(\.self).max() ?? document.createdAt
    }
}

nonisolated extension ProjectFigures.Values {
    /// As the store has them. A count and one page's row, about 0.3 ms however many pages the project has.
    init(of document: Document) {
        let newest = document.lastModifiedPage
        self.init(reviewedPageCount: document.reviewedPageCount, newestPage: newest?.persistentModelID, newestPageDate: newest?.lastModified)
    }
}

// MARK: - Library

@Observable
final class ProjectLibrary {
    /// Every project, the newest first. Assigned only when a project was added or is gone.
    private(set) var projects: [Document] = []

    @ObservationIgnored private var figures: [PersistentIdentifier: ProjectFigures] = [:]
    @ObservationIgnored private let context: ModelContext
    /// Kept for its own sake: a context doesn't keep its container, and asked for anything without one it ends the app. The app's lives as long as the app does, a test's doesn't.
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private nonisolated(unsafe) var observers: [any NSObjectProtocol] = []
    /// How many windows show Home. With none, nobody is there to see the figures, and they are only marked.
    @ObservationIgnored private var homeCount = 0
    @ObservationIgnored private var pendingLook: Task<Void, Never>?

    /// The least time between two looks at what others have changed. A download saves many times a second.
    private static let interval: Duration = .milliseconds(700)

    // MARK: One per context

    private struct Reference { weak var library: ProjectLibrary? }
    private static var known: [ObjectIdentifier: Reference] = [:]

    /// The library on `context`, the same one for all windows. It lives as long as a view has it (`@ProjectsInStore`).
    static func library(on context: ModelContext) -> ProjectLibrary {
        if let library = known[ObjectIdentifier(context)]?.library { return library }
        known = known.filter { $0.value.library != nil }
        let library = ProjectLibrary(context: context)
        known[ObjectIdentifier(context)] = Reference(library: library)
        return library
    }

    /// Called when a save has failed. No notification says so, and the changes stay in the context: a project deleted there must leave the screen all the same, because a deleted model can't be read.
    static func saveFailed(on context: ModelContext) {
        known[ObjectIdentifier(context)]?.library?.fetchProjects()
    }

    private init(context: ModelContext) {
        self.context = context
        container = context.container
        projects = Self.fetch(on: context) ?? []

        let center = NotificationCenter.default
        let main = ObjectIdentifier(context)
        observers = [
            center.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { [weak self] notification in
                let isOwn = (notification.object as? ModelContext).map { ObjectIdentifier($0) == main } ?? false
                // The main context saves on the main actor. What others save is noticed by the store's own notification.
                guard isOwn, Thread.isMainThread else { return }
                let saved = SavedIdentifiers(notification)
                MainActor.assumeIsolated { self?.mainContextDidSave(saved) }
            },
            // Core Data's; SwiftData has none. Posted for every change to the store, this process's own included, on whichever thread made it.
            center.addObserver(forName: .NSPersistentStoreRemoteChange, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.storeDidChange() }
            }
        ]
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: Projects

    /// `nil` when the store can't be asked.
    private static func fetch(on context: ModelContext) -> [Document]? {
        try? context.fetch(FetchDescriptor<Document>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))
    }

    /// Also brings the projects' objects up to date with the store, those without unsaved changes.
    private func fetchProjects() {
        // ⚠️ A store that can't be read isn't an empty one: Home would lose every card, and a window its project, with what was typed last.
        guard let now = Self.fetch(on: context) else { return }
        guard now.map(\.persistentModelID) != projects.map(\.persistentModelID) else { return }
        let ids = Set(now.map(\.persistentModelID))
        figures = figures.filter { ids.contains($0.key) }
        // The cards slide to their places.
        withAnimation(.default) { projects = now }
    }

    // MARK: Figures

    /// What Home shows about `document`'s pages. Kept up to date for as long as Home is on screen.
    func figures(of document: Document) -> ProjectFigures {
        let id = document.persistentModelID
        guard let known = figures[id] else {
            let new = ProjectFigures(ProjectFigures.Values(of: document))
            figures[id] = new
            return new
        }
        if known.isOutOfDate { lookUp(known, of: document) }
        return known
    }

    private func lookUp(_ figures: ProjectFigures, of document: Document) {
        figures.isOutOfDate = false
        figures.generation += 1
        let now = ProjectFigures.Values(of: document)
        if now != figures.values { figures.values = now }
    }

    func homeAppeared() {
        homeCount += 1
    }

    func homeDisappeared() {
        homeCount -= 1
    }

    // MARK: Changes

    /// What a save says about itself.
    private nonisolated struct SavedIdentifiers: Sendable {
        var projects: [PersistentIdentifier] = []
        var pages: [PersistentIdentifier] = []
        var addsOrDeletesProjects = false
        var deletesPages = false

        init(_ notification: Notification) {
            func identifiers(_ key: ModelContext.NotificationKey) -> [PersistentIdentifier] {
                notification.userInfo?[key.rawValue] as? [PersistentIdentifier] ?? []
            }
            let project = Schema.entityName(for: Document.self), page = Schema.entityName(for: Page.self)
            let (inserted, deleted) = (identifiers(.insertedIdentifiers), identifiers(.deletedIdentifiers))
            let changed = inserted + identifiers(.updatedIdentifiers)
            // ⚠️ By kind, and nothing of any other: a context that is asked for the page with the identifier of something else ends the app.
            projects = changed.filter { $0.entityName == project }
            pages = changed.filter { $0.entityName == page }
            addsOrDeletesProjects = (inserted + deleted).contains { $0.entityName == project }
            deletesPages = deleted.contains { $0.entityName == page }
        }
    }

    private func mainContextDidSave(_ saved: SavedIdentifiers) {
        if saved.addsOrDeletesProjects { fetchProjects() }
        guard !figures.isEmpty else { return }

        // The projects it was about. A page that was changed is registered, and knows its project; one that was deleted doesn't any more.
        var ids = Set(saved.projects)
        for id in saved.pages {
            if let page: Page = context.registeredModel(for: id), page.isLive, let project = page.document { ids.insert(project.persistentModelID) }
        }
        for (id, known) in figures where saved.deletesPages || ids.contains(id) {
            known.isOutOfDate = true
            guard homeCount > 0, let document: Document = context.registeredModel(for: id), document.isLive else { continue }
            lookUp(known, of: document)
        }
    }

    /// Everything that came with a download is in the store. The views that show a project are run again, whether it was changed or not: what a fetch has changed can't be told, and some of it an earlier one brought.
    func downloadEnded() {
        fetchProjects()
        for project in projects where project.isLive { project.tellViews() }
    }

    /// Something has changed the store, perhaps another device. Looked at at most once every `interval`, the last change included.
    private func storeDidChange() {
        guard pendingLook == nil else { return }
        pendingLook = Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            self?.pendingLook = nil
            await self?.lookAtStore()
        }
    }

    private func lookAtStore() async {
        // The projects and not their identifiers, though the list is nearly always the same: a save writes a project's whole row as its object has it, and many things here date the project. An object that doesn't know of a new name given on another device would take it back.
        fetchProjects()

        guard !figures.isEmpty else { return }
        guard homeCount > 0 else {
            for known in figures.values { known.isOutOfDate = true }
            return
        }
        let asked = figures.mapValues(\.generation)
        let now = await Self.loadValues(of: Array(asked.keys), in: container)
        for (id, values) in now {
            guard let known = figures[id], known.generation == asked[id], known.values != values else { continue }
            known.values = values
        }
    }

    @concurrent
    private nonisolated static func loadValues(of ids: [PersistentIdentifier], in container: ModelContainer) async -> [PersistentIdentifier: ProjectFigures.Values] {
        let context = ModelContext(container)
        var values: [PersistentIdentifier: ProjectFigures.Values] = [:]
        for id in ids {
            var descriptor = FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })
            descriptor.fetchLimit = 1
            // Gone meanwhile: the list notices.
            guard let document = (try? context.fetch(descriptor))?.first else { continue }
            values[id] = ProjectFigures.Values(of: document)
        }
        return values
    }
}

// MARK: - For views

/// The library in a view: `@ProjectsInStore private var library`. The view has it for as long as it is there.
@propertyWrapper
struct ProjectsInStore: DynamicProperty {
    @Environment(\.modelContext) private var context
    @State private var holder = Holder()

    var wrappedValue: ProjectLibrary {
        if let library = holder.library { return library }
        let library = ProjectLibrary.library(on: context)
        holder.library = library
        return library
    }

    private final class Holder {
        var library: ProjectLibrary?
    }
}

/// Has the views show what iCloud brings: a query over the projects, for as long as a download runs. See the top of the file.
struct CloudChangeFollower: View {
    private let monitor = CloudSyncMonitor.shared

    var body: some View {
        DownloadFollower(isDownloading: monitor.isDownloading, downloadCount: monitor.downloadCount)
    }
}

/// `CloudChangeFollower`, told about the downloads. (A test tells it about its own.)
struct DownloadFollower: View {
    let isDownloading: Bool
    /// See `CloudSyncMonitor.downloadCount`.
    let downloadCount: Int
    @State private var isFollowing = false
    @ProjectsInStore private var library

    private struct Download: Equatable {
        let isRunning: Bool
        let count: Int
    }

    var body: some View {
        // Something that is always there: a task attached to no view at all never starts.
        Color.clear
            .background {
                if isFollowing { LivingQuery() }
            }
            .task(id: Download(isRunning: isDownloading, count: downloadCount)) {
                // None yet.
                guard downloadCount > 0 else { return }
                guard !isDownloading else {
                    isFollowing = true
                    return
                }
                // What was saved last may still be on its way here.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                isFollowing = false
                library.downloadEnded()
            }
    }

    private struct LivingQuery: View {
        @Query private var projects: [Document]

        var body: some View {
            // ⚠️ It has to be read: a query that no view reads tells nobody anything.
            Color.clear.onChange(of: projects.count) {}
        }
    }
}

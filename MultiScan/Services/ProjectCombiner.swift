//
//  ProjectCombiner.swift
//  MultiScan
//
//  Combines several projects into one: the pages of every project after the first are **moved** into the first, in the order given, and the emptied projects are deleted.
//
//  ## Moved, not copied
//  A page keeps its row — its scan, text, review mark, illustrations, and above all its `Page.uuid` (Spotlight, deep links, saved shortcuts, printed-numbering anchors all go by it). Nothing is read from external storage and nothing is written twice; with iCloud sync on, no scan is uploaded again, only each page's project changes. The first project keeps its own identity, so links to it stay good; links to the others end with them.
//
//  ## What comes along
//  - **Scans shared by separated pages** (`SharedScan`) move with their pages.
//  - **Chapter marks** are on the pages.
//  - **Printed page numbers**: every project keeps the numbering it had. Ranges are anchored to pages, so they simply come along; a range that meant "from the first page of the project" is anchored to what was that project's first page, and a project whose first pages had no printed number gets an unnumbered range there, so that the numbering of the project in front of it doesn't run on into it.
//  - **The export cache** is put together from the projects' caches where those are still good (`TextExportCacheService.reconcile`), without reading any page's text.
//
//  ## Two saves, in this order
//  First the move, then the deletion of the emptied projects. A project deleted while it still held its pages would take them with it (the relationship cascades), so each one is deleted only once the store agrees it has none — and with iCloud sync on, the other devices are sent the pages' new project before the deletion of the old one.
//
//  A move that can't be saved is taken back, one property at a time (`rollback()` doesn't do it, see StoreSaving.swift). Left in place, the next save that worked would have combined projects the user was told are not combined. A deletion that can't be saved needs nothing: the pages are where they belong, and the next save tries it again.
//
//  ## A project another device has deleted
//  Its object still looks alive here, pages and all: `isDeleted` says nothing about a deletion saved by another context. Pages moved into such a project are gone with the next save, without an error. So the store is asked for every project (`existsInStore`) before anything is read, and for the first one again just before the move is saved, which can be seconds later when the text of a project has to be read for its cache. If one is missing, nothing is combined: the order and the name were chosen for the projects in the list.
//
//  ## What can't be combined
//  A project that is still importing (the import owns its page numbers until it ends), or has an import waiting its turn (it would find the project gone, and its pages would go nowhere), and one that is still arriving from iCloud (the pages on their way would arrive for a project that no longer exists). With sync off since, such a project stays short of pages; they are still in iCloud, and sync has to be turned on again first. `obstacle(to:)` says which; the sheet shows it instead of the Combine button.
//
//  There is no undo: the sheet says so.
//

import Foundation
import SwiftData

enum ProjectCombiner {

    /// Why a set of projects can't be combined right now.
    nonisolated enum Obstacle: Equatable, Sendable {
        case importing
        case downloading
        /// Pages are missing, and none are on their way: the project was still arriving when iCloud sync was turned off.
        case incomplete

        var message: LocalizedStringResource {
            switch self {
            case .importing: "A project that is still importing can’t be combined. Try again when the import has finished."
            case .downloading: "A project that is still downloading from iCloud can’t be combined. Try again when all of its pages have arrived."
            case .incomplete: "Some pages of this project are still in iCloud. Turn on iCloud sync in Settings and let them download, then try again."
            }
        }
    }

    nonisolated enum CombineError: LocalizedError, Equatable {
        case needsTwoProjects
        case blocked(Obstacle)
        /// One of the projects isn't in the store any more.
        case projectDeleted

        var errorDescription: String? {
            switch self {
            case .needsTwoProjects: String(localized: "Select two or more projects to combine.")
            case .blocked(let obstacle): String(localized: obstacle.message)
            case .projectDeleted: String(localized: "The projects weren’t combined because one of them has been deleted. Select the projects again to combine the others.")
            }
        }
    }

    struct Outcome {
        /// The combined project: the first of the projects given.
        let project: Document
        /// `Document.uuid`s of the projects that were emptied and deleted.
        let removedProjects: [UUID]
    }

    /// What stands in the way of combining `documents`, if anything does.
    static func obstacle(to documents: [Document], isSyncing: Bool = AppModelContainer.isSyncing) -> Obstacle? {
        if documents.contains(where: ProjectImportPipeline.shared.hasImportWork) { return .importing }
        if documents.contains(where: \.isAwaitingCloudData) { return isSyncing ? .downloading : .incomplete }
        return nil
    }

    /// The order the sheet opens on: oldest project first — the order a document scanned in parts was scanned in. (Home lists the newest first.)
    static func defaultOrder(_ documents: [Document]) -> [Document] {
        documents.sorted { $0.createdAt < $1.createdAt }
    }

    /// Moves the pages of `ordered[1...]` into `ordered[0]`, in that order, and deletes the emptied projects.
    ///
    /// **Close every window showing one of these projects first** (`AppRouter.closeWindows`): a review view holds the page order of the project it shows.
    /// - Parameters:
    ///   - name: the combined project's name; empty keeps the first project's.
    ///   - save: saves the move. Tests put one here that fails.
    @discardableResult
    static func combine(_ ordered: [Document], named name: String, context: ModelContext, save: (ModelContext) throws -> Void = { try $0.save() }) throws -> Outcome {
        var seen = Set<PersistentIdentifier>()
        let documents = ordered.filter { seen.insert($0.persistentModelID).inserted }
        guard documents.count > 1, let target = documents.first else { throw CombineError.needsTwoProjects }
        guard documents.allSatisfy(\.existsInStore) else { throw CombineError.projectDeleted }
        // What another device has changed meanwhile, too: the save below writes the pages' rows whole.
        for document in documents {
            document.refetchWithPages()
            refetchSharedScans(of: document, context: context)
        }
        if let obstacle = obstacle(to: documents) { throw CombineError.blocked(obstacle) }
        // The combined cache is no larger than the projects' own together.
        guard context.hasRoom(forBytes: documents.reduce(0) { $0 + ($1.textExportCache?.count ?? 0) }) else { throw LibraryWriteError.notEnoughSpace }
        guard context.canBeWritten(with: target) else { throw LibraryWriteError.cannotBeWritten(StoreSaveStatus.shared.failure ?? "") }
        let sources = Array(documents.dropFirst())

        // Each project's pages in order, read once — small columns only; nothing of a page is needed here but its number and identity.
        let pagesByProject: [(document: Document, pages: [Page])] = documents.map { document in
            let pages = document.lightweightPages().inPageOrder()
            // The numbering plan and everything durable names a page by this.
            for page in pages where page.uuid == nil { page.uuid = UUID() }
            return (document, pages)
        }

        // The cache entries of the pages about to move, by page: taken now, while each cache can still be checked against its own project.
        var knownEntries: [PersistentIdentifier: PageCacheEntry] = [:]
        var storage = target.cachedStorageBytes - Int64(target.textExportCache?.count ?? 0)
        for (document, pages) in pagesByProject.dropFirst() {
            storage += document.cachedStorageBytes - Int64(document.textExportCache?.count ?? 0)
            guard let cache = TextExportCacheService.loadFreshCache(from: document) else { continue }
            let pageIDs = Dictionary(pages.map { ($0.pageNumber, $0.persistentModelID) }, uniquingKeysWith: { first, _ in first })
            for entry in cache.pages {
                if let id = pageIDs[entry.pageNumber] { knownEntries[id] = entry }
            }
        }

        let numbering = combinedNumbering(of: pagesByProject.map { (plan: $0.document.printedNumbering, pageIDs: $0.pages.compactMap(\.uuid)) })

        // Where one of the projects goes by detected numbers, the combined one does, and every page keeps the name it has: it is stored, also where it was worked out. So is that a project's first and last pages have none (`PrintedNumberOrigin.isNot`): left open, the last pages of a book would be counted back from the first number of the next. A gap *inside* a project stays open, and can still close.
        let usesDetectedNumbers = documents.contains(where: \.usesDetectedPageNumbers)
        var numbersBefore: [(page: Page, number: String?, origin: Int, project: Document)] = []
        var labelsBefore: [PersistentIdentifier: PageLabels] = [:]
        if usesDetectedNumbers {
            for (document, pages) in pagesByProject {
                labelsBefore[document.persistentModelID] = document.pageLabels()
                numbersBefore += pages.map { ($0, $0.printedNumber, $0.printedNumberOriginRaw, document) }
            }
        }
        let detectedBefore = Set(documents.filter(\.usesDetectedPageNumbers).map(\.persistentModelID))
        /// What each of these pages is called now, by its number in its own project.
        let namesBefore = numbersBefore.map { labelsBefore[$0.project.persistentModelID]?[$0.page.pageNumber].printedLabel }

        /// Whether a page is in front of its project's first number, or behind the last.
        func isOutside(_ index: Int) -> Bool {
            func hasName(_ other: Int) -> Bool { namesBefore[other] != nil && numbersBefore[other].project === numbersBefore[index].project }
            return !namesBefore.indices[..<index].contains(where: hasName) || !namesBefore.indices[(index + 1)...].contains(where: hasName)
        }

        // What the move changes, for taking it back.
        let original = (totalPages: target.totalPages, numbering: target.printedNumberingData, usesDetectedNumbers: target.usesDetectedPageNumbers, cache: target.textExportCache, storage: target.cachedStorageBytes, name: target.name, emoji: target.emoji, lastModified: target.lastModified)
        let scans = sources.flatMap { source in source.unwrappedSharedScans.map { (scan: $0, project: source) } }
        let pageNumbers = pagesByProject.dropFirst().flatMap { project in project.pages.map { (page: $0, number: $0.pageNumber, project: project.document) } }
        func takeBack() {
            for (scan, project) in scans { scan.document = project }
            for (page, number, project) in pageNumbers {
                page.pageNumber = number
                page.document = project
            }
            target.totalPages = original.totalPages
            target.printedNumberingData = original.numbering
            target.usesDetectedPageNumbers = original.usesDetectedNumbers
            for (page, number, origin, _) in numbersBefore {
                page.printedNumber = number
                page.printedNumberOriginRaw = origin
            }
            target.textExportCache = original.cache
            target.cachedStorageBytes = original.storage
            target.name = original.name
            target.emoji = original.emoji
            target.lastModified = original.lastModified
        }

        // The move.
        var number = pagesByProject[0].pages.last?.pageNumber ?? 0
        for (scan, _) in scans { scan.document = target }
        for (page, _, _) in pageNumbers {
            number += 1
            page.pageNumber = number
            page.document = target
        }
        target.totalPages = target.unwrappedPages.count
        if let numbering { target.printedNumbering = numbering }
        if usesDetectedNumbers {
            target.usesDetectedPageNumbers = true
            for (index, ((page, _, _, project), name)) in zip(numbersBefore, namesBefore).enumerated() {
                let isDetected = detectedBefore.contains(project.persistentModelID)
                if let name {
                    // Counted from ranges someone set: that was said by hand.
                    if !isDetected { page.printedNumberOrigin = .byHand } else if page.isNumberWorkedOut { page.printedNumberOrigin = .settled }
                    page.printedNumber = name
                } else if !isDetected || (page.isNumberWorkedOut && isOutside(index)) {
                    page.printedNumber = nil
                    page.printedNumberOrigin = .isNot
                }
            }
        }

        TextExportCacheService.reconcile(target, known: knownEntries)
        target.cachedStorageBytes = max(0, storage + Int64(target.textExportCache?.count ?? 0))

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != target.name {
            target.name = trimmed
        }
        if (target.emoji ?? "").isEmpty {
            target.emoji = sources.lazy.compactMap(\.emoji).first { !$0.isEmpty }
        }
        target.lastModified = Date()
        do {
            guard target.existsInStore else { throw CombineError.projectDeleted }
            try save(context)
        } catch {
            takeBack()
            throw error
        }

        // The emptied projects go — each only once it really is empty (see the file comment).
        guard target.existsInStore else { throw CombineError.projectDeleted }
        var removed: [UUID] = []
        for source in sources where source.unwrappedPages.isEmpty && source.unwrappedSharedScans.isEmpty && isEmptyInStore(source, context: context) {
            if let uuid = source.uuid { removed.append(uuid) }
            context.delete(source)
        }
        context.saveOrReport()
        return Outcome(project: target, removedProjects: removed)
    }

    /// What `Document.refetchWithPages()` does for the pages. A scan object made when a page was separated keeps the image it was made with; written back, it would replace the smaller one that Optimize Images put there on another device.
    private static func refetchSharedScans(of document: Document, context: ModelContext) {
        let id = document.persistentModelID
        var descriptor = FetchDescriptor<SharedScan>(predicate: #Predicate { $0.document?.persistentModelID == id })
        descriptor.propertiesToFetch = [\.uuid]
        _ = try? context.fetch(descriptor)
    }

    /// Whether the store has neither pages nor scans for `document`. A page can have arrived for it from another device since the relationship was read. `false` when the store can't be asked.
    private static func isEmptyInStore(_ document: Document, context: ModelContext) -> Bool {
        let id = document.persistentModelID
        let pages = try? context.fetchCount(FetchDescriptor<Page>(predicate: #Predicate { $0.document?.persistentModelID == id }))
        let scans = try? context.fetchCount(FetchDescriptor<SharedScan>(predicate: #Predicate { $0.document?.persistentModelID == id }))
        return pages == 0 && scans == 0
    }

    /// The printed-numbering plan of the combined project: every project's own numbering, each still starting where it started. `nil` when none of them has any.
    ///
    /// Pure, on values, so it can be tested without a store.
    /// - Parameter projects: in the combined order — each project's plan and its pages' `uuid`s in page order.
    nonisolated static func combinedNumbering(of projects: [(plan: PrintedNumberingPlan?, pageIDs: [UUID])]) -> PrintedNumberingPlan? {
        guard projects.contains(where: { $0.plan != nil }) else { return nil }
        var ranges: [PrintedNumberingRange] = []
        var unnumbered = Set<UUID>()

        for (index, project) in projects.enumerated() {
            let firstPage = project.pageIDs.first
            // Whether a project in front of this one has numbering that would run on into it.
            let numberingIsInForce = !ranges.isEmpty
            var startsOnFirstPage = false
            for var range in project.plan?.ranges ?? [] {
                if range.startPageID == nil {
                    // "From the first page of the project" — which, for every project but the first, is no longer the first page of anything.
                    if index > 0 {
                        guard let firstPage else { continue }
                        range.startPageID = firstPage
                    }
                    startsOnFirstPage = true
                } else if range.startPageID == firstPage {
                    startsOnFirstPage = true
                }
                ranges.append(range)
            }
            unnumbered.formUnion(project.plan?.unnumberedPageIDs ?? [])

            // Pages that had no printed number — the whole project, or the pages in front of where its numbering starts — keep having none, instead of counting on from the project before.
            if numberingIsInForce, !startsOnFirstPage, let firstPage {
                ranges.append(PrintedNumberingRange(startPageID: firstPage, style: .none))
            }
        }
        return PrintedNumberingPlan(ranges: ranges, unnumberedPageIDs: unnumbered)
    }
}

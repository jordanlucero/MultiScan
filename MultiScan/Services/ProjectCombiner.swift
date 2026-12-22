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
//  ## What can't be combined
//  A project that is still importing (the import owns its page numbers until it ends) and one that is still arriving from iCloud (the pages on their way would arrive for a project that no longer exists). `obstacle(to:)` says which; the sheet shows it instead of the Combine button.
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

        var message: LocalizedStringResource {
            switch self {
            case .importing: "A project that is still importing can’t be combined. Try again when the import has finished."
            case .downloading: "A project that is still downloading from iCloud can’t be combined. Try again when all of its pages have arrived."
            }
        }
    }

    nonisolated enum CombineError: LocalizedError, Equatable {
        case needsTwoProjects
        case blocked(Obstacle)

        var errorDescription: String? {
            switch self {
            case .needsTwoProjects: String(localized: "Select two or more projects to combine.")
            case .blocked(let obstacle): String(localized: obstacle.message)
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
    static func obstacle(to documents: [Document]) -> Obstacle? {
        if documents.contains(where: ProjectImportPipeline.shared.isImporting) { return .importing }
        if documents.contains(where: \.isAwaitingCloudData) { return .downloading }
        return nil
    }

    /// The order the sheet opens on: oldest project first — the order a document scanned in parts was scanned in. (Home lists the newest first.)
    static func defaultOrder(_ documents: [Document]) -> [Document] {
        documents.sorted { $0.createdAt < $1.createdAt }
    }

    /// Moves the pages of `ordered[1...]` into `ordered[0]`, in that order, and deletes the emptied projects.
    ///
    /// **Close every window showing one of these projects first** (`AppRouter.closeWindows`): a review view holds the page order of the project it shows.
    /// - Parameter name: the combined project's name; empty keeps the first project's.
    @discardableResult
    static func combine(_ ordered: [Document], named name: String, context: ModelContext) throws -> Outcome {
        var seen = Set<PersistentIdentifier>()
        let documents = ordered.filter { seen.insert($0.persistentModelID).inserted }
        guard documents.count > 1, let target = documents.first else { throw CombineError.needsTwoProjects }
        if let obstacle = obstacle(to: documents) { throw CombineError.blocked(obstacle) }
        let sources = Array(documents.dropFirst())

        // Each project's pages in order, read once — small columns only; nothing of a page is needed here but its number and identity.
        let pagesByProject: [(document: Document, pages: [Page])] = documents.map { document in
            let pages = document.lightweightPages().sorted { $0.pageNumber < $1.pageNumber }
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

        // The move.
        var number = pagesByProject[0].pages.last?.pageNumber ?? 0
        for (document, pages) in pagesByProject.dropFirst() {
            for scan in document.unwrappedSharedScans {
                scan.document = target
            }
            for page in pages {
                number += 1
                page.pageNumber = number
                page.document = target
            }
        }
        target.totalPages = target.unwrappedPages.count
        if let numbering { target.printedNumbering = numbering }

        TextExportCacheService.reconcile(target, known: knownEntries)
        target.cachedStorageBytes = max(0, storage + Int64(target.textExportCache?.count ?? 0))

        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != target.name {
            target.name = trimmed
            // The name was given by hand; an automatic title must not replace it.
            target.isAutoTitled = false
        }
        if (target.emoji ?? "").isEmpty {
            target.emoji = sources.lazy.compactMap(\.emoji).first { !$0.isEmpty }
        }
        target.lastModified = Date()
        try context.save()

        // The emptied projects go — each only once it really is empty (see the file comment).
        var removed: [UUID] = []
        for source in sources where source.unwrappedPages.isEmpty && source.unwrappedSharedScans.isEmpty {
            if let uuid = source.uuid { removed.append(uuid) }
            context.delete(source)
        }
        try context.save()
        return Outcome(project: target, removedProjects: removed)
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

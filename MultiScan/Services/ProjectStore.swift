//
//  ProjectStore.swift
//  MultiScan
//
//  Read-side data access for App Intents, entity queries, Spotlight indexing, and app-wide search.
//
//  ## Isolation
//  `ProjectStore` is a model actor with a queue of its own (`BackgroundModelExecutor`): every fetch runs on its own context, off the main thread, whoever asks. Only `Sendable` snapshots (entities, search hits, fingerprints) cross the actor boundary — never `@Model` objects. All *writes* stay on the main context (`ProjectMaintenance`) so the views and the in-memory objects the UI holds stay coherent.
//

import AppIntents
import CryptoKit
import Foundation
import SwiftData
import UniformTypeIdentifiers
import os

// MARK: - Sendable results

nonisolated struct ProjectSearchHit: Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
    let emoji: String?
    let pageCount: Int
}

nonisolated struct PageSearchHit: Identifiable, Hashable, Sendable {
    let id: UUID
    let projectID: UUID
    let projectName: String
    let projectEmoji: String?
    /// The page's place in the project, for finding it. What it is called is `label`.
    let pageNumber: Int
    /// What the page is called once the project is open (`PageDisplayLabel.short`): its printed number where the project has them.
    let label: String
    /// A short window of the page text around the first match.
    let snippet: String
}

nonisolated struct SearchResults: Sendable {
    let term: String
    let projects: [ProjectSearchHit]
    let pages: [PageSearchHit]
    /// More pages match than `pages` holds. The list says so.
    var hasMorePages = false

    static let empty = SearchResults(term: "", projects: [], pages: [])
    var isEmpty: Bool { projects.isEmpty && pages.isEmpty }
}

/// Deterministic per-row fingerprints the Spotlight indexer diffs against its manifest.
nonisolated struct IndexFingerprints: Sendable {
    var projects: [UUID: String] = [:]
    var pages: [UUID: String] = [:]
    /// Page → owning project, so changed pages can be re-fetched by project.
    var pageProject: [UUID: UUID] = [:]

    /// The pages whose fingerprint isn't the one in `indexed` (by uuid string), one project after another. Entities are fetched by project, and pages in no order had nearly every project read again for every batch.
    func changedPages(since indexed: [String: String]) -> [UUID] {
        let changed = pages.filter { indexed[$0.key.uuidString] != $0.value }.map(\.key)
        return Dictionary(grouping: changed) { pageProject[$0] }.values.flatMap(\.self)
    }

    /// The pages in `indexed` that are no longer in the library.
    func deletedPages(since indexed: [String: String]) -> [UUID] {
        indexed.keys.compactMap { UUID(uuidString: $0) }.filter { pages[$0] == nil }
    }

    func changedProjects(since indexed: [String: String]) -> [UUID] {
        projects.filter { indexed[$0.key.uuidString] != $0.value }.map(\.key)
    }

    func deletedProjects(since indexed: [String: String]) -> [UUID] {
        indexed.keys.compactMap { UUID(uuidString: $0) }.filter { projects[$0] == nil }
    }
}

nonisolated struct ProjectTextExport: Sendable {
    let rtfData: Data?
    let plainText: String
}

/// Conforms to `CustomLocalizedStringResourceConvertible` as well as `LocalizedError`: these errors escape into App Intents (`GetProjectTextIntent`, the entities' `Transferable` exports), and the framework routes thrown errors by type — a `LocalizedError` alone shows as a generic failure.
nonisolated enum ProjectStoreError: LocalizedError, CustomLocalizedStringResourceConvertible {
    case projectNotFound
    case pageNotFound
    case noImage

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .projectNotFound: "That project no longer exists."
        case .pageNotFound: "That page no longer exists."
        case .noImage: "This page has no image."
        }
    }

    var errorDescription: String? {
        String(localized: localizedStringResource)
    }
}

// MARK: - Store

/// Runs a model actor's work on a queue of its own.
///
/// ⚠️ **`@ModelActor` doesn't.** The executor it makes runs the work on the thread the call comes from, wherever the actor was created: a search started by a view, or a query App Intents asks on the main actor, ran on the main thread, and typing and scrolling stopped until it was done (seen on macOS 27.4). A `@concurrent` function that only passes the call on doesn't help either.
nonisolated final class BackgroundModelExecutor: SerialModelExecutor, @unchecked Sendable {
    // Unchecked: the context is only used by the jobs below, which run one at a time.
    let modelContext: ModelContext
    private let queue = DispatchSerialQueue(label: "co.jservices.MultiScan.ProjectStore", autoreleaseFrequency: .workItem)

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }

    func checkIsolated() {
        dispatchPrecondition(condition: .onQueue(queue))
    }
}

/// `ModelActor` by hand and not with the macro, for the sake of the executor.
actor ProjectStore: ModelActor {
    @MainActor static let shared = ProjectStore(modelContainer: AppModelContainer.shared)

    nonisolated let modelContainer: ModelContainer
    nonisolated let modelExecutor: any ModelExecutor

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        modelExecutor = BackgroundModelExecutor(modelContext: ModelContext(modelContainer))
    }

    /// Characters of page text used for summaries / Spotlight descriptions.
    private nonisolated static let summaryLength = 200

    // MARK: Lookup

    private func document(uuid: UUID) -> Document? {
        var descriptor = FetchDescriptor<Document>(predicate: #Predicate { $0.uuid == uuid })
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first
    }

    private func page(uuid: UUID) -> Page? {
        var descriptor = FetchDescriptor<Page>(predicate: #Predicate { $0.uuid == uuid })
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first
    }

    private func allDocuments() -> [Document] {
        (try? modelContext.fetch(FetchDescriptor<Document>())) ?? []
    }

    /// What the pages of `document` are called. Works out the numbering plan only where there is one, from the pages' rows.
    private func pageLabels(of document: Document) -> PageLabels {
        guard document.hasPrintedNumbering else {
            return PageLabels(total: document.totalPages, isNumbered: false, printed: [:])
        }
        return document.pageLabels(of: PageRow.rows(ofProject: document.persistentModelID, uuid: document.uuid, in: modelContainer) ?? [])
    }

    /// The same for several projects. A search for a common word finds pages in nearly every project; from a few projects on, the rows of the whole library are had for less than those of one after the other.
    private func pageLabels(of documents: [Document]) -> [PersistentIdentifier: PageLabels] {
        let numbered = documents.count(where: \.hasPrintedNumbering)
        let rows = numbered > 3 ? PageRow.rowsByProject(in: modelContainer) : nil
        return Dictionary(documents.map { document in
            guard document.hasPrintedNumbering, let id = document.uuid, let rows else { return (document.persistentModelID, pageLabels(of: document)) }
            return (document.persistentModelID, document.pageLabels(of: rows[id] ?? []))
        }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Project entities

    func projectEntity(uuid: UUID) -> ProjectEntity? {
        document(uuid: uuid).flatMap(makeProjectEntity)
    }

    /// Batch resolve for `EntityQuery.entities(for:)` — one fetch for all identifiers, not one each.
    /// Identifiers with no match are simply absent from the result (the framework expects that).
    func projectEntities(uuids: [UUID]) -> [ProjectEntity] {
        guard !uuids.isEmpty else { return [] }
        let wanted = Set(uuids.map { Optional($0) })
        let descriptor = FetchDescriptor<Document>(predicate: #Predicate { wanted.contains($0.uuid) })
        let entities = ((try? modelContext.fetch(descriptor)) ?? []).compactMap(makeProjectEntity)
        let byID = Dictionary(entities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return uuids.compactMap { byID[$0] }
    }

    /// Most recently modified projects first.
    func recentProjectEntities(limit: Int) -> [ProjectEntity] {
        let documents = allDocuments()
        let modified = modificationDates(of: documents)
        return documents
            .sorted { modified($0) > modified($1) }
            .prefix(limit)
            .compactMap(makeProjectEntity)
    }

    /// Each project's last-modified date, worked out once. The date is the newest of the project's pages', so asking a `Document` for it asks the store — inside a sort's comparison that is two queries per comparison.
    private func modificationDates(of documents: [Document]) -> (Document) -> Date {
        let dates = Dictionary(documents.map { ($0.persistentModelID, $0.lastModifiedDate) }, uniquingKeysWith: { first, _ in first })
        return { dates[$0.persistentModelID] ?? $0.createdAt }
    }

    /// Projects whose name matches, plus projects containing pages whose text matches.
    func projectEntities(matching term: String, limit: Int = 20) -> [ProjectEntity] {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return recentProjectEntities(limit: limit) }

        var seen = Set<UUID>()
        var results: [ProjectEntity] = []

        let byName = FetchDescriptor<Document>(predicate: #Predicate { $0.name.localizedStandardContains(trimmed) })
        for document in (try? modelContext.fetch(byName)) ?? [] {
            guard let entity = makeProjectEntity(document), seen.insert(entity.id).inserted else { continue }
            results.append(entity)
            if results.count >= limit { return results }
        }

        // One question per project, "is it on any page?", which stops at the first page that has it. Asking for the matching pages and seeing which projects they belong to needs a limit, and one book with the term on every page used it up: the other projects weren't found.
        let documents = (try? modelContext.fetch(FetchDescriptor<Document>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []
        for document in documents {
            guard let id = document.uuid, !seen.contains(id) else { continue }
            let documentID = document.persistentModelID
            // Written like `Page.isPage(ofProject:)`, so that only the project's own pages are looked through.
            var onAnyPage = FetchDescriptor<Page>(predicate: #Predicate {
                $0.document != nil && $0.document!.persistentModelID == documentID && $0.plainText.localizedStandardContains(trimmed)
            })
            onAnyPage.fetchLimit = 1
            guard (try? modelContext.fetchIdentifiers(onAnyPage))?.isEmpty == false,
                  let entity = makeProjectEntity(document) else { continue }
            seen.insert(id)
            results.append(entity)
            if results.count >= limit { break }
        }
        return results
    }

    /// Executes a parsed Shortcuts "Find Projects where…" filter. Projects are few (pages are the unbounded side), so filtering in memory is bounded — but entities are only built for the survivors, because `makeProjectEntity` re-encodes a cover thumbnail.
    func projectEntities(
        matching filters: [ProjectQueryFilter],
        matchAll: Bool,
        sortedBy: [QuerySortOrder<ProjectSortKey>],
        limit: Int?
    ) -> [ProjectEntity] {
        var documents = allDocuments()
        if !filters.isEmpty {
            documents = documents.filter { document in
                matchAll
                    ? filters.allSatisfy { $0.matches(document) }
                    : filters.contains { $0.matches(document) }
            }
        }
        let modified = modificationDates(of: documents)
        documents.sort { a, b in
            for order in sortedBy {
                if let ascending = order.compare(a, b, modified: modified) { return ascending }
            }
            return modified(a) > modified(b)
        }
        if let limit { documents = Array(documents.prefix(limit)) }
        return documents.compactMap(makeProjectEntity)
    }

    // MARK: Page entities

    /// Batch resolve for `EntityQuery.entities(for:)` — one fetch for all identifiers, not one each.
    func pageEntities(uuids: [UUID]) -> [PageEntity] {
        guard !uuids.isEmpty else { return [] }
        let wanted = Set(uuids.map { Optional($0) })
        let descriptor = FetchDescriptor<Page>(predicate: #Predicate { wanted.contains($0.uuid) })
        let entities = makePageEntities((try? modelContext.fetch(descriptor)) ?? [])
        let byID = Dictionary(entities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return uuids.compactMap { byID[$0] }
    }

    /// Pages of the given projects, restricted to `ids`. Fetches each project once instead of N page lookups.
    func pageEntities(byProject groups: [UUID: [UUID]]) -> [PageEntity] {
        var entities: [PageEntity] = []
        for (projectID, pageIDs) in groups {
            guard let document = document(uuid: projectID) else { continue }
            let id = document.persistentModelID
            let wanted = Set(pageIDs.map { Optional($0) })
            let pages = (try? modelContext.fetch(FetchDescriptor<Page>(predicate: #Predicate { wanted.contains($0.uuid) }))) ?? []
            entities += makePageEntities(pages.filter { $0.document?.persistentModelID == id })
        }
        return entities
    }

    /// Pages of the most recently modified project (for Shortcuts suggestions).
    func suggestedPageEntities(limit: Int) -> [PageEntity] {
        let documents = allDocuments()
        let modified = modificationDates(of: documents)
        guard let document = documents.max(by: { modified($0) < modified($1) }) else { return [] }
        var first = FetchDescriptor<Page>(predicate: Page.isPage(ofProject: document.persistentModelID), sortBy: [SortDescriptor(\.pageNumber)])
        first.fetchLimit = max(1, limit)
        return makePageEntities((try? modelContext.fetch(first)) ?? [])
    }

    func pageEntities(matching term: String, limit: Int = 50) -> [PageEntity] {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return suggestedPageEntities(limit: limit) }
        var descriptor = FetchDescriptor<Page>(
            predicate: #Predicate { $0.plainText.localizedStandardContains(trimmed) },
            sortBy: [SortDescriptor(\.pageNumber)]
        )
        descriptor.fetchLimit = limit
        return makePageEntities((try? modelContext.fetch(descriptor)) ?? [])
    }

    /// Executes a parsed Shortcuts "Find Pages where…" filter. There can be any number of pages, and a page's row holds its thumbnail and its text, so the store does all of the work: every filter, the order and the limit are part of the fetch (`PageQueryFilter.predicate`), and only the pages that are returned are loaded, some at a time.
    func pageEntities(
        matching filters: [PageQueryFilter],
        matchAll: Bool,
        sortedBy: [QuerySortOrder<PageSortKey>],
        limit: Int?
    ) -> [PageEntity] {
        // For a fetch, 0 means no limit.
        if let limit, limit <= 0 { return [] }
        var descriptor = FetchDescriptor<Page>(
            predicate: PageQueryFilter.predicate(for: filters, matchAll: matchAll, among: allDocuments),
            sortBy: sortedBy.flatMap(\.sortDescriptors) + [SortDescriptor(\.pageNumber), SortDescriptor(\.uuid)]
        )
        descriptor.fetchLimit = limit
        // There never are any on this context, and with them identifiers can't be fetched in order.
        descriptor.includePendingChanges = false
        guard let found = try? modelContext.fetchIdentifiers(descriptor) else { return [] }

        // Every page that matches is returned — but a Find with no limit can match the whole library, and each entity's thumbnail is a decode and a JPEG encode. Only the results a list will plausibly show get one.
        var entities: [PageEntity] = []
        var labels: [PersistentIdentifier: PageLabels] = [:]
        for start in stride(from: 0, to: found.count, by: Self.findBatchSize) {
            let batch = Array(found[start..<min(start + Self.findBatchSize, found.count)])
            autoreleasepool {
                let pages = (try? modelContext.fetch(FetchDescriptor<Page>(predicate: #Predicate { batch.contains($0.persistentModelID) }))) ?? []
                let byID = Dictionary(pages.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { first, _ in first })
                entities += makePageEntities(batch.compactMap { byID[$0] }, labels: &labels, thumbnails: Self.thumbnailedResultLimit - entities.count)
            }
        }
        return entities
    }

    private nonisolated static let thumbnailedResultLimit = 60
    private nonisolated static let findBatchSize = 100

    // MARK: App-wide search

    /// Projects whose name matches and pages whose text does. At most `pageLimit` pages, the ones nearest the beginning of their project first; `SearchResults.hasMorePages` says when there are others.
    ///
    /// Gives up, with nothing found, once the task that asked has been cancelled: the next letter was typed. This actor does one thing at a time, so a search that nobody waits for any more holds up the one that somebody does. In a library of 10,000 pages, a word typed at a letter every 300 ms was answered eight seconds after the last one.
    func search(term: String, pageLimit: Int = 200) -> SearchResults {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return .empty }

        let projectDescriptor = FetchDescriptor<Document>(
            predicate: #Predicate { $0.name.localizedStandardContains(trimmed) },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        let projects: [ProjectSearchHit] = ((try? modelContext.fetch(projectDescriptor)) ?? []).compactMap { document in
            guard let id = document.uuid else { return nil }
            return ProjectSearchHit(id: id, name: document.name, emoji: document.emoji, pageCount: document.totalPages)
        }

        var pageDescriptor = FetchDescriptor<Page>(
            predicate: #Predicate { $0.plainText.localizedStandardContains(trimmed) },
            sortBy: [SortDescriptor(\.pageNumber)]
        )
        // One more than is shown, to know whether there are more.
        pageDescriptor.fetchLimit = pageLimit + 1
        guard !Task.isCancelled else { return .empty }
        let found = (try? modelContext.fetch(pageDescriptor)) ?? []
        guard !Task.isCancelled else { return .empty }
        let shown = found.prefix(pageLimit)
        let labels = pageLabels(of: Array(Set(shown.compactMap(\.document))))
        let pages: [PageSearchHit] = shown.compactMap { page in
            guard let id = page.uuid, let document = page.document, let projectID = document.uuid, let projectLabels = labels[document.persistentModelID] else { return nil }
            return PageSearchHit(
                id: id,
                projectID: projectID,
                projectName: document.name,
                projectEmoji: document.emoji,
                pageNumber: page.pageNumber,
                label: projectLabels[page.pageNumber].short,
                snippet: Self.snippet(in: page.plainText, matching: trimmed)
            )
        }
        .sorted { lhs, rhs in
            if lhs.projectID != rhs.projectID {
                let names = lhs.projectName.localizedStandardCompare(rhs.projectName)
                // Two projects of the same name one after the other, not page by page between each other.
                return names == .orderedSame ? lhs.projectID.uuidString < rhs.projectID.uuidString : names == .orderedAscending
            }
            return lhs.pageNumber < rhs.pageNumber
        }

        return SearchResults(term: trimmed, projects: projects, pages: pages, hasMorePages: found.count > pageLimit)
    }

    /// A single-line window of `text` around the first case/diacritic-insensitive match of `term`.
    nonisolated static func snippet(in text: String, matching term: String, radius: Int = 60) -> String {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        guard let range = text.range(of: term, options: options) else {
            return String(text.prefix(radius * 2)).collapsingWhitespace()
        }
        let start = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
        var window = String(text[start..<end]).collapsingWhitespace()
        if start > text.startIndex { window = "…" + window }
        if end < text.endIndex { window += "…" }
        return window
    }

    // MARK: Text export

    /// Combined project text (RTF + plain) built from the export cache — one external read.
    func projectText(uuid: UUID, options: ExportOptions) async throws -> ProjectTextExport {
        guard let document = document(uuid: uuid) else { throw ProjectStoreError.projectNotFound }
        let result = await TextExporter.export(document, options: options)
        return ProjectTextExport(rtfData: result.rtfData, plainText: result.plainText)
    }

    /// What the title suggester needs to know about a project, gathered here so that a rename beginning on Home doesn't walk the project's pages on the main actor (`DocumentCardName`). `nil` when the project is gone.
    func titleEvidence(uuid: UUID) -> ProjectTitleSuggester.Evidence? {
        document(uuid: uuid).map(ProjectTitleSuggester.evidence(for:))
    }

    /// One page's text as RTF: the stored bytes when they are RTF already, which is every page without tables or illustrations. RTF has no attachments, so in the others a table becomes a real one (or tabs, on iOS) and an illustration a note, like in an exported project. Left in, both would be missing without a trace.
    func pageRTF(uuid: UUID) throws -> Data {
        guard let page = page(uuid: uuid) else { throw ProjectStoreError.pageNotFound }
        if let data = page.richTextData, RichTextArchiver.isRTF(data) { return data }
        var hasImages = false
        // No captures: they are only asked for pictures and draft marks, and these options leave both out.
        let text = TextExporter.resolveAttachments(in: page.attributedText, captures: [], options: .simple(separatePages: false), baseFont: PageTextStyle.storageFont, hasImages: &hasImages)
        return RichTextArchiver.rtfData(from: text) ?? Data()
    }

    /// The page image with rotation and display adjustments applied, encoded as JPEG.
    func pageJPEG(uuid: UUID) async throws -> Data {
        guard let page = page(uuid: uuid) else { throw ProjectStoreError.pageNotFound }
        // Read before the wait: the page can be deleted meanwhile.
        let (rotation, increaseContrast, increaseBlackPoint) = (page.rotation, page.increaseContrast, page.increaseBlackPoint)
        guard let source = await page.loadImageSource(),
              let cgImage = PlatformImage.processedCGImage(
                from: source,
                userRotation: rotation,
                increaseContrast: increaseContrast,
                increaseBlackPoint: increaseBlackPoint
              ),
              let jpeg = PlatformImage.encode(cgImage, as: .jpeg, quality: 0.85) else {
            throw ProjectStoreError.noImage
        }
        return jpeg
    }

    // MARK: Fingerprints (Spotlight reconcile)

    /// `nil` when the library couldn't be read. The reconcile treats every project missing from the result as deleted, so a failed fetch must never look like an empty library.
    func fingerprints() -> IndexFingerprints? {
        // Rows and not pages. This runs after every save (the reconcile's debounce is two seconds): walking the pages loaded each one's thumbnail and transcripts to read a number and a date.
        guard let documents = try? modelContext.fetch(FetchDescriptor<Document>()), let rows = PageRow.rowsByProject(in: modelContainer) else { return nil }
        var result = IndexFingerprints()
        for document in documents {
            guard let documentID = document.uuid else { continue }
            let pages = (rows[documentID] ?? []).inPageOrder()
            let newest = pages.max(by: { $0.lastModified < $1.lastModified })
            let modified = [newest?.lastModified, document.lastModified, document.createdAt].compactMap { $0 }.max() ?? document.createdAt
            // `nil` where pages go by their place in the project, which is in the fingerprint anyway.
            let labels = document.hasPrintedNumbering ? document.pageLabels(of: pages) : nil
            result.projects[documentID] = [
                document.name,
                document.emoji ?? "",
                String(document.totalPages),
                String(modified.timeIntervalSinceReferenceDate),
                newest?.uuid?.uuidString ?? "",
                newest?.plainTextUpdatedAt.map { String($0.timeIntervalSinceReferenceDate) } ?? "",
                // What the entry says about the pages and no date tells: how many are reviewed, and which one the summary is from.
                String(pages.count(where: \.isDone)),
                pages.first?.uuid?.uuidString ?? ""
            ].joined(separator: "|")

            for page in pages {
                guard let pageID = page.uuid else { continue }
                result.pages[pageID] = [
                    documentID.uuidString,
                    document.name,
                    String(page.pageNumber),
                    page.isDone ? "1" : "0",
                    String(page.lastModified.timeIntervalSinceReferenceDate),
                    // The indexed text is the mirror, which can be put right without the page having changed (`ProjectMaintenance`).
                    page.plainTextUpdatedAt.map { String($0.timeIntervalSinceReferenceDate) } ?? "",
                    page.originalFileName ?? "",
                    // The page's own name and not the numbering plan: a changed plan renames some of the pages.
                    labels?[page.pageNumber].short ?? ""
                ].joined(separator: "|")
                result.pageProject[pageID] = documentID
            }
        }
        return result
    }

    // MARK: Entity building

    private func makeProjectEntity(_ document: Document) -> ProjectEntity? {
        guard let uuid = document.uuid else { return nil }
        // Two pages are read — the newest (its thumbnail is the cover) and the first (its text is the summary) — and the others only counted.
        let newest = document.lastModifiedPage
        var inOrder = FetchDescriptor<Page>(predicate: Page.isPage(ofProject: document.persistentModelID), sortBy: [SortDescriptor(\.pageNumber)])
        inOrder.fetchLimit = 1
        let first = (try? modelContext.fetch(inOrder))?.first
        let cover = newest?.thumbnailData ?? first?.thumbnailData
        return ProjectEntity(
            id: uuid,
            name: document.name,
            emoji: document.emoji,
            pageCount: document.totalPages,
            reviewedPageCount: document.reviewedPageCount,
            createdAt: document.createdAt,
            lastModified: [newest?.lastModified, document.lastModified, document.createdAt].compactMap { $0 }.max() ?? document.createdAt,
            summary: Self.summary(of: first?.plainText ?? ""),
            coverThumbnail: PlatformImage.thumbnailData(from: cover, maxPixelSize: 200, as: .jpeg, quality: 0.6)
        )
    }

    private func makePageEntities(_ pages: some Sequence<Page>) -> [PageEntity] {
        var labels: [PersistentIdentifier: PageLabels] = [:]
        return makePageEntities(pages, labels: &labels, thumbnails: .max)
    }

    /// - Parameters:
    ///   - labels: what the pages are called, by project. Filled as projects come up, so that each project's numbering is worked out once.
    ///   - thumbnails: how many of the pages get their thumbnail.
    private func makePageEntities(_ pages: some Sequence<Page>, labels: inout [PersistentIdentifier: PageLabels], thumbnails: Int) -> [PageEntity] {
        var entities: [PageEntity] = []
        for page in pages {
            guard let document = page.document else { continue }
            let projectLabels = labels[document.persistentModelID] ?? pageLabels(of: document)
            labels[document.persistentModelID] = projectLabels
            if let entity = makePageEntity(page, label: projectLabels[page.pageNumber], includingThumbnail: entities.count < thumbnails) {
                entities.append(entity)
            }
        }
        return entities
    }

    private func makePageEntity(_ page: Page, label: PageDisplayLabel, includingThumbnail: Bool) -> PageEntity? {
        guard let uuid = page.uuid, let document = page.document, let projectID = document.uuid else { return nil }
        return PageEntity(
            id: uuid,
            projectID: projectID,
            displayLabel: label.short,
            pageNumber: page.pageNumber,
            projectName: document.name,
            isReviewed: page.isDone,
            fileName: page.originalFileName,
            text: page.plainText,
            lastModified: page.lastModified,
            thumbnail: includingThumbnail ? PlatformImage.thumbnailData(from: page.thumbnailData, maxPixelSize: 128, as: .jpeg, quality: 0.6) : nil
        )
    }

    nonisolated static func summary(of text: String) -> String {
        String(text.prefix(summaryLength)).collapsingWhitespace()
    }
}

// MARK: - Main-context maintenance & commands

/// Why an operation on whole projects (combining them, deleting them) stopped before it changed anything, or isn't finished.
nonisolated enum LibraryWriteError: LocalizedError {
    /// The store doesn't take a save; the reason in the system's words. Nothing was changed.
    case cannotBeWritten(String)
    /// The disk is too full for what would have to be written. Nothing was changed.
    case notEnoughSpace
    /// Everything was changed and couldn't be saved. The next save tries again.
    case notSavedYet(String)

    var errorDescription: String? {
        switch self {
        case .cannotBeWritten(let reason): String(localized: "Your projects can’t be changed right now. \(reason)", comment: "The placeholder is the system's description of the error, a full sentence")
        case .notEnoughSpace: String(localized: "There isn’t enough storage space left for this. Please free storage and try again.")
        case .notSavedYet(let reason): String(localized: "The change couldn’t be saved yet. MultiScan will try again. \(reason)", comment: "The placeholder is the system's description of the error, a full sentence")
        }
    }
}

/// Writes that App Intents and the launch sequence perform. Everything here runs on the main
/// context (main-actor isolated, the project default) so the UI's in-memory objects update immediately.
enum ProjectMaintenance {
    private nonisolated static let logger = Logger(subsystem: "co.jservices.MultiScan", category: "ProjectMaintenance")

    /// Assigns missing `uuid`s, gets back text that an upgrade from 1.5 lost, and (re)derives `plainText` mirrors that are stale. Idempotent; runs at every launch before the store is checked and repaired, and again after a download from iCloud; a no-op once all rows are current.
    ///
    /// **A mirror is only written from text that could be read.** Data that doesn't decode leaves it as it is, stale: it may be the last readable copy of the page's words, and the editor falls back on it. Such a page is looked at again at the next pass.
    /// - Returns: number of pages that got an identity or a new mirror.
    @discardableResult
    static func backfillIdentityAndPlainText(context: ModelContext, syncEnabled: Bool = SchemaVersioning.isICloudSyncEnabled) async -> Int {
        // First, while nothing has had a chance to write over the old caches.
        recoverTextOfEarlierVersions(context: context, syncEnabled: syncEnabled)

        // The store's rows say which projects need anything, and are read off the main actor: this runs just after launch, with Home on screen, and on every launch after the first nothing needs doing. What isn't saved yet isn't in them, so with unsaved changes the projects themselves are looked at.
        let rows = context.hasChanges ? nil : await PageRow.loadRowsByProject(in: context.container)

        let documents = (try? context.fetch(FetchDescriptor<Document>())) ?? []
        assignIdentities(to: documents)

        // Pages that have stored text but an empty mirror. Their dates don't give them away: a development build that couldn't read the unformatted pages of a 1.6 library stored empty mirrors for them and marked them as current. What is left here afterwards is pages that really are blank.
        let blank = (try? context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.plainText == "" && $0.richTextData != nil }))) ?? []
        let withoutMirror = Set(blank.map(\.persistentModelID))
        let blankByProject = Dictionary(grouping: blank) { $0.document?.persistentModelID }
        var updatedPages = 0

        for document in documents {
            // The interface gets a turn between projects (below), and Home is on screen: a project further down the list can be gone by the time its turn comes, deleted by the user or by a change from iCloud.
            guard document.existsInStore else { continue }

            // A project whose rows are all in order has nothing to look at but its blank pages. (No rows: it has no pages, or had no identity until just now.)
            let isInOrder = document.uuid.flatMap { rows?[$0] }?.allSatisfy { $0.uuid != nil && !isMirrorStale($0.plainTextUpdatedAt, $0.lastModified) } ?? false
            // Those were looked up before the interface had its turns, and their stored text is read below: looked up again, and only if they are still there (ModelLiveness.swift).
            let pages = isInOrder ? (blankByProject[document.persistentModelID] ?? []).filter(\.existsInStore) : document.lightweightPages()
            if isInOrder { pages.forEach { $0.refetch() } }
            // Not while part of the project is still in iCloud: of two pages with the same file name, the one that is here would get the identity that belongs to the other. The pass that runs when the rest has come names them all.
            let isPartial = syncEnabled && document.totalPages > pages.count
            var updated: Set<PersistentIdentifier> = isPartial || isInOrder ? [] : assignIdentities(to: pages, of: document)

            for page in pages {
                let isStale = isMirrorStale(page.plainTextUpdatedAt, page.lastModified)
                guard isStale || withoutMirror.contains(page.persistentModelID) else { continue }
                // A page with no stored text at all has nothing to derive a mirror from; the one it has stays.
                guard let text = page.richTextData == nil ? page.plainText : RichTextArchiver.plainText(from: page.richTextData) else { continue }
                guard isStale || text != page.plainText else { continue }
                page.plainText = text
                page.plainTextUpdatedAt = page.lastModified
                updated.insert(page.persistentModelID)
            }
            updatedPages += updated.count

            // After the uuids exist: the numbering plan anchors to them.
            migratePrintedNumbering(of: document)

            if context.hasChanges { context.saveOrReport() }
            // The interface gets a turn between projects: this is the main actor, just after launch.
            await Task.yield()
        }

        if updatedPages > 0 {
            logger.info("Backfill complete: \(updatedPages) pages updated across \(documents.count) projects")
        }
        return updatedPages
    }

    /// Whether a page's plain text is older than the text it was made from.
    private nonisolated static func isMirrorStale(_ updated: Date?, _ modified: Date) -> Bool {
        (updated ?? .distantPast) < modified
    }

    /// Libraries that skipped 1.6, or that 1.6 already damaged: pages without any text, stored or mirrored, that count as read. (A page that has only its plain-text mirror keeps it: that is the last copy of its words, and reading the page would write over it.) See `TextExportCacheService.recoverText(of:)`, which gets the text back from the project's old export cache.
    ///
    /// Where there is none to get back (1.4.2 and earlier had no such cache; a page that was blank in 1.5 can't be told from one whose text is gone), the pages are marked as not read. They are not blank, and an empty editor says they are; a page that isn't read says so and offers to read it. Not while iCloud sync is on: then the mark would go to devices that may still have the text.
    private static func recoverTextOfEarlierVersions(context: ModelContext, syncEnabled: Bool) {
        let recognized = PageRecognitionState.recognized.rawValue
        let lost = (try? context.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.richTextData == nil && $0.plainText == "" && $0.recognitionStateRaw == recognized }))) ?? []
        guard !lost.isEmpty else { return }

        var recovered = 0
        for document in Set(lost.compactMap(\.document)) {
            recovered += TextExportCacheService.recoverText(of: document)
        }
        if !syncEnabled {
            // No engine: only pages from before 2.0 have none. A page read since then can be without text too, when reading it failed.
            for page in lost where page.richTextData == nil && page.ocrEngine == nil {
                page.recognitionState = .pending
            }
        }
        if context.hasChanges { context.saveOrReport() }
        logger.notice("Pages without stored text: \(lost.count), recovered: \(recovered)")
    }

    // MARK: Identities of rows from before 2.0

    /// Gives every project without a `uuid` one.
    ///
    /// **Worked out from the row, not made up.** Two devices that share a 1.6 library over iCloud each do this on their own, when they are updated. With random values each would use its own, one set would replace the other when they sync, and everything that names a page by it (the anchors of the printed numbering, saved shortcuts) would point at nothing on one of them. So the values come from what 1.6 stored and both devices have. Dates go in as whole seconds, cut off, so that it doesn't matter how precisely iCloud keeps them.
    private static func assignIdentities(to documents: [Document]) {
        let nameless = documents.filter { $0.uuid == nil }
        guard !nameless.isEmpty else { return }
        var identities = DerivedIdentities(taken: documents.compactMap(\.uuid))
        for document in nameless.sorted(by: { $0.createdAt < $1.createdAt }) {
            let created = DerivedIdentities.seconds(document.createdAt)
            document.uuid = identities.next(from: [["project", created], ["project", created, document.name]])
        }
    }

    /// Gives every page of `document` without a `uuid` one, the same way.
    ///
    /// The file name alone, where it is enough: reading a page again moves its `createdAt`, and a page can be moved to another number, both on one device before the other is updated.
    /// - Returns: the pages that got one.
    private static func assignIdentities(to pages: [Page], of document: Document) -> Set<PersistentIdentifier> {
        let nameless = pages.filter { $0.uuid == nil }
        guard !nameless.isEmpty, let project = document.uuid?.uuidString else { return [] }
        var identities = DerivedIdentities(taken: pages.compactMap(\.uuid))
        for page in nameless.sorted(by: { ($0.createdAt, $0.pageNumber) < ($1.createdAt, $1.pageNumber) }) {
            let created = DerivedIdentities.seconds(page.createdAt)
            let name = page.originalFileName ?? ""
            var candidates = [["page", project, name, created], ["page", project, name, created, String(page.pageNumber)]]
            if !name.isEmpty { candidates.insert(["page", project, name], at: 0) }
            page.uuid = identities.next(from: candidates)
        }
        return Set(nameless.map(\.persistentModelID))
    }

    /// Rewrites a position-based printed-numbering plan (plan version 1, written by schema-3 development builds) in its current page-anchored form. The getter already reads version 1 by anchoring each range to the page now at its position; this just makes that permanent, so later page moves carry the numbering with them. Skipped while any page still lacks a `uuid` — the plan would lose that range.
    /// - Returns: whether the document changed.
    @discardableResult
    static func migratePrintedNumbering(of document: Document) -> Bool {
        guard PrintedNumberingPlan.storedVersion(of: document.printedNumberingData) == 1,
              document.lightweightPages().allSatisfy({ $0.uuid != nil }) else { return false }
        document.printedNumbering = document.printedNumbering
        return true
    }

    /// Deletes projects by identity: `delete(_:context:)` for those that are there.
    static func deleteProjects(uuids: [UUID], context: ModelContext) async throws -> Int {
        var projects: [Document] = []
        for uuid in uuids {
            var descriptor = FetchDescriptor<Document>(predicate: #Predicate { $0.uuid == uuid })
            descriptor.fetchLimit = 1
            projects += try context.fetch(descriptor)
        }
        return try await delete(projects, context: context)
    }

    /// Deletes projects, from Home and from the Delete Project intent. Cascades to pages; Spotlight cleanup follows from the save notification.
    ///
    /// A project that is open in a window is closed first (`AppRouter.closeWindows`) — another window may have it open, and the intent can name the very project on screen. Everything after that wait happens in one main-actor turn, as stopping an import requires.
    ///
    /// Throws `LibraryWriteError`: with nothing changed when the store doesn't take a save, or `.notSavedYet` when only the last save failed. The projects are gone from the screen then, and the next save that works deletes them (see StoreSaving.swift).
    /// - Returns: how many there were to delete.
    static func delete(_ projects: [Document], context: ModelContext) async throws -> Int {
        await AppRouter.shared.closeWindows(showing: projects.filter(\.existsInStore).compactMap(\.uuid))

        // Another device may have deleted some of them, while the user was asked or just now.
        let live = projects.filter(\.existsInStore)
        guard let first = live.first else { return 0 }
        guard context.canBeWritten(with: first) else { throw LibraryWriteError.cannotBeWritten(StoreSaveStatus.shared.failure ?? "") }

        let uuids = live.compactMap(\.uuid)
        for project in live {
            // Stops an import still running into it (see `ProjectImportPipeline.cancelImport`).
            ProjectImportPipeline.shared.cancelImport(of: project)
            context.delete(project)
        }
        guard context.saveOrReport() else { throw LibraryWriteError.notSavedYet(StoreSaveStatus.shared.failure ?? "") }
        // Donations outlive the data they point at unless we prune them.
        deleteDonations(forProjects: uuids)
        return live.count
    }

    /// Drops donations that point at projects which no longer exist. Stale donations degrade
    /// prediction quality, and the system never prunes them on its own.
    nonisolated static func deleteDonations(forProjects uuids: [UUID]) {
        guard !uuids.isEmpty, !AppModelContainer.isHostingTestsOrCanvas else { return }
        Task(priority: .utility) { await removeDonations(forProjects: uuids) }
    }

    @concurrent
    private nonisolated static func removeDonations(forProjects uuids: [UUID]) async {
        for uuid in uuids {
            let identifier = EntityIdentifier(for: ProjectEntity.self, identifier: uuid)
            _ = try? await IntentDonationManager.shared.deleteDonations(
                matching: .entityIdentifier(identifier)
            )
        }
    }

    /// Resolves a project for the UI (deep links / search results).
    static func document(uuid: UUID, context: ModelContext) -> Document? {
        var descriptor = FetchDescriptor<Document>(predicate: #Predicate { $0.uuid == uuid })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }
}

/// Hands out `uuid`s that are worked out from a row's own values, never the same one twice.
private struct DerivedIdentities {
    private var taken: Set<UUID>

    init(taken: [UUID]) {
        self.taken = Set(taken)
    }

    /// The identity made from the first of `candidates` that nothing has yet. The later ones are more particular. A random one if none is free.
    mutating func next(from candidates: [[String]]) -> UUID {
        for parts in candidates {
            let id = Self.uuid(from: parts)
            if taken.insert(id).inserted { return id }
        }
        return UUID()
    }

    static func seconds(_ date: Date) -> String {
        String(format: "%.0f", date.timeIntervalSinceReferenceDate.rounded(.down))
    }

    /// ⚠️ The result is a promise (see `Page.uuid`): the same parts must give the same value in every version of the app.
    private static func uuid(from parts: [String]) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).prefix(16))
        // Version 8 (made by the app's own rule) and the standard variant.
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

// MARK: - String helpers

private nonisolated extension String {
    /// Collapses runs of whitespace/newlines into single spaces (for one-line snippets).
    func collapsingWhitespace() -> String {
        split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}

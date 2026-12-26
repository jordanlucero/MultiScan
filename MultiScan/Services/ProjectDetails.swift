//
//  ProjectDetails.swift
//  MultiScan
//
//  What Project Options ▸ Project Details counts about a project's pages. Everything here is a question to the store (`fetchCount`, or the one newest page), so it costs the same for ten pages as for three thousand and loads no page's thumbnail or text. What would have to be worked out from the pages, the number of words for one, isn't here.
//
//  As the project is saved: a change that is only in memory is counted when it has been.
//

import Foundation
import SwiftData

nonisolated struct ProjectDetails: Equatable, Sendable {
    var pageCount = 0
    var reviewedCount = 0
    var chapterCount = 0
    var illustrationCount = 0
    /// Scans that were separated into two pages each.
    var separatedScanCount = 0
    /// Pages that haven't been read yet, and pages on which no text was found (or that couldn't be read).
    var unreadCount = 0
    var emptyCount = 0
    /// When the page that was changed last was changed.
    var newestPageDate: Date?

    /// Off the calling actor. `nil` when the project can't be found, or the store can't be asked.
    @concurrent
    static func load(ofProject id: PersistentIdentifier, in container: ModelContainer) async -> ProjectDetails? {
        try? ProjectDetails(ofProject: id, in: ModelContext(container))
    }

    /// Each condition is written like `Page.isPage(ofProject:)`, for the reason given there.
    init(ofProject id: PersistentIdentifier, in context: ModelContext) throws {
        let pending = PageRecognitionState.pending.rawValue, empty = PageRecognitionState.empty.rawValue
        pageCount = try context.fetchCount(FetchDescriptor(predicate: Page.isPage(ofProject: id)))
        reviewedCount = try context.fetchCount(FetchDescriptor<Page>(predicate: #Predicate { $0.document != nil && $0.document!.persistentModelID == id && $0.isDone }))
        chapterCount = try context.fetchCount(FetchDescriptor<Page>(predicate: #Predicate { $0.document != nil && $0.document!.persistentModelID == id && $0.sectionTitle != nil }))
        unreadCount = try context.fetchCount(FetchDescriptor<Page>(predicate: #Predicate { $0.document != nil && $0.document!.persistentModelID == id && $0.recognitionStateRaw == pending }))
        emptyCount = try context.fetchCount(FetchDescriptor<Page>(predicate: #Predicate { $0.document != nil && $0.document!.persistentModelID == id && $0.recognitionStateRaw == empty }))
        separatedScanCount = try context.fetchCount(FetchDescriptor(predicate: SharedScan.isScan(ofProject: id)))
        illustrationCount = try context.fetchCount(FetchDescriptor<PageCapture>(predicate: #Predicate { $0.page?.document?.persistentModelID == id }))

        var newest = FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id), sortBy: [SortDescriptor(\.lastModified, order: .reverse)])
        newest.fetchLimit = 1
        newest.propertiesToFetch = [\.lastModified]
        newestPageDate = try context.fetch(newest).first?.lastModified
    }

    init() {}
}

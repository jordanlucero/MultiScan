//
//  EntityQueries.swift
//  MultiScan
//
//  Resolve entities by identifier or search string (Shortcuts, Siri), offer suggestions, answer the Shortcuts "Find…" action (`EntityPropertyQuery`), and re-donate to Spotlight when the system asks (`IndexedEntityQuery`).
//
//  The framework only *parses* a Find filter into `ComparatorMappingType` values — executing it is ours, so the filter/sort vocabulary below is handed to `ProjectStore`, which runs it against SwiftData: projects, of which there are few, in memory; pages in the store. `EnumerableEntityQuery` is deliberately not used: the page store is unbounded.
//

import AppIntents
import CoreSpotlight
import Foundation
import SwiftData

// MARK: - Parsed Find-action filters

/// One parsed comparator from a "Find Projects where…" filter. `Sendable` so it can cross into the
/// `ProjectStore` actor.
nonisolated enum ProjectQueryFilter: Sendable {
    case nameEqualTo(String)
    case nameNotEqualTo(String)
    case nameContains(String)
    case nameHasPrefix(String)
    case pageCountEqualTo(Int)
    case pageCountGreaterThan(Int)
    case pageCountLessThan(Int)
    case createdAfter(Date)
    case createdBefore(Date)
    case modifiedAfter(Date)
    case modifiedBefore(Date)
}

/// One parsed comparator from a "Find Pages where…" filter.
nonisolated enum PageQueryFilter: Sendable {
    case textContains(String)
    case projectNameEqualTo(String)
    case projectNameContains(String)
    case pageNumberEqualTo(Int)
    case pageNumberGreaterThan(Int)
    case pageNumberLessThan(Int)
    case reviewedIs(Bool)
    case modifiedAfter(Date)
    case modifiedBefore(Date)
}

nonisolated enum ProjectSortKey: Sendable { case name, pageCount, createdAt, lastModified }
nonisolated enum PageSortKey: Sendable { case pageNumber, projectName, lastModified }

/// A `Sendable` stand-in for `EntityQuerySort`, which carries a non-`Sendable` `PartialKeyPath`.
nonisolated struct QuerySortOrder<Key: Sendable>: Sendable {
    let key: Key
    let ascending: Bool

    /// `true`/`false` when the two values differ, `nil` when they tie so the next key can decide.
    fileprivate func resolve(_ isOrderedBefore: Bool, _ isEqual: Bool) -> Bool? {
        isEqual ? nil : (ascending ? isOrderedBefore : !isOrderedBefore)
    }
}

// MARK: - Filter / sort execution against the SwiftData models
// `nonisolated extension`: an extension does not inherit the type's `nonisolated`, and these run on `ProjectStore`'s model actor.

nonisolated extension ProjectQueryFilter {
    func matches(_ document: Document) -> Bool {
        switch self {
        case .nameEqualTo(let value): document.name.localizedCaseInsensitiveCompare(value) == .orderedSame
        case .nameNotEqualTo(let value): document.name.localizedCaseInsensitiveCompare(value) != .orderedSame
        case .nameContains(let value): document.name.localizedStandardContains(value)
        case .nameHasPrefix(let value): document.name.lowercased().hasPrefix(value.lowercased())
        case .pageCountEqualTo(let value): document.totalPages == value
        case .pageCountGreaterThan(let value): document.totalPages > value
        case .pageCountLessThan(let value): document.totalPages < value
        case .createdAfter(let value): document.createdAt > value
        case .createdBefore(let value): document.createdAt < value
        case .modifiedAfter(let value): document.lastModifiedDate > value
        case .modifiedBefore(let value): document.lastModifiedDate < value
        }
    }
}

nonisolated extension PageQueryFilter {
    /// The filters as one condition the store can check by itself. `nil` when there are none: every page.
    /// - Parameter documents: the projects. Only asked for when a filter is about their names, which are compared here (the store has no comparison that ignores case the way the current language does) and handed over as a list of projects.
    static func predicate(for filters: [PageQueryFilter], matchAll: Bool, among documents: () -> [Document]) -> Predicate<Page>? {
        let conditions = filters.map { $0.predicate(among: documents) }
        guard let first = conditions.first else { return nil }
        return conditions.dropFirst().reduce(first) { result, condition in
            matchAll
                ? #Predicate { result.evaluate($0) && condition.evaluate($0) }
                : #Predicate { result.evaluate($0) || condition.evaluate($0) }
        }
    }

    private func predicate(among documents: () -> [Document]) -> Predicate<Page> {
        switch self {
        case .textContains(let value):
            return #Predicate { $0.plainText.localizedStandardContains(value) }
        case .projectNameEqualTo(let value):
            return Self.pages(of: documents().filter { $0.name.localizedCaseInsensitiveCompare(value) == .orderedSame })
        case .projectNameContains(let value):
            return Self.pages(of: documents().filter { $0.name.localizedStandardContains(value) })
        case .pageNumberEqualTo(let value):
            return #Predicate { $0.pageNumber == value }
        case .pageNumberGreaterThan(let value):
            return #Predicate { $0.pageNumber > value }
        case .pageNumberLessThan(let value):
            return #Predicate { $0.pageNumber < value }
        case .reviewedIs(let value):
            return #Predicate { $0.isDone == value }
        case .modifiedAfter(let value):
            return #Predicate { $0.lastModified > value }
        case .modifiedBefore(let value):
            return #Predicate { $0.lastModified < value }
        }
    }

    private static func pages(of documents: [Document]) -> Predicate<Page> {
        let ids = documents.map(\.persistentModelID)
        return #Predicate { page in
            page.document.flatMap { ids.contains($0.persistentModelID) } == true
        }
    }
}

nonisolated extension QuerySortOrder where Key == ProjectSortKey {
    /// - Parameter modified: a project's last-modified date. `ProjectStore` passes a lookup it filled once: the date comes from the project's pages, and a sort asks for it at every comparison.
    func compare(_ a: Document, _ b: Document, modified: (Document) -> Date = { $0.lastModifiedDate }) -> Bool? {
        switch key {
        case .name:
            let order = a.name.localizedStandardCompare(b.name)
            return resolve(order == .orderedAscending, order == .orderedSame)
        case .pageCount:
            return resolve(a.totalPages < b.totalPages, a.totalPages == b.totalPages)
        case .createdAt:
            return resolve(a.createdAt < b.createdAt, a.createdAt == b.createdAt)
        case .lastModified:
            let (first, second) = (modified(a), modified(b))
            return resolve(first < second, first == second)
        }
    }
}

nonisolated extension QuerySortOrder where Key == PageSortKey {
    /// The order as the store sorts by it. By name, projects of the same name follow one another whole.
    var sortDescriptors: [SortDescriptor<Page>] {
        let order: SortOrder = ascending ? .forward : .reverse
        return switch key {
        case .pageNumber: [SortDescriptor(\.pageNumber, order: order)]
        case .projectName: [SortDescriptor(\.document?.name, comparator: .localizedStandard, order: order), SortDescriptor(\.document?.uuid)]
        case .lastModified: [SortDescriptor(\.lastModified, order: order)]
        }
    }
}

// MARK: - Project query

// The query/entity/intent types stay main-actor isolated (the project default): `nonisolated` on the type is rejected because it propagates onto the `@Dependency`/`@Property`/`@Parameter` storage. Members the framework calls synchronously are marked `nonisolated` individually; the async requirements run on the main actor.
struct ProjectEntityQuery: EntityQuery, EntityStringQuery, IndexedEntityQuery, EntityPropertyQuery {
    typealias ComparatorMappingType = ProjectQueryFilter

    @Dependency var store: ProjectStore

    nonisolated init() {}

    func entities(for identifiers: [UUID]) async throws -> [ProjectEntity] {
        await store.projectEntities(uuids: identifiers)
    }

    func suggestedEntities() async throws -> [ProjectEntity] {
        await store.recentProjectEntities(limit: 8)
    }

    func entities(matching string: String) async throws -> [ProjectEntity] {
        await store.projectEntities(matching: string)
    }

    // MARK: EntityPropertyQuery

    // `let` + `nonisolated(unsafe)`: the App Intents metadata extractor requires the literal `= QueryProperties { … }` declaration shape (a computed getter fails extraction), and these framework builder types carry no `Sendable` conformance. They are immutable after init.
    nonisolated(unsafe) static let properties = QueryProperties {
        Property(\.$name) {
            EqualToComparator { ProjectQueryFilter.nameEqualTo($0) }
            NotEqualToComparator { ProjectQueryFilter.nameNotEqualTo($0) }
            ContainsComparator { ProjectQueryFilter.nameContains($0) }
            HasPrefixComparator { ProjectQueryFilter.nameHasPrefix($0) }
        }
        Property(\.$pageCount) {
            EqualToComparator { ProjectQueryFilter.pageCountEqualTo($0) }
            GreaterThanComparator { ProjectQueryFilter.pageCountGreaterThan($0) }
            LessThanComparator { ProjectQueryFilter.pageCountLessThan($0) }
        }
        Property(\.$createdAt) {
            GreaterThanComparator { ProjectQueryFilter.createdAfter($0) }
            LessThanComparator { ProjectQueryFilter.createdBefore($0) }
        }
        Property(\.$lastModified) {
            GreaterThanComparator { ProjectQueryFilter.modifiedAfter($0) }
            LessThanComparator { ProjectQueryFilter.modifiedBefore($0) }
        }
    }

    nonisolated(unsafe) static let sortingOptions = SortingOptions {
        SortableBy(\.$name)
        SortableBy(\.$pageCount)
        SortableBy(\.$createdAt)
        SortableBy(\.$lastModified)
    }

    func entities(
        matching comparators: [ProjectQueryFilter],
        mode: ComparatorMode,
        sortedBy: [Sort<ProjectEntity>],
        limit: Int?
    ) async throws -> [ProjectEntity] {
        await store.projectEntities(
            matching: comparators,
            matchAll: mode == .and,
            sortedBy: Self.sortOrders(sortedBy),
            limit: limit
        )
    }

    /// Maps the framework's key-path sorts onto the `Sendable` vocabulary the store understands.
    /// `SortableBy` takes the `$`-projected key path, so that is what comes back in `Sort.by`.
    private static func sortOrders(_ sorts: [Sort<ProjectEntity>]) -> [QuerySortOrder<ProjectSortKey>] {
        sorts.compactMap { sort in
            let key: ProjectSortKey?
            if sort.by == \ProjectEntity.$name { key = .name }
            else if sort.by == \ProjectEntity.$pageCount { key = .pageCount }
            else if sort.by == \ProjectEntity.$createdAt { key = .createdAt }
            else if sort.by == \ProjectEntity.$lastModified { key = .lastModified }
            else { key = nil }
            return key.map { QuerySortOrder(key: $0, ascending: sort.order == .ascending) }
        }
    }

    // MARK: IndexedEntityQuery

    func reindexEntities(for identifiers: [UUID], indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindex(projects: identifiers)
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindexAll()
    }
}

// MARK: - Page query

struct PageEntityQuery: EntityQuery, EntityStringQuery, IndexedEntityQuery, EntityPropertyQuery {
    typealias ComparatorMappingType = PageQueryFilter

    @Dependency var store: ProjectStore

    nonisolated init() {}

    func entities(for identifiers: [UUID]) async throws -> [PageEntity] {
        await store.pageEntities(uuids: identifiers)
    }

    func suggestedEntities() async throws -> [PageEntity] {
        await store.suggestedPageEntities(limit: 20)
    }

    func entities(matching string: String) async throws -> [PageEntity] {
        await store.pageEntities(matching: string)
    }

    // MARK: EntityPropertyQuery

    nonisolated(unsafe) static let properties = QueryProperties {
        Property(\.$text) {
            ContainsComparator { PageQueryFilter.textContains($0) }
        }
        Property(\.$projectName) {
            EqualToComparator { PageQueryFilter.projectNameEqualTo($0) }
            ContainsComparator { PageQueryFilter.projectNameContains($0) }
        }
        Property(\.$pageNumber) {
            EqualToComparator { PageQueryFilter.pageNumberEqualTo($0) }
            GreaterThanComparator { PageQueryFilter.pageNumberGreaterThan($0) }
            LessThanComparator { PageQueryFilter.pageNumberLessThan($0) }
        }
        Property(\.$isReviewed) {
            EqualToComparator { PageQueryFilter.reviewedIs($0) }
        }
        Property(\.$lastModified) {
            GreaterThanComparator { PageQueryFilter.modifiedAfter($0) }
            LessThanComparator { PageQueryFilter.modifiedBefore($0) }
        }
    }

    nonisolated(unsafe) static let sortingOptions = SortingOptions {
        SortableBy(\.$pageNumber)
        SortableBy(\.$projectName)
        SortableBy(\.$lastModified)
    }

    func entities(
        matching comparators: [PageQueryFilter],
        mode: ComparatorMode,
        sortedBy: [Sort<PageEntity>],
        limit: Int?
    ) async throws -> [PageEntity] {
        await store.pageEntities(
            matching: comparators,
            matchAll: mode == .and,
            sortedBy: Self.sortOrders(sortedBy),
            limit: limit
        )
    }

    private static func sortOrders(_ sorts: [Sort<PageEntity>]) -> [QuerySortOrder<PageSortKey>] {
        sorts.compactMap { sort in
            let key: PageSortKey?
            if sort.by == \PageEntity.$pageNumber { key = .pageNumber }
            else if sort.by == \PageEntity.$projectName { key = .projectName }
            else if sort.by == \PageEntity.$lastModified { key = .lastModified }
            else { key = nil }
            return key.map { QuerySortOrder(key: $0, ascending: sort.order == .ascending) }
        }
    }

    // MARK: IndexedEntityQuery

    func reindexEntities(for identifiers: [UUID], indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindex(pages: identifiers)
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindexAll()
    }
}

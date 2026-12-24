//
//  ProjectStoreTests.swift
//  MultiScanTests
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Project store")
struct ProjectStoreTests {
    let container = Fixtures.container()

    @Test func snippetWindowsAroundTheMatch() {
        #expect(ProjectStore.snippet(in: "The quick brown fox jumps", matching: "brown", radius: 4) == "…ick brown fox…")
        #expect(ProjectStore.snippet(in: "brown fox", matching: "brown", radius: 4) == "brown fox")
        #expect(ProjectStore.snippet(in: "brown fox jumps", matching: "brown", radius: 2) == "brown f…")
        #expect(ProjectStore.snippet(in: "abc def", matching: "zzz", radius: 2) == "abc")
        #expect(ProjectStore.snippet(in: "Línea con acento", matching: "linea", radius: 50) == "Línea con acento")
    }

    @Test func summaryCollapsesWhitespace() {
        #expect(ProjectStore.summary(of: "a  b\n\nc") == "a b c")
        #expect(ProjectStore.summary(of: String(repeating: "x", count: 300)).count == 200)
    }

    @Test func searchFindsProjectsByNameAndPagesByText() async throws {
        let document = Fixtures.makeProject(named: "Alpha Project", texts: ["Alpha text", "Beta", "Gamma alpha"], in: container.mainContext)
        let store = ProjectStore(modelContainer: container)

        let results = await store.search(term: "alpha")
        #expect(results.term == "alpha")
        #expect(results.projects.map(\.name) == ["Alpha Project"])
        #expect(results.pages.map(\.pageNumber) == [1, 3])
        #expect(results.pages.allSatisfy { $0.projectID == document.uuid })
        #expect(results.pages[0].snippet.localizedCaseInsensitiveContains("alpha"))

        #expect(await store.search(term: "   ").isEmpty)
        #expect(await store.search(term: "nothing here").isEmpty)
    }

    @Test func theStoreWorksOffTheMainThread() async {
        // Called from the main actor, like every query and the search field do.
        #expect(await !ProjectStore(modelContainer: container).isOnTheMainThread)
    }

    @Test func pagesOfProjectsWithTheSameNameAreNotMixedUp() async {
        for _ in 0..<2 {
            Fixtures.makeProject(named: "Scan", texts: Array(repeating: "needle", count: 6), in: container.mainContext)
        }
        let results = await ProjectStore(modelContainer: container).search(term: "needle")
        #expect(results.pages.count == 12)
        #expect(Set(results.pages.prefix(6).map(\.projectID)).count == 1)
        #expect(Set(results.pages.suffix(6).map(\.projectID)).count == 1)
        #expect(results.pages.map(\.pageNumber) == Array(1...6) + Array(1...6))
    }

    @Test func aSearchSaysWhenThereIsMore() async {
        Fixtures.makeProject(texts: Array(repeating: "needle", count: 5), in: container.mainContext)
        let store = ProjectStore(modelContainer: container)
        let cut = await store.search(term: "needle", pageLimit: 4)
        #expect(cut.pages.count == 4)
        #expect(cut.hasMorePages)
        let whole = await store.search(term: "needle", pageLimit: 5)
        #expect(whole.pages.count == 5)
        #expect(!whole.hasMorePages)
    }

    @Test func aBookFullOfATermDoesNotHideTheOtherProjects() async {
        Fixtures.makeProject(named: "Encyclopedia", texts: Array(repeating: "needle", count: 250), in: container.mainContext)
        Fixtures.makeProject(named: "Letters", texts: ["hay", "needle"], in: container.mainContext)
        Fixtures.makeProject(named: "Hay", texts: ["hay"], in: container.mainContext)
        Fixtures.makeProject(named: "About a needle", texts: ["hay"], in: container.mainContext)
        let store = ProjectStore(modelContainer: container)
        // By name first, then by text.
        let found = await store.projectEntities(matching: "needle").map(\.name)
        #expect(found.first == "About a needle")
        #expect(Set(found) == ["About a needle", "Encyclopedia", "Letters"])
        #expect(await store.projectEntities(matching: "needle", limit: 2).count == 2)
    }

    @Test func pagesGoByTheirPrintedNumbers() async throws {
        let document = Fixtures.makeProject(texts: ["cover needle", "needle", "needle"], in: container.mainContext)
        let store = ProjectStore(modelContainer: container)
        let before = try #require(await store.fingerprints())
        #expect(await store.search(term: "needle").pages.map(\.label) == document.sortedPages.map(\.title))

        // Counting starts on the second page; the cover has no number.
        document.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 2, startValue: 1, frontMatter: .none).anchored(to: document.sortedPages)
        try container.mainContext.save()

        let expected = document.sortedPages.map(\.displayLabel.short)
        #expect(expected[1] == PageDisplayLabel.printed("1", number: 2, total: 3).short)
        let fresh = ProjectStore(modelContainer: container)
        let hits = await fresh.search(term: "needle").pages
        #expect(hits.map(\.label) == expected)
        // Where the page is stays what it was: the hit is opened by it.
        #expect(hits.map(\.pageNumber) == [1, 2, 3])
        let ids = document.sortedPages.compactMap(\.uuid)
        #expect(await fresh.pageEntities(uuids: ids).map(\.displayLabel) == expected)

        // Spotlight has to be told the new names.
        let after = try #require(await fresh.fingerprints())
        #expect(Set(after.changedPages(since: strings(before.pages))) == Set(ids))
    }

    // MARK: Find Pages

    @Test func findPagesFiltersSortsAndLimitsInTheStore() async throws {
        let context = container.mainContext
        let atlas = Fixtures.makeProject(named: "Atlas", texts: ["north", "south", "north east"], in: context)
        let ledger = Fixtures.makeProject(named: "ledger", texts: ["north", "sums"], in: context)
        atlas.sortedPages[0].isDone = true
        ledger.sortedPages[1].isDone = true
        ledger.sortedPages[1].lastModified = Date(timeIntervalSinceNow: 1000)
        try context.save()
        let store = ProjectStore(modelContainer: container)

        func find(_ filters: [PageQueryFilter], all: Bool = true, by order: [QuerySortOrder<PageSortKey>] = [.init(key: .projectName, ascending: true)], limit: Int? = nil) async -> [String] {
            await store.pageEntities(matching: filters, matchAll: all, sortedBy: order, limit: limit).map { "\($0.projectName) \($0.pageNumber)" }
        }

        #expect(await find([]) == ["Atlas 1", "Atlas 2", "Atlas 3", "ledger 1", "ledger 2"])
        #expect(await find([.reviewedIs(false)]) == ["Atlas 2", "Atlas 3", "ledger 1"])
        #expect(await find([.reviewedIs(false)], limit: 2) == ["Atlas 2", "Atlas 3"])
        #expect(await find([], limit: 0) == [])
        #expect(await find([.textContains("NORTH"), .reviewedIs(false)]) == ["Atlas 3", "ledger 1"])
        #expect(await find([.textContains("sums"), .pageNumberEqualTo(3)], all: false) == ["Atlas 3", "ledger 2"])
        #expect(await find([.projectNameEqualTo("LEDGER")]) == ["ledger 1", "ledger 2"])
        #expect(await find([.projectNameContains("tla"), .pageNumberGreaterThan(1), .pageNumberLessThan(3)]) == ["Atlas 2"])
        #expect(await find([.projectNameEqualTo("Nothing")]) == [])
        #expect(await find([.textContains("")]) == [])
        #expect(await find([.modifiedAfter(Date(timeIntervalSinceNow: 500))]) == ["ledger 2"])
        #expect(await find([.modifiedBefore(Date(timeIntervalSinceNow: 500))], by: [.init(key: .projectName, ascending: false)]) == ["ledger 1", "Atlas 1", "Atlas 2", "Atlas 3"])
        #expect(await find([], by: [.init(key: .lastModified, ascending: false)], limit: 1) == ["ledger 2"])
        #expect(await find([.projectNameEqualTo("Atlas")], by: [.init(key: .pageNumber, ascending: false)]) == ["Atlas 3", "Atlas 2", "Atlas 1"])
    }

    @Test func findPagesReturnsEveryMatchInOrder() async {
        // More than are loaded at a time.
        Fixtures.makeProject(texts: Array(repeating: "x", count: 230), in: container.mainContext)
        let found = await ProjectStore(modelContainer: container).pageEntities(matching: [.textContains("x")], matchAll: true, sortedBy: [], limit: nil)
        #expect(found.map(\.pageNumber) == Array(1...230))
    }

    // MARK: A page as RTF

    @Test func aPagesTableAndIllustrationAreInItsRTF() async throws {
        let page = Fixtures.makeProject(texts: ["Before"], in: container.mainContext).sortedPages[0]
        let text = NSMutableAttributedString(attributedString: page.attributedText)
        let table = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["Bolts", "twelve"]])))
        for attachment in [table, InlineAttachments.makeCaptureAttachment(captureID: UUID())] {
            text.append(InlineAttachments.attributedString(for: attachment, font: PageTextStyle.storageFont))
        }
        page.attributedText = text
        try container.mainContext.save()

        let rtf = try await ProjectStore(modelContainer: container).pageRTF(uuid: try #require(page.uuid))
        #expect(RichTextArchiver.isRTF(rtf))
        let read = try #require(RichTextArchiver.decodedText(from: rtf)).string
        #expect(read.contains("Before"))
        #expect(read.contains("twelve"))
        #expect(read.contains(String(localized: "[Illustration]")))
    }

    // MARK: What Spotlight has to be told

    /// The fingerprints as the indexer keeps them.
    private func strings(_ fingerprints: [UUID: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: fingerprints.map { ($0.key.uuidString, $0.value) })
    }

    @Test func reviewingAndReorderingChangeTheProjectsEntry() async throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)
        let id = try #require(document.uuid)
        func fingerprint() async throws -> String? {
            try container.mainContext.save()
            return await ProjectStore(modelContainer: container).fingerprints()?.projects[id]
        }
        let original = try await fingerprint()
        let pages = document.sortedPages
        pages[1].isDone = true
        let reviewed = try await fingerprint()
        #expect(reviewed != original)

        // No date says that a page was moved.
        pages[0].pageNumber = 3
        pages[2].pageNumber = 1
        #expect(try await fingerprint() != reviewed)
    }

    @Test func changedPagesComeProjectByProject() {
        var current = IndexFingerprints()
        for _ in 0..<20 {
            let project = UUID()
            for _ in 0..<10 {
                let page = UUID()
                current.pages[page] = "new"
                current.pageProject[page] = project
            }
        }
        let known = current.pages.keys.first!
        let changed = current.changedPages(since: [known.uuidString: "new"])
        #expect(changed.count == 199)
        #expect(!changed.contains(known))
        // Every project comes up once: it changes from one page to the next 19 times.
        let projects = changed.map { current.pageProject[$0] }
        #expect(zip(projects, projects.dropFirst()).count { $0 != $1 } == 19)
    }

    @Test func aReindexRequestForSomethingDeletedStillDeletesIt() {
        let (kept, deleted) = (UUID(), UUID())
        var current = IndexFingerprints()
        current.pages = [kept: "a"]
        current.projects = [kept: "a"]
        // How a request leaves the manifest: the entries are there, with nothing in them.
        let manifest = [kept.uuidString: "", deleted.uuidString: ""]
        #expect(current.changedPages(since: manifest) == [kept])
        #expect(current.deletedPages(since: manifest) == [deleted])
        #expect(current.changedProjects(since: manifest) == [kept])
        #expect(current.deletedProjects(since: manifest) == [deleted])
    }

    @Test func entitiesAndFingerprintsDescribeTheProject() async throws {
        let document = Fixtures.makeProject(named: "Entity Project", texts: ["First page text", "Second"], in: container.mainContext)
        let uuid = try #require(document.uuid)
        let store = ProjectStore(modelContainer: container)

        let entity = try #require(await store.projectEntity(uuid: uuid))
        #expect(entity.id == uuid)
        #expect(entity.name == "Entity Project")
        #expect(entity.pageCount == 2)
        #expect(entity.summary == "First page text")

        let batch = await store.projectEntities(uuids: [uuid, UUID()])
        #expect(batch.map(\.id) == [uuid])

        let pageIDs = Fixtures.sortedPages(of: document).compactMap(\.uuid)
        let pages = await store.pageEntities(uuids: pageIDs)
        #expect(pages.map(\.pageNumber) == [1, 2])
        #expect(pages.map(\.text) == ["First page text", "Second"])

        let fingerprints = try #require(await store.fingerprints())
        #expect(fingerprints.projects[uuid] != nil)
        #expect(fingerprints.pages.count == 2)
        #expect(fingerprints.pageProject.values.allSatisfy { $0 == uuid })

        let export = try await store.projectText(uuid: uuid, options: .simple(separatePages: false))
        #expect(export.plainText == "First page text Second")
        await #expect(throws: ProjectStoreError.self) { try await store.projectText(uuid: UUID(), options: .simple(separatePages: false)) }
    }

    @Test func backfillAssignsIdentityAndRefreshesPlainText() async throws {
        let document = Fixtures.makeProject(texts: ["Real text"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        page.uuid = nil
        page.plainText = "stale"
        page.plainTextUpdatedAt = nil
        document.uuid = nil
        try container.mainContext.save()

        let updated = await ProjectMaintenance.backfillIdentityAndPlainText(context: container.mainContext)

        #expect(updated == 1)
        #expect(page.uuid != nil)
        #expect(document.uuid != nil)
        #expect(page.plainText == "Real text")
        #expect(page.plainTextUpdatedAt == page.lastModified)

        // Idempotent
        #expect(await ProjectMaintenance.backfillIdentityAndPlainText(context: container.mainContext) == 0)
    }

    @Test func deleteProjectsRemovesByIdentity() async throws {
        let keep = Fixtures.makeProject(named: "Keep", texts: ["a"], in: container.mainContext)
        let remove = Fixtures.makeProject(named: "Remove", texts: ["b", "c"], in: container.mainContext)
        let removeID = try #require(remove.uuid)

        let deleted = try await ProjectMaintenance.deleteProjects(uuids: [removeID, UUID()], context: container.mainContext)
        #expect(deleted == 1)

        let remaining = try container.mainContext.fetch(FetchDescriptor<Document>())
        #expect(remaining.map(\.name) == ["Keep"])
        #expect(ProjectMaintenance.document(uuid: keep.uuid!, context: container.mainContext) === keep)
        #expect(ProjectMaintenance.document(uuid: removeID, context: container.mainContext) == nil)
        // Cascade: the removed project's pages are gone too
        #expect(try container.mainContext.fetch(FetchDescriptor<Page>()).count == 1)
    }
}

private extension ProjectStore {
    var isOnTheMainThread: Bool { pthread_main_np() != 0 }
}

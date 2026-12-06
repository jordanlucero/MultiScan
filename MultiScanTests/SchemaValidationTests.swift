//
//  SchemaValidationTests.swift
//  MultiScanTests
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Schema validation", .serialized)
struct SchemaValidationTests {
    let container = Fixtures.container()

    @Test func detectsAndHealsIntegrityIssues() {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        document.totalPages = 5
        pages[2].pageNumber = 7 // 1, 2, 7 — a gap

        let issues = SchemaValidationService.validateDocument(document)
        #expect(issues.count == 2)
        #expect(issues.contains { if case .totalPagesMismatch(_, _, let stored, let actual) = $0 { return stored == 5 && actual == 3 } else { return false } })
        #expect(issues.contains { if case .pageNumberingIssue(_, _, let found, let expected) = $0 { return found == [1, 2, 7] && expected == [1, 2, 3] } else { return false } })
        #expect(issues.allSatisfy { !$0.isCritical })

        let unfixable = SchemaValidationService.attemptSelfHeal(issues: issues, context: container.mainContext)
        #expect(unfixable.isEmpty)
        #expect(document.totalPages == 3)
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3])
        #expect(SchemaValidationService.validateDocument(document).isEmpty)
    }

    @Test func newerSchemaVersionIsCriticalAndNotHealed() {
        let issue = IntegrityIssue.newerSchemaVersion(stored: 99, current: SchemaVersioning.currentVersion)
        #expect(issue.isCritical)
        #expect(SchemaValidationService.attemptSelfHeal(issues: [issue], context: container.mainContext).count == 1)
    }

    @Test func postLoadValidationCreatesMetadataForThisDevice() async throws {
        let issues = await SchemaValidationService.validatePostLoad(context: container.mainContext)
        #expect(issues.isEmpty)
        let metadata = try container.mainContext.fetch(FetchDescriptor<SchemaMetadata>())
        #expect(metadata.count == 1)
        #expect(metadata.first?.deviceID == SchemaMetadata.currentDeviceID)
        #expect(metadata.first?.schemaVersion == SchemaVersioning.currentVersion)
    }

    @Test func preLoadGateOnlyEverRises() {
        let defaults = UserDefaults.standard
        let key = SchemaVersioning.userDefaultsKey
        let original = defaults.object(forKey: key)
        defer {
            if let original { defaults.set(original, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        defaults.removeObject(forKey: key)
        if case .newerThanApp = SchemaValidationService.checkPreLoadCompatibility() { Issue.record("fresh install must be compatible") }
        SchemaValidationService.recordSuccessfulLoad()
        #expect(defaults.integer(forKey: key) == SchemaVersioning.currentVersion)

        defaults.set(SchemaVersioning.currentVersion + 1, forKey: key)
        guard case .newerThanApp(let stored) = SchemaValidationService.checkPreLoadCompatibility() else {
            Issue.record("a newer stored version must gate the launch")
            return
        }
        #expect(stored == SchemaVersioning.currentVersion + 1)

        // Recording a load must never lower the gate
        SchemaValidationService.recordSuccessfulLoad()
        #expect(defaults.integer(forKey: key) == SchemaVersioning.currentVersion + 1)
    }

    // MARK: Repairs wait for iCloud

    @Test func repairsWaitWhileAProjectIsStillArriving() {
        let now = Date()
        let day: TimeInterval = 24 * 3600
        // No sync: what is in the store is all there is.
        #expect(SchemaValidationService.mayHeal(isAwaitingCloudData: true, firstFlagged: nil, now: now, syncEnabled: false))

        // Sync on and complete: only once it has stayed wrong for a day…
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: false, firstFlagged: nil, now: now, syncEnabled: true))
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: false, firstFlagged: now - 3600, lastCloudImport: now - 60, now: now, syncEnabled: true))
        // …and iCloud has finished a download since (the rest of a half-delivered reorder had its chance to arrive). The check runs at launch, before that session's download: a day on the clock alone proves nothing.
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: false, firstFlagged: now - 25 * 3600, now: now, syncEnabled: true))
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: false, firstFlagged: now - 25 * 3600, lastCloudImport: now - 26 * 3600, now: now, syncEnabled: true))
        #expect(SchemaValidationService.mayHeal(isAwaitingCloudData: false, firstFlagged: now - 25 * 3600, lastCloudImport: now - 3600, now: now, syncEnabled: true))
        // A device where sync never runs has nothing half-delivered to wait for: after a week.
        #expect(SchemaValidationService.mayHeal(isAwaitingCloudData: false, firstFlagged: now - 8 * day, now: now, syncEnabled: true))

        // Sync on and pages still missing: not on first sight, not within the week…
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: true, firstFlagged: nil, lastCloudImport: now, now: now, syncEnabled: true))
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: true, firstFlagged: now - 3 * day, lastCloudImport: now - day, now: now, syncEnabled: true))
        // …and never on a device that hasn't finished a download since (it was offline: the pages may yet come).
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: true, firstFlagged: now - 90 * day, lastCloudImport: nil, now: now, syncEnabled: true))
        #expect(!SchemaValidationService.mayHeal(isAwaitingCloudData: true, firstFlagged: now - 90 * day, lastCloudImport: now - 91 * day, now: now, syncEnabled: true))
        // A week without a page, with iCloud delivering other things meanwhile: the pages aren't coming.
        #expect(SchemaValidationService.mayHeal(isAwaitingCloudData: true, firstFlagged: now - 8 * day, lastCloudImport: now - 2 * day, now: now, syncEnabled: true))
    }

    @Test func aPartlyDownloadedProjectIsNotReportedForRenumbering() async {
        let defaults = Fixtures.defaults("schema-\(UUID().uuidString)")
        // What a 300-page project looks like after its first few pages have come down: gaps, and fewer pages than it says it has.
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        pages[1].pageNumber = 5
        pages[2].pageNumber = 9
        document.totalPages = 300
        #expect(SchemaValidationService.validateDocument(document).count == 2)

        let synced = await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: true, defaults: defaults)
        #expect(synced.isEmpty)
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 5, 9])

        // The same store without sync is simply damaged, and is reported.
        let local = await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: false, defaults: defaults)
        #expect(local.count == 2)
    }

    @Test func aCompleteButMisnumberedProjectIsGivenTimeWhenSyncIsOn() async {
        let defaults = Fixtures.defaults("schema-\(UUID().uuidString)")
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        Fixtures.sortedPages(of: document)[2].pageNumber = 7
        let start = Date()

        // First sighting: noted, not repaired.
        let first = await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start)
        #expect(first.isEmpty)
        #expect(defaults.data(forKey: SchemaValidationService.documentQuarantineKey) != nil)

        // An hour later: still waiting.
        let soon = await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start + 3600)
        #expect(soon.isEmpty)

        // Still wrong a day later, but nothing has come down from iCloud in between: still waiting.
        let offline = await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start + 25 * 3600)
        #expect(offline.isEmpty)

        // A download finished since, and it is still wrong: reported.
        defaults.set(start + 2 * 3600, forKey: CloudSyncMonitor.lastSuccessfulImportKey)
        let later = await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start + 25 * 3600)
        #expect(later.count == 1)
        // Reported means about to be repaired: the note is spent.
        #expect(defaults.data(forKey: SchemaValidationService.documentQuarantineKey) == nil)
    }

    @Test func aDownloadThatStoppedIsEventuallyTakenForWhatIsThere() async {
        let defaults = Fixtures.defaults("schema-\(UUID().uuidString)")
        let day: TimeInterval = 24 * 3600
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        document.totalPages = 300
        let start = Date()

        func issues(at offset: TimeInterval) async -> [IntegrityIssue] {
            await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start + offset)
        }

        #expect(await issues(at: 0).isEmpty)

        // A page arrives on day 5: that is progress, and the week starts over.
        let page = Page(pageNumber: 4, text: "D", imageData: nil)
        page.document = document
        document.pages?.append(page)
        #expect(await issues(at: 5 * day).isEmpty)

        // Nine days after that, but this device hasn't finished a single download in the meantime (it was offline): left alone.
        #expect(await issues(at: 14 * day).isEmpty)

        // iCloud has been delivering since, and still no page of this project: it is repaired.
        defaults.set(start + 10 * day, forKey: CloudSyncMonitor.lastSuccessfulImportKey)
        #expect(await issues(at: 14 * day).count == 1)
    }

    // MARK: Orphan pages

    private func makeOrphan(_ text: String) -> Page {
        let page = Page(pageNumber: 1, text: text, imageData: nil)
        container.mainContext.insert(page)
        return page
    }

    private func pageCount() -> Int {
        (try? container.mainContext.fetchCount(FetchDescriptor<Page>())) ?? -1
    }

    @Test func withoutSyncAnOrphanPageIsRemovedAtOnce() throws {
        let defaults = Fixtures.defaults("schema-\(UUID().uuidString)")
        // A page that belongs to a project is never an orphan.
        _ = Fixtures.makeProject(texts: ["A"], in: container.mainContext)
        _ = makeOrphan("lost")
        try container.mainContext.save()
        #expect(pageCount() == 2)

        let deleted = SchemaValidationService.deleteQuarantinedOrphanPages(context: container.mainContext, syncEnabled: false, defaults: defaults)
        try container.mainContext.save()
        #expect(deleted == 1)
        #expect(pageCount() == 1)
    }

    @Test func withSyncAnOrphanPageIsOnlyRemovedOnceItCannotBeADownload() throws {
        let defaults = Fixtures.defaults("schema-\(UUID().uuidString)")
        let day: TimeInterval = 24 * 3600
        _ = makeOrphan("ahead of its project")
        try container.mainContext.save()
        let start = Date()

        func sweep(at offset: TimeInterval) -> Int {
            SchemaValidationService.deleteQuarantinedOrphanPages(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start + offset)
        }

        // First sighting, a day later, and a month later on a device that never finished a download: kept. The pass runs at launch, before that session's download — time alone doesn't show the page's project isn't still on its way.
        #expect(sweep(at: 0) == 0)
        #expect(sweep(at: 2 * day) == 0)
        #expect(sweep(at: 30 * day) == 0)

        // iCloud has been delivering since, but another orphan is new on this pass — records are still coming in: nothing is deleted.
        defaults.set(start + 20 * day, forKey: CloudSyncMonitor.lastSuccessfulImportKey)
        let newcomer = makeOrphan("just arrived")
        try container.mainContext.save()
        #expect(sweep(at: 30 * day) == 0)
        #expect(pageCount() == 2)

        // The newcomer's project arrives; the first page is still alone, a week on with downloads in between: removed.
        let document = Fixtures.makeProject(texts: ["A"], in: container.mainContext)
        newcomer.document = document
        document.pages?.append(newcomer)
        try container.mainContext.save()
        #expect(sweep(at: 31 * day) == 1)
        try container.mainContext.save()
        #expect(pageCount() == 2)
    }

    // MARK: Reset

    @Test func aStoreIsItsDatabaseItsLogsAndItsBlobs() {
        let store = URL(fileURLWithPath: "/tmp/Application Support/default.store")
        let names = SchemaValidationService.storeFiles(for: store).map(\.lastPathComponent)
        #expect(names == ["default.store", "default.store-wal", "default.store-shm", ".default_SUPPORT"])
        #expect(SchemaValidationService.storeFiles(for: store).allSatisfy { $0.deletingLastPathComponent().path == "/tmp/Application Support" })
    }

    @Test func resetRemovesEveryFileOfAStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("reset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("default.store")
        let blobs = directory.appendingPathComponent(".default_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        for url in [store, directory.appendingPathComponent("default.store-wal"), directory.appendingPathComponent("default.store-shm"), blobs.appendingPathComponent("scan")] {
            try Data("x".utf8).write(to: url)
        }
        // A neighbour that is not part of the store stays.
        let neighbour = directory.appendingPathComponent("spotlight-manifest.plist")
        try Data("x".utf8).write(to: neighbour)

        let versionKey = SchemaVersioning.userDefaultsKey
        let original = UserDefaults.standard.object(forKey: versionKey)
        defer {
            if let original { UserDefaults.standard.set(original, forKey: versionKey) } else { UserDefaults.standard.removeObject(forKey: versionKey) }
        }

        #expect(SchemaValidationService.resetDatabase(containerURL: store))
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(left == ["spotlight-manifest.plist"])
    }
}

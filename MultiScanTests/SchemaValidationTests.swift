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

    /// Without this every later export of the project read all its pages one by one.
    @Test func theExportCacheIsStillGoodAfterPagesWereRenumbered() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        Fixtures.sortedPages(of: document)[1].pageNumber = 5
        Fixtures.sortedPages(of: document)[1].pageNumber = 4 // A, C, B as 1, 4, 5
        TextExportCacheService.rebuildCache(for: document)

        _ = SchemaValidationService.attemptSelfHeal(issues: SchemaValidationService.validateDocument(document), context: container.mainContext)
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3])
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.plainText) == Fixtures.sortedPages(of: document).map(\.plainText))
    }

    /// Their entries can't be told apart, so the cache must not be taken for current.
    @Test func theExportCacheIsNotUsedAfterTwoPagesHadOneNumber() {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        Fixtures.sortedPages(of: document)[2].pageNumber = 2
        TextExportCacheService.rebuildCache(for: document)
        _ = SchemaValidationService.attemptSelfHeal(issues: SchemaValidationService.validateDocument(document), context: container.mainContext)
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3])
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil)
    }

    @Test func newerSchemaVersionIsCriticalAndNotHealed() {
        let issue = IntegrityIssue.newerSchemaVersion(stored: 99, current: SchemaVersioning.currentVersion)
        #expect(issue.isCritical)
        #expect(SchemaValidationService.attemptSelfHeal(issues: [issue], context: container.mainContext).count == 1)
    }

    @Test func thisDeviceIsRecordedInTheStore() throws {
        // Read through a context of its own: it has to be saved, not only noted.
        func records() throws -> [SchemaMetadata] { try ModelContext(container).fetch(FetchDescriptor<SchemaMetadata>()) }
        SchemaValidationService.recordThisDevice(in: container.mainContext)
        #expect(try records().map(\.deviceID) == [SchemaMetadata.currentDeviceID])
        #expect(try records().map(\.schemaVersion) == [SchemaVersioning.currentVersion])

        // As 1.6 left it: raised, not joined by another.
        let own = try #require(try container.mainContext.fetch(FetchDescriptor<SchemaMetadata>()).first)
        own.schemaVersion = 1
        try container.mainContext.save()
        SchemaValidationService.recordThisDevice(in: container.mainContext)
        #expect(try records().map(\.schemaVersion) == [SchemaVersioning.currentVersion])
    }

    @Test func aRecordOfANewerVersionIsReported() async throws {
        // `defaults`: without a suite of its own, an empty store clears the real library's notes on what is waiting to be repaired.
        let defaults = Fixtures.defaults("schema")
        SchemaValidationService.recordThisDevice(in: container.mainContext)
        #expect(await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: false, defaults: defaults).isEmpty)
        _ = try addMetadata(device: "other", version: SchemaVersioning.currentVersion + 1)
        let issues = await SchemaValidationService.validatePostLoad(context: container.mainContext, syncEnabled: false, defaults: defaults)
        #expect(issues.count == 1 && issues.allSatisfy(\.isCritical))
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

    // MARK: Other versions on other devices

    private func addMetadata(device: String, version: Int, lastLoad: Date = Date()) throws -> SchemaMetadata {
        let metadata = SchemaMetadata()
        metadata.deviceID = device
        metadata.schemaVersion = version
        metadata.lastSuccessfulLoad = lastLoad
        container.mainContext.insert(metadata)
        try container.mainContext.save()
        return metadata
    }

    @Test func newerDataIsFoundWhenItArrives() throws {
        let current = SchemaVersioning.currentVersion
        #expect(SchemaValidationService.newerSchemaVersion(in: container) == nil)
        let other = try addMetadata(device: "other", version: current)
        #expect(SchemaValidationService.newerSchemaVersion(in: container) == nil)

        // The other device is updated: it changes the record it has, behind this context's back.
        let id = other.persistentModelID
        let elsewhere = ModelContext(container)
        let record = try #require(try elsewhere.fetch(FetchDescriptor<SchemaMetadata>(predicate: #Predicate { $0.persistentModelID == id })).first)
        record.schemaVersion = current + 2
        try elsewhere.save()
        _ = try addMetadata(device: "third", version: current + 1)
        #expect(SchemaValidationService.newerSchemaVersion(in: container) == current + 2)
    }

    @Test func nothingIsSavedOnceTheStoreIsOffLimits() throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["A"], in: context)
        try context.save()
        func storedName() throws -> String? { try ModelContext(container).fetch(FetchDescriptor<Document>()).first?.name }
        let name = document.name

        document.name = "Changed"
        #expect(!context.canBeWritten(with: document, isStoreUsable: false))
        #expect(!context.saveOrReport(isStoreUsable: false))
        #expect(try storedName() == name)
        #expect(context.saveOrReport(isStoreUsable: true))
        #expect(try storedName() == "Changed")
    }

    @Test func devicesStillOnAnOlderVersionAreFound() throws {
        let current = SchemaVersioning.currentVersion
        let now = Date()
        let day: TimeInterval = 24 * 3600
        _ = try addMetadata(device: "old", version: 1, lastLoad: now - 5 * day)
        _ = try addMetadata(device: "preview", version: current - 1, lastLoad: now - day)
        _ = try addMetadata(device: "current", version: current, lastLoad: now)
        _ = try addMetadata(device: "in a drawer", version: 1, lastLoad: now - 60 * day)
        _ = try addMetadata(device: "", version: 1, lastLoad: now)
        // This device's own record from before its update, and a device that has a record of each kind.
        _ = try addMetadata(device: SchemaMetadata.currentDeviceID, version: 1, lastLoad: now)
        _ = try addMetadata(device: "updated", version: 1, lastLoad: now - day)
        _ = try addMetadata(device: "updated", version: current, lastLoad: now)

        #expect(SchemaValidationService.devicesOnOlderVersion(in: container, usedSince: now - 30 * day) == ["old", "preview"])
    }

    @Test func anOlderDeviceIsMentionedOnce() {
        let defaults = Fixtures.defaults("schema")
        let status = LibraryStatus(defaults: defaults)
        status.foundDevices(onOlderVersion: [])
        #expect(status.devicesToUpdate.isEmpty)
        status.foundDevices(onOlderVersion: ["a", "b"])
        #expect(status.devicesToUpdate == ["a", "b"])

        // Not read yet: the next launch says it again.
        #expect(LibraryStatus(defaults: defaults).devicesToUpdate.isEmpty)
        let relaunched = LibraryStatus(defaults: defaults)
        relaunched.foundDevices(onOlderVersion: ["a", "b"])
        #expect(relaunched.devicesToUpdate == ["a", "b"])
        relaunched.dismissDevicesToUpdate()
        #expect(relaunched.devicesToUpdate.isEmpty)

        // Read: only a device that wasn't in the warning is worth another.
        let later = LibraryStatus(defaults: defaults)
        later.foundDevices(onOlderVersion: ["a", "b", "c"])
        #expect(later.devicesToUpdate == ["c"])
    }

    // MARK: A store that has been in iCloud, with sync off now

    @Test func aStoreRemembersThatItHasBeenInICloud() {
        let fresh = Fixtures.defaults("schema")
        #expect(!SchemaVersioning.hasBeenMirrored(defaults: fresh))

        // Last opened by 1.6, which kept no note: the setting was switched on at some time, and off again.
        let from16 = Fixtures.defaults("schema")
        from16.set(false, forKey: SchemaVersioning.iCloudSyncEnabledKey)
        #expect(SchemaVersioning.hasBeenMirrored(defaults: from16))

        // A new store after a reset is this device's own, whatever the setting has been.
        from16.set(false, forKey: SchemaVersioning.storeHasBeenMirroredKey)
        #expect(!SchemaVersioning.hasBeenMirrored(defaults: from16))
    }

    @Test func switchingSyncOnAndOffAgainBeforeARelaunchIsNotSyncing() {
        let defaults = Fixtures.defaults("schema")
        SchemaVersioning.noteOpening(syncEnabled: false, defaults: defaults)
        defaults.set(true, forKey: SchemaVersioning.iCloudSyncEnabledKey)
        defaults.set(false, forKey: SchemaVersioning.iCloudSyncEnabledKey)
        #expect(!SchemaVersioning.hasBeenMirrored(defaults: defaults))
        SchemaVersioning.noteOpening(syncEnabled: false, defaults: defaults)
        #expect(!SchemaVersioning.hasBeenMirrored(defaults: defaults))

        // Opened with sync on once, it stays noted.
        SchemaVersioning.noteOpening(syncEnabled: true, defaults: defaults)
        SchemaVersioning.noteOpening(syncEnabled: false, defaults: defaults)
        #expect(SchemaVersioning.hasBeenMirrored(defaults: defaults))

        // A library 1.6 synced, opened by this version for the first time with sync off.
        let from16 = Fixtures.defaults("schema")
        from16.set(false, forKey: SchemaVersioning.iCloudSyncEnabledKey)
        SchemaVersioning.noteOpening(syncEnabled: false, defaults: from16)
        #expect(SchemaVersioning.hasBeenMirrored(defaults: from16))
    }

    @Test func turningSyncOffHalfwayThroughADownloadRepairsNothing() async throws {
        let defaults = Fixtures.defaults("schema")
        defaults.set(true, forKey: SchemaVersioning.storeHasBeenMirroredKey)
        let context = container.mainContext
        // Three pages of a project of 300, one page whose project hasn't come yet, and a project caught in the middle of a reorder.
        let partial = Fixtures.makeProject(texts: ["A", "B", "C"], in: context)
        Fixtures.sortedPages(of: partial)[2].pageNumber = 9
        partial.totalPages = 300
        let reordered = Fixtures.makeProject(texts: ["A", "B", "C"], in: context)
        Fixtures.sortedPages(of: reordered)[2].pageNumber = 1
        _ = makeOrphan("ahead of its project")
        try context.save()

        // What earlier launches noted, long enough ago for every deadline to be over.
        let day: TimeInterval = 24 * 3600
        let start = Date()
        for offset in [0, 1] {
            let issues = await SchemaValidationService.validatePostLoad(context: context, syncEnabled: true, defaults: defaults, now: start + Double(offset))
            _ = SchemaValidationService.attemptSelfHeal(issues: issues, context: context, syncEnabled: true, defaults: defaults, now: start + Double(offset))
        }
        defaults.set(start + 2 * day, forKey: CloudSyncMonitor.lastSuccessfulImportKey)

        let issues = await SchemaValidationService.validatePostLoad(context: context, syncEnabled: false, defaults: defaults, now: start + 30 * day)
        #expect(issues.isEmpty)
        #expect(SchemaValidationService.attemptSelfHeal(issues: issues + [.orphanPages(count: 1)], context: context, syncEnabled: false, defaults: defaults, now: start + 30 * day).isEmpty)
        #expect(pageCount() == 7)
        #expect(partial.totalPages == 300)
        #expect(Fixtures.sortedPages(of: partial).map(\.pageNumber) == [1, 2, 9])
        #expect(Fixtures.sortedPages(of: reordered).map(\.pageNumber) == [1, 1, 2])

        // Sync is on again: the waiting starts over, because nothing could arrive until now.
        let resumed = await SchemaValidationService.validatePostLoad(context: context, syncEnabled: true, defaults: defaults, now: start + 31 * day)
        #expect(!resumed.contains { if case .orphanPages = $0 { return false } else { return true } })
        _ = SchemaValidationService.attemptSelfHeal(issues: resumed, context: context, syncEnabled: true, defaults: defaults, now: start + 31 * day)
        #expect(pageCount() == 7)
    }

    // MARK: The same repair on every device

    @Test func twoDevicesNumberClashingPagesTheSameWay() async throws {
        // Two pages were each added as number 3 on another device. The order they arrive in differs.
        let ids = [UUID(), UUID(), UUID(), UUID()]
        func repaired(arrivingAs order: [Int], in container: ModelContainer) async throws -> [UUID: Int] {
            let context = container.mainContext
            let document = Document(name: "Shared", totalPages: 4)
            context.insert(document)
            for index in order {
                let page = Page(pageNumber: min(index + 1, 3), text: "\(index)", imageData: nil)
                page.uuid = ids[index]
                page.document = document
                document.pages?.append(page)
                try context.save()
            }
            let defaults = Fixtures.defaults("schema")
            let issues = await SchemaValidationService.validatePostLoad(context: context, syncEnabled: false, defaults: defaults)
            _ = SchemaValidationService.attemptSelfHeal(issues: issues, context: context, syncEnabled: false, defaults: defaults)
            return Dictionary(uniqueKeysWithValues: document.unwrappedPages.compactMap { page in page.uuid.map { ($0, page.pageNumber) } })
        }
        let one = try await repaired(arrivingAs: [0, 1, 2, 3], in: container)
        let other = try await repaired(arrivingAs: [3, 2, 1, 0], in: Fixtures.container())
        #expect(one.values.sorted() == [1, 2, 3, 4])
        #expect(one == other)
    }

    @Test func anOrphanFromBefore20IsNotGivenAnIdentity() throws {
        let defaults = Fixtures.defaults("schema")
        let day: TimeInterval = 24 * 3600
        let page = makeOrphan("from 1.6")
        page.uuid = nil
        try container.mainContext.save()
        let start = Date()

        #expect(SchemaValidationService.deleteQuarantinedOrphanPages(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start) == 0)
        // Another device works its identity out from its project; a made-up one would replace that.
        #expect(page.uuid == nil)
        // It is recognized all the same, and goes when its time is up.
        defaults.set(start + 2 * day, forKey: CloudSyncMonitor.lastSuccessfulImportKey)
        #expect(SchemaValidationService.deleteQuarantinedOrphanPages(context: container.mainContext, syncEnabled: true, defaults: defaults, now: start + 8 * day) == 1)
    }

    // MARK: Imports

    @Test func aProjectBeingImportedIntoIsLeftAlone() async {
        let defaults = Fixtures.defaults("schema")
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: context)
        document.totalPages = 300

        let during = await SchemaValidationService.validatePostLoad(context: context, syncEnabled: false, defaults: defaults) { $0 === document }
        #expect(during.isEmpty)

        // Found before the import started, repaired after: still left alone.
        let before = await SchemaValidationService.validatePostLoad(context: context, syncEnabled: false, defaults: defaults) { _ in false }
        #expect(before.count == 1)
        _ = SchemaValidationService.attemptSelfHeal(issues: before, context: context, syncEnabled: false, defaults: defaults) { $0 === document }
        #expect(document.totalPages == 300)

        // A page was added since the count was taken: the count is what is there now.
        let page = Page(pageNumber: 4, text: "D", imageData: nil)
        page.document = document
        document.pages?.append(page)
        _ = SchemaValidationService.attemptSelfHeal(issues: before, context: context, syncEnabled: false, defaults: defaults) { _ in false }
        #expect(document.totalPages == 4)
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
        let defaults = Fixtures.defaults("schema")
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
        let defaults = Fixtures.defaults("schema")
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
        let defaults = Fixtures.defaults("schema")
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
        let defaults = Fixtures.defaults("schema")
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
        let defaults = Fixtures.defaults("schema")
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
        #expect(names == ["default.store", "default.store-wal", "default.store-shm", ".default_SUPPORT", "default_ckAssets"])
        #expect(SchemaValidationService.storeFiles(for: store).allSatisfy { $0.deletingLastPathComponent().path == "/tmp/Application Support" })
    }

    @Test func resetRemovesEveryFileOfAStore() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("reset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("default.store")
        let blobs = directory.appendingPathComponent(".default_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let assets = directory.appendingPathComponent("default_ckAssets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        for url in [assets.appendingPathComponent("asset"), store, directory.appendingPathComponent("default.store-wal"), directory.appendingPathComponent("default.store-shm"), blobs.appendingPathComponent("scan")] {
            try Data("x".utf8).write(to: url)
        }
        // A neighbour that is not part of the store stays.
        let neighbour = directory.appendingPathComponent("spotlight-manifest.plist")
        try Data("x".utf8).write(to: neighbour)

        let defaults = Fixtures.defaults("schema")
        for key in Self.keptAboutTheStore { defaults.set(1, forKey: key) }
        defaults.set(true, forKey: SchemaVersioning.iCloudSyncEnabledKey)
        defaults.set(true, forKey: SchemaVersioning.storeHasBeenMirroredKey)

        #expect(AppModelContainer.resetStore(at: store, defaults: defaults))
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(left == ["spotlight-manifest.plist"])
        #expect(Self.keptAboutTheStore.allSatisfy { defaults.object(forKey: $0) == nil })
        #expect(!SchemaVersioning.hasBeenMirrored(defaults: defaults))
        // The setting is the user's.
        #expect(defaults.bool(forKey: SchemaVersioning.iCloudSyncEnabledKey))
    }

    /// What `resetStore` removes along with the store.
    private static let keptAboutTheStore = [
        SchemaVersioning.userDefaultsKey, SchemaValidationService.documentQuarantineKey,
        SchemaValidationService.orphanQuarantineKey, CloudSyncMonitor.lastSuccessfulImportKey
    ]

    @Test func aStoreThatCannotBeDeletedKeepsItsGate() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("reset-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = directory.appendingPathComponent("default.store")
        try Data("x".utf8).write(to: store)
        // Nothing can be removed from a folder that can't be written to.
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? manager.removeItem(at: directory)
        }

        let defaults = Fixtures.defaults("schema")
        for key in Self.keptAboutTheStore { defaults.set(99, forKey: key) }
        defaults.set(true, forKey: SchemaVersioning.storeHasBeenMirroredKey)

        #expect(!AppModelContainer.resetStore(at: store, defaults: defaults))
        #expect(manager.fileExists(atPath: store.path))
        #expect(Self.keptAboutTheStore.allSatisfy { defaults.integer(forKey: $0) == 99 })
        #expect(SchemaVersioning.hasBeenMirrored(defaults: defaults))
    }

    @Test func theResetDialogSaysWhatStaysInICloud() {
        let own = String(localized: SchemaRecoveryView.resetMessage(syncEnabled: false, hasBeenMirrored: false))
        let paused = String(localized: SchemaRecoveryView.resetMessage(syncEnabled: false, hasBeenMirrored: true))
        let synced = String(localized: SchemaRecoveryView.resetMessage(syncEnabled: true, hasBeenMirrored: true))
        #expect(Set([own, paused, synced]).count == 3)
        #expect(!own.contains("iCloud"))
        #expect(paused.contains("iCloud") && synced.contains("iCloud"))
    }
}

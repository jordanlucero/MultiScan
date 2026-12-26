//
//  ImportActivity.swift
//  MultiScan
//
//  The pieces of an import that live outside the pipeline's own bookkeeping:
//  - `ImportActivity` — what is happening in one project right now, for the views that show it (Home's card, the Import Status view, the spinners beside page labels, the text panel of a page that is waiting).
//  - `EngineChoice` — which engine reads the pages of one user action, possibly not known yet (the user is asked as soon as the import is queued). Asked with Option held, the same answer says whether this import uses Smart Separate, and may be "Don’t Recognize Text".
//  - `ImportJournal` — the imports this device started and hasn't finished, so they can be resumed, and those still waiting for their turn, so that they aren't lost without a word.
//
//  **Smart Separate in a finished project is one, too** (`Work.separating`, `ProjectImportPipeline.startSeparating`): the project shows it like an import, with the same spinners and the same status view, and its pages are the pipeline's until it is done. Such an activity is published the moment it is asked for, before its turn in the queue has come, because the scans are taken from then on (`holds(_:)`).
//
//  `ProjectImportPipeline` is the only writer of an activity; views read it. It is a class of its own, rather than fields on the pipeline, so that a page being read invalidates the views of *that* project and nothing else.
//

import Foundation
import Observation
import SwiftData
#if os(macOS)
import AppKit
#endif

/// What an import is doing in one project. Published by `ProjectImportPipeline.activity(for:)` from the moment a job starts on the project until its last page has been read.
@Observable
final class ImportActivity {
    enum Work: Sendable {
        /// Pages go into the project and are read.
        case importing
        /// Scans of two pages that are in the project already are separated, and the new pages read.
        case separating
    }

    enum Phase: Sendable {
        /// Scans are to be separated, and another import has to end first.
        case waiting
        /// Scans are being separated. Their pages are read when that is done with all of them.
        case separating
        /// The job's pages are being put into the project (thumbnails made, images stored).
        case adding
        /// The pages are being read.
        case reading
    }

    /// Where a page that hasn't been read yet stands.
    enum PageStatus: Sendable {
        /// It is the page being read now.
        case reading
        /// It is in this import's queue.
        case queued
        /// Nothing is reading it: an import was interrupted, or the project arrived from another device that is still importing it.
        case waiting
    }

    let documentID: PersistentIdentifier

    let work: Work

    /// A new project (as opposed to pages added to an existing one). The review view opens a new project on its Import Status view.
    let isNewProject: Bool

    var phase: Phase

    /// The pages still to be read, the current one included. While scans are separated, also the scans whose turn hasn't come.
    var queuedPageIDs: Set<PersistentIdentifier>

    /// The page being read, if one is.
    var currentPageID: PersistentIdentifier?

    /// Which of the import's pages that is, from 1 on: what Import Status counts. It goes with `totalCount`, and not with the page's place in the project. While scans are separated, which of `scanCount` it is.
    var currentPlace = 0

    /// How many scans are to be separated.
    var scanCount = 0

    /// The scans that have been separated, by the identity their first page has kept. The review view has its undo history forget them.
    var separatedPageIDs: [PersistentIdentifier] = []

    /// The numbers seen on the pages so far, by `Page.uuid`, where the project will go by them (`PageNumberDetector`); `nil` where it won't. **Only to look at** (`name(of:otherwise:in:)`): a number is told by how the pages count, so the next page can still change it, and nothing of this is stored. The project gets its numbers when the last page has been read.
    var seenPageNumbers: [UUID: String]?

    /// The pages this import has read, by `Page.uuid`.
    var readPageIDs: Set<UUID> = []

    /// Pages read so far, and pages in the import altogether (Smart Separate can add to the total as it goes).
    var completedCount: Int
    var totalCount: Int

    /// The engine at work: Apple Vision until it is known that a model writes the text (Vision reads the layout either way). `nil` where nothing is read: the pages of a project bundle come with their text.
    var engineName: String?

    /// Goes up whenever the import changes which pages the project has — a batch inserted, a scan separated in two. The review view refreshes its page order from it.
    var structureVersion = 0

    init(
        documentID: PersistentIdentifier,
        work: Work = .importing,
        isNewProject: Bool,
        phase: Phase = .adding,
        queuedPageIDs: Set<PersistentIdentifier> = [],
        currentPageID: PersistentIdentifier? = nil,
        completedCount: Int = 0,
        totalCount: Int = 0,
        engineName: String? = String(localized: OCREngineKind.vision.label)
    ) {
        self.documentID = documentID
        self.work = work
        self.isNewProject = isNewProject
        self.phase = phase
        self.queuedPageIDs = queuedPageIDs
        self.currentPageID = currentPageID
        self.completedCount = completedCount
        self.totalCount = totalCount
        self.engineName = engineName
    }

    /// Share of the import's pages that have been read, 0…1.
    var fraction: Double {
        guard totalCount > 0 else { return 0 }
        return min(1, Double(completedCount) / Double(totalCount))
    }

    /// Whether the page with this identity is a scan that is about to be separated, or a half that hasn't been read. Such a page can't be edited: its text is about to be replaced. The scan still has its text until then, and keeps it if it isn't separated after all, so its `recognitionState` doesn't say.
    func holds(_ id: PersistentIdentifier) -> Bool {
        work == .separating && queuedPageIDs.contains(id)
    }

    /// Where `page` stands, or `nil` once it has been read. A page that is waiting with no import under way is `.waiting`.
    static func status(of page: Page, in activity: ImportActivity?) -> PageStatus? {
        let id = page.persistentModelID
        guard page.recognitionState == .pending || activity?.holds(id) == true else { return nil }
        guard let activity else { return .waiting }
        if activity.currentPageID == id { return .reading }
        return activity.queuedPageIDs.contains(id) ? .queued : .waiting
    }

    /// What `page` is called in the page lists and over its text. That is `label`, except for a page of an import that is looking for page numbers: the number seen for it so far, or `nil` as long as there is none. It may not have been read yet, or get its number from the pages behind it.
    static func name(of page: Page, otherwise label: PageDisplayLabel, in activity: ImportActivity?) -> PageDisplayLabel? {
        guard let activity, let seen = activity.seenPageNumbers, let uuid = page.uuid,
              // Someone has set page ranges meanwhile.
              let document = page.document, document.usesDetectedPageNumbers || document.printedNumberingData == nil else { return label }
        switch status(of: page, in: activity) {
        case .reading, .queued: return nil
        case .waiting: return label
        case nil:
            // Pages that were in the project before go by the number they have.
            guard activity.isNewProject || activity.readPageIDs.contains(uuid) else { return label }
            return seen[uuid].map { .printed($0, number: label.number, total: label.total) }
        }
    }
}

// MARK: - Engine choice

/// The engine for one import action. Either known from the start (Settings), or the answer to a question that is asked **the moment the choice is made** — when the user queues the import, not when the import's turn in the queue comes. An addition queued behind a long import would otherwise put its question up whenever that import happened to end, long after the files were picked and possibly with nobody there to answer; asked at once, every queued import already knows its model when it starts.
///
/// The import doesn't wait for the answer to get going: the project is put in place and Vision reads the layout meanwhile; only the text (`value()`) waits.
final class EngineChoice {
    /// The configuration, once known.
    private(set) var resolved: OCREngineConfiguration?

    private var task: Task<OCREngineConfiguration, Never>?

    /// The answer also says whether *this import* separates two-page scans (`OCREngineConfiguration.smartSeparateEnabled` of the answer): the question was asked because Option was held, and its sheet has a Smart Separate switch for the import (`ProjectImportPipeline.EngineRequest.withoutText`). Separating is part of reading a page's layout, so such an import's layouts wait for the answer as well as its text (`ProjectImportPipeline.read`); the pages still go into the project meanwhile. Everywhere else Smart Separate is what Settings says when the job starts.
    let decidesSmartSeparate: Bool

    /// Whether somebody is there while the import runs, to be asked for another model when this one doesn't respond. Not for a shortcut: it runs in the background, and a question would hold it up, and every import behind it, until someone happened to open the app.
    let isAttended: Bool

    /// An engine that is already decided.
    init(configuration: OCREngineConfiguration, isAttended: Bool = true) {
        resolved = configuration
        decidesSmartSeparate = false
        self.isAttended = isAttended
    }

    /// An engine the user is asked for. `ask` runs once, starting now.
    init(decidesSmartSeparate: Bool = false, asking ask: @escaping () async -> OCREngineConfiguration) {
        self.decidesSmartSeparate = decidesSmartSeparate
        isAttended = true
        task = Task {
            let configuration = await ask()
            self.resolved = configuration
            return configuration
        }
    }

    /// A second answer, after the first turned out not to work (a model server that isn't responding — `ProjectImportPipeline.respondingEngine`). Every import that shares this choice uses it from here on, so a selection that makes several projects is asked once, not once per project.
    func replace(with configuration: OCREngineConfiguration) {
        var configuration = configuration
        // Another model, the same import: what was said about Smart Separate for it stands.
        if let resolved { configuration.smartSeparateEnabled = resolved.smartSeparateEnabled }
        resolved = configuration
    }

    /// The configuration, waiting for the answer if need be.
    func value() async -> OCREngineConfiguration {
        if let resolved { return resolved }
        return await task?.value ?? OCREngineSettings.shared.configuration
    }
}

// MARK: - Asking for the question

/// The key that asks for "which model?": **Option, held while an import is started** (Mac). The question is then asked whatever would otherwise have settled it — a remembered answer, or "Always ask which model to use" being off, or Apple Vision being the only model there is.
///
/// **For an import, the question asked this way is about the import too** (`ProjectImportPipeline.EngineRequest.withoutText`): its sheet has a Smart Separate switch that applies to this import alone, and the model list ends in "Don’t Recognize Text". Neither is offered when the question comes up by itself ("Always ask which model to use"), nor for Recognize Text Again.
///
/// "Started" is either end of the action: when its command is chosen (the picker opens) or when the files are handed over (Open is clicked, the drop is let go). A view that presents a picker keeps one of these as `@State`, calls `commandChosen()` as the picker opens, and `take()` when the selection arrives; a drop, or a command that acts at once, reads `isHeldNow`.
///
/// Mac only: iOS has no way to ask what keys are down outside a key event (`onModifierKeysChanged` is unavailable there), so an iPad's hardware keyboard doesn't do this. On iPhone and iPad a remembered answer is forgotten by quitting the app, or by changing the engine or "Always ask" in Settings.
struct ModelQuestionKey {
    /// Held when the command was chosen.
    private var wasHeldAtCommand = false

    /// Whether Option is down at this moment.
    static var isHeldNow: Bool {
        #if os(macOS)
        NSEvent.modifierFlags.contains(.option)
        #else
        false
        #endif
    }

    /// The import's command was just chosen and its picker is opening. Every opening is noted afresh, so a picker that was cancelled doesn't decide the next import.
    mutating func commandChosen() {
        wasHeldAtCommand = Self.isHeldNow
    }

    /// The selection has arrived: whether the user asked to be asked, at either end. Starts over for the next import.
    mutating func take() -> Bool {
        defer { wasHeldAtCommand = false }
        return wasHeldAtCommand || Self.isHeldNow
    }
}

// MARK: - Journal

/// The imports this device started and hasn't finished, in UserDefaults: project uuid → how it was being read. `ProjectImportPipeline.resumeInterruptedImports` reads it at launch.
///
/// Local, not part of the synced model, on purpose: a project that reaches another device half-imported must not be picked up there as well.
///
/// ## A page that ends the app
/// The entry names the page being read. Still there at the next launch, and the page still unread, it means that the app ended on that page: because of the page (a picture that takes more memory than there is), or because of something else that happened just then (on the Mac not an ordinary quit: `forgetPagesBeingRead`). So the first time, the page only goes to the end of the line (`interruptedPageIDs`), and the others are read before it. The second time it is given up on (`pageToGiveUp`).
///
/// The pages that are being looked at ahead of their turn (`ProjectImportPipeline.readAhead`) are named as well, because it may have been one of them. They go to the end of the line with it. **A page there is read by itself**, with none beside it, so the second time there is no doubt which one it was.
///
/// ## Imports that haven't started
/// They have no project yet, or haven't touched it, and their files can't be reached again after the app quits. All that can be kept is what they were (`Waiting`), to tell the person at the next launch.
enum ImportJournal {
    nonisolated struct Entry: Codable, Equatable, Sendable {
        var engineKind: String
        var serverBaseURL: String
        var serverModelID: String
        var smartSeparate: Bool
        /// The import leaves its pages without text (`OCREngineConfiguration.skipsText`). Absent = no, which is every entry written before this existed.
        var skipsText: Bool?
        var optimize: Bool
        var isNewProject: Bool
        /// The pages come from a project bundle, with their text (absent = no). Nothing is left to be read when such an import was interrupted, and the file can simply be imported again (`ProjectImportPipeline.settleInterruptedBundle`).
        var isBundle: Bool?
        /// The date-placeholder name of a project the on-device model may still title.
        var placeholderName: String?
        /// How many launches have started on this import again since a page was last read (absent = none). One in which it only waited for its turn doesn't count. See `ProjectImportPipeline.maximumAutomaticResumes`.
        var resumeCount: Int?
        /// How many pages the project should have once this job's pages are all in (absent in entries written before this was recorded).
        var expectedPageCount: Int?
        /// `false` from the moment the job starts until its last page has been inserted. An import interrupted before that is short of pages — the scans that hadn't gone in were only ever in memory — and `resumeInterruptedImports` says so instead of quietly finishing a shorter project.
        var pagesInserted: Bool?
        /// How many pages the project has without the ones that were taken out again because not all could go in, when that couldn't be saved (`ProjectImportPipeline.takeOutInsertedPages`).
        var pagesAfterTakingOut: Int?
        /// `Page.uuid` of the page that is being read at this moment.
        var currentPageID: UUID?
        /// `Page.uuid` of the pages that are being looked at ahead of their turn.
        var aheadPageIDs: [UUID]?
        /// Pages the app has already ended on once: read last, and not a third time.
        var interruptedPageIDs: [UUID]?

        init(configuration: OCREngineConfiguration, smartSeparate: Bool, optimize: Bool, isNewProject: Bool, placeholderName: String?) {
            engineKind = configuration.kind.rawValue
            serverBaseURL = configuration.serverBaseURL.absoluteString
            serverModelID = configuration.serverModelID
            skipsText = configuration.skipsText ? true : nil
            self.smartSeparate = smartSeparate
            self.optimize = optimize
            self.isNewProject = isNewProject
            self.placeholderName = placeholderName
        }

        /// Whether the app ended while the job's pages were going in, so that some are missing and nobody has said so: `pagesPresent` is what the project has at the next launch. When the pages were taken out again, the user was told that none went in. That is so, unless the app quit before it could be saved and they are back.
        func lacksPages(pagesPresent: Int) -> Bool {
            guard pagesInserted == false, let expectedPageCount, pagesPresent < expectedPageCount else { return false }
            return pagesAfterTakingOut.map { pagesPresent > $0 } ?? true
        }
    }

    private static let key = "multiScanImportJournal"

    static func load(from defaults: UserDefaults = .standard) -> [UUID: Entry] {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        var result: [UUID: Entry] = [:]
        for (key, entry) in stored {
            if let uuid = UUID(uuidString: key) { result[uuid] = entry }
        }
        return result
    }

    static func set(_ entry: Entry, for uuid: UUID, in defaults: UserDefaults = .standard) {
        var journal = load(from: defaults)
        journal[uuid] = entry
        store(journal, in: defaults)
    }

    /// Changes the entry for `uuid`, if there is one. Written only when something is different: some of this happens for every page.
    private static func update(_ uuid: UUID, in defaults: UserDefaults, _ change: (inout Entry) -> Void) {
        var journal = load(from: defaults)
        guard let before = journal[uuid] else { return }
        var entry = before
        change(&entry)
        guard entry != before else { return }
        journal[uuid] = entry
        store(journal, in: defaults)
    }

    /// Records the engine once it is known (it may have been asked for after the import began).
    static func updateEngine(_ configuration: OCREngineConfiguration, for uuid: UUID, in defaults: UserDefaults = .standard) {
        update(uuid, in: defaults) { entry in
            entry.engineKind = configuration.kind.rawValue
            entry.serverBaseURL = configuration.serverBaseURL.absoluteString
            entry.serverModelID = configuration.serverModelID
            entry.skipsText = configuration.skipsText ? true : nil
        }
    }

    /// Records whether the import separates two-page scans, once that is known (an import whose question decides it — `EngineChoice.decidesSmartSeparate`).
    static func updateSmartSeparate(_ smartSeparate: Bool, for uuid: UUID, in defaults: UserDefaults = .standard) {
        update(uuid, in: defaults) { $0.smartSeparate = smartSeparate }
    }

    /// Records that every page of the job is in the project: from here on an interruption costs nothing but time.
    static func markPagesInserted(for uuid: UUID, in defaults: UserDefaults = .standard) {
        update(uuid, in: defaults) { $0.pagesInserted = true }
    }

    /// Records that the job's pages were taken out of the project again, which isn't saved yet. `count` pages are left.
    static func markPagesTakenOut(leaving count: Int, for uuid: UUID, in defaults: UserDefaults = .standard) {
        update(uuid, in: defaults) { $0.pagesAfterTakingOut = count }
    }

    /// Records which page is about to be read; `nil` when none is (its layout is read and its text has to wait, or it is held until the app is in front again).
    /// - Parameter ahead: the pages that are looked at meanwhile, ahead of their turn.
    static func setCurrentPage(_ pageID: UUID?, ahead: [UUID] = [], for uuid: UUID, in defaults: UserDefaults = .standard) {
        update(uuid, in: defaults) { entry in
            entry.currentPageID = pageID
            entry.aheadPageIDs = ahead.isEmpty ? nil : ahead
        }
    }

    /// The app is quitting because someone wants it to, which says nothing about the pages it is reading at the moment. (Mac: iOS ends an app without a word.)
    static func forgetPagesBeingRead(in defaults: UserDefaults = .standard) {
        for uuid in load(from: defaults).keys { setCurrentPage(nil, for: uuid, in: defaults) }
    }

    /// Records that a page has been read, or couldn't be. Either way the import is getting somewhere, so the launches it took so far no longer count against it.
    static func markPageDone(_ pageID: UUID?, for uuid: UUID, in defaults: UserDefaults = .standard) {
        update(uuid, in: defaults) { entry in
            entry.currentPageID = nil
            entry.resumeCount = nil
            entry.interruptedPageIDs?.removeAll { $0 == pageID }
            if entry.interruptedPageIDs?.isEmpty == true { entry.interruptedPageIDs = nil }
        }
    }

    /// At launch: settles what the page the app ended on means for the import (see the top of this type).
    /// - Parameter pending: the project's unread pages.
    /// - Returns: the page to give up on, when this was the second time.
    nonisolated static func pageToGiveUp(in entry: inout Entry, pending: [UUID]) -> UUID? {
        let ahead = (entry.aheadPageIDs ?? []).filter { pending.contains($0) && $0 != entry.currentPageID }
        entry.aheadPageIDs = nil
        var interrupted = entry.interruptedPageIDs ?? []
        // It may have been one of these. Never the second time: a page that is suspected is not looked at ahead.
        interrupted += ahead.filter { !interrupted.contains($0) }
        if !interrupted.isEmpty { entry.interruptedPageIDs = interrupted }
        guard let pageID = entry.currentPageID else { return nil }
        entry.currentPageID = nil
        // Read after all, or no longer in the project.
        guard pending.contains(pageID) else { return nil }
        let isSecondTime = interrupted.contains(pageID)
        if isSecondTime {
            interrupted.removeAll { $0 == pageID }
        } else {
            interrupted.append(pageID)
        }
        entry.interruptedPageIDs = interrupted.isEmpty ? nil : interrupted
        return isSecondTime ? pageID : nil
    }

    static func remove(_ uuid: UUID, from defaults: UserDefaults = .standard) {
        var journal = load(from: defaults)
        guard journal.removeValue(forKey: uuid) != nil else { return }
        store(journal, in: defaults)
    }

    /// Forgets every import (the store was reset: there are no projects left to resume one in).
    static func removeAll(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: waitingKey)
    }

    // MARK: Waiting imports

    /// An import that is queued behind another.
    nonisolated struct Waiting: Codable, Sendable {
        let id: UUID
        /// What the person would know it by: a filename, "12 photos".
        let label: String
        /// The run of the app that queued it (`thisRun`).
        let run: UUID
    }

    private static let waitingKey = "multiScanWaitingImports"
    static let thisRun = UUID()

    /// Notes an import that has been queued. `removeWaiting` when it has an entry in the journal, or has ended without one.
    static func addWaiting(_ label: String, run: UUID = thisRun, in defaults: UserDefaults = .standard) -> UUID {
        let waiting = Waiting(id: UUID(), label: label, run: run)
        storeWaiting(loadWaiting(from: defaults) + [waiting], in: defaults)
        return waiting.id
    }

    static func removeWaiting(_ id: UUID, from defaults: UserDefaults = .standard) {
        let all = loadWaiting(from: defaults)
        let kept = all.filter { $0.id != id }
        if kept.count != all.count { storeWaiting(kept, in: defaults) }
    }

    /// The labels of the imports an earlier run never got to, in the order they were queued; they are forgotten with this. Those of this run stay: one may have been queued before the launch gets round to asking.
    static func takeAbandoned(in defaults: UserDefaults = .standard) -> [String] {
        let all = loadWaiting(from: defaults)
        let abandoned = all.filter { $0.run != thisRun }
        if !abandoned.isEmpty { storeWaiting(all.filter { $0.run == thisRun }, in: defaults) }
        return abandoned.map(\.label)
    }

    private static func loadWaiting(from defaults: UserDefaults) -> [Waiting] {
        defaults.data(forKey: waitingKey).flatMap { try? JSONDecoder().decode([Waiting].self, from: $0) } ?? []
    }

    private static func storeWaiting(_ waiting: [Waiting], in defaults: UserDefaults) {
        if waiting.isEmpty {
            defaults.removeObject(forKey: waitingKey)
        } else {
            defaults.set(try? JSONEncoder().encode(waiting), forKey: waitingKey)
        }
    }

    private static func store(_ journal: [UUID: Entry], in defaults: UserDefaults) {
        guard !journal.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        var stored: [String: Entry] = [:]
        for (uuid, entry) in journal { stored[uuid.uuidString] = entry }
        defaults.set(try? JSONEncoder().encode(stored), forKey: key)
    }

    /// The engine configuration a journal entry describes: today's settings (prompt, timeout, API key, the on-device model's location) with the entry's engine and model.
    static func configuration(for entry: Entry, settings: OCREngineSettings) -> OCREngineConfiguration {
        var configuration = settings.configuration
        if let kind = OCREngineKind(storedValue: entry.engineKind), OCREngineKind.availableOnThisPlatform.contains(kind) {
            // An import that was being read by Apple Intelligence goes on with Apple Vision when Apple Intelligence has gone since (switched off, or its model is being updated): the pages are read now rather than left waiting for it.
            configuration.kind = kind == .appleIntelligence && !settings.isAppleIntelligenceAvailable ? .vision : kind
        }
        if let url = URL(string: entry.serverBaseURL) {
            configuration.serverBaseURL = url
            // The key that goes with *that* server — not whichever is configured now.
            configuration.serverAPIKey = settings.apiKey(forServerAt: url)
        }
        configuration.serverModelID = entry.serverModelID
        configuration.smartSeparateEnabled = entry.smartSeparate
        // An import without text stays one when it is resumed: its remaining pages mustn't come back read.
        if entry.skipsText == true {
            configuration.kind = .vision
            configuration.skipsText = true
        }
        return configuration
    }
}

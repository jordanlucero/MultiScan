//
//  ImportActivity.swift
//  MultiScan
//
//  The pieces of an import that live outside the pipeline's own bookkeeping:
//  - `ImportActivity` — what is happening in one project right now, for the views that show it (Home's card, the Import Status view, the spinners beside page labels, the text panel of a page that is waiting).
//  - `EngineChoice` — which engine reads the pages of one user action, possibly not known yet (the user is asked as soon as the import is queued). Asked with Option held, the same answer says whether this import uses Smart Separate, and may be "Don’t Recognize Text".
//  - `ImportJournal` — the imports this device started and hasn't finished, so they can be resumed.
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
    enum Phase: Sendable {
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

    /// A new project (as opposed to pages added to an existing one). The review view opens a new project on its Import Status view.
    let isNewProject: Bool

    var phase: Phase

    /// The pages still to be read, the current one included.
    var queuedPageIDs: Set<PersistentIdentifier>

    /// The page being read, if one is.
    var currentPageID: PersistentIdentifier?

    /// Pages read so far, and pages in the import altogether (Smart Separate can add to the total as it goes).
    var completedCount: Int
    var totalCount: Int

    /// The engine at work: Apple Vision until it is known that a model writes the text (Vision reads the layout either way).
    var engineName: String

    /// Goes up whenever the import changes which pages the project has — a batch inserted, a scan separated in two. The review view refreshes its page order from it.
    var structureVersion = 0

    /// Jobs working on this project. The pipeline removes the activity when the last one ends.
    var sessionCount = 0

    init(
        documentID: PersistentIdentifier,
        isNewProject: Bool,
        phase: Phase = .adding,
        queuedPageIDs: Set<PersistentIdentifier> = [],
        currentPageID: PersistentIdentifier? = nil,
        completedCount: Int = 0,
        totalCount: Int = 0,
        engineName: String = String(localized: OCREngineKind.vision.label)
    ) {
        self.documentID = documentID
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

    /// Where `page` stands, or `nil` once it has been read.
    func status(of page: Page) -> PageStatus? {
        Self.status(of: page, in: self)
    }

    /// `status(of:)` for callers that may not have an activity: a page that is waiting with no import under way is `.waiting`.
    static func status(of page: Page, in activity: ImportActivity?) -> PageStatus? {
        guard page.recognitionState == .pending else { return nil }
        guard let activity else { return .waiting }
        let id = page.persistentModelID
        if activity.currentPageID == id { return .reading }
        return activity.queuedPageIDs.contains(id) ? .queued : .waiting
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

    /// An engine that is already decided.
    init(configuration: OCREngineConfiguration) {
        resolved = configuration
        decidesSmartSeparate = false
    }

    /// An engine the user is asked for. `ask` runs once, starting now.
    init(decidesSmartSeparate: Bool = false, asking ask: @escaping () async -> OCREngineConfiguration) {
        self.decidesSmartSeparate = decidesSmartSeparate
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
enum ImportJournal {
    nonisolated struct Entry: Codable, Sendable {
        var engineKind: String
        var serverBaseURL: String
        var serverModelID: String
        var smartSeparate: Bool
        /// The import leaves its pages without text (`OCREngineConfiguration.skipsText`). Absent = no, which is every entry written before this existed.
        var skipsText: Bool?
        var optimize: Bool
        var isNewProject: Bool
        /// The date-placeholder name of a project the on-device model may still title.
        var placeholderName: String?
        /// How many launches have already picked this import up again (absent = none). See `ProjectImportPipeline.maximumAutomaticResumes`.
        var resumeCount: Int?
        /// How many pages the project should have once this job's pages are all in (absent in entries written before this was recorded).
        var expectedPageCount: Int?
        /// `false` from the moment the job starts until its last page has been inserted. An import interrupted before that is short of pages — the scans that hadn't gone in were only ever in memory — and `resumeInterruptedImports` says so instead of quietly finishing a shorter project.
        var pagesInserted: Bool?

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

    /// Records the engine once it is known (it may have been asked for after the import began).
    static func updateEngine(_ configuration: OCREngineConfiguration, for uuid: UUID, in defaults: UserDefaults = .standard) {
        var journal = load(from: defaults)
        guard var entry = journal[uuid] else { return }
        entry.engineKind = configuration.kind.rawValue
        entry.serverBaseURL = configuration.serverBaseURL.absoluteString
        entry.serverModelID = configuration.serverModelID
        entry.skipsText = configuration.skipsText ? true : nil
        journal[uuid] = entry
        store(journal, in: defaults)
    }

    /// Records whether the import separates two-page scans, once that is known (an import whose question decides it — `EngineChoice.decidesSmartSeparate`).
    static func updateSmartSeparate(_ smartSeparate: Bool, for uuid: UUID, in defaults: UserDefaults = .standard) {
        var journal = load(from: defaults)
        guard var entry = journal[uuid], entry.smartSeparate != smartSeparate else { return }
        entry.smartSeparate = smartSeparate
        journal[uuid] = entry
        store(journal, in: defaults)
    }

    /// Records that every page of the job is in the project: from here on an interruption costs nothing but time.
    static func markPagesInserted(for uuid: UUID, in defaults: UserDefaults = .standard) {
        var journal = load(from: defaults)
        guard var entry = journal[uuid] else { return }
        entry.pagesInserted = true
        journal[uuid] = entry
        store(journal, in: defaults)
    }

    static func remove(_ uuid: UUID, from defaults: UserDefaults = .standard) {
        var journal = load(from: defaults)
        guard journal.removeValue(forKey: uuid) != nil else { return }
        store(journal, in: defaults)
    }

    /// Forgets every import (the store was reset: there are no projects left to resume one in).
    static func removeAll(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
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

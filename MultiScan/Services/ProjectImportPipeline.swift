//
//  ProjectImportPipeline.swift
//  MultiScan
//
//  The one import path: files/folders/Photos → page images → a project whose pages are read one by one. Used by the Home screen, the review view (adding pages), the share extension hand-off, and the "Start New Project" App Intent.
//
//  Main-actor isolated (the project default): it owns observable in-flight state and writes SwiftData models. The heavy stages are `@concurrent` (`plan`, `scan`, `PDFImportService.renderPDF`, `OCRService`'s per-page work) and report back here.
//
//  ## An import is visible from its first moment
//  The project and **all of its pages exist before anything has been read**: each page is inserted with its image and `recognitionState == .pending`, then read in order. Home's card shows the page count and a rising fill; the project can be opened while it is still importing, pages that are done can be reviewed and edited, and the ones still waiting show their image with a spinner. Pages are saved as they are read, so an import that is interrupted (the app quits) is picked up again at the next launch (`resumeInterruptedImports`, from `ImportJournal` in UserDefaults — local on purpose, so a device that merely *receives* a half-imported project over iCloud never starts reading it).
//
//  Per page, two stages (`OCRService`): **layout** (Vision, always — and Smart Separate's decision, which can turn one page into two) and **text** (Vision's transcript, or a transformer model's). They are separate because the engine may not be known yet: with "Always ask which model to use" on, the question (`engineRequest`) is asked the moment an import is queued (`makeEngineChoice`) — not when its turn comes, which for an addition waiting behind another import can be much later — and the import never waits for the answer to start: the project is put in place and Vision reads the layout; the model reads each page when the answer arrives. **One exception:** an import started with Option held asks about itself as well — Smart Separate for this import, and "Don’t Recognize Text" (`EngineRequest.offersImportOptions`). Separating is decided while a layout is read, so that import's layouts wait for the answer too (`EngineChoice.decidesSmartSeparate`); its pages still go in meanwhile. With "Don’t Recognize Text" (`OCREngineConfiguration.skipsText`) the layout stage runs as always and the text stage writes nothing: the pages end `empty`.
//
//  What is going on is published per project as an `ImportActivity` (`activity(for:)`): which page is being read, which are queued, how far along it is, and with which engine. While a project has one, its page structure is the pipeline's to change — `NavigationState` refuses reorders and deletions (`isStructureLocked`).
//
//  ## One job at a time
//  Every job — a new project, pages added to an open one, a resumed import — runs through one serial queue (`schedule`). Recognition reports through the single `progress`, a PDF render is sized to the memory there is, and a job that inserts pages numbers them from where the project stands *when it starts*.
//
//  ## Home's import queue
//  What Home is handed (file picker, drop, Photos picker) goes through `importProjects(from:)` / `importProject(fromPhotos:)`, which decide how many projects the input makes (`ImportPlan`: every PDF picked or dropped directly is its own project; images and folders go into one project together). Each project waiting for its turn is a `PendingProject` (Home shows a placeholder card), and anything the user should hear about — a file type MultiScan can't read, a PDF that wouldn't open, pages that couldn't be read — is an `ImportNotice`. A notice never holds the queue up: it is posted and the rest of the import carries on.
//  The files that were picked can be moved or deleted while their import waits: it reads copies made as it was queued (QueuedFiles.swift). So do pages waiting to be added to an open project.
//  A project that was asked for on Home can be called off for as long as it is a placeholder card (`cancelPending(_:)`). From the moment it has a card of its own it is stopped by deleting it.
//
//  ## Folders become chapters
//  Pages that were in a subfolder open a chapter named after it, and folders picked side by side count as subfolders. The scan of the files works it out (`FilePlace.chapterTitle`), `prepare` puts the title on the first page of each chapter (`ImportedScan.chapterTitle`), and the mark goes in along with the page. From then on it is a mark like one made by hand: `ChapterMark.isAutomatic` is for what the app guessed from the text, which a later guess may take back.
//  - Pages in front of the first subfolder have no chapter. A chapter lasts until the next one begins, so loose files *behind* a subfolder would be taken for part of it: they get a chapter of their own, named after the first of them, the only name there is.
//  - A folder in a subfolder is named with the way to it, "Part One — Chapter 1". By its own name alone, "Chapter 1/Scans" and "Chapter 2/Scans" would both be "Scans".
//  - Pages added in the middle of a chapter join it, as pages do that are dragged there (ChapterSections.swift), and no chapters are made: the last of them would take over the pages behind (`importAdditionalPages`). Nor are any made in the middle of pages without a chapter.
//
//  ## Project bundles
//  A `.jservicesmultiscan` file (ProjectBundle.swift) is picked, dropped, opened and queued like any other file, and always makes a project of its own. Its pages come with their text, so there is no engine, no question about one, and no `read`: they go in finished (`insertPages(of:…)`), and the import ends with the last of them. The checking is done in ProjectBundleImport.swift. Added to an open project, the pages of a bundle go where other pages would (`addBundle(_:to:…)`); the review view asks which of the two is meant.
//  Such an import is all or nothing, like an addition of files. When the app quits in the middle of it, the project that was being made is taken away at the next launch: the file is still where it was, and can be imported again.
//
//  ## Separating scans of a finished project
//  Smart Separate in Project Options, and a line someone has drawn on a scan, are jobs in the same queue (`startSeparating`): the project's page structure is changed and pages are read, which is what an import does, and all that shows an import shows this (`ImportActivity.Work.separating`). From the moment it is asked for until it is done, the scans can't be edited. **All of them are separated first** (`separateScans`), then the new pages are read, in order (`read`).
//  It isn't all or nothing. A scan that can't be separated stays as it is, with its text, and so do those that were still waiting when it was stopped or the app quit. Pages that have been separated and not read are read at the next launch, like an import's; when it was stopped by hand they stay unread, each with its Recognize Text button.
//
//  ## When saving fails
//  Before anything is inserted the import asks whether the store takes it and whether there is room (`PageSeparationService.makeSureItCanBeSaved`): what was waiting to be inserted when a save failed can't be taken back (`StoreSaving.swift`). Pages that can't go in end the import with that reason, and nothing is left of it: a new project is discarded, and the pages of an addition that did go in are taken out again (`takeOutInsertedPages`), so that the user can add the same files once more. For a new project the first thing written is this device's own record, which finds out the same (`recordDevice`). A two-page scan is asked about as well before it is separated, because that inserts a page; if the answer is no, it stays one page with its text, and the import says so at the end (`unseparatedNotice`).
//  A save that fails while pages are read (the disk is full) stops nothing: what was read stays in the context, and the next save takes it along. Only the last one counts. If that fails too, the import ends with `ImportError.notSaved` where it would have ended with "Scan complete", and keeps its journal entry, so the pages are read again at the next launch instead of standing there unread with nothing to say why.
//
//  ## When the store goes off limits
//  Data from a newer version of the app can arrive from iCloud in the middle of an import (`AppModelContainer.checkForNewerData`). Nothing may be written from then on, and the import doesn't fail either: a new project whose import fails is deleted, and the deletion would sync. It waits where it is (`waitWhileStoreIsOffLimits`), until the app quits. Its journal entry stays, and the updated app picks it up.
//
//  ## When the app isn't in front
//  An iPhone or iPad keeps the import running for a while, or suspends it (ImportBackgroundTime.swift). A page the model couldn't read meanwhile is read again (`AppPresence`).
//

import Foundation
import Observation
import PhotosUI
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

@Observable
final class ProjectImportPipeline {
    static let shared = ProjectImportPipeline()

    /// What can be picked to be imported.
    nonisolated static let fileTypes: [UTType] = [.image, .pdf, .multiScanBundle, .folder]

    /// The image of one page on its way into a project.
    nonisolated struct ImportedScan: Sendable {
        let data: Data
        let fileName: String
        /// The chapter this page opens, when the folders the files were in make one (see the file comment).
        var chapterTitle: String?
    }

    /// Images ready for OCR plus naming hints gathered while scanning the input.
    nonisolated struct PreparedImport: Sendable {
        let images: [ImportedScan]
        let suggestedName: String?
        /// What the caller should tell the user: files that were left out because they couldn't be read (only when `prepare` was asked to tolerate failures — otherwise the first such failure is thrown), and — always — PDFs that were imported without some of their pages (`isPartial`).
        var failures: [ImportFailure] = []
    }

    /// A file that couldn't be imported, or couldn't be imported whole, and why (the reason is already localized).
    nonisolated struct ImportFailure: Sendable, Equatable {
        let fileName: String
        let message: String
        /// The file *was* imported, minus what `message` describes (a PDF some of whose pages wouldn't render).
        var isPartial = false
        /// The file couldn't be reached or read at all. That tends to happen to many at once (a folder in iCloud, with no connection), so these are told about together (`unreadableFilesNotice`).
        var isUnreadable = false

        static func unreadable(_ fileName: String) -> ImportFailure {
            ImportFailure(fileName: fileName, message: ImportError.unreadable.localizedDescription, isUnreadable: true)
        }
    }

    /// How a set of picked or dropped items becomes projects on Home. Pure data, built off the main actor by `plan(for:)`.
    nonisolated struct ImportPlan: Sendable, Equatable {
        /// Images and folders: one project together (a folder stays whole, PDFs inside it included). Empty when there are none.
        var combined: [URL] = []
        /// PDFs picked or dropped directly: one project each, in filename order.
        var pdfs: [URL] = []
        /// Project bundles: one project each, in filename order. One in a folder is passed over, like any file there that isn't a scan.
        var bundles: [URL] = []
        /// Names of the picked or dropped files MultiScan can't import. Files *inside* a folder are never listed — a folder's stray files are skipped quietly.
        var unsupported: [String] = []
    }

    /// A project Home was asked to create whose `Document` doesn't exist yet: waiting for its turn, or having its files read. Home shows a placeholder card for each.
    nonisolated struct PendingProject: Identifiable, Sendable, Equatable {
        let id: UUID
        /// Known up front for a PDF (its filename); `nil` shows "New Project".
        let name: String?
        /// Asked for on Home, so the user can call it off there (`cancelPending(_:)`). Not what was shared: the batch stays in the inbox until it is claimed, and the next look into the inbox would queue it again. Nor a shortcut's import: Shortcuts stops that.
        let canBeCancelled: Bool

        init(id: UUID = UUID(), name: String? = nil, canBeCancelled: Bool = false) {
            self.id = id
            self.name = name
            self.canBeCancelled = canBeCancelled
        }
    }

    /// Something about an import the user should be told. Home presents them one at a time, in order.
    nonisolated struct ImportNotice: Identifiable, Sendable, Equatable {
        let id: UUID
        let title: String
        let message: String

        init(id: UUID = UUID(), title: String, message: String) {
            self.id = id
            self.title = title
            self.message = message
        }
    }

    nonisolated enum ImportError: LocalizedError {
        case noImages
        /// Every page of a new project failed to read; the string is the first failure's reason.
        case nothingReadable(String)
        /// A file that was picked isn't there any more, or can't be read.
        case unreadable
        /// Pages were to be added to a project and couldn't all go in, so none did. The reason is a whole sentence, already localized.
        case notAdded(reason: String)
        /// The pages are in the project, and what was read on them couldn't be saved.
        case notSaved(project: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .unreadable:
                return String(localized: "The file couldn’t be read. It may have been moved, or not be downloaded from iCloud yet.")
            case .notAdded(let reason):
                return String(localized: "None of the pages were added. \(reason)", comment: "Alert message: pages couldn't be added to a project; the placeholder is the reason, one or more whole sentences")
            case .notSaved(let project, let reason):
                return String(localized: "The text of “\(project)” couldn’t be saved. \(reason)\n\nIf it can’t be saved before MultiScan quits, the pages will be read again the next time it opens.", comment: "Alert message; placeholders are a project name and the system's reason, a whole sentence")
            case .noImages:
                return String(localized: "No images or pages were found.")
            case .nothingReadable(let reason):
                return reason
            }
        }
    }

    /// The question "which model should read these pages?", waiting for an answer. The views that can be in front (`engineChoicePrompt`) show it — as `EngineChoiceSheet` — and report back through `answerEngineRequest(with:remembering:)` or `dismissEngineRequest()`.
    struct EngineRequest: Identifiable, Equatable {
        let id = UUID()
        /// Apple Vision first.
        let options: [OCREngineOption]
        /// What the model server said about its models when the options were gathered (for the sheet's runtime options).
        var catalog: ModelServerCatalog?
        /// What the question is about, where the place it is asked doesn't say: a share-sheet import names its projects (`SharedImportCoordinator.questionSubject`). `nil` everywhere else — the question follows the user's own "import" or "add pages" on the view it appears over.
        var subject: String?
        /// Set when the question is asked because the model an import was going to use isn't responding at all (`respondingEngine`): that model, offered once more — the last entry of the sheet's list, "(try again)". Not one of `options`, which are the *other* models.
        var unresponsive: OCREngineOption?
        /// Whether the question can be turned down (`chooseEngine`: Recognize Text Again): closing the sheet then means "don't" — where an import, which is already under way, goes on without an answer (`askForEngine`).
        var allowsCancel = false
        /// Set when an import asks because Option was held as it was started (`askForEngine`): "Don’t Recognize Text", the last entry of the sheet's list (`OCREngineConfiguration.skipsText`). Not one of `options`. With it the question is about the import as well as the model — see `offersImportOptions`.
        var withoutText: OCREngineOption?
        /// The projects on Home whose import asks (`PendingProject.id`), for `cancelPending(_:)`: the question goes away with the last of them. Empty for everything else that asks.
        var projects: Set<UUID> = []
        /// The job that asks because its model isn't responding (`askForReplacement`): the question goes away when that is stopped.
        var asker: UUID?

        /// Whether the sheet also asks about the import itself: a Smart Separate switch for this import alone, beside "Don’t Recognize Text" in the list. Only for an import started with Option held — not when the question comes up by itself, and never for Recognize Text Again.
        var offersImportOptions: Bool { withoutText != nil }

        static func == (lhs: EngineRequest, rhs: EngineRequest) -> Bool { lhs.id == rhs.id }
    }

    /// What is being imported right now, by project. A project has an entry from the moment its job starts until its last page is read.
    private(set) var activities: [PersistentIdentifier: ImportActivity] = [:]

    /// Progress of the job that is running, 0…1 (pages read / pages to read).
    private(set) var progress: Double = 0

    /// Per-page progress callback for the active `importQueuedProject` call (App Intents `Progress`).
    private var pageProgressHandler: ((Double) -> Void)?

    /// Projects Home asked for that don't have a `Document` yet, in the order they will be created.
    private(set) var pendingProjects: [PendingProject] = []

    /// The jobs of the projects asked for on Home, by `PendingProject.id`, while they are waiting or running, and the files each is to read.
    @ObservationIgnored private var homeJobs: [UUID: (task: Task<Void, Error>, source: ImportJob.Source)] = [:]
    /// The projects among them that were called off.
    @ObservationIgnored private var cancelledProjects: Set<UUID> = []

    /// Notices no window has shown yet, oldest first. A window on Home takes the first out with `acknowledge(_:)` as it shows it, so that two windows don't both show it.
    private(set) var notices: [ImportNotice] = []

    /// Set while MultiScan is waiting to be told which model to use.
    private(set) var engineRequest: EngineRequest?
    /// Resumed with the answer, or with `nil` when the question went away without one.
    private var engineContinuation: CheckedContinuation<OCREngineConfiguration?, Never>?
    private var engineRequestTail: Task<Void, Never>?

    /// Jobs that were stopped before their question could be asked (`EngineRequest.asker`).
    @ObservationIgnored private var stoppedAskers: Set<UUID> = []

    /// The end of the job queue. Jobs run one after another — see the file comment.
    private var jobTail: Task<Void, Never>?

    /// The project the running job is reading files or pages for, and how to stop it (see `cancelImport(of:)`). One, because jobs run one at a time.
    private var runningImport: (documentID: PersistentIdentifier, cancel: () -> Void)?

    /// How many jobs in the queue are for each project that already exists, the one that is running included.
    private var queuedWork: [PersistentIdentifier: Int] = [:]

    /// How many jobs there are altogether, waiting or running.
    @ObservationIgnored private var jobCount = 0

    /// How to stop the separation of a project's scans, while it is waiting or running (`stopSeparating(in:)`).
    @ObservationIgnored private var separations: [PersistentIdentifier: () -> Void] = [:]

    /// The running job's note in `ImportJournal`'s list of waiting imports, until the job has a journal entry of its own.
    private var runningWaitingID: UUID?

    @ObservationIgnored private let saveContext: (ModelContext) throws -> Void
    @ObservationIgnored private let makeSureItCanBeSaved: (_ document: Document, _ bytes: Int, _ largest: Int, ModelContext) throws -> Void
    @ObservationIgnored private let recordDevice: (ModelContext) -> Bool
    @ObservationIgnored private let isStoreUsable: () -> Bool
    @ObservationIgnored private let isSyncing: () -> Bool
    @ObservationIgnored private let optimizesImages: () -> Bool
    @ObservationIgnored private let isResponding: (OCREngineConfiguration) async -> Bool
    @ObservationIgnored private let makeTranscriber: (OCREngineConfiguration) -> (any PageTranscribing)?
    @ObservationIgnored private let presence: AppPresence
    @ObservationIgnored private let holdFiles: ([URL]) -> QueuedFiles
    @ObservationIgnored private let notePageBeingRead: (_ page: UUID?, _ ahead: [UUID], _ project: UUID) -> Void

    /// The app has one, `shared`. Tests make their own.
    /// - Parameters:
    ///   - save: how the main context is saved. A test hands in one that fails.
    ///   - makeSureItCanBeSaved: throws when the store wouldn't take that many bytes more for the project, the largest image being so big. Asked before pages are inserted. A test hands in one that refuses.
    ///   - recordDevice: notes in the store that this device uses it, and says whether that could be saved. Done before a new project goes in. A test hands in one that fails.
    ///   - isStoreUsable: whether anything may be written. A test hands in one that says no.
    ///   - isSyncing: whether pages can be in iCloud that aren't here, which can be so with sync off as well (`AppModelContainer.hasBeenMirrored`). Under test they can't, whatever this machine's store was; a test hands in one that says yes.
    ///   - optimizesImages: whether a new import optimizes its images. Under test none does, whatever this machine's settings say; a test about it says so.
    ///   - isResponding: whether a model server answers. Under test every server does; a test about one that doesn't says so.
    ///   - makeTranscriber: where the model that reads the pages comes from. A test hands in one that needs no model.
    ///   - presence: whether the app is in front. A test hands in one that isn't.
    ///   - holdFiles: keeps the files picked on Home until they are read. A test hands in one that finds them too large.
    ///   - notePageBeingRead: names a project's page in the journal, or none, and the pages looked at ahead of their turn (`noteReading`). Tests don't write to the journal; one about these notes takes them itself.
    init(
        save: @escaping (ModelContext) throws -> Void = { try $0.save() },
        makeSureItCanBeSaved: @escaping (_ document: Document, _ bytes: Int, _ largest: Int, ModelContext) throws -> Void = { try PageSeparationService.makeSureItCanBeSaved($0, writing: $1, largest: $2, in: $3) },
        recordDevice: @escaping (ModelContext) -> Bool = { SchemaValidationService.recordThisDevice(in: $0) },
        isStoreUsable: @escaping () -> Bool = { AppModelContainer.isStoreUsable },
        isSyncing: @escaping () -> Bool = { AppModelContainer.hasBeenMirrored },
        optimizesImages: @escaping () -> Bool = { !AppModelContainer.isRunningTests && UserDefaults.standard.bool(forKey: DefaultsKey.optimizeImagesOnImport) },
        isResponding: @escaping (OCREngineConfiguration) async -> Bool = { AppModelContainer.isRunningTests ? true : await ModelServerAPI.isResponding(baseURL: $0.serverBaseURL, apiKey: $0.serverAPIKey) },
        makeTranscriber: @escaping (OCREngineConfiguration) -> (any PageTranscribing)? = { ModelTranscriber.make(for: $0) },
        presence: AppPresence = .live,
        holdFiles: @escaping ([URL]) -> QueuedFiles = { QueuedFiles($0) },
        notePageBeingRead: @escaping (_ page: UUID?, _ ahead: [UUID], _ project: UUID) -> Void = { if !AppModelContainer.isHostingTestsOrCanvas { ImportJournal.setCurrentPage($0, ahead: $1, for: $2) } }
    ) {
        saveContext = save
        self.makeSureItCanBeSaved = makeSureItCanBeSaved
        self.recordDevice = recordDevice
        self.isStoreUsable = isStoreUsable
        self.isSyncing = isSyncing
        self.optimizesImages = optimizesImages
        self.isResponding = isResponding
        self.makeTranscriber = makeTranscriber
        self.presence = presence
        self.holdFiles = holdFiles
        self.notePageBeingRead = notePageBeingRead
    }

    private func save(_ context: ModelContext) throws {
        // The last line of defense: every job waits before it gets here (`waitWhileStoreIsOffLimits`).
        guard isStoreUsable() else { throw CocoaError(.fileWriteNoPermission) }
        try saveContext(context)
    }

    /// Holds a job up for as long as nothing may be written to the store, which is until the app quits (see the file comment). Called after the long waits, before what was waited for is written.
    private func waitWhileStoreIsOffLimits() async throws {
        while !isStoreUsable() { try await Task.sleep(for: .seconds(60)) }
    }

    // MARK: Activity

    /// The import under way in `document`, if any.
    func activity(for document: Document) -> ImportActivity? {
        activities[document.persistentModelID]
    }

    /// Whether `document` is being imported into right now.
    func isImporting(_ document: Document) -> Bool {
        activities[document.persistentModelID] != nil
    }

    /// Whether anything is importing into `document` or waiting to: `isImporting`, and also an addition or a resumed import whose turn hasn't come, or whose files are being read. For what would take the project away from under it.
    func hasImportWork(_ document: Document) -> Bool {
        isImporting(document) || queuedWork[document.persistentModelID] != nil
    }

    /// The job that is at work, if one is that has a project. Not one whose scans wait for their turn (`ImportActivity.Phase.waiting`): any number of those can be there besides.
    var runningActivity: ImportActivity? {
        activities.values.first { $0.phase != .waiting }
    }

    /// The projects in which pages are being read again or rejoined, which is the review view's work and no job of this queue (`ReviewView.perform`). Their scans can't be separated meanwhile.
    private var pageOperations: [PersistentIdentifier: Int] = [:]

    func isRunningPageOperation(in document: Document) -> Bool {
        pageOperations[document.persistentModelID] != nil
    }

    func pageOperationBegan(inProject id: PersistentIdentifier) {
        pageOperations[id, default: 0] += 1
    }

    func pageOperationEnded(inProject id: PersistentIdentifier) {
        guard let count = pageOperations[id] else { return }
        pageOperations[id] = count > 1 ? count - 1 : nil
    }

    // MARK: Stopping an import

    /// Stops everything importing into `document`: the files still being read for it, the page being read — a model server stops generating when its request is dropped, a model it was still loading is abandoned — and the pages still waiting.
    ///
    /// **For a project that is about to be deleted: call this, then delete it, in the same main-actor turn.** The jobs unwind afterwards and find the project gone; every place they come back to after waiting checks for that before touching a page. A new project whose import is cancelled and that *isn't* deleted by the caller is discarded by its own job, as a cancelled import always was.
    func cancelImport(of document: Document) {
        let documentID = document.persistentModelID
        if let runningImport, runningImport.documentID == documentID { runningImport.cancel() }
        stopSeparating(in: document)
        guard activities[documentID] != nil else { return }
        // Nothing to resume at the next launch, and no card left showing progress.
        if let uuid = document.uuid, !AppModelContainer.isHostingTestsOrCanvas {
            ImportJournal.remove(uuid)
        }
        activities[documentID] = nil
    }

    /// Runs the part of a job that reads files or pages for `document` as a task `cancelImport(of:)` can reach. Throws `CancellationError` when it was stopped, even if the work got to its end first.
    private func cancellable<T: Sendable>(for document: Document, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let task = Task { try await work() }
        runningImport = (document.persistentModelID, { task.cancel() })
        defer { runningImport = nil }
        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            if task.isCancelled { throw CancellationError() }
            return value
        } catch {
            // Whatever a stopped job ended in, it was stopped: nothing to report as a failure.
            throw task.isCancelled ? CancellationError() : error
        }
    }

    // MARK: Choosing the engine

    /// The engine for one user action (one drop, one "Add Pages"): what Settings says, or the user's answer to "which model?" — asked once however many projects the action makes.
    ///
    /// The question is asked when Settings says so ("Always ask which model to use"), unless an answer is being remembered (the sheet's "Remember until MultiScan quits") and its model is still there — and **whenever the user asks for it** (`asksForModel`: they held Option while starting the import, `ModelQuestionKey`), remembered answer or not, "Always ask" or not.
    ///
    /// **The question is asked by this call**, so call it when the user queues the import and only once it is known that there is something to import. Several imports queued one after another each get their question right away, one at a time in the order they were queued (`askForEngine`), instead of each asking when the import before it ends.
    ///
    /// **Asked for (`asksForModel`), the question is about this import too**: its sheet has a Smart Separate switch and "Don’t Recognize Text" (`EngineRequest.offersImportOptions`), so it is asked even when Apple Vision is the only model, and the import's layouts wait for the answer (`EngineChoice.decidesSmartSeparate`).
    /// - Parameters:
    ///   - subject: what the question is about, for the one caller whose question doesn't appear where the import was started (the share sheet).
    ///   - asksForModel: ask even where nothing would be asked.
    ///   - projects: the projects on Home it is for (`EngineRequest.projects`).
    func makeEngineChoice(subject: String? = nil, asksForModel: Bool = false, projects: Set<UUID> = []) -> EngineChoice {
        let settings = OCREngineSettings.shared
        // Under unit tests: Apple Vision, whatever this machine's settings and models are. A test that wants a model passes its own `EngineChoice`.
        if AppModelContainer.isRunningTests {
            var configuration = settings.configuration
            configuration.kind = .vision
            return EngineChoice(configuration: configuration)
        }
        guard asksForModel || settings.shouldAskEachImport || settings.rememberedEngineChoice != nil else {
            return EngineChoice(configuration: settings.configuration)
        }
        return EngineChoice(decidesSmartSeparate: asksForModel) { [weak self] in
            await self?.askForEngine(subject: subject, asksForModel: asksForModel, projects: projects) ?? settings.configuration
        }
    }

    /// The model for something the user asked for just now on a page that is already there (Recognize Text Again): what Settings says, the remembered answer, or their answer to the question — asked under the same rules as an import's (`makeEngineChoice`), after any question already up.
    ///
    /// **In a project from a bundle** (`Document.isFromBundle`) neither Settings nor a remembered answer decides: it is asked once, even where there is only one model to choose, and the answer is kept with the project for all of its pages. It is asked again when the user holds Option, or when this device doesn't have the model. Someone who has chosen to be asked every time is asked every time here as well.
    ///
    /// `nil` when the question was turned down. An import that isn't answered goes on, because it is already under way; here nothing has happened yet, and closing the sheet is how to keep it that way.
    func chooseEngine(asksForModel: Bool = false, for document: Document? = nil) async -> OCREngineConfiguration? {
        let settings = OCREngineSettings.shared
        // Under unit tests: Apple Vision, as in `makeEngineChoice`.
        if AppModelContainer.isRunningTests {
            var configuration = settings.configuration
            configuration.kind = .vision
            return configuration
        }
        if let document, document.isLive, document.isFromBundle, !settings.shouldAskEachImport {
            return await inTurn {
                let (options, catalog) = await settings.engineChoices()
                return await self.chooseEngine(forBundled: document, asksForModel: asksForModel, among: options, catalog: catalog)
            }
        }
        guard asksForModel || settings.shouldAskEachImport || settings.rememberedEngineChoice != nil else { return settings.configuration }
        return await inTurn {
            switch await self.standingAnswer(asksForModel: asksForModel) {
            case .known(let configuration): return configuration
            case .ask(let options, let catalog):
                return await self.answer(to: EngineRequest(options: options, catalog: catalog, allowsCancel: true))
            }
        }
    }

    /// The model for a project from a bundle: the one that was chosen for it, or the answer to the question, which is kept. `options` is what this device has at the moment.
    func chooseEngine(forBundled document: Document, asksForModel: Bool, among options: [OCREngineOption], catalog: ModelServerCatalog? = nil) async -> OCREngineConfiguration? {
        guard document.existsInStore else { return nil }
        if !asksForModel, let model = document.rereadingModel, let option = options.first(where: { $0.configuration.modelIdentifier == model }) {
            return OCREngineSettings.shared.configuration(choosing: option)
        }
        guard !options.isEmpty else { return nil }
        var request = EngineRequest(options: options, catalog: catalog, allowsCancel: true)
        request.subject = String(localized: "MultiScan will use this model whenever it reads pages of “\(document.name)” again.", comment: "Choose a Model sheet, Recognize Text Again in a project that was imported from a project file; the placeholder is the project's name")
        guard let chosen = await answer(to: request) else { return nil }
        // Deleted while the question was up. What reads the pages finds that out as well.
        guard document.existsInStore else { return nil }
        // The whole row is written, and it can have changed on another device meanwhile.
        document.refetch()
        document.rereadingModel = chosen.modelIdentifier
        document.modelContext?.saveOrReport()
        return chosen
    }

    /// Finds out what there is to choose from and asks — unless the answer is already known (`standingAnswer`). One question at a time, so an import queued while the question is up for another is covered by that one's answer when it is remembered.
    private func askForEngine(subject: String?, asksForModel: Bool, projects: Set<UUID>) async -> OCREngineConfiguration {
        await inTurn {
            // Asked for with Option held, there is always something to ask: the import's own options are in the sheet.
            switch await self.standingAnswer(asksForModel: asksForModel, alwaysAsks: asksForModel) {
            case .known(let configuration): return configuration
            case .ask(let options, let catalog):
                let settings = OCREngineSettings.shared
                // Called off while another question was up, or the model server was asked what it has.
                guard !self.areAllCancelled(projects) else { return settings.configuration }
                // No answer (the sheet was closed): what the import would have used had nothing been asked — the remembered model, or the engine in Settings; and Apple Vision, the first option, where it had to ask. Smart Separate is then what Settings says, as in all of these.
                let unanswered = settings.rememberedConfiguration(among: options)
                    ?? (settings.shouldAskEachImport ? options[0].configuration : settings.configuration)
                var request = EngineRequest(options: options, catalog: catalog, subject: subject)
                if asksForModel { request.withoutText = settings.withoutTextOption() }
                request.projects = projects
                return await self.answer(to: request) ?? unanswered
            }
        }
    }

    /// Whether the model is known without asking, or what to ask about.
    private enum StandingAnswer {
        case known(OCREngineConfiguration)
        /// More than Apple Vision to choose from, and nothing that settles it. Apple Vision first.
        case ask(options: [OCREngineOption], catalog: ModelServerCatalog?)
    }

    /// What there is to choose from right now, and whether it has to be asked about: not when a remembered answer's model is still among the options (unless the user asked to be asked), and not when Apple Vision is all there is (unless the question is about more than the model: `alwaysAsks`).
    private func standingAnswer(asksForModel: Bool, alwaysAsks: Bool = false) async -> StandingAnswer {
        let settings = OCREngineSettings.shared
        let (options, catalog) = await settings.engineChoices()
        if !asksForModel, let remembered = settings.rememberedConfiguration(among: options) { return .known(remembered) }
        guard options.count > 1 || (alwaysAsks && !options.isEmpty) else { return .known(options.first?.configuration ?? settings.configuration) }
        return .ask(options: options, catalog: catalog)
    }

    /// Asks for another model because `unresponsive` — a model server — didn't answer at all. Answered with `unresponsive` itself when the person chose to try it again. Queued behind any question already up, like `askForEngine`.
    ///
    /// Throws when the job that asks is stopped, and takes the question away. Without that, Stop did nothing until someone had answered, and every import behind the job waited along.
    private func askForReplacement(of unresponsive: OCREngineConfiguration) async throws -> OCREngineConfiguration {
        let asker = UUID()
        let answer = Task {
            await inTurn {
                defer { self.stoppedAskers.remove(asker) }
                let settings = OCREngineSettings.shared
                let (options, catalog) = await settings.engineChoices()
                // Stopped while another question was up, or the model server was asked what it has.
                guard !self.stoppedAskers.contains(asker) else { return unresponsive }
                var request = Self.replacementRequest(for: unresponsive, among: options, catalog: catalog)
                request.asker = asker
                return await self.answer(to: request) ?? request.options.first?.configuration ?? settings.configuration
            }
        }
        // Ends with the answer, or when the job is stopped, which waiting for the answer itself wouldn't notice (as in `turn(after:)`).
        let (answered, continuation) = AsyncStream<Never>.makeStream()
        Task {
            _ = await answer.value
            continuation.finish()
        }
        for await _ in answered {}
        if Task.isCancelled {
            stoppedAskers.insert(asker)
            if engineRequest?.asker == asker { dismissEngineRequest() }
        }
        try Task.checkCancellation()
        return await answer.value
    }

    /// Runs `question` when the questions asked before it have been answered: one is up at a time, in the order they were asked.
    private func inTurn<Answer: Sendable>(_ question: @escaping @MainActor () async -> Answer) async -> Answer {
        let previous = engineRequestTail
        let task = Task { () -> Answer in
            await previous?.value
            return await question()
        }
        engineRequestTail = Task { _ = await task.value }
        return await task.value
    }

    /// Puts `request` up for whichever view is in front and waits for the answer — `nil` when the question went away without one.
    private func answer(to request: EngineRequest) async -> OCREngineConfiguration? {
        await withCheckedContinuation { continuation in
            engineContinuation = continuation
            engineRequest = request
        }
    }

    /// The question for a model that isn't responding: every other model on offer, and that one as Try Again.
    static func replacementRequest(for unresponsive: OCREngineConfiguration, among options: [OCREngineOption], catalog: ModelServerCatalog?) -> EngineRequest {
        // The server may have come back between the check and the listing; its model is still offered once, as Try Again.
        let others = options.filter { !$0.configuration.isSameModel(as: unresponsive) }
        return EngineRequest(
            options: others,
            catalog: catalog,
            unresponsive: OCREngineOption(title: unresponsive.engineDisplayName, configuration: unresponsive)
        )
    }

    /// The user's answer — a configuration, since the runtime options may have been edited while the sheet was up (`OCREngineSettings.configuration(choosing:)`).
    /// - Parameter remembering: the sheet's "Remember until MultiScan quits" box as it stood when the model was chosen. Checked, the answer stands for every later question until the app quits; unchecked, anything remembered before is forgotten.
    func answerEngineRequest(with configuration: OCREngineConfiguration, remembering: Bool) {
        guard engineRequest != nil else { return }
        if configuration.skipsText {
            // "Don’t Recognize Text" is about the one import: never remembered — every later import would arrive without text, with nothing to say why — and what is remembered stays as it is.
        } else if remembering {
            OCREngineSettings.shared.rememberEngineChoice(configuration)
        } else {
            OCREngineSettings.shared.forgetEngineChoice()
        }
        resolveEngineRequest(with: configuration)
    }

    /// The question went away without an answer (the sheet was closed). Nothing is remembered or forgotten.
    func dismissEngineRequest() {
        resolveEngineRequest(with: nil)
    }

    private func resolveEngineRequest(with configuration: OCREngineConfiguration?) {
        guard engineRequest != nil else { return }
        let continuation = engineContinuation
        engineContinuation = nil
        // Cleared whether or not anything is waiting on the answer: a request that stayed set would put the question back up on the next view that shows.
        engineRequest = nil
        continuation?.resume(returning: configuration)
    }

    // MARK: Home's import queue

    /// Turns picked or dropped files and folders into projects — see `ImportPlan` for how they are divided. Returns once every project from this call has been created (or has failed and been reported).
    /// - Parameter asksForModel: the user asked to be asked which model reads these (Option held — `ModelQuestionKey`).
    func importProjects(from urls: [URL], asksForModel: Bool = false) async {
        guard !urls.isEmpty else { return }

        // Held until the last project of this batch is done: a PDF near the end of the queue is read long after the picker closed.
        let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in accessed { url.stopAccessingSecurityScopedResource() } }

        let plan = await Self.plan(for: urls)

        // Say so right away; the files that can be imported don't wait for the alert.
        if let notice = Self.unsupportedFilesNotice(for: plan.unsupported) {
            notices.append(notice)
        }

        var projects: [(pending: PendingProject, source: ImportJob.Source)] = []
        if !plan.combined.isEmpty {
            projects.append((PendingProject(canBeCancelled: true), .files(holdFiles(plan.combined))))
        }
        for pdf in plan.pdfs {
            projects.append((PendingProject(name: Self.projectName(forPDF: pdf), canBeCancelled: true), .pdf(pdf, holdFiles([pdf]))))
        }
        var jobs: [ImportJob] = []
        // Nothing here that has to be read: nothing to ask about either.
        if !projects.isEmpty {
            // One answer to "which model?" covers every project this selection makes — asked now, however long the projects wait their turn.
            let engine = makeEngineChoice(asksForModel: asksForModel, projects: Set(projects.map(\.pending.id)))
            jobs = projects.map { ImportJob(pending: $0.pending, source: $0.source, engine: engine) }
        }
        jobs += plan.bundles.map { url in
            ImportJob(pending: PendingProject(name: Self.projectName(forPDF: url), canBeCancelled: true), source: .bundle(url, holdFiles([url])), engine: Self.noEngine)
        }
        await enqueue(jobs)
    }

    /// Imports files the system asked the app to open: project bundles, the only type the app is registered for. Home comes forward, where their cards appear.
    func importOpenedFiles(_ urls: [URL]) {
        // The recovery screen is up. The files are where they were.
        guard isStoreUsable(), !urls.isEmpty else { return }
        AppRouter.shared.wantsHome = true
        Task { await importProjects(from: urls) }
    }

    /// iPhone and iPad: a file handed over by AirDrop or another app can be a copy, made for this app and put into its own folder, where nobody would ever see it again. It goes when its import is over, whether that worked, failed or was called off. Any other file is the user's and isn't touched. (One whose import the app didn't live to end goes at a later launch: `ImportScratch.removeLeftovers`.)
    static func removeDeliveredCopy(_ url: URL, inbox: URL = .documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory)) {
        #if os(iOS)
        func path(_ folder: URL) -> String { folder.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false) }
        guard path(url.deletingLastPathComponent()) == path(inbox) else { return }
        try? FileManager.default.removeItem(at: url)
        #endif
    }

    /// For an import that reads nothing.
    private static var noEngine: EngineChoice { EngineChoice(configuration: OCREngineSettings.shared.configuration) }

    /// One project from Photos picker selections.
    func importProject(fromPhotos items: [PhotosPickerItem], asksForModel: Bool = false) async {
        guard !items.isEmpty else { return }
        let pending = PendingProject(canBeCancelled: true)
        await enqueue([ImportJob(pending: pending, source: .photos(items), engine: makeEngineChoice(asksForModel: asksForModel, projects: [pending.id]))])
    }

    /// Calls off a project that was asked for on Home and has no `Document` yet: it is waiting for its turn, or its files are being read. Nothing is left of it, nothing is said about it, and the imports behind it go on in their order.
    ///
    /// **Not once the project exists.** Home's placeholder card is gone then, but a menu that was opened on it can still be there. The project may have been opened by that time, and pages of it read; it is stopped like every project that is being imported, by deleting it, which asks first.
    /// - Returns: whether it was called off.
    @discardableResult
    func cancelPending(_ id: PendingProject.ID) -> Bool {
        guard let pending = pendingProjects.first(where: { $0.id == id }), let job = homeJobs[id] else { return false }
        job.task.cancel()
        job.source.files?.release()
        if case .bundle(let url, _) = job.source { Self.removeDeliveredCopy(url) }
        // Here, and not left to the job: one that is stopped while it waits ends before `run(_:)` begins (`turn(after:)`).
        homeJobs[id] = nil
        removePending(pending)
        cancelledProjects.insert(id)
        // "Which model?" has nothing left to be about.
        if let engineRequest, areAllCancelled(engineRequest.projects) { dismissEngineRequest() }
        return true
    }

    /// Whether there were any, and all of them were called off.
    private func areAllCancelled(_ projects: Set<UUID>) -> Bool {
        !projects.isEmpty && projects.isSubset(of: cancelledProjects)
    }

    /// What a queued project is made from, once its input has been read.
    struct QueuedInput {
        let name: String
        let allowsAutomaticTitle: Bool
        fileprivate let scans: ScanSupply

        init(name: String, images: [ImportedScan], allowsAutomaticTitle: Bool) {
            self.name = name
            self.allowsAutomaticTitle = allowsAutomaticTitle
            scans = ScanSupply(images)
        }
    }

    /// The scans of one job on their way into the project, given out as they go in.
    ///
    /// A class, because a job is a chain of calls that ends when the last page has been read, hours after the last scan went in, and an array handed down that chain is held by every one of them until then: gigabytes of scratch files (see ImportScratch.swift) that nothing needs.
    fileprivate final class ScanSupply {
        /// How many there were to begin with.
        let count: Int
        private var waiting: [ImportedScan]

        init(_ images: [ImportedScan]) {
            count = images.count
            waiting = images
        }

        /// - Parameter bytes: the batch ends with the scan that reaches this many.
        func next(_ limit: Int, bytes: Int = .max) -> [ImportedScan] {
            var size = 0
            let batch = Array(waiting.prefix(limit).prefix { scan in
                guard size < bytes else { return false }
                size += scan.data.count
                return true
            })
            waiting.removeFirst(batch.count)
            return batch
        }
    }

    /// One project whose input is read only when its turn in the queue comes (a share-sheet batch, the "Start New Project" intent's files). Home shows a placeholder card while it waits.
    ///
    /// The point of reading *inside* the job: whatever `input` consumes — the share inbox's batch — is still where it was if the app quits while the project waits behind a long import, and its PDF isn't rendered alongside the import that is running (a render is sized to the memory there is; two at once is how an import ends the app on iOS).
    /// - Parameter input: reads the files. `nil` means there is nothing to import and nothing to say about it; no images throws `ImportError.noImages`.
    /// - Returns: the new project's identity, or `nil` when `input` had nothing.
    @discardableResult
    func importQueuedProject(
        placeholderName: String? = nil,
        engine: EngineChoice,
        onPageProgress: ((Double) -> Void)? = nil,
        input: @escaping @MainActor () async throws -> QueuedInput?
    ) async throws -> UUID? {
        let pending = PendingProject(name: placeholderName)
        pendingProjects.append(pending)
        defer { removePending(pending) }

        return try await runSerially {
            defer { self.removePending(pending) }
            guard let input = try await input() else { return nil }
            // The project's own card takes the placeholder's place.
            self.removePending(pending)
            return try await self.importNewProject(input, engine: engine, onPageProgress: onPageProgress)
        }
    }

    /// Reports a failure that happened outside the queue (the file picker itself failing, say).
    func report(_ error: Error) {
        notices.append(Self.failureNotice(fileName: nil, message: error.localizedDescription))
    }

    /// Tells the user about the files `prepare` couldn't import, or couldn't import whole.
    func report(_ failures: [ImportFailure]) {
        notices.append(contentsOf: Self.notices(for: failures))
    }

    /// A window shows this notice now. By identity, so that a call made twice can't take the next notice with it.
    func acknowledge(_ notice: ImportNotice) {
        notices.removeAll { $0.id == notice.id }
    }

    /// The window that took this notice went away before the user dismissed it: it is the next to be shown again.
    func putBack(_ notice: ImportNotice) {
        guard !notices.contains(where: { $0.id == notice.id }) else { return }
        notices.insert(notice, at: 0)
    }

    /// What one queued project is made from.
    private struct ImportJob {
        enum Source {
            /// Images and folders, merged into one project.
            case files(QueuedFiles)
            /// A single PDF, named after its file.
            case pdf(URL, QueuedFiles)
            /// A project bundle.
            case bundle(URL, QueuedFiles)
            case photos([PhotosPickerItem])

            var files: QueuedFiles? {
                switch self {
                case .files(let files), .pdf(_, let files), .bundle(_, let files): files
                case .photos: nil
                }
            }
        }

        let pending: PendingProject
        let source: Source
        let engine: EngineChoice

        /// What the user would know this by, should it never be imported (`ImportJournal.Waiting`).
        var label: String {
            switch source {
            case .pdf(let url, _), .bundle(let url, _): url.lastPathComponent
            case .photos(let items): String(localized: "\(items.count) photos", comment: "One line in a list of what couldn't be imported")
            case .files(let files):
                files.originals.count == 1
                    ? files.originals[0].lastPathComponent
                    : String(localized: "\(files.originals[0].lastPathComponent) and \(files.originals.count - 1) more", comment: "One line in a list of what couldn't be imported: the name of the first file or folder, and how many were picked with it")
            }
        }
    }

    private func enqueue(_ jobs: [ImportJob]) async {
        guard !jobs.isEmpty else { return }
        pendingProjects.append(contentsOf: jobs.map(\.pending))

        // Every job takes its place in the queue now, so a second import started meanwhile lines up behind all of them.
        let tasks = jobs.map { job in
            let task = schedule(label: job.label) { await self.run(job) }
            homeJobs[job.pending.id] = (task, job.source)
            return task
        }
        for task in tasks {
            _ = try? await task.value
        }
    }

    // MARK: The job queue

    /// Puts `work` at the end of the job queue and returns the task that will run it.
    /// - Parameters:
    ///   - document: the project it is for, when that exists already (`hasImportWork`).
    ///   - byUser: somebody has just started it (`ImportBackgroundTime`), as opposed to an import that is picked up again.
    ///   - label: what to tell the user about when the app quits before the import has begun (`ImportJournal.Waiting`). `nil` for one that isn't lost by that (a share batch stays in its inbox, a resumed import in the journal) or that somebody else reports (Shortcuts).
    private func schedule<T: Sendable>(for document: Document? = nil, byUser: Bool = true, label: String? = nil, _ work: @escaping @MainActor () async throws -> T) -> Task<T, Error> {
        let documentID = document?.persistentModelID
        if let documentID { queuedWork[documentID, default: 0] += 1 }
        jobCount += 1
        let waitingID = AppModelContainer.isHostingTestsOrCanvas ? nil : label.map { ImportJournal.addWaiting($0) }
        #if os(iOS)
        if !AppModelContainer.isHostingTestsOrCanvas { ImportBackgroundTime.shared.jobWasQueued(byUser: byUser) }
        #endif

        let previous = jobTail
        let task = Task { () throws -> T in
            defer {
                // Only now, not when the job starts: until then its files are being read, and a project that went away meanwhile would take the pages with it.
                if let documentID, let count = queuedWork[documentID] { queuedWork[documentID] = count > 1 ? count - 1 : nil }
                jobCount -= 1
                if let waitingID { ImportJournal.removeWaiting(waitingID) }
                #if os(iOS)
                if !AppModelContainer.isHostingTestsOrCanvas { ImportBackgroundTime.shared.jobEnded() }
                #endif
            }
            try await Self.turn(after: previous)
            try await waitWhileStoreIsOffLimits()
            runningWaitingID = waitingID
            return try await work()
        }
        jobTail = Task {
            // Both: a job that was stopped while it waited is over before the one ahead of it.
            await previous?.value
            _ = try? await task.value
        }
        return task
    }

    /// Waits until `previous` is over, or until the job that is waiting is stopped, which waiting for the task itself wouldn't notice: a shortcut stopped behind a long import went on until that had read its last page.
    private static func turn(after previous: Task<Void, Never>?) async throws {
        if let previous {
            let (turn, continuation) = AsyncStream<Never>.makeStream()
            Task {
                await previous.value
                continuation.finish()
            }
            for await _ in turn {}
        }
        try Task.checkCancellation()
    }

    /// Runs `work` when its turn comes, passing the caller's cancellation on to it.
    private func runSerially<T: Sendable>(for document: Document? = nil, label: String? = nil, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let task = schedule(for: document, label: label, work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func run(_ job: ImportJob) async {
        defer {
            removePending(job.pending)
            homeJobs[job.pending.id] = nil
            // However it ended: a damaged file is of no use, and nobody could find the copy to try it again.
            if case .bundle(let url, _) = job.source { Self.removeDeliveredCopy(url) }
        }

        do {
            if case .bundle(_, let files) = job.source {
                try await importBundle(files, pending: job.pending)
                return
            }
            guard let input = try await readInput(of: job) else { return }
            // Swap the placeholder for the project's own card: the document is inserted before the first suspension.
            removePending(job.pending)
            try await importNewProject(input, engine: job.engine, onPageProgress: nil)
        } catch is CancellationError {
            // Nothing to report.
        } catch where cancelledProjects.contains(job.pending.id) {
            // Nor when being stopped made reading its files fail in some way of its own.
        } catch ImportError.notSaved(let project, let reason) {
            // The file was imported: the alert is about the project.
            notices.append(Self.failureNotice(fileName: nil, message: ImportError.notSaved(project: project, reason: reason).localizedDescription))
        } catch {
            let fileName: String? = switch job.source {
            case .pdf(let url, _), .bundle(let url, _): url.lastPathComponent
            case .files, .photos: nil
            }
            notices.append(Self.failureNotice(fileName: fileName, message: error.localizedDescription))
        }
    }

    /// Reads a queued project's files, and reports those that couldn't be read. `nil` when that leaves nothing to import, and the user has been told why, or needn't be (`prepare(_:)`).
    private func readInput(of job: ImportJob) async throws -> QueuedInput? {
        switch job.source {
        case .files(let files):
            // A folder with one unreadable PDF in it still makes a project from everything else.
            guard let prepared = try await prepare(files, toleratingFailures: true, onEstimate: Self.announceEstimate) else { return nil }
            // Called off as the last file was read: nothing is said about any of them.
            try Task.checkCancellation()
            report(prepared.failures)
            guard !prepared.images.isEmpty else {
                // Nothing usable and nothing said about it yet: the picked items simply held no images.
                if prepared.failures.isEmpty { throw ImportError.noImages }
                return nil
            }
            // A picked folder names the project; otherwise the date placeholder goes in and the on-device model may propose a real title afterwards.
            return QueuedInput(name: prepared.suggestedName ?? Self.defaultProjectName(), images: prepared.images, allowsAutomaticTitle: prepared.suggestedName == nil)

        case .pdf(let url, let files):
            guard let prepared = try await prepare(files, onEstimate: Self.announceEstimate) else { return nil }
            try Task.checkCancellation()
            // The PDF opened; any page of it that wouldn't render is said so, and the rest is imported.
            report(prepared.failures)
            // Something else is in its place by now.
            guard !prepared.images.isEmpty else { throw PDFImportError.cannotLoad }
            // The filename is the title — unless it is what a scanner calls everything, in which case the model may do better.
            let name = Self.projectName(forPDF: url)
            return QueuedInput(name: name, images: prepared.images, allowsAutomaticTitle: Self.isGenericFileName(name))

        case .bundle:
            // Has no scans to read: `importBundle`.
            return nil

        case .photos(let items):
            let prepared = await loadPhotos(items)
            try Task.checkCancellation()
            report(prepared.failures)
            guard !prepared.images.isEmpty else {
                if prepared.failures.isEmpty { throw ImportError.noImages }
                return nil
            }
            Self.announceEstimate(prepared.images.count)
            return QueuedInput(name: Self.defaultProjectName(), images: prepared.images, allowsAutomaticTitle: true)
        }
    }

    private func removePending(_ pending: PendingProject) {
        pendingProjects.removeAll { $0.id == pending.id }
    }

    // MARK: What VoiceOver is told

    // Up to three things about an import, whether it makes a project or adds pages to one: how many pages there are to read (said by whoever has just read the files, so not for an import that is picked up again), that half of them are done, and that it is over. The last two are said here and not by a view: two windows would each say them, and a window without that view would say nothing.

    /// The files are known, and their pages are about to be read.
    static func announceEstimate(_ pageCount: Int) {
        guard pageCount > 0 else { return }
        AccessibilityNotification.Announcement(String(localized: "Processing \(pageCount) pages. This will take a few moments.")).post()
    }

    /// Once per import. Not for one that is over with the same page. Nobody is waiting for an unattended one (a shortcut).
    private static func announceHalfway(of session: ReadingSession) {
        guard session.engine.isAttended, !session.hasAnnouncedHalfway, (0.5..<1).contains(session.activity.fraction) else { return }
        session.hasAnnouncedHalfway = true
        AccessibilityNotification.Announcement(String(localized: "Processing is \(50.formatted(.percent)) done.", comment: "VoiceOver announcement when OCR progress passes the halfway point")).post()
    }

    private static func announceEnd(of session: ReadingSession) {
        let activity = session.activity
        if activity.work == .separating {
            AccessibilityNotification.Announcement(String(localized: "Separated \(activity.separatedPageIDs.count) scans into two pages each.")).post()
            return
        }
        guard session.engine.isAttended,
              let count = readyPageCount(isNewProject: activity.isNewProject, projectPages: session.document.totalPages, importedPages: activity.totalCount, failures: session.failures) else { return }
        AccessibilityNotification.Announcement(String(localized: "Scan complete. \(count) pages ready for review.")).post()
    }

    /// How many pages an import that is over has made ready: all of a new project's, or those that were added. Pages, not scans: Smart Separate makes two of some. `nil` when there is nothing to call ready, because none of them could be read (an alert says so).
    nonisolated static func readyPageCount(isNewProject: Bool, projectPages: Int, importedPages: Int, failures: Int) -> Int? {
        guard failures < importedPages else { return nil }
        return isNewProject ? projectPages : importedPages
    }

    // MARK: Planning (pure)

    /// Sorts picked or dropped items into the projects they make. Reads only file metadata.
    @concurrent
    nonisolated static func plan(for urls: [URL]) async -> ImportPlan {
        var plan = ImportPlan()
        for url in urls {
            switch kind(of: url) {
            case .pdf: plan.pdfs.append(url)
            case .bundle: plan.bundles.append(url)
            case .image, .folder: plan.combined.append(url)
            case .unsupported: plan.unsupported.append(url.lastPathComponent)
            }
        }
        plan.pdfs.sort { FileNameOrder.compare($0.lastPathComponent, $1.lastPathComponent) == .orderedAscending }
        plan.bundles.sort { FileNameOrder.compare($0.lastPathComponent, $1.lastPathComponent) == .orderedAscending }
        return plan
    }

    /// Whether `url` is a project bundle.
    nonisolated static func isBundle(_ url: URL) -> Bool {
        kind(of: url) == .bundle
    }

    private nonisolated enum ItemKind {
        case image, pdf, bundle, folder, unsupported
    }

    private nonisolated static func kind(of url: URL) -> ItemKind {
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isPackageKey])
        // The file's own type when it can be read; the extension's otherwise (a dropped item that has since moved still gets a sensible answer).
        let contentType = values?.contentType ?? UTType(filenameExtension: url.pathExtension)

        if let contentType {
            if contentType.conforms(to: .pdf) { return .pdf }
            if contentType.conforms(to: .image) { return .image }
            if contentType.conforms(to: .multiScanBundle) { return .bundle }
        }
        // Another app on this Mac could claim the extension.
        if url.pathExtension.lowercased() == ProjectBundle.fileExtension, values?.isDirectory != true { return .bundle }
        // A package (an .rtfd, an app, a Pages document) is a directory on disk but a file to the person who dropped it.
        if values?.isDirectory == true, values?.isPackage != true { return .folder }
        return .unsupported
    }

    /// The project name for a PDF imported on its own: its filename without the extension.
    nonisolated static func projectName(forPDF url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? defaultProjectName() : name
    }

    /// Whether a filename says nothing about its contents — "Scan 0001", "IMG_2231", "Document (3)", a bare timestamp. Such a PDF still gets its filename as the project name, but the on-device model is allowed to replace it.
    ///
    /// The test: once digits, punctuation, and separators are gone, is every remaining word one that scanners, cameras, and "Save As" dialogs produce by themselves?
    nonisolated static func isGenericFileName(_ name: String) -> Bool {
        let words = name
            .lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty }
        return words.allSatisfy { genericFileNameWords.contains($0) }
    }

    private nonisolated static let genericFileNameWords: Set<String> = [
        // What produced it
        "scan", "scans", "scanned", "scanner", "scanning", "camscanner", "genius", "adobe", "epson", "canon", "brother", "xerox", "hp", "fax",
        "img", "image", "images", "dsc", "dscn", "dscf", "pxl", "photo", "photos", "picture", "pic", "screenshot", "screen", "shot",
        // What it is called when nobody names it
        "doc", "docs", "document", "documents", "file", "files", "pdf", "page", "pages", "untitled", "unnamed", "new", "copy", "final", "export", "exported", "output", "print", "printed", "download", "attachment", "temp", "tmp", "test",
        // Dates and times
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "january", "february", "march", "april", "june", "july", "august", "september", "october", "november", "december",
        "at", "am", "pm", "of", "t", "z",
        // Spanish (the app's other language)
        "escaneo", "escaneado", "escaner", "documento", "documentos", "imagen", "imagenes", "foto", "fotos", "archivo", "pagina", "paginas", "sin", "titulo", "nuevo", "nueva", "copia", "de", "captura", "pantalla",
        "ene", "abr", "ago", "dic", "enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre",
    ]

    // MARK: Notices (pure)

    /// The alert for files of a type MultiScan can't read, or `nil` when there are none.
    nonisolated static func unsupportedFilesNotice(for fileNames: [String]) -> ImportNotice? {
        guard let first = fileNames.first else { return nil }
        if fileNames.count == 1 {
            return ImportNotice(
                title: String(localized: "Unsupported Format"),
                message: String(localized: "“\(first)” isn’t an image or PDF.", comment: "Alert message; placeholder is a filename")
            )
        }

        return ImportNotice(
            title: String(localized: "Unsupported Formats"),
            message: String(localized: "These files aren’t images or PDFs.\n\n\(shortList(of: fileNames))", comment: "Alert message; placeholder is a list of filenames, one per line")
        )
    }

    /// The first few names, one per line, and how many there are besides: a long list would push the alert's button off screen.
    private nonisolated static func shortList(of names: [String]) -> String {
        let listed = names.prefix(8)
        var lines = listed.joined(separator: "\n")
        let remaining = names.count - listed.count
        if remaining > 0 {
            lines += "\n" + String(localized: "and \(remaining) more", comment: "Last line of a list of filenames that was cut short; placeholder is how many were left out")
        }
        return lines
    }

    /// One alert for all the files that couldn't be read, or `nil` when there are fewer than two (one is reported like any other failure).
    nonisolated static func unreadableFilesNotice(for failures: [ImportFailure]) -> ImportNotice? {
        let names = failures.filter(\.isUnreadable).map(\.fileName)
        guard names.count > 1 else { return nil }
        return ImportNotice(
            title: String(localized: "Couldn’t Import \(names.count) Files", comment: "Alert title; placeholder is a number of files, two or more"),
            message: String(localized: "These files couldn’t be read. They may have been moved, or not be downloaded from iCloud yet.\n\n\(shortList(of: names))", comment: "Alert message; placeholder is a list of filenames, one per line")
        )
    }

    /// The alert for imports an earlier run of the app never got to.
    nonisolated static func neverStartedNotice(for labels: [String]) -> ImportNotice? {
        guard !labels.isEmpty else { return nil }
        return ImportNotice(
            title: String(localized: "Import Interrupted"),
            message: String(localized: "MultiScan quit before the import began. Please try again.\n\n\(shortList(of: labels))", comment: "Alert message; placeholder is a list of filenames and the like, one per line")
        )
    }

    /// The alert for an import that isn't picked up again, because the app kept closing without reading a page of it.
    nonisolated static func abandonedImportNotice(projectName: String, unreadPages: Int) -> ImportNotice {
        ImportNotice(
            title: String(localized: "Import Interrupted"),
            message: String(localized: "MultiScan closed several times while reading “\(projectName)”, so it stopped trying. \(unreadPages) pages haven’t been read. To read them, select them in the project and choose Recognize Text Again.", comment: "Alert message; placeholders are a project name and a number of pages")
        )
    }

    /// The alert for two-page scans that Smart Separate would have separated, had there been room for it.
    nonisolated static func unseparatedNotice(scans: Int, projectName: String) -> ImportNotice {
        ImportNotice(
            title: String(localized: "Some Scans Weren’t Separated"),
            message: String(localized: "\(scans) two-page scans in “\(projectName)” were each kept as one page, because the project couldn’t be saved or storage space was low.", comment: "Alert message; placeholders are a number of scans and a project name")
        )
    }

    /// The alert for a page that is left without text because the app closed twice while reading it.
    nonisolated static func givenUpPageNotice(page: String, projectName: String) -> ImportNotice {
        ImportNotice(
            title: String(localized: "A Page Couldn’t Be Read"),
            message: String(localized: "MultiScan quit repeatedly while processing “\(projectName)”, so this page was included without text: \(page). Other pages were not affected.", comment: "Alert message; placeholders are a project name and what a page is called, e.g. Page 40")
        )
    }

    /// The alert for pages that have Apple Vision's text although a model was asked for, or `nil` when there are none. One for the whole import, with the reason the first page gave.
    nonisolated static func fallbackNotice(for problems: [RecognitionProblem], projectName: String) -> ImportNotice? {
        guard let first = problems.first else { return nil }
        return ImportNotice(
            title: String(localized: "Read by Apple Vision", comment: "Alert title: pages of an import have Apple Vision's text and not the chosen model's"),
            message: String(localized: "\(problems.count) pages of “\(projectName)” were read by Apple Vision instead: \(first.text).", comment: "Alert message; placeholders are a number of pages, a project name, and a reason such as “the model took too long”")
        )
    }

    /// The alert for an import that failed. With a filename it names the file; without, it is a general failure.
    nonisolated static func failureNotice(fileName: String?, message: String) -> ImportNotice {
        if let fileName {
            return ImportNotice(
                title: String(localized: "Couldn’t Import “\(fileName)”", comment: "Alert title; placeholder is a filename"),
                message: message
            )
        }
        return ImportNotice(title: String(localized: "Import Failed"), message: message)
    }

    /// The alert for an import that was cut off (the app quit or was ended) while its pages were still being added.
    nonisolated static func interruptedImportNotice(projectName: String, pagesPresent: Int, pagesExpected: Int) -> ImportNotice {
        ImportNotice(
            title: String(localized: "Import Interrupted"),
            message: pagesPresent == 0
                ? String(localized: "MultiScan quit before importing “\(projectName)”. Please try again.", comment: "Alert message; placeholder is a project name")
                : String(localized: "MultiScan quit while adding pages to “\(projectName)”. \(pagesPresent) of \(pagesExpected) pages were added.", comment: "Alert message; placeholders are a project name, how many pages the project has, and how many it should have")
        )
    }

    /// The alert for one file `prepare` reported. A file that was imported in part is named plainly — "Couldn't Import" would be wrong for it.
    nonisolated static func notice(for failure: ImportFailure) -> ImportNotice {
        failure.isPartial
            ? ImportNotice(title: failure.fileName, message: failure.message)
            : failureNotice(fileName: failure.fileName, message: failure.message)
    }

    /// The alerts for what `prepare` reported.
    nonisolated static func notices(for failures: [ImportFailure]) -> [ImportNotice] {
        guard let unreadable = unreadableFilesNotice(for: failures) else { return failures.map(notice(for:)) }
        return failures.filter { !$0.isUnreadable }.map(notice(for:)) + [unreadable]
    }

    /// What to report for a PDF that was imported without the pages numbered in `pages`, or `nil` when it lost none.
    nonisolated static func skippedPagesFailure(fileName: String, pages: [Int]) -> ImportFailure? {
        guard !pages.isEmpty else { return nil }
        return ImportFailure(
            fileName: fileName,
            message: String(localized: "\(pages.count) pages of this PDF couldn’t be rendered and were left out: \(shortList(of: pages)).", comment: "Alert message; placeholders are how many pages of a PDF were skipped and their page numbers"),
            isPartial: true
        )
    }

    /// The same for an image file that holds several pages (`MultiPageTIFF`).
    private nonisolated static func skippedImagesFailure(fileName: String, pages: [Int]) -> ImportFailure? {
        guard !pages.isEmpty else { return nil }
        return ImportFailure(
            fileName: fileName,
            message: String(localized: "\(pages.count) pages of this file couldn’t be read and were left out: \(shortList(of: pages)).", comment: "Alert message; placeholders are how many pages of an image file were skipped and their page numbers"),
            isPartial: true
        )
    }

    /// Page numbers in a row, for the end of a sentence. A long list would push the alert's button off screen.
    private nonisolated static func shortList(of pages: [Int]) -> String {
        let listed = pages.prefix(12).map(String.init).joined(separator: ", ")
        let remaining = pages.count - 12
        guard remaining > 0 else { return listed }
        return String(localized: "\(listed) and \(remaining) more", comment: "A list of page numbers that was cut short, at the end of a sentence; placeholders are the first page numbers, with commas between them, and how many were left out")
    }

    // MARK: Input preparation

    /// `prepare(urls:)` for files that were held while their import waited. They are let go of afterwards.
    /// - Returns: `nil` when all of them were too large to hold and are gone. Nothing is said about that (QueuedFiles.swift).
    func prepare(
        _ files: QueuedFiles,
        toleratingFailures: Bool = false,
        onEstimate: ((Int) -> Void)? = nil
    ) async throws -> PreparedImport? {
        defer { files.release() }
        let urls = await files.urls()
        guard !urls.isEmpty else { return nil }
        return try await prepare(urls: urls, toleratingFailures: toleratingFailures, onEstimate: onEstimate)
    }

    /// Scans files/folders, renders PDFs to page images, and returns everything ready for OCR — **in filename order**, folder by folder (`FilePlace`), images and PDFs alike: a PDF's pages take the place its file has among the others.
    /// - Parameters:
    ///   - toleratingFailures: `false` (the default) throws when a file can't be read, so a caller with a single input gets that file's own error. `true` leaves the file out, records it in `PreparedImport.failures`, and carries on with the rest.
    ///   - onEstimate: Called with the expected page count *before* PDF rendering, so callers can announce/size progress immediately.
    ///
    /// Images are returned exactly as picked. "Optimize images on import" is applied later, by `OCRService`, to the copy that gets stored — recognition always reads the original pixels.
    func prepare(
        urls: [URL],
        toleratingFailures: Bool = false,
        onEstimate: ((Int) -> Void)? = nil
    ) async throws -> PreparedImport {
        // Hold security-scoped access to the picked items for the whole scan + render, so PDFs inside a picked folder stay readable.
        let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in accessed { url.stopAccessingSecurityScopedResource() } }

        let scanned = await Self.scan(urls)
        // Stopped while it scanned: what it has is not all there is.
        try Task.checkCancellation()
        if !toleratingFailures, scanned.failures.contains(where: \.isUnreadable) { throw ImportError.unreadable }
        onEstimate?(scanned.estimatedPageCount)

        var images: [ImportedScan] = []
        var failures = scanned.failures
        /// The file the last page came from. Not simply the file before: one that gives no page (a PDF that won't open) neither opens a chapter nor ends one.
        var last: FilePlace?
        func append(_ pages: [(data: Data, fileName: String)], from place: FilePlace) {
            guard let first = pages.first else { return }
            images.append(ImportedScan(data: first.data, fileName: first.fileName, chapterTitle: place.chapterTitle(after: last)))
            images.append(contentsOf: pages.dropFirst().map { ImportedScan(data: $0.data, fileName: $0.fileName) })
            last = place
        }
        for (place, item) in scanned.files.flatMap({ file in file.items.map { (file.place, $0) } }) {
            switch item {
            case .image(let data, let fileName):
                append([(data, fileName)], from: place)
            case .pdf(let url, _):
                do {
                    let rendered = try await PDFImportService.renderPDF(at: url)
                    append(rendered.pages, from: place)
                    // Never silently: a PDF that arrives short of pages is reported whether or not the caller tolerates failures.
                    if let skipped = Self.skippedPagesFailure(fileName: url.lastPathComponent, pages: rendered.failedPages) {
                        failures.append(skipped)
                    }
                } catch {
                    guard toleratingFailures, !(error is CancellationError) else { throw error }
                    // Deleted while the files before it were read, as only one that was too large to hold can be.
                    if !FileManager.default.fileExists(atPath: url.path) { continue }
                    failures.append(ImportFailure(fileName: url.lastPathComponent, message: error.localizedDescription))
                }
            }
        }

        return PreparedImport(images: images, suggestedName: scanned.suggestedName, failures: failures)
    }

    /// Loads Photos picker selections into image data (with the original filename when Photos provides one), **in the order the photos were taken** — see `photoPageOrder`. How many couldn't be loaded is in the result's failures, for the caller to report; Photos doesn't say which.
    ///
    /// A few are asked for at once (`photosAtOnce`). Most of the time a photo takes is waiting for iCloud.
    ///
    /// When the import is stopped, this ends at the next photo and returns nothing: hundreds of photos were fetched from iCloud for a project that had been deleted, with the next import waiting. Nor are any reported missing then. Loading may fail *because* the import was stopped.
    func loadPhotos(_ items: [PhotosPickerItem]) async -> PreparedImport {
        let stopped = PreparedImport(images: [], suggestedName: nil)
        let answers = await withTaskGroup(of: (index: Int, photo: LoadedPhoto?).self) { group in
            // In the order they were picked, which `photoPageOrder` goes by where the dates don't decide.
            var answers = [LoadedPhoto?](repeating: nil, count: items.count)
            for (index, item) in items.enumerated() {
                if index >= Self.photosAtOnce, let answer = await group.next() { answers[answer.index] = answer.photo }
                if Task.isCancelled { break }
                group.addTask { (index, await Self.loadPhoto(item, index: index)) }
            }
            for await answer in group { answers[answer.index] = answer.photo }
            return answers
        }
        if Task.isCancelled { return stopped }
        let loaded = answers.compactMap(\.self)

        var images: [ImportedScan] = []
        var failures: [ImportFailure] = []
        for index in Self.photoPageOrder(loaded.map { (fileName: $0.fileName, captureDate: $0.captureDate) }) {
            if Task.isCancelled { return stopped }
            let file = await Self.pages(ofImage: loaded[index].data, fileName: loaded[index].fileName)
            images.append(contentsOf: file.images.map { ImportedScan(data: $0.data, fileName: $0.fileName) })
            if let skipped = file.failure { failures.append(skipped) }
        }
        // Stopped during the last one.
        if Task.isCancelled { return stopped }
        if let missing = Self.missingPhotosFailure(count: items.count - loaded.count) { failures.append(missing) }
        return PreparedImport(images: images, suggestedName: nil, failures: failures)
    }

    private static let photosAtOnce = 4

    /// What to report when `count` of the picked photos couldn't be loaded, or `nil` for none.
    nonisolated static func missingPhotosFailure(count: Int) -> ImportFailure? {
        guard count > 0 else { return nil }
        return ImportFailure(
            fileName: String(localized: "Photos Left Out", comment: "Alert title: some of the picked photos couldn't be imported"),
            message: String(localized: "\(count) photos couldn’t be loaded. If they are in iCloud, check your internet connection and add them again.", comment: "Alert message; placeholder is a number of photos"),
            // Names no file, so it can't be put as "Couldn't Import …".
            isPartial: true
        )
    }

    /// The pages in one image file: the image itself, or each page of a TIFF that holds several.
    @concurrent
    private nonisolated static func pages(ofImage data: Data, fileName: String) async -> (images: [(data: Data, fileName: String)], failure: ImportFailure?) {
        splitPages(ofImage: data, fileName: fileName)
    }

    private nonisolated static func splitPages(ofImage data: Data, fileName: String) -> (images: [(data: Data, fileName: String)], failure: ImportFailure?) {
        guard let tiff = MultiPageTIFF.pages(of: data) else { return ([(data, fileName)], nil) }
        // Nothing could be taken out. The file still shows its first page.
        guard !tiff.pages.isEmpty else {
            return ([(data, fileName)], skippedImagesFailure(fileName: fileName, pages: tiff.failedPages.filter { $0 > 1 }))
        }
        let images = tiff.pages.map { page in
            (data: page.data, fileName: String(localized: "\(fileName) (page \(PageDisplayLabel.numeral(page.number)))", comment: "File name shown for one page of an image file that holds several: the file's name and the page's number in it"))
        }
        return (images, skippedImagesFailure(fileName: fileName, pages: tiff.failedPages))
    }

    /// The order picked photos become pages: oldest first. A document is photographed page by page, so its first page is the oldest picture — but the picker hands back its selection in its own order (newest first on the Mac, as its grid is laid out), which put the pages backwards.
    /// When every photo carries a capture date (`PlatformImage.captureDate`), that decides; photos taken in the same instant go by file name (`IMG_1234` before `IMG_1235`). When any photo has none, comparing dates for only some of them can't give one order, so file names decide for all — a camera numbers its files as it takes them. The picker's order breaks what remains.
    /// - Returns: indices into `photos`, in page order.
    nonisolated static func photoPageOrder(_ photos: [(fileName: String, captureDate: Date?)]) -> [Int] {
        let dates = photos.compactMap(\.captureDate)
        let byName: (Int, Int) -> ComparisonResult = { FileNameOrder.compare(photos[$0].fileName, photos[$1].fileName) }
        guard dates.count == photos.count else {
            return photos.indices.sorted { a, b in
                let names = byName(a, b)
                return names == .orderedSame ? a < b : names == .orderedAscending
            }
        }
        return photos.indices.sorted { a, b in
            if dates[a] != dates[b] { return dates[a] < dates[b] }
            let names = byName(a, b)
            return names == .orderedSame ? a < b : names == .orderedAscending
        }
    }

    /// Default project name when the input suggests none.
    nonisolated static func defaultProjectName() -> String {
        String(localized: "Import \(Date().formatted(date: .abbreviated, time: .shortened))", comment: "Default project name; placeholder is the current date")
    }

    // MARK: Project creation

    /// Creates a project from `input` and reads its pages, for a caller whose turn in the job queue it is. Returns when the last page has been read.
    /// The document and its pages are inserted right away (Home shows the card, the project can be opened); a cancelled import, or one in which no page could be read, removes the project again.
    /// - Returns: the new project's stable identity.
    @discardableResult
    private func importNewProject(_ input: QueuedInput, engine: EngineChoice, onPageProgress: ((Double) -> Void)?) async throws -> UUID {
        let name = input.name
        let allowsAutomaticTitle = input.allowsAutomaticTitle
        let scans = input.scans
        guard scans.count > 0 else { throw ImportError.noImages }
        // Reading the files can have taken a while.
        try await waitWhileStoreIsOffLimits()
        try Task.checkCancellation()
        let context = AppModelContainer.shared.mainContext

        // A shortcut can get here before the first window, and with it the pass that writes this device's record (`AppModelContainer.performPostLoadMaintenance`). The record has to be there before any project is. Writing it also finds out whether the store takes anything at all: a project inserted when it doesn't would go in twice with the next save that works (StoreSaving.swift).
        guard recordDevice(context) else { throw PageSeparationError.notSaved(StoreSaveStatus.shared.failure ?? "") }

        // The page count is known now, so the card never says "0 of 0".
        let document = Document(name: name, totalPages: scans.count)
        context.insert(document)
        do {
            try save(context)
        } catch {
            // Left in the context, the next save that works would persist a project with no pages and no import.
            context.delete(document)
            throw error
        }

        let session = beginSession(for: document, isNewProject: true, engine: engine, placeholderName: allowsAutomaticTitle ? name : nil, expectedPageCount: scans.count)
        pageProgressHandler = onPageProgress
        defer {
            pageProgressHandler = nil
            endSession(session)
        }

        do {
            try await cancellable(for: document) {
                try await self.insertPendingPages(scans, startingAt: 1, makingChapters: true, session: session)
                self.markPagesInserted(session)
                try await self.read(session)
            }

            if session.failures > 0, session.failures == session.activity.totalCount {
                throw ImportError.nothingReadable(session.firstFailure ?? String(localized: "Could not load image file"))
            }
        } catch {
            await discard(document)
            throw error
        }
        // Not in the block above: a project whose text couldn't be saved is all there, and stays.
        try finish(session)

        // Not under unit tests: the hosted app's store is a throwaway, and its project names have no business in the system's shortcut parameters.
        if !AppModelContainer.isHostingTestsOrCanvas {
            MultiScanShortcuts.updateAppShortcutParameters()
        }
        // Post-import intelligence. (Automatic chapter detection used to run here; it is on hold — see ChapterDetector.swift. Chapters come from folders, or are marked by hand.)
        if allowsAutomaticTitle {
            // Never wait for the title: the import is done and the project is usable under its placeholder name. The suggester works off the main actor, at low priority, and re-fetches the project before renaming it (see ProjectTitleSuggester.swift).
            Task(priority: .utility) { await ProjectTitleSuggester.suggestAndApply(to: document, placeholderName: name) }
        }
        return document.uuid ?? UUID()
    }

    /// Removes a project whose import didn't produce anything. It may be open (projects can be opened while they import), so the window showing it goes back to Home first — a view must never be left holding a deleted model.
    private func discard(_ document: Document) async {
        // Already gone: the user deleted it, which is what stopped the import. A deleted model must not be read, let alone deleted again.
        guard document.existsInStore else { return }
        let uuid = document.uuid
        if let uuid { await AppRouter.shared.closeWindows(showing: [uuid]) }
        guard document.existsInStore else { return }
        let context = AppModelContainer.shared.mainContext
        context.delete(document)
        // When this can't be saved, the project is back at the next launch. It keeps its journal entry then, so that its pages don't stand there unread for no reason.
        guard (try? save(context)) != nil, let uuid else { return }
        ImportJournal.remove(uuid)
    }

    // MARK: Adding pages to an existing project

    /// Adds pages to an existing project and reads them. The pages appear (waiting to be read) as soon as the job starts; the call returns when the last one has been read.
    /// - Parameters:
    ///   - insertion: The place for the new pages; `nil` appends to the end. Inserting at a position is an iOS-only entry point. Resolved when the pages go in: an addition waits its turn, and pages can be deleted, moved or separated by then. When the page it goes by is gone, the new pages go on the end.
    ///   - evenIfIncomplete: the user knows that pages of the project haven't arrived from iCloud, and wants the new ones where `insertion` says all the same (`NavigationState.mayChangePages`). Otherwise the pages of such a project go on the end (see `importAdditionalPages`).
    ///   - engine: which engine reads the pages.
    ///   - input: reads the files (and reports the ones it couldn't), when the addition's turn in the queue comes and not before. Read up front, a PDF picked for an open project was rendered at once — beside whatever import was running, or beside another PDF being rendered for another window. No images means there is nothing to add.
    func addPages(
        to document: Document,
        insertion: PageInsertion? = nil,
        evenIfIncomplete: Bool = false,
        engine: EngineChoice,
        input: @escaping @MainActor () async throws -> PreparedImport
    ) async throws {
        let label = String(localized: "Pages for “\(document.name)”", comment: "One line in a list of what couldn't be imported: pages that were to be added to a project; the placeholder is its name")
        try await runSerially(for: document, label: label) {
            // The project may have been deleted while this addition waited: nothing is read for it.
            guard document.existsInStore else { throw CancellationError() }
            // Reading the files is part of what a deletion stops: a long PDF would be rendered to the end for nothing, with every other import waiting behind it.
            try await self.cancellable(for: document) {
                let scans = ScanSupply(try await input().images)
                guard scans.count > 0 else { return }
                try await self.importAdditionalPages(scans, into: document, insertion: insertion, evenIfIncomplete: evenIfIncomplete, engine: engine)
            }
        }
    }

    /// **A project that is still coming down from iCloud** gets its new pages behind the last page it says it has, and keeps saying that it has the pages that aren't here (`ReadingSession.isArriving`). Numbered from the pages that happen to be here, the new ones would collide with those still on their way; and with a page count to match, nothing would show any more that pages are missing. Decided here, because an addition asked for during an import comes without the question the user is asked otherwise.
    private func importAdditionalPages(
        _ scans: ScanSupply,
        into document: Document,
        insertion: PageInsertion?,
        evenIfIncomplete: Bool,
        engine: EngineChoice
    ) async throws {
        try await waitWhileStoreIsOffLimits()
        // The project may have been deleted while the files were read.
        guard document.existsInStore else { throw CancellationError() }

        let session = beginSession(for: document, isNewProject: false, engine: engine, placeholderName: nil, expectedPageCount: document.unwrappedPages.count + scans.count)
        defer { endSession(session) }

        let place = place(for: insertion, evenIfIncomplete: evenIfIncomplete, session: session)
        do {
            try await insertPendingPages(scans, startingAt: place.start, makingChapters: place.takesChapters, session: session)
        } catch {
            let noneIsLeft = takeOutInsertedPages(of: session)
            throw noneIsLeft && !(error is CancellationError) ? ImportError.notAdded(reason: error.localizedDescription) : error
        }
        markPagesInserted(session)
        try await read(session)
        try finish(session)
    }

    /// The number of the first page of an addition, and whether chapters can begin on its pages.
    private func place(for insertion: PageInsertion?, evenIfIncomplete: Bool, session: ReadingSession) -> (start: Int, takesChapters: Bool) {
        let document = session.document
        let highest = document.unwrappedPages.map(\.pageNumber).max() ?? 0
        let end = session.isArriving ? max(highest, document.totalPages) : highest
        // Where that is *now*.
        let place = session.isArriving && !evenIfIncomplete ? nil : insertion?.place(in: document)
        // The page behind the new ones, if there is one, would end up in the last of their chapters, unless it opens a chapter itself.
        let next = document.unwrappedPages.filter { $0.pageNumber > place ?? end }.min { $0.pageNumber < $1.pageNumber }
        return ((place ?? end) + 1, next == nil || next?.chapterMark != nil)
    }

    // MARK: Project bundles

    /// Makes a project from a bundle, for a caller whose turn in the job queue it is. Without a word when the file was too large to hold and is gone (QueuedFiles.swift).
    private func importBundle(_ files: QueuedFiles, pending: PendingProject) async throws {
        defer { files.release() }
        guard let url = await files.urls().first else { return }
        let bundle = try await BundledProject.open(url)
        try await waitWhileStoreIsOffLimits()
        try Task.checkCancellation()
        let context = AppModelContainer.shared.mainContext
        // As in `importNewProject`.
        guard recordDevice(context) else { throw PageSeparationError.notSaved(StoreSaveStatus.shared.failure ?? "") }
        // Now, and not when half of the pages are in.
        guard context.hasRoom(forBytes: bundle.byteCount, largest: bundle.largestPicture) else { throw PageSeparationError.notEnoughSpace }

        let document = Document(name: bundle.name, totalPages: bundle.pageCount)
        document.emoji = bundle.emoji
        document.createdAt = bundle.createdAt
        document.lastModified = bundle.lastModified
        document.printedNumbering = bundle.numbering
        document.usesDetectedPageNumbers = bundle.usesDetectedPageNumbers
        document.isFromBundle = true
        // The project's own card takes the placeholder's place.
        removePending(pending)
        context.insert(document)
        do {
            try save(context)
        } catch {
            context.delete(document)
            throw error
        }

        let session = beginSession(for: document, isNewProject: true, engine: Self.noEngine, placeholderName: nil, expectedPageCount: bundle.pageCount, isBundle: true)
        session.lastModified = bundle.lastModified
        defer { endSession(session) }
        do {
            try await cancellable(for: document) {
                try await self.insertPages(of: bundle, startingAt: 1, makingChapters: true, session: session)
            }
        } catch {
            await discard(document)
            throw error
        }
        markPagesInserted(session)
        try finish(session)
        reportUnreadablePictures(in: session)
        if !AppModelContainer.isHostingTestsOrCanvas { MultiScanShortcuts.updateAppShortcutParameters() }
    }

    /// Adds the pages of a bundle to an existing project, in its turn. They bring everything that is theirs (text, illustrations, review marks, what read them); what the project says about all of its pages stays the project's: its name, its page ranges, and the model for reading pages again. For `insertion` and `evenIfIncomplete` see `addPages`.
    func addBundle(_ files: QueuedFiles, to document: Document, insertion: PageInsertion? = nil, evenIfIncomplete: Bool = false) async throws {
        let label = String(localized: "Pages for “\(document.name)”", comment: "One line in a list of what couldn't be imported: pages that were to be added to a project; the placeholder is its name")
        try await runSerially(for: document, label: label) {
            defer { files.release() }
            guard document.existsInStore else { throw CancellationError() }
            try await self.cancellable(for: document) {
                guard let url = await files.urls().first else { return }
                let bundle = try await BundledProject.open(url)
                try await self.waitWhileStoreIsOffLimits()
                guard document.existsInStore else { throw CancellationError() }
                guard AppModelContainer.shared.mainContext.hasRoom(forBytes: bundle.byteCount, largest: bundle.largestPicture) else { throw PageSeparationError.notEnoughSpace }

                let session = self.beginSession(for: document, isNewProject: false, engine: Self.noEngine, placeholderName: nil, expectedPageCount: document.unwrappedPages.count + bundle.pageCount, isBundle: true)
                defer { self.endSession(session) }
                let place = self.place(for: insertion, evenIfIncomplete: evenIfIncomplete, session: session)
                do {
                    try await self.insertPages(of: bundle, startingAt: place.start, makingChapters: place.takesChapters, session: session)
                } catch {
                    let noneIsLeft = self.takeOutInsertedPages(of: session)
                    throw noneIsLeft && !(error is CancellationError) ? ImportError.notAdded(reason: error.localizedDescription) : error
                }
                self.markPagesInserted(session)
                try self.finish(session)
                self.reportUnreadablePictures(in: session)
                // Where the project goes by detected numbers, the new pages have theirs looked for.
                await PageNumberDetector.refresh(document)
            }
        }
    }

    /// Puts a bundle's pages into the project, numbered from `start`: `insertPendingPages`, whose comment has the reasons, for pages that are finished.
    private func insertPages(of bundle: BundledProject, startingAt start: Int, makingChapters: Bool, session: ReadingSession) async throws {
        let document = session.document
        let context = AppModelContainer.shared.mainContext
        let activity = session.activity
        activity.totalCount = bundle.pageCount
        let movesPages = !activity.isNewProject && document.unwrappedPages.contains { $0.pageNumber >= start }

        var done = 0
        while done < bundle.pageCount {
            let batch = try await bundle.batch(from: done, limit: movesPages ? Self.movingBatchSize : nil, having: Set(session.insertedScans.keys))
            try await waitWhileStoreIsOffLimits()
            guard document.existsInStore else { throw CancellationError() }
            try makeSureItCanBeSaved(document, batch.bytes, batch.largest, context)

            let number = start + done
            let pageCount = document.totalPages
            let pageNumbers = movesPages ? PageNumberKeeper(document) : nil
            Self.movePages(from: number, by: batch.pages.count, in: document)
            let scans = batch.scans.mapValues { $0.insert(into: document) }
            session.insertedScans.merge(scans) { known, _ in known }
            let inserted = batch.pages.enumerated().map { offset, page in
                page.insert(into: document, as: number + offset, scans: session.insertedScans, keepsChapter: makingChapters)
            }
            pageNumbers?.settle(except: inserted)
            if !activity.isNewProject { Self.updatePageCount(of: document, adding: inserted.count, isArriving: session.isArriving) }
            let sizes = inserted.map(\.storageBytes)
            let bytes = sizes.reduce(0, +) + batch.scans.values.reduce(0) { $0 + Int64($1.imageData?.count ?? 0) }
            Self.count(bytes, in: document)

            do {
                try save(context)
            } catch {
                // As in `insertPendingPages`.
                document.pages?.removeAll { page in inserted.contains { $0 === page } }
                for page in inserted { context.delete(page) }
                for (place, scan) in scans {
                    session.insertedScans[place] = nil
                    document.sharedScans?.removeAll { $0 === scan }
                    context.delete(scan)
                }
                Self.movePages(from: number + inserted.count, by: -inserted.count, in: document)
                document.totalPages = pageCount
                Self.count(-bytes, in: document)
                throw error
            }
            for (index, page) in inserted.enumerated() {
                session.insertedBytes[page.persistentModelID] = sizes[index]
                session.known[page.persistentModelID] = batch.pages[index].cacheEntry?.renumbered(to: page.pageNumber)
            }
            session.unreadablePictures += batch.unreadablePictures
            done += inserted.count
            activity.completedCount = done
            activity.structureVersion += 1
            progress = activity.fraction
            await Task.yield()
        }
    }

    private func reportUnreadablePictures(in session: ReadingSession) {
        guard session.unreadablePictures > 0 else { return }
        notices.append(ImportNotice(
            title: String(localized: "Some Images Couldn’t Be Imported"),
            message: String(localized: "\(session.unreadablePictures) images of “\(session.document.name)” were left out because MultiScan could not read them. Their pages were imported with their text.", comment: "Alert message; placeholders are a number of images and a project name")
        ))
    }

    /// At launch: deals with a bundle that was being imported when the app quit. A project that is short of pages goes, and the user is told to import the file again. In a project that got some of them as an addition they stay, because it can have been worked on since, and the user is told how many there are.
    private func settleInterruptedBundle(_ entry: ImportJournal.Entry, in document: Document, uuid: UUID) {
        let pagesPresent = document.unwrappedPages.count
        if entry.lacksPages(pagesPresent: pagesPresent), let expected = entry.expectedPageCount {
            notices.append(Self.interruptedImportNotice(projectName: document.name, pagesPresent: entry.isNewProject ? 0 : pagesPresent, pagesExpected: expected))
            if entry.isNewProject {
                Task { await self.discard(document) }
                return
            }
        }
        Self.updatePageCount(of: document, isArriving: isArriving(document, isNewProject: entry.isNewProject))
        document.refetch()
        if document.textExportCache == nil {
            Self.countingTextCache(of: document) { TextExportCacheService.reconcile(document) }
        }
        if (try? save(AppModelContainer.shared.mainContext)) != nil { ImportJournal.remove(uuid) }
    }

    /// Takes the pages of an addition that couldn't be finished out of the project again. **All of the files or none**: which scans went in could hardly be told in a way that lets someone add just the others (they may be the pages of one PDF), and the same files added again would be in the project twice.
    ///
    /// A page that somebody has read by hand in the meantime stays.
    /// - Returns: whether none of the pages is left.
    private func takeOutInsertedPages(of session: ReadingSession) -> Bool {
        let document = session.document
        // Off limits, the store keeps what it has. The journal entry stays, and the updated app reads the pages.
        guard isStoreUsable(), document.existsInStore else { return false }
        // The pages behind them move back, which writes their rows.
        document.refetchWithPages()
        let inserted = document.sortedPages.filter { session.insertedBytes[$0.persistentModelID] != nil }
        // The pages of a bundle came with their text.
        let leaving = inserted.filter { session.isBundle || $0.recognitionState == .pending }
        if !leaving.isEmpty {
            let ids = Set(leaving.map(\.persistentModelID))
            let numbers = leaving.map(\.pageNumber)
            Self.countingTextCache(of: document) { TextExportCacheService.removeEntries(pageNumbers: Set(numbers), from: document) }
            document.pages?.removeAll { ids.contains($0.persistentModelID) }
            // Each moves by as many as leave in front of it. Not simply 1, 2, 3…: a project that is still arriving has gaps to keep.
            for page in document.unwrappedPages {
                let places = numbers.prefix { $0 < page.pageNumber }.count
                if places > 0 { page.pageNumber -= places }
            }
            Self.updatePageCount(of: document, adding: -leaving.count, isArriving: session.isArriving)
            Self.count(-ids.reduce(0) { $0 + (session.insertedBytes[$1] ?? 0) }, in: document)
            for page in leaving { document.modelContext?.delete(page) }
            for scan in session.insertedScans.values where scan.isLive {
                Self.count(-Int64(scan.imageData?.count ?? 0), in: document)
                document.sharedScans?.removeAll { $0 === scan }
                document.modelContext?.delete(scan)
            }
            session.insertedScans = [:]
            session.activity.queuedPageIDs.subtract(ids)
            session.activity.structureVersion += 1
        }
        // When this can't be saved, the next save that works takes it along (deletions are only tried again, see StoreSaving.swift). If the app quits before that, the pages are back at the next launch, and the journal entry has it say how many there are, and read them. When none had gone in, there is nothing to come back.
        let isSaved = (try? save(AppModelContainer.shared.mainContext)) != nil
        if isSaved || session.insertedBytes.isEmpty {
            closeJournalEntry(of: session)
        } else if let uuid = document.uuid, !AppModelContainer.isHostingTestsOrCanvas {
            ImportJournal.markPagesTakenOut(leaving: document.unwrappedPages.count, for: uuid)
        }
        return leaving.count == inserted.count
    }

    // MARK: Resuming

    /// Picks up imports this device started and didn't finish (the app quit, or crashed, while pages were still waiting). Called once at launch, after the store has been validated.
    ///
    /// Only projects in this device's journal are resumed. A project that arrives over iCloud with pages still pending belongs to another device's import; reading it here too would have two devices writing the same pages.
    func resumeInterruptedImports() {
        guard !AppModelContainer.isHostingTestsOrCanvas else { return }
        let context = AppModelContainer.shared.mainContext

        // Imports that were still in the queue. Their files are out of reach now; they can only be named.
        if let notice = Self.neverStartedNotice(for: ImportJournal.takeAbandoned()) { notices.append(notice) }

        for (uuid, entry) in ImportJournal.load() {
            guard let document = ProjectMaintenance.document(uuid: uuid, context: context) else {
                ImportJournal.remove(uuid)
                continue
            }
            // **Not interrupted at all.** Every job writes its journal entry when it *starts*, so an import that is running right now is in the journal too. Treating it as interrupted would queue a second reading of it, use up its resume allowance — or, for a new project whose first pages aren't in yet, delete it (just below).
            // (An addition that is still reading its files has no activity and no entry yet: the one found here is an older import's, and that is picked up after it.)
            if activities[document.persistentModelID] != nil { continue }

            if entry.isBundle == true {
                settleInterruptedBundle(entry, in: document, uuid: uuid)
                continue
            }

            // **Interrupted while its pages were still going in.** The scans that hadn't been inserted were only in memory, so the project is short of pages and nothing can bring them back — which the user has to be told. Finishing quietly with what is there is the "300 pages arrive as 298" mistake, at a larger scale.
            var entry = entry
            let pagesPresent = document.unwrappedPages.count
            if entry.lacksPages(pagesPresent: pagesPresent), let expected = entry.expectedPageCount {
                notices.append(Self.interruptedImportNotice(projectName: document.name, pagesPresent: pagesPresent, pagesExpected: expected))
            }
            // Said once: a resume that is itself interrupted has nothing new to report.
            entry.pagesInserted = true

            // Interrupted before a single page went in: there is nothing to resume and nothing to keep. It goes the way every discarded project does — a window that opened the empty card in the meantime (this runs after the launch's maintenance pass) is sent back to Home first.
            if entry.isNewProject, pagesPresent == 0 {
                Task { await self.discard(document) }
                continue
            }

            var pending = document.pendingPages.inPageOrder()

            // **The page the app ended on** (see `ImportJournal`): read last from now on, and left without text the second time, which is progress like any other page that is done with.
            if let givenUp = ImportJournal.pageToGiveUp(in: &entry, pending: pending.compactMap(\.uuid)),
               let page = pending.first(where: { $0.uuid == givenUp }) {
                page.recognitionState = .empty
                page.ocrEngine = RecognitionProblem.interrupted.failureProvenance
                pending.removeAll { $0 === page }
                entry.resumeCount = nil
                notices.append(Self.givenUpPageNotice(page: page.displayLabel.short, projectName: document.name))
            }
            let interrupted = Set(entry.interruptedPageIDs ?? [])
            let waitsLast = pending.filter { page in page.uuid.map(interrupted.contains) ?? false }
            pending = pending.filter { page in !waitsLast.contains { $0 === page } } + waitsLast

            guard !pending.isEmpty else {
                // Every page that made it in was read; only the wrap-up was missed.
                Self.updatePageCount(of: document, isArriving: isArriving(document, isNewProject: entry.isNewProject))
                // Another device replaces the cache's file with every text save, and reading the old one ends the app.
                document.refetch()
                if document.textExportCache == nil {
                    Self.countingTextCache(of: document) { TextExportCacheService.reconcile(document) }
                }
                if (try? save(context)) != nil { ImportJournal.remove(uuid) }
                continue
            }

            // **An import is picked up again a limited number of times without a page being read.** If the app ends at every launch, whatever the page, resuming at every launch would keep it from ever opening — the share inbox's "attempted at most once" rule exists for the same reason. A page that is read starts the count over: quitting in the middle of a long book, evening after evening, is no reason to give it up. Nor is a launch in which its turn never came, behind another long import: a launch counts when the job starts (`beginSession` writes the number), not here. Once the number is reached, the pages stay "Not Recognized Yet", each with its own Recognize Text button.
            let resumes = entry.resumeCount ?? 0
            guard resumes < Self.maximumAutomaticResumes else {
                Self.updatePageCount(of: document, isArriving: isArriving(document, isNewProject: entry.isNewProject))
                if (try? save(context)) != nil { ImportJournal.remove(uuid) }
                notices.append(Self.abandonedImportNotice(projectName: document.name, unreadPages: pending.count))
                continue
            }
            ImportJournal.set(entry, for: uuid)
            // As the job takes them along (values that no longer change).
            entry.resumeCount = resumes + 1
            let resumedEntry = entry
            let waiting = pending

            _ = schedule(for: document, byUser: false) {
                guard document.existsInStore else { return }
                let stillPending = waiting.filter { $0.isLive && $0.recognitionState == .pending }
                let engine = EngineChoice(configuration: ImportJournal.configuration(for: resumedEntry, settings: OCREngineSettings.shared))
                let session = self.beginSession(for: document, isNewProject: resumedEntry.isNewProject, engine: engine, placeholderName: resumedEntry.placeholderName, settings: resumedEntry)
                defer { self.endSession(session) }

                session.pages = stillPending
                session.activity.totalCount += stillPending.count
                session.activity.queuedPageIDs.formUnion(stillPending.map(\.persistentModelID))
                do {
                    try await self.cancellable(for: document) {
                        try await self.read(session)
                    }
                    try self.finish(session)
                    if let placeholder = resumedEntry.placeholderName, document.name == placeholder {
                        Task(priority: .utility) { await ProjectTitleSuggester.suggestAndApply(to: document, placeholderName: placeholder) }
                    }
                } catch is CancellationError {
                    // The project was deleted.
                } catch {
                    // The journal entry stays, and the next launch tries again.
                    self.notices.append(Self.failureNotice(fileName: nil, message: error.localizedDescription))
                }
            }
        }
    }

    /// How many launches in a row may start on an interrupted import again, without a page of it being read, before it is left to the user.
    static let maximumAutomaticResumes = 2

    // MARK: - Separating scans

    /// What came of separating scans.
    struct SeparationResult: Equatable {
        /// How many were to be separated, and how many were.
        let scanCount: Int
        var separatedCount = 0
        /// Why the others weren't, or what else went wrong: one or more whole sentences, already localized. `nil` when nothing did, and when it was stopped.
        var problem: String?
    }

    /// Separates scans of `document` and reads the new pages (see the file comment). The project shows them as taken from this very turn on, whenever their turn in the queue comes.
    ///
    /// The user has been told that the text of these pages is replaced.
    /// - Parameter engine: what reads the new pages.
    /// - Returns: how it went, when it is over. `nil` when it can't begin, because something is importing into the project or waiting to, or because pages of it are being read again.
    func startSeparating(_ candidates: [SeparationCandidate], in document: Document, engine: EngineChoice? = nil) -> Task<SeparationResult, Never>? {
        guard document.isLive, !candidates.isEmpty, !hasImportWork(document), !isRunningPageOperation(in: document) else { return nil }
        let engine = engine ?? EngineChoice(configuration: OCREngineSettings.shared.configuration)
        let documentID = document.persistentModelID
        let activity = ImportActivity(
            documentID: documentID,
            work: .separating,
            isNewProject: false,
            phase: jobCount > 0 ? .waiting : .separating,
            queuedPageIDs: Set(candidates.map(\.pageID)),
            totalCount: candidates.count * 2,
            engineName: engine.resolved?.engineDisplayName
        )
        activity.scanCount = candidates.count
        // Which numbers the new pages have is only known when they have been read, as at an import.
        if document.usesDetectedPageNumbers { activity.seenPageNumbers = [:] }
        activities[documentID] = activity

        let job = schedule(for: document) { try await self.separate(candidates, in: document, engine: engine, activity: activity) }
        separations[documentID] = { job.cancel() }
        return Task {
            defer {
                // Not those of another that has begun since: the project was let go of when this one was stopped.
                if activities[documentID] === activity || activities[documentID] == nil { separations[documentID] = nil }
                if activities[documentID] === activity { activities[documentID] = nil }
            }
            do {
                return try await job.value
            } catch {
                // Stopped before its turn, or the project is gone.
                return SeparationResult(scanCount: candidates.count, problem: error is CancellationError ? nil : error.localizedDescription)
            }
        }
    }

    /// Ends the separation of a project's scans: after the scans that are being cut, or in the middle of the page that is being read. What has been separated stays separated.
    func stopSeparating(in document: Document) {
        separations.removeValue(forKey: document.persistentModelID)?()
    }

    /// Tells the user on Home about scans that weren't separated, when nobody is there to be told in the project.
    func report(_ result: SeparationResult, projectName: String) {
        guard let problem = result.problem else { return }
        notices.append(ImportNotice(title: String(localized: "Some Scans Weren’t Separated"), message: "“\(projectName)”\n\n\(problem)"))
    }

    private func separate(_ candidates: [SeparationCandidate], in document: Document, engine: EngineChoice, activity: ImportActivity) async throws -> SeparationResult {
        // The project may have been deleted while this waited.
        guard document.existsInStore, activities[activity.documentID] === activity else { throw CancellationError() }
        // What a launch goes by after this was interrupted. There is nothing left to separate then, and the pictures stay as they are.
        var settings = ImportJournal.Entry(configuration: engine.resolved ?? OCREngineSettings.shared.configuration, smartSeparate: false, optimize: false, isNewProject: false, placeholderName: nil)
        settings.pagesInserted = true
        let earlier = AppModelContainer.isHostingTestsOrCanvas ? nil : document.uuid.flatMap { ImportJournal.load()[$0] }
        let session = beginSession(for: document, isNewProject: false, engine: engine, placeholderName: nil, settings: settings, activity: activity)
        session.replacedEntry = earlier
        defer { endSession(session) }

        var result = SeparationResult(scanCount: candidates.count)
        do {
            try await cancellable(for: document) {
                try await self.separateScans(candidates, session: session)
                if !session.pages.isEmpty { try await self.read(session) }
            }
            if session.pages.isEmpty { closeJournalEntry(of: session) } else { try finish(session) }
        } catch is CancellationError {
            guard document.existsInStore else { throw CancellationError() }
            // Stopped. The pages that weren't read wait for someone to read them, and not for the next launch. For the others it is over like any reading of pages.
            session.numberSearch?.cancel()
            Self.countingTextCache(of: document) { TextExportCacheService.reconcile(document, known: session.known) }
            closeJournalEntry(of: session)
            document.modelContext?.saveOrReport()
            await PageNumberDetector.refresh(document)
        } catch {
            session.separationProblem = error.localizedDescription
        }
        result.separatedCount = activity.separatedPageIDs.count
        result.problem = session.separationProblem
        return result
    }

    /// Makes two pages of each scan, a few scans at a time: each save writes their pictures and the row of every page behind them, on the main actor (`insertPendingPages` has the figures). They are `session.pages` afterwards, waiting to be read.
    private func separateScans(_ candidates: [SeparationCandidate], session: ReadingSession) async throws {
        let (document, activity) = (session.document, session.activity)
        activity.phase = .separating
        var prepared: [PreparedSeparation] = []
        let candidates = candidates.sorted { $0.pageNumber < $1.pageNumber }
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            activity.currentPageID = candidate.pageID
            activity.currentPlace = index + 1
            do {
                if let scan = try await PageSeparationService.prepare(candidate, in: document) {
                    prepared.append(scan)
                } else {
                    letGo(of: [candidate.pageID], activity: activity)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                session.separationProblem = error.localizedDescription
                letGo(of: [candidate.pageID], activity: activity)
            }
            try Task.checkCancellation()
            try await waitWhileStoreIsOffLimits()
            guard document.existsInStore else { throw CancellationError() }

            let bytes = prepared.flatMap(\.pictureSizes).reduce(0, +)
            guard index == candidates.count - 1 || prepared.count >= Self.insertionBatchSize || bytes >= Self.insertionBatchBytes else { continue }
            do {
                try separate(prepared, session: session)
            } catch {
                // The store takes no more. What has been separated is read all the same.
                session.separationProblem = error.localizedDescription
                letGo(of: prepared.map(\.pageID) + candidates[(index + 1)...].map(\.pageID), activity: activity)
                break
            }
            prepared = []
            await Task.yield()
        }
        activity.currentPageID = nil
        activity.currentPlace = 0
    }

    /// These scans aren't separated after all: they can be edited again, and there are two pages fewer to read for each.
    private func letGo(of scans: [PersistentIdentifier], activity: ImportActivity) {
        activity.queuedPageIDs.subtract(scans)
        activity.totalCount -= scans.count * 2
    }

    /// - Throws: when the store wouldn't take it. Nothing has changed then.
    private func separate(_ scans: [PreparedSeparation], session: ReadingSession) throws {
        guard !scans.isEmpty, let context = session.document.modelContext else { return }
        let (document, activity) = (session.document, session.activity)
        let sizes = scans.flatMap(\.pictureSizes)
        try makeSureItCanBeSaved(document, sizes.reduce(0, +), sizes.max() ?? 0, context)

        var separated: [PageSeparationService.SeparatedPages] = []
        Self.countingTextCache(of: document) { separated = PageSeparationService.separate(scans, in: document, context: context) }
        Self.updatePageCount(of: document, adding: separated.count, isArriving: session.isArriving)
        Self.count(separated.reduce(0) { $0 + $1.bytesAdded }, in: document)
        // A save that fails is no reason to leave them unread, as in `apply`.
        do { try save(context) } catch { session.hasUnsavedPage = true }

        let firstIDs = separated.map(\.first.persistentModelID)
        letGo(of: scans.map(\.pageID).filter { !firstIDs.contains($0) }, activity: activity)
        session.pages.append(contentsOf: separated.flatMap { [$0.first, $0.second] })
        // After the save: until then a new page's identifier is a temporary one.
        activity.queuedPageIDs.formUnion(separated.map(\.second.persistentModelID))
        activity.separatedPageIDs += firstIDs
        activity.structureVersion += 1
    }

    // MARK: - Reading sessions

    /// A page that comes next, with what is needed to begin on it (`pagesToReadAhead`).
    private struct NextPage {
        let page: Page
        let id: PersistentIdentifier
        let uuid: UUID?
        let fileName: String
        let splitPosition: Int
        let rotation: Int
        let smartSeparate: Bool
    }

    /// Stage 1 of a page whose turn hasn't come (`readAhead`).
    private struct LayoutAhead {
        /// The page, and what this was begun with. When its turn comes and any of it is different, it is a picture of something else.
        let of: NextPage
        /// `nil` when it didn't work out. The page is then read in its turn, which also deals with why.
        let work: Task<(source: PageImageSource, pass: OCRService.LayoutPass)?, Never>
    }

    /// The state of one job while it runs.
    private final class ReadingSession {
        let document: Document
        let activity: ImportActivity
        let engine: EngineChoice
        /// What Settings said when the job started — or, for an import whose question decides it (`EngineChoice.decidesSmartSeparate`), the answer, set before the first layout is read.
        var smartSeparate: Bool
        let optimize: Bool
        /// Pages of the project were still on their way from iCloud when the job started (`isArriving(_:isNewProject:)`).
        let isArriving: Bool

        /// Pages to read, in order. Smart Separate adds a page's second half right after it.
        var pages: [Page] = []
        /// Set when the engine is known.
        var configuration: OCREngineConfiguration?
        var transcriber: (any PageTranscribing)?
        /// Cache entries for the pages read, from the text while it was in memory.
        var known: [PersistentIdentifier: PageCacheEntry] = [:]
        var failures = 0
        var firstFailure: String?
        /// Why the model couldn't read pages that have Apple Vision's text instead, one entry for each.
        var fallbacks: [RecognitionProblem] = []
        /// The pages this job has put into the project, with the bytes each brought along.
        var insertedBytes: [PersistentIdentifier: Int64] = [:]
        /// The pages come from a project bundle, with their text.
        var isBundle = false
        /// What the project is to say afterwards about when it was last changed; `nil` is now.
        var lastModified: Date?
        /// The scans this job has put into the project for several pages to share, by their place in the bundle.
        var insertedScans: [Int: SharedScan] = [:]
        var unreadablePictures = 0
        /// The journal entry of an earlier import into the project, which this job's own took the place of (`closeJournalEntry`).
        var replacedEntry: ImportJournal.Entry?
        /// Two-page scans that stayed one page because the store wouldn't take another.
        var unseparatedScans = 0
        /// Why scans of a finished project weren't separated, the last reason there was (`separateScans`).
        var separationProblem: String?
        /// A separated scan's second page went in without being saved, so its identifier is still a temporary one (`markDone`).
        var hasUnsavedPage = false
        /// The pages that are looked at ahead of their turn, in order (`readAhead`).
        var ahead: [LayoutAhead] = []
        /// Pages the app has ended on before. They are read by themselves (see `ImportJournal`).
        var suspects: Set<UUID> = []
        /// Looks for page numbers on what has been read so far (`showPageNumbers`), and whether a page was read since it last began to.
        var numberSearch: Task<Void, Never>?
        var hasUnseenPages = false
        var hasAnnouncedHalfway = false

        init(document: Document, activity: ImportActivity, engine: EngineChoice, smartSeparate: Bool, optimize: Bool, isArriving: Bool) {
            self.document = document
            self.activity = activity
            self.engine = engine
            self.smartSeparate = smartSeparate
            self.optimize = optimize
            self.isArriving = isArriving
        }
    }

    /// Opens a job on `document`: publishes its activity and writes the journal entry that lets the import resume.
    /// The Smart Separate and "Optimize images on import" settings are snapshotted here, once per job, so a settings change mid-import can't switch behavior halfway through a project.
    private func beginSession(
        for document: Document,
        isNewProject: Bool,
        engine: EngineChoice,
        placeholderName: String?,
        settings: ImportJournal.Entry? = nil,
        expectedPageCount: Int? = nil,
        isBundle: Bool = false,
        activity: ImportActivity? = nil
    ) -> ReadingSession {
        let documentID = document.persistentModelID
        // One that was published when the job was asked for, or a new one.
        let activity = activity ?? ImportActivity(documentID: documentID, isNewProject: isNewProject)
        // Known from the start unless the user is still being asked; until then the status says Apple Vision, which is what is reading the layout meanwhile.
        if let resolved = engine.resolved {
            activity.engineName = resolved.engineDisplayName
        }
        activities[documentID] = activity
        progress = 0

        let engineSettings = OCREngineSettings.shared
        let session = ReadingSession(
            document: document,
            activity: activity,
            engine: engine,
            smartSeparate: settings?.smartSeparate ?? engineSettings.smartSeparateEnabled,
            optimize: settings?.optimize ?? optimizesImages(),
            isArriving: isArriving(document, isNewProject: isNewProject)
        )
        session.isBundle = isBundle
        if isBundle {
            activity.engineName = nil
        } else if wantsPageNumbers(session) {
            activity.seenPageNumbers = [:]
        }
        if let uuid = document.uuid, !AppModelContainer.isHostingTestsOrCanvas {
            var entry = ImportJournal.Entry(
                configuration: engine.resolved ?? engineSettings.configuration,
                smartSeparate: session.smartSeparate,
                optimize: session.optimize,
                isNewProject: isNewProject,
                placeholderName: placeholderName
            )
            entry.isBundle = isBundle ? true : nil
            entry.resumeCount = settings?.resumeCount
            entry.expectedPageCount = expectedPageCount ?? settings?.expectedPageCount
            // A resumed import has no pages left to insert (and has said so if it lost any).
            entry.pagesInserted = settings?.pagesInserted ?? false
            entry.interruptedPageIDs = settings?.interruptedPageIDs
            session.suspects = Set(settings?.interruptedPageIDs ?? [])
            if settings == nil { session.replacedEntry = ImportJournal.load()[uuid] }
            ImportJournal.set(entry, for: uuid)
        }
        // From here on the journal speaks for this import.
        if let runningWaitingID { ImportJournal.removeWaiting(runningWaitingID) }
        runningWaitingID = nil
        return session
    }

    /// Whether pages of `document` may be in iCloud that aren't here (yet). Never for a project this device is importing: one that is short of pages lost them in an interruption, and nothing will bring them.
    private func isArriving(_ document: Document, isNewProject: Bool) -> Bool {
        guard !isNewProject, isSyncing() else { return false }
        document.refetch()
        return document.isAwaitingCloudData
    }

    /// Brings the project's page count up to date, `added` pages having gone in. It is the number of pages that are here, except while others are still arriving: they stay in the count.
    private static func updatePageCount(of document: Document, adding added: Int = 0, isArriving: Bool) {
        let present = document.unwrappedPages.count
        document.totalPages = isArriving ? max(document.totalPages + added, present) : present
    }

    /// The job's pages are all in the project (see `ImportJournal.Entry.pagesInserted`).
    private func markPagesInserted(_ session: ReadingSession) {
        let document = session.document
        guard document.isLive,
              let uuid = document.uuid, !AppModelContainer.isHostingTestsOrCanvas else { return }
        ImportJournal.markPagesInserted(for: uuid)
    }

    /// Removes the job's journal entry, which has nothing left to stand for. The entry it replaced comes back if pages are still waiting to be read: they are that import's, and nothing else would have them read.
    private func closeJournalEntry(of session: ReadingSession) {
        guard let uuid = session.document.uuid, !AppModelContainer.isHostingTestsOrCanvas else { return }
        if let earlier = session.replacedEntry, !session.document.pendingPages.isEmpty {
            ImportJournal.set(earlier, for: uuid)
        } else {
            ImportJournal.remove(uuid)
        }
    }

    private func endSession(_ session: ReadingSession) {
        session.numberSearch?.cancel()
        session.activity.currentPageID = nil
        activities[session.activity.documentID] = nil
    }

    /// Notes in the journal which page is about to be decoded and read, and `nil` when it is out of the way again: what the next launch goes by if the app ends in between (see `ImportJournal`). `markDone` clears it too. Not while a page is held until the app is in front again: iOS often ends the app then, and the page has nothing to do with it.
    /// - Parameter ahead: pages that are about to be looked at beside it (`readAhead`), besides those that are already.
    private func noteReading(_ page: Page?, ahead: [NextPage] = [], session: ReadingSession) {
        guard let uuid = session.document.uuid else { return }
        let beside = Set((session.ahead.compactMap(\.of.uuid) + ahead.compactMap(\.uuid)).filter { $0 != page?.uuid })
        notePageBeingRead(page?.uuid, beside.sorted { $0.uuidString < $1.uuidString }, uuid)
    }

    /// Moves the project's storage figure by `bytes`. Along with the change that made the difference, so that both are saved together: kept until the end, the figure lost all the images of an import that was interrupted.
    private static func count(_ bytes: Int64, in document: Document) {
        guard bytes != 0 else { return }
        // Changing the figure writes the project's whole row, with the name this object has.
        document.refetch()
        document.adjustStorageSize(by: bytes)
    }

    /// Makes `change`, and counts what it does to the size of the project's text cache.
    private static func countingTextCache(of document: Document, _ change: () -> Void) {
        // The file this object names can have been replaced by another device, and reading it then ends the app.
        document.refetch()
        let before = document.textExportCache?.count ?? 0
        change()
        count(Int64((document.textExportCache?.count ?? 0) - before), in: document)
    }

    /// Inserts one waiting page per scan, numbered from `start`, a handful at a time: thumbnails are made off the main actor, each batch is saved (the images go to external storage), and the main actor gets a turn in between — a long PDF never blocks the interface for the whole insertion.
    ///
    /// **After every batch the project is whole**: the pages behind the insertion point, their cache entries and the page count move by that batch and are saved with it. Moved for all of the scans up front, an insertion that ended early (the disk full, the app quit) left a gap in the page numbers and a count of pages that weren't there.
    ///
    /// Moving pages is what takes time: it writes the row of each, and the text cache of the whole project. In front of 3,000 pages a batch holds the interface up for a second, whether it brings 16 scans or 128 (measured on an M5 Pro). So where there are pages to move, the batches are large (`movingBatchSize`).
    /// - Parameter makingChapters: whether the scans' chapter titles are used.
    private func insertPendingPages(_ scans: ScanSupply, startingAt start: Int, makingChapters: Bool, session: ReadingSession) async throws {
        let document = session.document
        let context = AppModelContainer.shared.mainContext
        let activity = session.activity
        activity.totalCount += scans.count
        let movesPages = !activity.isNewProject && document.unwrappedPages.contains { $0.pageNumber >= start }

        var number = start
        while true {
            try Task.checkCancellation()
            let batch = movesPages ? scans.next(Self.movingBatchSize) : scans.next(Self.insertionBatchSize, bytes: Self.insertionBatchBytes)
            guard !batch.isEmpty else { return }

            let thumbnails = await OCRService.thumbnails(for: batch.map(\.data))
            try await waitWhileStoreIsOffLimits()
            guard document.existsInStore else { throw CancellationError() }
            // While nothing has changed yet.
            let sizes = batch.map(\.data.count)
            try makeSureItCanBeSaved(document, sizes.reduce(0, +), sizes.max() ?? 0, context)

            let pageCount = document.totalPages
            // Pages going in between others don't change what those are called.
            let pageNumbers = movesPages ? PageNumberKeeper(document) : nil
            Self.movePages(from: number, by: batch.count, in: document)
            var inserted: [Page] = []
            var bytes: Int64 = 0
            for (offset, (scan, thumbnail)) in zip(batch, thumbnails).enumerated() {
                let page = Page(pending: number + offset, imageData: scan.data, originalFileName: scan.fileName, thumbnailData: thumbnail)
                if makingChapters, let title = scan.chapterTitle { page.chapterMark = ChapterMark(title: title, isAutomatic: false) }
                page.document = document
                document.pages?.append(page)
                inserted.append(page)
                bytes += Int64(scan.data.count) + Int64(thumbnail?.count ?? 0)
            }
            pageNumbers?.settle()
            // A new project's count has been right from the start.
            if !activity.isNewProject { Self.updatePageCount(of: document, adding: batch.count, isArriving: session.isArriving) }
            Self.count(bytes, in: document)

            // Saved before the identifiers are handed out: a model's identifier is temporary until then.
            do {
                try save(context)
            } catch {
                // This batch isn't in the store, and must not get there with the next save that works. (SwiftData doesn't keep to that for what was inserted, which is why the store was asked first.)
                document.pages?.removeAll { page in inserted.contains { $0 === page } }
                for page in inserted { context.delete(page) }
                Self.movePages(from: number + batch.count, by: -batch.count, in: document)
                document.totalPages = pageCount
                Self.count(-bytes, in: document)
                throw error
            }
            number += batch.count
            session.pages.append(contentsOf: inserted)
            for (page, (scan, thumbnail)) in zip(inserted, zip(batch, thumbnails)) {
                session.insertedBytes[page.persistentModelID] = Int64(scan.data.count) + Int64(thumbnail?.count ?? 0)
            }
            activity.queuedPageIDs.formUnion(inserted.map(\.persistentModelID))
            activity.structureVersion += 1
            await Task.yield()
        }
    }

    /// Moves the pages from `start` on, and their cache entries, by `count` places. (The new pages' own entries are added when they have been read.)
    private static func movePages(from start: Int, by count: Int, in document: Document) {
        guard document.unwrappedPages.contains(where: { $0.pageNumber >= start }) else { return }
        // A new number writes the page's whole row, with the text this object has.
        document.refetchWithPages()
        let moving = document.unwrappedPages.filter { $0.pageNumber >= start }
        for page in moving { page.pageNumber += count }
        countingTextCache(of: document) { TextExportCacheService.shiftEntries(from: start, by: count, in: document) }
    }

    private static let insertionBatchSize = 16
    /// A batch is written in one save, on the main actor: 16 uncompressed TIFFs can be 640 MB. (Not where pages move, which takes longer than the writing.)
    private static let insertionBatchBytes = 50_000_000
    private static let movingBatchSize = 128

    /// Reads the session's pages in order: layout for each, and its text as soon as the engine is known. While the user hasn't answered "which model?", layout runs ahead and the pages wait for their text.
    private func read(_ session: ReadingSession) async throws {
        defer {
            session.ahead.forEach { $0.work.cancel() }
            session.ahead = []
        }
        session.activity.phase = .reading
        // A resumed import has pages that were read before.
        if session.activity.isNewProject, session.document.unwrappedPages.contains(where: { $0.recognitionState != .pending }) { showPageNumbers(session) }
        var awaitingText: [Page] = []

        // Asked with Option held, the question also says whether this import separates two-page scans — and separating is part of reading a layout. So here the layouts wait for the answer as well; the pages are in the project by now.
        if session.engine.decidesSmartSeparate {
            let answer = await session.engine.value()
            // The wait doesn't end when the job is cancelled (the project was deleted while the question was up).
            try Task.checkCancellation()
            guard session.document.existsInStore else { throw CancellationError() }
            session.smartSeparate = answer.smartSeparateEnabled
            if let uuid = session.document.uuid, !AppModelContainer.isHostingTestsOrCanvas {
                ImportJournal.updateSmartSeparate(answer.smartSeparateEnabled, for: uuid)
            }
        }

        var index = 0
        while index < session.pages.count {
            try Task.checkCancellation()
            try await waitWhileStoreIsOffLimits()
            guard session.document.existsInStore else { throw CancellationError() }
            let page = session.pages[index]
            index += 1

            let produced = try await readLayout(of: page, followedBy: session.pages[index...], session: session)
            // A separated scan's second page is read right after its first.
            if produced.count > 1 {
                session.pages.insert(contentsOf: produced.dropFirst(), at: index)
                index += produced.count - 1
            }
            awaitingText.append(contentsOf: produced)

            if session.engine.resolved != nil {
                try await readText(of: &awaitingText, session: session)
            }
        }

        _ = await session.engine.value()
        // The wait for an answer doesn't end when the job is cancelled; what comes after it must not start.
        try Task.checkCancellation()
        try await readText(of: &awaitingText, session: session)
        // From here on it is about all of the pages.
        session.numberSearch?.cancel()
        let numbers = await detectPageNumbers(session)
        try Task.checkCancellation()
        // `finish` writes next.
        try await waitWhileStoreIsOffLimits()
        guard session.document.existsInStore else { throw CancellationError() }
        if let numbers {
            applyPageNumbers(numbers, session: session)
            // `finish` looks the pages up again, and one with a change that isn't saved is asked about by itself: with a new number on nearly every page of a long book, half a second in which nothing else happened. A save that fails here is made up for by the one there.
            try? save(AppModelContainer.shared.mainContext)
        }
    }

    // MARK: Looking ahead

    /// How many pages are looked at while another is being read. Vision isn't busy with one page: three at once take 118 ms a page instead of 205, for the same amount of work (12 megapixels, M5 Pro), and a fourth gains nothing. Each has its picture in memory, 150 to 250 MB for a page from a phone's camera. So on iPhone and iPad it is one, and none with less than 8 GB.
    private static let pagesAhead: Int = {
        #if os(macOS)
        2
        #else
        // What a device with 8 GB says it has is a little less.
        ProcessInfo.processInfo.physicalMemory > 7_000_000_000 ? 1 : 0
        #endif
    }()

    /// Which of the pages that come next may be looked at while `page` is being read.
    ///
    /// - Not while a language model reads the pages: it takes thirty times as long as this, and wants the memory.
    /// - None beside a page the app has ended on before, nor such a page itself (`ImportJournal`).
    /// - None that has its layout already (a resumed import), and none that isn't waiting to be read any more.
    /// - None that is being looked at already.
    private func pagesToReadAhead(of page: Page, among next: ArraySlice<Page>, session: ReadingSession) -> [NextPage] {
        guard Self.pagesAhead > 0, session.engine.resolved?.usesTransformer != true, page.uuid.map(session.suspects.contains) != true else { return [] }
        return next.prefix(Self.pagesAhead).compactMap { next in
            let id = next.persistentModelID
            guard !session.ahead.contains(where: { $0.of.id == id }), isWaiting(next, session: session),
                  next.visionLayoutData == nil, next.uuid.map(session.suspects.contains) != true else { return nil }
            // Read now, with the page just looked up. It can be gone a moment later (ModelLiveness.swift).
            return NextPage(
                page: next, id: id, uuid: next.uuid, fileName: next.originalFileName ?? next.title, splitPosition: next.splitPosition, rotation: next.rotation,
                smartSeparate: session.smartSeparate && PageSeparationService.canSeparate(next)
            )
        }
    }

    /// Begins stage 1 for `pages`, whose turn hasn't come: reads the picture and has Vision look at it. Nothing is written to them, and what comes of it is only used if the page is still what it was (`takeAhead`).
    private func readAhead(_ pages: [NextPage], session: ReadingSession) {
        for next in pages {
            session.ahead.append(LayoutAhead(of: next, work: Task {
                guard let source = await next.page.loadImageSource(), !Task.isCancelled,
                      let pass = try? await Self.lookAt(source, fileName: next.fileName, splitPosition: next.splitPosition, rotation: next.rotation, smartSeparate: next.smartSeparate) else { return nil }
                return (source, pass)
            }))
        }
    }

    /// Stage 1 for the picture of one page. A half that hasn't been read is only its part of the scan, the way up it is displayed; it was separated in a finished project, where a scan that lies on its side has long been turned.
    private static func lookAt(_ source: PageImageSource, fileName: String, splitPosition: Int, rotation: Int, smartSeparate: Bool) async throws -> OCRService.LayoutPass {
        guard splitPosition != 0 else { return try await OCRService.readLayout(of: source.data, fileName: fileName, smartSeparate: smartSeparate) }
        return try await OCRService.readLayout(ofHalf: source, rotation: rotation, fileName: fileName)
    }

    /// What was found out about `page` ahead of its turn, if it still holds. Waits for it when it isn't done.
    private func takeAhead(_ page: Page, smartSeparate: Bool, session: ReadingSession) async -> (source: PageImageSource, pass: OCRService.LayoutPass)? {
        guard let index = session.ahead.firstIndex(where: { $0.of.id == page.persistentModelID }) else { return nil }
        let ahead = session.ahead.remove(at: index)
        // A half is read the way up it is displayed (`lookAt`).
        guard ahead.of.splitPosition == page.splitPosition, ahead.of.smartSeparate == smartSeparate, page.splitPosition == 0 || ahead.of.rotation == page.rotation else {
            ahead.work.cancel()
            return nil
        }
        return await ahead.work.value
    }

    /// The numbers printed on the project's pages, once the last one has been read: they are found by how they go on from page to page (`PageNumberDetector`). Read from the store, where every page has been saved by now. `nil` when the project doesn't go by them.
    private func detectPageNumbers(_ session: ReadingSession) async -> PageNumberDetector.Found? {
        guard session.document.existsInStore, wantsPageNumbers(session) else { return nil }
        return await PageNumberDetector.find(in: session.document)
    }

    /// Whether the project goes by the numbers on its pages, or will when it is imported.
    private func wantsPageNumbers(_ session: ReadingSession) -> Bool {
        let document = session.document
        return document.usesDetectedPageNumbers || (session.activity.isNewProject && PageNumberDetector.mayNumberNewProject(document))
    }

    /// Shows the page numbers that can be seen by now (`ImportActivity.seenPageNumbers`). Called for every page that has been read.
    ///
    /// All pages are looked at each time, because they explain each other. So one search at a time, off the main actor, and after each a rest of five times as long as it took: in a small project the numbers appear page by page, and in one of thousands of pages the search doesn't hold up the reading.
    private func showPageNumbers(_ session: ReadingSession) {
        guard session.activity.seenPageNumbers != nil else { return }
        session.hasUnseenPages = true
        guard session.numberSearch == nil else { return }
        session.numberSearch = Task(priority: .utility) {
            defer { session.numberSearch = nil }
            while session.hasUnseenPages, !Task.isCancelled {
                session.hasUnseenPages = false
                let document = session.document
                guard document.existsInStore, let container = document.modelContext?.container else { return }
                guard self.wantsPageNumbers(session) else {
                    session.activity.seenPageNumbers = nil
                    return
                }
                let added = document.usesDetectedPageNumbers ? Set(session.pages.compactMap { $0.isLive ? $0.uuid : nil }) : nil
                let start = ContinuousClock.now
                let numbers = await PageNumberDetector.preview(ofProject: document.persistentModelID, in: container, added: added)
                guard !Task.isCancelled else { return }
                if let numbers, numbers != session.activity.seenPageNumbers { session.activity.seenPageNumbers = numbers }
                try? await Task.sleep(for: (ContinuousClock.now - start) * 5)
            }
        }
    }

    /// Notes which page is being read, for the views.
    private func noteCurrent(_ page: Page, session: ReadingSession) {
        session.activity.currentPageID = page.persistentModelID
        if let index = session.pages.firstIndex(where: { $0 === page }) { session.activity.currentPlace = index + 1 }
    }

    /// Asked once more whether they are wanted: the project may be open, and have been given page ranges meanwhile.
    private func applyPageNumbers(_ found: PageNumberDetector.Found, session: ReadingSession) {
        let document = session.document
        if document.usesDetectedPageNumbers {
            PageNumberDetector.apply(found.labels, to: document, added: Set(session.pages.compactMap { $0.isLive ? $0.uuid : nil }))
        } else if found.isConvincing, PageNumberDetector.mayNumberNewProject(document) {
            PageNumberDetector.apply(found.labels, to: document)
        }
    }

    /// Whether `page` is still there and still waiting to be read. Asked of the store as well, and for the project too: an import goes on for hours, and a page or project that another device has deleted meanwhile looks alive here until something of it is read (ModelLiveness.swift). `cancelImport(of:)` only stops an import whose project is deleted on this device.
    ///
    /// The page is looked up again too: read and corrected on another device meanwhile, it would go on saying here that it is waiting, and get the import's text over the corrections. Only a page without unsaved changes learns of that, which is why `apply` saves a layout that has to wait for its text.
    private func isWaiting(_ page: Page, session: ReadingSession) -> Bool {
        guard page.existsInStore, session.document.existsInStore else { return false }
        page.refetch()
        return page.recognitionState == .pending
    }

    /// Stage 1 for one page. Returns the pages it stands for now: the page itself, or — when Smart Separate split the scan — the page and its new facing page.
    /// - Parameter next: the pages after it, of which some are looked at meanwhile (`readAhead`).
    private func readLayout(of page: Page, followedBy next: ArraySlice<Page> = [], session: ReadingSession) async throws -> [Page] {
        // Read by hand in the meantime (a resumed import can wait a long time for its turn), or gone: nothing to do, and one page fewer to go. The same after every wait below.
        guard isWaiting(page, session: session) else {
            markDone(page, session: session)
            return []
        }
        noteCurrent(page, session: session)

        // Resumed imports: the layout was stored before the interruption.
        if page.visionLayoutData != nil, page.visionTranscript != nil { return [page] }

        let (splitPosition, rotation) = (page.splitPosition, page.rotation)
        let smartSeparate = session.smartSeparate && PageSeparationService.canSeparate(page)
        // Named in the journal before any of them is decoded: this page, and those beside it.
        let beside = pagesToReadAhead(of: page, among: next, session: session)
        noteReading(page, ahead: beside, session: session)
        // (An answer that is already on its way for this page stays the first to be waited for.)
        readAhead(beside, session: session)
        let found = await takeAhead(page, smartSeparate: smartSeparate, session: session)
        let source = if let found { found.source } else { await page.loadImageSource() }
        guard isWaiting(page, session: session) else {
            markDone(page, session: session)
            return []
        }
        guard let source else {
            fail(page, error: PageSeparationError.imageUnavailable, session: session)
            return []
        }
        let departures = presence.departures()
        do {
            var pass = if let found { found.pass } else {
                try await Self.lookAt(source, fileName: page.originalFileName ?? page.title, splitPosition: splitPosition, rotation: rotation, smartSeparate: smartSeparate)
            }
            try await waitWhileStoreIsOffLimits()
            // Still the page that was sent off: alive, unread, and showing the same part of its scan (a page separated or rejoined meanwhile is a different picture from the one this layout describes).
            guard isWaiting(page, session: session), page.splitPosition == splitPosition else {
                markDone(page, session: session)
                return []
            }
            noteReading(nil, session: session)
            // A half that was turned meanwhile was looked at the wrong way up.
            if splitPosition != 0, page.rotation != rotation { return try await readLayout(of: page, session: session) }
            // Two pages: the scan is written again under a record of its own, and a page is inserted. When the store won't take that, nothing is wrong with the scan: it stays one page, and is read like any other.
            if pass.regions.count == 2, let unseparated = pass.unseparated {
                do {
                    try makeSureItCanBeSaved(session.document, source.data.count, source.data.count, AppModelContainer.shared.mainContext)
                } catch {
                    pass = OCRService.LayoutPass(regions: [unseparated])
                    session.unseparatedScans += 1
                }
            }
            return apply(pass, to: page, scanData: source.data, session: session)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try await waitWhileStoreIsOffLimits()
            // As with the model's reading (`modelText`). Not for a picture that can't be decoded, which is no different in front.
            if !(error is OCRError), wasAway(since: departures, session: session) {
                noteReading(nil, session: session)
                try await presence.waitForReturn()
                return try await readLayout(of: page, session: session)
            }
            fail(page, error: error, session: session)
            return []
        }
    }

    /// Stores what stage 1 found. Two regions make two pages that share one `SharedScan`: the page keeps its identity as the first, and the second is inserted right after it.
    /// - Parameter scanData: the page's stored image, which the shared scan takes over. Handed in, because reading it on the page object would leave it in memory until the import ends (see PageImageLoading.swift).
    private func apply(_ pass: OCRService.LayoutPass, to page: Page, scanData: Data, session: ReadingSession) -> [Page] {
        guard pass.regions.count == 2 else {
            Self.count(Int64(pass.regions.first?.layoutData?.count ?? 0) - Int64(page.visionLayoutData?.count ?? 0), in: session.document)
            page.visionLayoutData = pass.regions.first?.layoutData
            page.visionTranscript = pass.regions.first?.transcript ?? ""
            // Its text comes later when a model reads it, or while the user is still being asked which. Until the layout is in the store, what another device does to the page can't be seen (`isWaiting`). A save that fails is made up for by the next.
            if session.engine.resolved?.usesTransformer ?? true { try? save(AppModelContainer.shared.mainContext) }
            return [page]
        }

        let document = session.document
        let context = AppModelContainer.shared.mainContext
        // The pages after this one move up a number, which writes their rows, and the text cache is read.
        document.refetchWithPages()
        let fileName = page.originalFileName ?? page.title

        // The scan's bytes move to a record both pages share.
        let scan = SharedScan(imageData: ImportScratch.spilled(scanData), originalFileName: page.originalFileName, document: document)
        context.insert(scan)
        document.sharedScans?.append(scan)
        page.imageData = nil

        // Make room right after the page.
        let firstNumber = page.pageNumber
        for other in document.unwrappedPages where other.pageNumber > firstNumber {
            other.pageNumber += 1
        }
        Self.countingTextCache(of: document) { TextExportCacheService.shiftEntries(from: firstNumber + 1, by: 1, in: document) }

        let second = Page(pending: firstNumber + 1, imageData: nil, originalFileName: nil)
        second.document = document
        document.pages?.append(second)
        Self.updatePageCount(of: document, adding: 1, isArriving: session.isArriving)

        // The page may have been turned, or had illustrations captured from it, while it waited. The regions are parts of the upright scan, and what is captured is measured on the scan as it is shown.
        PageSeparationService.divide(page, with: second, displayRegions: pass.regions.map { region in
            NormalizedGeometry.rotated(region.crop?.cgRect ?? NormalizedGeometry.unit, clockwise: page.rotation)
        })

        var bytesAdded = -Int64(page.thumbnailData?.count ?? 0)
        for (target, region) in zip([page, second], pass.regions) {
            target.sharedScan = scan
            target.imageCrop = region.crop?.cgRect
            target.splitPosition = region.splitPosition
            target.thumbnailData = region.thumbnailData ?? target.thumbnailData
            target.originalFileName = OCRService.separatedFileName(fileName, position: region.splitPosition)
            target.visionLayoutData = region.layoutData
            target.visionTranscript = region.transcript
            bytesAdded += Int64(target.thumbnailData?.count ?? 0) + Int64(region.layoutData?.count ?? 0)
        }
        Self.count(bytesAdded, in: document)

        // A save that fails here is no reason to leave the two unread: they are in the project, and a later save takes them along (see the file comment).
        do { try save(context) } catch { session.hasUnsavedPage = true }
        session.activity.totalCount += 1
        session.activity.queuedPageIDs.insert(second.persistentModelID)
        session.activity.structureVersion += 1
        return [page, second]
    }

    /// Stage 2 for every page that has its layout, in order. Sets the session's engine up the first time through.
    private func readText(of pages: inout [Page], session: ReadingSession) async throws {
        guard !pages.isEmpty else { return }
        if session.configuration == nil {
            let chosen = await session.engine.value()
            // The project may have been deleted while the question was up (that cancels the job, but not the wait): a deleted model must not be read.
            try Task.checkCancellation()
            guard session.document.existsInStore else { throw CancellationError() }
            let configuration = try await respondingEngine(startingWith: chosen, session: session)
            session.configuration = configuration
            // One circuit breaker for the whole import (see `GuardedTranscriber`).
            session.transcriber = makeTranscriber(configuration)
            session.activity.engineName = configuration.engineDisplayName
            if let uuid = session.document.uuid, !AppModelContainer.isHostingTestsOrCanvas {
                ImportJournal.updateEngine(configuration, for: uuid)
            }
        }
        guard let configuration = session.configuration else { return }

        while !pages.isEmpty {
            try Task.checkCancellation()
            try await waitWhileStoreIsOffLimits()
            guard session.document.existsInStore else { throw CancellationError() }
            let page = pages.removeFirst()
            try await readText(of: page, configuration: configuration, session: session)
        }
    }

    /// The engine the import reads with: `configuration`, unless it is a model server that doesn't answer at all — not running, or not at that address — in which case the person is asked for another model before a single page is sent to it (the model sheet), with the unresponsive model offered again — last in the list, "(try again)" — for someone who just went to start the server. Trying again checks again, and asks again if there is still nothing there.
    ///
    /// Asked whether or not "Always ask which model to use" is on: the model *was* chosen, and doesn't work. Only an absent server asks — one that is there but slow or failing is handled page by page as before (the deadline, the circuit breaker, Vision's text). The answer replaces the choice for every project of the same action (`EngineChoice.replace`).
    ///
    /// Where nobody is there to answer (`EngineChoice.isAttended`), nothing is asked: the pages are sent to the model all the same, and get Apple Vision's text when it doesn't take them.
    private func respondingEngine(startingWith configuration: OCREngineConfiguration, session: ReadingSession) async throws -> OCREngineConfiguration {
        var configuration = configuration
        guard session.engine.isAttended else { return configuration }
        while configuration.kind == .modelServer, await !isResponding(configuration) {
            try Task.checkCancellation()
            ModelTranscriber.logger.info("Model server at \(ModelServerCredentialStore.displayAddress(of: configuration.serverBaseURL), privacy: .public) isn't responding; asking for another model")
            configuration = try await askForReplacement(of: configuration)
            // The project may have been deleted while the question was up.
            try Task.checkCancellation()
            guard session.document.existsInStore else { throw CancellationError() }
            session.engine.replace(with: configuration)
        }
        return configuration
    }

    private func readText(of page: Page, configuration: OCREngineConfiguration, session: ReadingSession) async throws {
        guard isWaiting(page, session: session) else {
            markDone(page, session: session)
            return
        }
        noteCurrent(page, session: session)

        let recognized: RecognizedPage
        if configuration.skipsText {
            // "Don’t Recognize Text": the page gets none. What Apple Vision read in stage 1 stays on it — the layout and the transcript — so the page has what any imported page has, and Restore Apple Vision Text can still put the transcript in.
            recognized = RecognizedPage(
                text: "",
                richTextData: nil,
                visionLayoutData: page.visionLayoutData,
                visionTranscript: page.visionTranscript ?? "",
                ocrEngine: OCREngineKind.noTextProvenance
            )
        } else if session.transcriber == nil || !configuration.usesTransformer {
            // Apple Vision is the engine: its transcript is already on the page.
            recognized = .vision(transcript: page.visionTranscript ?? "", layoutData: page.visionLayoutData)
        } else {
            noteReading(page, session: session)
            let source = await page.loadImageSource()
            guard isWaiting(page, session: session) else {
                markDone(page, session: session)
                return
            }
            guard let source else {
                fail(page, error: PageSeparationError.imageUnavailable, session: session)
                return
            }
            do {
                guard let answer = try await modelText(of: page, source: source, configuration: configuration, session: session) else {
                    markDone(page, session: session)
                    return
                }
                recognized = answer
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await waitWhileStoreIsOffLimits()
                fail(page, error: error, session: session)
                return
            }
        }

        commit(recognized, to: page, session: session)
        if session.optimize { await optimizeImage(of: page, session: session) }
    }

    /// The model's reading of one page; read again when it failed while the app wasn't in front (ImportBackgroundTime.swift). `nil` when the page is no longer waiting to be read: deleted, or read by hand while the model was at it, and perhaps corrected since. That text stays.
    private func modelText(of page: Page, source: PageImageSource, configuration: OCREngineConfiguration, session: ReadingSession) async throws -> RecognizedPage? {
        while let transcriber = session.transcriber {
            let departures = presence.departures()
            let answer = try await OCRService.primaryText(
                for: source,
                layoutData: page.visionLayoutData,
                fileName: page.originalFileName ?? page.title,
                configuration: configuration,
                transcriber: transcriber
            )
            try await waitWhileStoreIsOffLimits()
            guard isWaiting(page, session: session) else { return nil }
            guard let problem = answer.fallback, problem.isAboutTheModel, wasAway(since: departures, session: session) else { return answer }

            noteReading(nil, session: session)
            try await presence.waitForReturn()
            guard isWaiting(page, session: session) else { return nil }
            noteReading(page, session: session)
            // A new one, because the failures count toward giving up on the model.
            session.transcriber = makeTranscriber(configuration) ?? transcriber
        }
        return nil
    }

    /// Whether the app has been out of front since then, so that a failure says little. An import nobody is waiting for in front of the app (a shortcut) takes what it gets: it may be over before anyone opens the app.
    private func wasAway(since departures: Int, session: ReadingSession) -> Bool {
        session.engine.isAttended && (!presence.isInFront() || presence.departures() != departures)
    }

    /// "Optimize images on import", after the page has been read and saved: the stored copy is re-encoded when that makes it smaller. A scan shared by two separated pages is done once, when the second has been read: done after the first, the second would be read from the re-encoded copy.
    private func optimizeImage(of page: Page, session: ReadingSession) async {
        guard page.isLive else { return }
        let saved: Int64
        if let scan = page.sharedScan {
            guard page.splitPosition == 2 else { return }
            saved = await scan.optimizeStoredImage()
        } else {
            saved = await page.optimizeStoredImage()
        }
        guard session.document.isLive else { return }
        Self.count(-saved, in: session.document)
    }

    /// Writes a page's text and marks it read.
    private func commit(_ recognized: RecognizedPage, to page: Page, session: ReadingSession) {
        // A model that returns nothing for a page Apple Vision found nothing on either agrees with it: the page is blank.
        if let problem = recognized.fallback, problem != .emptyAnswer || !recognized.text.allSatisfy(\.isWhitespace) {
            session.fallbacks.append(problem)
        }
        func textBytes() -> Int64 { Int64(page.richTextData?.count ?? 0) + Int64(page.visionLayoutData?.count ?? 0) }
        let bytesBefore = textBytes()
        let text = PageRecognitionService.apply(recognized, to: page, keeping: page.unwrappedCaptures)
        Self.count(textBytes() - bytesBefore, in: session.document)
        page.recognitionState = text.length == 0 ? .empty : .recognized
        // "Edited since import" compares the two dates (`Page.hasBeenEditedOrReviewed`); the page was only now imported.
        page.markTextAsRead()

        session.known[page.persistentModelID] = PageCacheEntry(
            pageNumber: page.pageNumber,
            fileName: page.originalFileName,
            attributedText: text,
            encoded: page.richTextData,
            pageLastModified: page.lastModified
        )
        markDone(page, session: session)
    }

    /// A page that couldn't be read stays in the project, without text: the image is there, and the user can add text or have it read again. One bad page doesn't cost the rest of the import.
    private func fail(_ page: Page, error: any Error, session: ReadingSession) {
        // A read that was stopped because its project was deleted can end in an error of its own; there is no page left to mark. (A page that was deleted by itself is one fewer to go, and so is one that was read by hand meanwhile: it has its text.)
        guard isWaiting(page, session: session) else { return markDone(page, session: session) }
        page.recognitionState = .empty
        page.ocrEngine = RecognitionProblem(error).failureProvenance
        session.failures += 1
        if session.firstFailure == nil { session.firstFailure = error.localizedDescription }
        markDone(page, session: session)
    }

    /// One page fewer to go, whatever became of it.
    private func markDone(_ page: Page, session: ReadingSession) {
        let document = session.document
        guard document.existsInStore else { return }
        let activity = session.activity
        if page.isLive, let uuid = page.uuid { activity.readPageIDs.insert(uuid) }
        activity.queuedPageIDs.remove(page.persistentModelID)
        activity.completedCount += 1
        progress = activity.fraction
        Self.announceHalfway(of: session)
        pageProgressHandler?(progress)
        // Saved page by page: what has been read survives the app quitting. A save that fails is made up for by the next; `finish` tells the user when the last one fails as well.
        guard (try? save(AppModelContainer.shared.mainContext)) != nil, document.isLive else { return }
        if session.hasUnsavedPage {
            session.hasUnsavedPage = false
            activity.queuedPageIDs = Set(session.pages.filter { $0.isLive && $0.recognitionState == .pending }.map(\.persistentModelID))
        }
        if let uuid = document.uuid, !AppModelContainer.isHostingTestsOrCanvas {
            ImportJournal.markPageDone(page.isLive ? page.uuid : nil, for: uuid)
        }
        showPageNumbers(session)
    }

    /// Wraps a job up: the export cache is brought in line with the pages in one write, and the journal entry goes. When that can't be saved the entry stays, and this throws `ImportError.notSaved`.
    private func finish(_ session: ReadingSession) throws {
        let document = session.document
        guard document.existsInStore else { return }
        // The text of every page that isn't in `known` is read below, and of one that another device has deleted it can't be.
        document.refetchWithPages()

        Self.countingTextCache(of: document) { TextExportCacheService.reconcile(document, known: session.known) }
        Self.updatePageCount(of: document, isArriving: session.isArriving)
        document.lastModified = session.lastModified ?? Date()
        do {
            try save(AppModelContainer.shared.mainContext)
        } catch {
            throw ImportError.notSaved(project: document.name, reason: error.localizedDescription)
        }

        closeJournalEntry(of: session)
        if session.failures > 0 {
            notices.append(ImportNotice(
                title: String(localized: "Some Pages Couldn’t Be Processed"),
                message: String(localized: "\(session.failures) pages of “\(document.name)” were added without text because MultiScan could not process them.", comment: "Alert message; placeholders are a number of pages and a project name")
            ))
        }
        if let notice = Self.fallbackNotice(for: session.fallbacks, projectName: document.name) { notices.append(notice) }
        if session.unseparatedScans > 0 {
            notices.append(Self.unseparatedNotice(scans: session.unseparatedScans, projectName: document.name))
        }
        Self.announceEnd(of: session)
    }

    // MARK: File scanning (off the main actor)

    /// One input file found by a scan: an image's bytes, or a PDF still to be rendered.
    private nonisolated enum ScannedItem: Sendable {
        case image(data: Data, fileName: String)
        case pdf(URL, pageCount: Int)

        var pageCount: Int {
            switch self {
            case .image: 1
            case .pdf(_, let pageCount): pageCount
            }
        }
    }

    /// Where a file is among the picked items: which of them it is or is in, and its path from there. When several items were picked, the item's own name comes first in the path.
    ///
    /// The order of the pages goes by it, one folder after another and by name within each. By filename alone, "Chapter 1" and "Chapter 2", each with a 001.jpg and a 002.jpg, were shuffled into one another.
    private nonisolated struct FilePlace: Sendable, Comparable {
        let pickedItem: Int
        let path: [String]

        /// The folders the file is in, from the outside in. Not the one folder that was picked: that names the project.
        private var folders: ArraySlice<String> { path.dropLast() }

        /// The title of the chapter that begins with this file, `previous` being the file in front of it, or `nil` when it begins none. See the file comment.
        func chapterTitle(after previous: FilePlace?) -> String? {
            guard !folders.isEmpty else {
                guard let previous, !previous.folders.isEmpty, let fileName = path.last else { return nil }
                return (fileName as NSString).deletingPathExtension
            }
            // Two picked folders can have the same name.
            if let previous, previous.folders == folders, previous.pickedItem == pickedItem { return nil }
            return folders.joined(separator: " — ")
        }

        static func < (a: FilePlace, b: FilePlace) -> Bool {
            for (depth, (name, other)) in zip(a.path, b.path).enumerated() {
                // The last part of a path is the file; those before it are folders.
                switch FileNameOrder.compare(name, other, areFolders: (depth < a.path.count - 1, depth < b.path.count - 1)) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame:
                    // Two picked folders of the same name, from different places: one after the other, as picked.
                    if depth == 0, a.pickedItem != b.pickedItem { return a.pickedItem < b.pickedItem }
                    if name != other { return name < other }
                }
            }
            return a.path.count < b.path.count
        }
    }

    /// What a scan of the picked URLs found: the files in order (`FilePlace`), those that couldn't be read, and a name hint.
    private nonisolated struct ScannedInput: Sendable {
        /// A file, with what it holds: itself, or each page of a TIFF that has several.
        var files: [(place: FilePlace, items: [ScannedItem])] = []
        var failures: [ImportFailure] = []
        var suggestedName: String?

        var estimatedPageCount: Int {
            files.flatMap(\.items).reduce(0) { $0 + $1.pageCount }
        }
    }

    /// Walks files and folders, reading images and noting PDFs. Everything is sorted into one list, so a PDF sits among the images where its name puts it; a single picked folder names the project.
    ///
    /// An image, PDF or folder that is there and can't be read is a failure, like a picked item that isn't there any more. Files of other types in a folder are passed over (`ImportPlan.unsupported`).
    @concurrent
    private nonisolated static func scan(_ urls: [URL]) async -> ScannedInput {
        var result = ScannedInput()
        let fileManager = FileManager.default

        for (pickedItem, url) in urls.enumerated() {
            // Stopped (`prepare` looks too): each file that is still in iCloud would be downloaded first, with the next import waiting.
            if Task.isCancelled { break }
            let root = urls.count > 1 ? [url.lastPathComponent] : []
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                result.failures.append(.unreadable(url.lastPathComponent))
                continue
            }

            if isDirectory.boolValue {
                var unlistedFolders: [String] = []
                let enumerator = fileManager.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.contentTypeKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) { folder, _ in
                    unlistedFolders.append(folder.lastPathComponent)
                    return true
                }
                if enumerator == nil { unlistedFolders.append(url.lastPathComponent) }
                while !Task.isCancelled, let enumerator, let fileURL = enumerator.nextObject() as? URL {
                    let path = fileURL.pathComponents.suffix(enumerator.level)
                    collect(fileURL, at: FilePlace(pickedItem: pickedItem, path: root + path), into: &result)
                }
                result.failures.append(contentsOf: unlistedFolders.map { .unreadable($0) })
            } else {
                collect(url, at: FilePlace(pickedItem: pickedItem, path: [url.lastPathComponent]), into: &result)
            }
        }

        result.files.sort { $0.place < $1.place }

        if urls.count == 1, let only = urls.first {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: only.path, isDirectory: &isDirectory), isDirectory.boolValue {
                result.suggestedName = only.lastPathComponent
            }
        }
        return result
    }

    private nonisolated static func collect(_ url: URL, at place: FilePlace, into result: inout ScannedInput) {
        // By the extension when the file won't say what it is: a scan that can't be reached is still a scan.
        let contentType = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension)
        guard let contentType else { return }

        if contentType.conforms(to: .pdf) {
            result.files.append((place, [.pdf(url, pageCount: PDFImportService.pageCount(for: url))]))
            return
        }

        guard contentType.conforms(to: .image) else { return }
        // Mapped, not read: an import holds every scan until its last page is in the project (see ImportScratch.swift).
        guard let data = try? ImportScratch.contents(of: url) else {
            result.failures.append(.unreadable(url.lastPathComponent))
            return
        }
        let pages = splitPages(ofImage: data, fileName: url.lastPathComponent)
        result.files.append((place, pages.images.map { .image(data: $0.data, fileName: $0.fileName) }))
        if let failure = pages.failure { result.failures.append(failure) }
    }

    // MARK: Photos

    /// Loads one picked photo, preferring the file representation (which carries the original filename).
    private static func loadPhoto(_ item: PhotosPickerItem, index: Int) async -> LoadedPhoto? {
        do {
            if let file = try await item.loadTransferable(type: LoadedPhoto.self) {
                return file
            }
        } catch {
            print("Failed to load file representation: \(error)")
        }

        // Fallback: raw data without a filename
        if let data = try? await item.loadTransferable(type: Data.self) {
            return LoadedPhoto(
                data: ImportScratch.spilled(data),
                fileName: String(localized: "Photo \(index + 1)", comment: "Fallback filename for imported photo"),
                captureDate: PlatformImage.captureDate(of: data)
            )
        }
        return nil
    }
}

/// A picked photo: its bytes, its original filename, and when it was taken (from its own metadata — the picker grants no library access, so the asset's date isn't available).
private nonisolated struct LoadedPhoto: Transferable {
    let data: Data
    let fileName: String
    let captureDate: Date?

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let fileName = received.file.lastPathComponent
            // The received file goes away when this closure returns; a mapping of it stays good (see ImportScratch.swift).
            let data = try ImportScratch.contents(of: received.file)
            return LoadedPhoto(data: data, fileName: fileName, captureDate: PlatformImage.captureDate(of: data))
        }
    }
}

extension View {
    /// The system Photos picker as every "add photos" entry point presents it — Home, the review view, the iPhone page grid. The private picker: the person grants access to the photos they choose and nothing else, so no library permission is asked.
    /// `.current` encoding hands over each photo as stored (HEIC stays HEIC) instead of a compatibility transcode — recognition reads the pixels exactly as taken. Selection is unordered on purpose: pages are put in the order the photos were taken (`ProjectImportPipeline.photoPageOrder`), so numbered badges would promise an order that isn't the one used.
    func photoPagesPicker(isPresented: Binding<Bool>, selection: Binding<[PhotosPickerItem]>) -> some View {
        photosPicker(
            isPresented: isPresented,
            selection: selection,
            maxSelectionCount: nil,
            selectionBehavior: .default,
            matching: .images,
            preferredItemEncoding: .current
        )
    }
}

/// These reach Shortcuts through the "Start New Project" intent, which shows an error's own message only when the error says so with this protocol (see `PDFImportError`).
nonisolated extension ProjectImportPipeline.ImportError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(errorDescription ?? "")" }
}

/// An import throws these as well, when the store is full or can't be written to.
nonisolated extension PageSeparationError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(errorDescription ?? "")" }
}

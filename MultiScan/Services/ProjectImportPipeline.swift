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
//  Per page, two stages (`OCRService`): **layout** (Vision, always — and Smart Separate's decision, which can turn one page into two) and **text** (Vision's transcript, or a transformer model's). They are separate because the engine may not be known yet: with "Always ask which model to use" on, the question (`engineRequest`) is asked once the project is in place and Vision has already started on the layout; the model reads each page when the answer arrives.
//
//  What is going on is published per project as an `ImportActivity` (`activity(for:)`): which page is being read, which are queued, how far along it is, and with which engine. While a project has one, its page structure is the pipeline's to change — `NavigationState` refuses reorders and deletions (`isStructureLocked`).
//
//  ## One job at a time
//  Every job — a new project, pages added to an open one, a resumed import — runs through one serial queue (`schedule`). Recognition reports through the single `progress`, a PDF render is sized to the memory there is, and a job that inserts pages numbers them from where the project stands *when it starts*.
//
//  ## Home's import queue
//  What Home is handed (file picker, drop, Photos picker) goes through `importProjects(from:)` / `importProject(fromPhotos:)`, which decide how many projects the input makes (`ImportPlan`: every PDF picked or dropped directly is its own project; images and folders go into one project together). Each project waiting for its turn is a `PendingProject` (Home shows a placeholder card), and anything the user should hear about — a file type MultiScan can't read, a PDF that wouldn't open, pages that couldn't be read — is an `ImportNotice`. A notice never holds the queue up: it is posted and the rest of the import carries on.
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

    /// Images ready for OCR plus naming hints gathered while scanning the input.
    nonisolated struct PreparedImport: Sendable {
        let images: [(data: Data, fileName: String)]
        let suggestedName: String?
        /// Files that were left out because they couldn't be read. Only filled when `prepare` was asked to tolerate failures; otherwise the first failure is thrown.
        var failures: [ImportFailure] = []
    }

    /// A file that couldn't be imported, and why (the reason is already localized).
    nonisolated struct ImportFailure: Sendable, Equatable {
        let fileName: String
        let message: String
    }

    /// How a set of picked or dropped items becomes projects on Home. Pure data, built off the main actor by `plan(for:)`.
    nonisolated struct ImportPlan: Sendable, Equatable {
        /// Images and folders: one project together (a folder stays whole, PDFs inside it included). Empty when there are none.
        var combined: [URL] = []
        /// PDFs picked or dropped directly: one project each, in filename order.
        var pdfs: [URL] = []
        /// Names of the picked or dropped files MultiScan can't import. Files *inside* a folder are never listed — a folder's stray files are skipped quietly.
        var unsupported: [String] = []
    }

    /// A project Home was asked to create whose `Document` doesn't exist yet: waiting for its turn, or having its files read. Home shows a placeholder card for each.
    nonisolated struct PendingProject: Identifiable, Sendable, Equatable {
        let id: UUID
        /// Known up front for a PDF (its filename); `nil` shows "New Project".
        let name: String?

        init(id: UUID = UUID(), name: String? = nil) {
            self.id = id
            self.name = name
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

        var errorDescription: String? {
            switch self {
            case .noImages:
                return String(localized: "No images or pages were found.")
            case .nothingReadable(let reason):
                return reason
            }
        }
    }

    /// The question "which model should read these pages?", waiting for an answer. The views that can be in front (`engineChoiceAlert`) show it as an alert and report back through `answerEngineRequest`.
    struct EngineRequest: Identifiable, Equatable {
        let id = UUID()
        /// Apple Vision first.
        let options: [OCREngineOption]
    }

    /// What is being imported right now, by project. A project has an entry from the moment its job starts until its last page is read.
    private(set) var activities: [PersistentIdentifier: ImportActivity] = [:]

    /// Progress of the job that is running, 0…1 (pages read / pages to read).
    private(set) var progress: Double = 0

    /// Per-page progress callback for the active `createProject` call (App Intents `Progress`).
    private var pageProgressHandler: ((Double) -> Void)?

    /// Projects Home asked for that don't have a `Document` yet, in the order they will be created.
    private(set) var pendingProjects: [PendingProject] = []

    /// Notices the user hasn't dismissed yet, oldest first. Home shows the first and calls `acknowledge(_:)` when its alert is dismissed.
    private(set) var notices: [ImportNotice] = []

    /// Set while MultiScan is waiting to be told which model to use.
    private(set) var engineRequest: EngineRequest?
    private var engineContinuation: CheckedContinuation<OCREngineConfiguration, Never>?
    private var engineRequestTail: Task<OCREngineConfiguration, Never>?

    /// The end of the job queue. Jobs run one after another — see the file comment.
    private var jobTail: Task<Void, Never>?

    /// How to stop each job that is importing into a project right now (see `cancelImport(of:)`).
    private var runningImports: [PersistentIdentifier: [UUID: () -> Void]] = [:]

    private init() {}

    // MARK: Activity

    /// The import under way in `document`, if any.
    func activity(for document: Document) -> ImportActivity? {
        activities[document.persistentModelID]
    }

    /// Whether `document` is being imported into right now.
    func isImporting(_ document: Document) -> Bool {
        activities[document.persistentModelID] != nil
    }

    // MARK: Stopping an import

    /// Stops everything importing into `document`: the page being read — a model server stops generating when its request is dropped, a model it was still loading is abandoned — and the pages still waiting.
    ///
    /// **For a project that is about to be deleted: call this, then delete it, in the same main-actor turn.** The jobs unwind afterwards and find the project gone; every place they come back to after waiting checks for that before touching a page. A new project whose import is cancelled and that *isn't* deleted by the caller is discarded by its own job, as a cancelled import always was.
    func cancelImport(of document: Document) {
        let documentID = document.persistentModelID
        guard let jobs = runningImports[documentID] else { return }
        for cancel in jobs.values { cancel() }
        // Nothing to resume at the next launch, and no card left showing progress.
        if let uuid = document.uuid, !AppModelContainer.isRunningTests {
            ImportJournal.remove(uuid)
        }
        activities[documentID] = nil
    }

    /// Runs the part of a job that reads into `document` as a task `cancelImport(of:)` can reach. Throws `CancellationError` when it was stopped, even if the work got to its end first.
    private func cancellable<T: Sendable>(for document: Document, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let documentID = document.persistentModelID
        let task = Task { try await work() }
        let token = UUID()
        runningImports[documentID, default: [:]][token] = { task.cancel() }
        defer {
            runningImports[documentID]?[token] = nil
            if runningImports[documentID]?.isEmpty == true { runningImports[documentID] = nil }
        }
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

    /// The engine for one user action (one drop, one "Add Pages"): what Settings says, or — with "Always ask" on — the user's answer, asked once however many projects the action makes. The question isn't asked until the first job calls `begin()`.
    func makeEngineChoice() -> EngineChoice {
        let settings = OCREngineSettings.shared
        guard settings.shouldAskEachImport, !AppModelContainer.isRunningTests else {
            return EngineChoice(configuration: settings.configuration)
        }
        return EngineChoice { [weak self] in
            await self?.askForEngine() ?? settings.configuration
        }
    }

    /// Finds out what there is to choose from and, when that is more than Apple Vision, asks. One question at a time.
    private func askForEngine() async -> OCREngineConfiguration {
        let previous = engineRequestTail
        let task = Task { () -> OCREngineConfiguration in
            _ = await previous?.value
            let settings = OCREngineSettings.shared
            let options = await settings.engineOptions()
            guard options.count > 1 else { return options.first?.configuration ?? settings.configuration }
            return await withCheckedContinuation { continuation in
                self.engineContinuation = continuation
                self.engineRequest = EngineRequest(options: options)
            }
        }
        engineRequestTail = task
        return await task.value
    }

    /// The user's answer. `nil` (the alert went away without a choice) means Apple Vision, the first option.
    func answerEngineRequest(_ option: OCREngineOption?) {
        guard let request = engineRequest else { return }
        let continuation = engineContinuation
        engineContinuation = nil
        // Cleared whether or not anything is waiting on the answer: a request that stayed set would put the alert back up on the next view that shows.
        engineRequest = nil
        continuation?.resume(returning: option?.configuration ?? request.options.first?.configuration ?? OCREngineSettings.shared.configuration)
    }

    // MARK: Home's import queue

    /// Turns picked or dropped files and folders into projects — see `ImportPlan` for how they are divided. Returns once every project from this call has been created (or has failed and been reported).
    func importProjects(from urls: [URL]) async {
        guard !urls.isEmpty else { return }

        // Held until the last project of this batch is done: a PDF near the end of the queue is read long after the picker closed.
        let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in accessed { url.stopAccessingSecurityScopedResource() } }

        let plan = await Self.plan(for: urls)

        // Say so right away; the files that can be imported don't wait for the alert.
        if let notice = Self.unsupportedFilesNotice(for: plan.unsupported) {
            notices.append(notice)
        }

        // One answer to "which model?" covers every project this selection makes.
        let engine = makeEngineChoice()
        var jobs: [ImportJob] = []
        if !plan.combined.isEmpty {
            jobs.append(ImportJob(pending: PendingProject(), source: .files(plan.combined), engine: engine))
        }
        for pdf in plan.pdfs {
            jobs.append(ImportJob(pending: PendingProject(name: Self.projectName(forPDF: pdf)), source: .pdf(pdf), engine: engine))
        }
        await enqueue(jobs)
    }

    /// One project from Photos picker selections.
    func importProject(fromPhotos items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        await enqueue([ImportJob(pending: PendingProject(), source: .photos(items), engine: makeEngineChoice())])
    }

    /// Reports a failure that happened outside the queue (the file picker itself failing, say).
    func report(_ error: Error) {
        notices.append(Self.failureNotice(fileName: nil, message: error.localizedDescription))
    }

    /// The user dismissed this notice. By identity, so a dismissal reported twice can't take the next notice with it.
    func acknowledge(_ notice: ImportNotice) {
        notices.removeAll { $0.id == notice.id }
    }

    /// What one queued project is made from.
    private struct ImportJob {
        enum Source {
            /// Images and folders, merged into one project.
            case files([URL])
            /// A single PDF, named after its file.
            case pdf(URL)
            case photos([PhotosPickerItem])
        }

        let pending: PendingProject
        let source: Source
        let engine: EngineChoice
    }

    private func enqueue(_ jobs: [ImportJob]) async {
        guard !jobs.isEmpty else { return }
        pendingProjects.append(contentsOf: jobs.map(\.pending))

        // Every job takes its place in the queue now, so a second import started meanwhile lines up behind all of them.
        let tasks = jobs.map { job in schedule { await self.run(job) } }
        for task in tasks {
            _ = try? await task.value
        }
    }

    // MARK: The job queue

    /// Puts `work` at the end of the job queue and returns the task that will run it.
    private func schedule<T: Sendable>(_ work: @escaping @MainActor () async throws -> T) -> Task<T, Error> {
        let previous = jobTail
        let task = Task { () throws -> T in
            await previous?.value
            return try await work()
        }
        jobTail = Task { _ = try? await task.value }
        return task
    }

    /// Runs `work` when its turn comes, passing the caller's cancellation on to it.
    private func runSerially<T: Sendable>(_ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let task = schedule(work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func run(_ job: ImportJob) async {
        defer { removePending(job.pending) }

        var failedFileName: String?
        do {
            let images: [(data: Data, fileName: String)]
            let name: String
            let allowsAutomaticTitle: Bool

            switch job.source {
            case .files(let urls):
                // A folder with one unreadable PDF in it still makes a project from everything else.
                let prepared = try await prepare(urls: urls, toleratingFailures: true, onEstimate: Self.announceEstimate)
                for failure in prepared.failures {
                    notices.append(Self.failureNotice(fileName: failure.fileName, message: failure.message))
                }
                // Nothing usable and nothing said about it yet: the picked items simply held no images.
                if prepared.images.isEmpty, prepared.failures.isEmpty { throw ImportError.noImages }
                images = prepared.images
                // A picked folder names the project; otherwise the date placeholder goes in and the on-device model may propose a real title afterwards.
                name = prepared.suggestedName ?? Self.defaultProjectName()
                allowsAutomaticTitle = prepared.suggestedName == nil

            case .pdf(let url):
                failedFileName = url.lastPathComponent
                images = try await prepare(urls: [url], onEstimate: Self.announceEstimate).images
                // The filename is the title — unless it is what a scanner calls everything, in which case the model may do better.
                name = Self.projectName(forPDF: url)
                allowsAutomaticTitle = Self.isGenericFileName(name)

            case .photos(let items):
                images = await loadPhotos(items)
                if images.isEmpty { throw ImportError.noImages }
                Self.announceEstimate(images.count)
                name = Self.defaultProjectName()
                allowsAutomaticTitle = true
            }

            guard !images.isEmpty else { return }

            // Swap the placeholder for the project's own card: the document is inserted before the first suspension.
            removePending(job.pending)
            try await importNewProject(named: name, images: images, allowsAutomaticTitle: allowsAutomaticTitle, engine: job.engine, onPageProgress: nil)
            AccessibilityNotification.Announcement(String(localized: "Scan complete. \(images.count) pages ready for review.")).post()
        } catch is CancellationError {
            // Nothing to report.
        } catch {
            notices.append(Self.failureNotice(fileName: failedFileName, message: error.localizedDescription))
        }
    }

    private func removePending(_ pending: PendingProject) {
        pendingProjects.removeAll { $0.id == pending.id }
    }

    private static func announceEstimate(_ pageCount: Int) {
        guard pageCount > 0 else { return }
        AccessibilityNotification.Announcement(String(localized: "Processing \(pageCount) pages. This will take a few moments.")).post()
    }

    // MARK: Planning (pure)

    /// Sorts picked or dropped items into the projects they make. Reads only file metadata.
    @concurrent
    nonisolated static func plan(for urls: [URL]) async -> ImportPlan {
        var plan = ImportPlan()
        for url in urls {
            switch kind(of: url) {
            case .pdf: plan.pdfs.append(url)
            case .image, .folder: plan.combined.append(url)
            case .unsupported: plan.unsupported.append(url.lastPathComponent)
            }
        }
        plan.pdfs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return plan
    }

    private nonisolated enum ItemKind {
        case image, pdf, folder, unsupported
    }

    private nonisolated static func kind(of url: URL) -> ItemKind {
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isPackageKey])
        // The file's own type when it can be read; the extension's otherwise (a dropped item that has since moved still gets a sensible answer).
        let contentType = values?.contentType ?? UTType(filenameExtension: url.pathExtension)

        if let contentType {
            if contentType.conforms(to: .pdf) { return .pdf }
            if contentType.conforms(to: .image) { return .image }
        }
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

        // A long list would push the alert's button off screen.
        let listed = fileNames.prefix(8)
        var lines = listed.joined(separator: "\n")
        let remaining = fileNames.count - listed.count
        if remaining > 0 {
            lines += "\n" + String(localized: "and \(remaining) more", comment: "Last line of a list of filenames that was cut short; placeholder is how many were left out")
        }
        return ImportNotice(
            title: String(localized: "Unsupported Formats"),
            message: String(localized: "These files aren’t images or PDFs.\n\n\(lines)", comment: "Alert message; placeholder is a list of filenames, one per line")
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

    // MARK: Input preparation

    /// Scans files/folders, renders PDFs to page images, and returns everything ready for OCR — **in filename order**, images and PDFs alike: a PDF's pages take the place its file has among the others.
    /// - Parameters:
    ///   - toleratingFailures: `false` (the default) throws when a PDF can't be read, so a caller with a single input gets that file's own error. `true` leaves the file out, records it in `PreparedImport.failures`, and carries on with the rest.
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
        onEstimate?(scanned.estimatedPageCount)

        var images: [(data: Data, fileName: String)] = []
        var failures: [ImportFailure] = []
        for item in scanned.items {
            switch item {
            case .image(let data, let fileName):
                images.append((data: data, fileName: fileName))
            case .pdf(let url, _):
                do {
                    images.append(contentsOf: try await PDFImportService.renderPDF(at: url))
                } catch {
                    guard toleratingFailures, !(error is CancellationError) else { throw error }
                    failures.append(ImportFailure(fileName: url.lastPathComponent, message: error.localizedDescription))
                }
            }
        }

        return PreparedImport(images: images, suggestedName: scanned.suggestedName, failures: failures)
    }

    /// Loads Photos picker selections into image data (with the original filename when Photos provides one).
    func loadPhotos(_ items: [PhotosPickerItem]) async -> [(data: Data, fileName: String)] {
        var images: [(data: Data, fileName: String)] = []
        for (index, item) in items.enumerated() {
            guard let loaded = await Self.loadPhoto(item, index: index) else { continue }
            images.append((data: loaded.data, fileName: loaded.fileName))
        }
        return images
    }

    /// Default project name when the input suggests none.
    nonisolated static func defaultProjectName() -> String {
        String(localized: "Import \(Date().formatted(date: .abbreviated, time: .shortened))", comment: "Default project name; placeholder is the current date")
    }

    // MARK: Project creation

    /// Creates a project from `images` and reads its pages. Returns when the last page has been read.
    /// The document and its pages are inserted right away (Home shows the card, the project can be opened); a cancelled import, or one in which no page could be read, removes the project again.
    /// - Parameters:
    ///   - allowsAutomaticTitle: `true` when `name` is the date placeholder rather than a human-chosen name (picked folder, share-sheet title, intent parameter). Only then does the on-device model get to propose a title — see `ProjectTitleSuggester`.
    ///   - engine: which engine reads the pages. `nil` uses what Settings says without asking (App Intents, where there is nobody to ask).
    /// - Returns: the new project's stable identity.
    @discardableResult
    func createProject(
        named name: String,
        images: [(data: Data, fileName: String)],
        allowsAutomaticTitle: Bool = false,
        engine: EngineChoice? = nil,
        onPageProgress: ((Double) -> Void)? = nil
    ) async throws -> UUID {
        guard !images.isEmpty else { throw ImportError.noImages }
        let engine = engine ?? EngineChoice(configuration: OCREngineSettings.shared.configuration)
        let scans = images.map { ImportedScan(data: $0.data, fileName: $0.fileName) }
        return try await runSerially {
            try await self.importNewProject(named: name, scans: scans, allowsAutomaticTitle: allowsAutomaticTitle, engine: engine, onPageProgress: onPageProgress)
        }
    }

    /// `createProject` for a caller that already holds a place in the job queue (Home's own jobs).
    @discardableResult
    private func importNewProject(
        named name: String,
        images: [(data: Data, fileName: String)],
        allowsAutomaticTitle: Bool,
        engine: EngineChoice,
        onPageProgress: ((Double) -> Void)?
    ) async throws -> UUID {
        guard !images.isEmpty else { throw ImportError.noImages }
        let scans = images.map { ImportedScan(data: $0.data, fileName: $0.fileName) }
        return try await importNewProject(named: name, scans: scans, allowsAutomaticTitle: allowsAutomaticTitle, engine: engine, onPageProgress: onPageProgress)
    }

    private func importNewProject(
        named name: String,
        scans: [ImportedScan],
        allowsAutomaticTitle: Bool,
        engine: EngineChoice,
        onPageProgress: ((Double) -> Void)?
    ) async throws -> UUID {
        let context = AppModelContainer.shared.mainContext

        // The page count is known now, so the card never says "0 of 0".
        let document = Document(name: name, totalPages: scans.count)
        context.insert(document)
        try context.save()

        let session = beginSession(for: document, isNewProject: true, engine: engine, placeholderName: allowsAutomaticTitle ? name : nil)
        pageProgressHandler = onPageProgress
        defer {
            pageProgressHandler = nil
            endSession(session)
        }

        do {
            // The project is in place: this is the moment to ask which model, while Vision gets going underneath.
            engine.begin()
            try await cancellable(for: document) {
                try await self.insertPendingPages(scans, startingAt: 1, session: session)
                try await self.read(session)
            }

            if session.failures > 0, session.failures == session.activity.totalCount {
                throw ImportError.nothingReadable(session.firstFailure ?? String(localized: "Could not load image file"))
            }
            finish(session)

            // Not under unit tests: the hosted app's store is a throwaway, and its project names have no business in the system's shortcut parameters.
            if !AppModelContainer.isRunningTests {
                MultiScanShortcuts.updateAppShortcutParameters()
            }
            // Post-import intelligence. (Automatic chapter detection used to run here; it is on hold — see ChapterDetector.swift. Chapters are marked by hand.)
            if allowsAutomaticTitle {
                // Never wait for the title: the import is done and the project is usable under its placeholder name. The suggester works off the main actor, at low priority, and re-fetches the project before renaming it (see ProjectTitleSuggester.swift).
                Task(priority: .utility) { await ProjectTitleSuggester.suggestAndApply(to: document, placeholderName: name) }
            }
            return document.uuid ?? UUID()
        } catch {
            await discard(document)
            throw error
        }
    }

    /// Removes a project whose import didn't produce anything. It may be open (projects can be opened while they import), so the window showing it goes back to Home first — a view must never be left holding a deleted model.
    private func discard(_ document: Document) async {
        // Already gone: the user deleted it, which is what stopped the import. A deleted model must not be read, let alone deleted again.
        guard document.modelContext != nil, !document.isDeleted else { return }
        if let uuid = document.uuid {
            ImportJournal.remove(uuid)
            AppRouter.shared.closeRequest = uuid
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard document.modelContext != nil, !document.isDeleted else { return }
        let context = AppModelContainer.shared.mainContext
        context.delete(document)
        try? context.save()
    }

    // MARK: Adding pages to an existing project

    /// Outcome of an `addPages` call.
    nonisolated struct AddPagesResult: Sendable {
        /// Page number of the first page added, or `nil` if nothing was added.
        let firstNewPageNumber: Int?
        /// Whether the pages went on the end rather than being inserted mid-project.
        let isAppend: Bool
    }

    /// Adds `images` to an existing project as pages and reads them. The pages appear (waiting to be read) as soon as the job starts; the call returns when the last one has been read.
    /// - Parameters:
    ///   - insertAfter: Page number to insert after — `nil` appends to the end, `0` inserts at the beginning. Inserting at a position is an iOS-only entry point. Resolved when the job *starts*: an addition waits its turn, and the project may have changed by then.
    ///   - engine: which engine reads the pages; `nil` uses what Settings says without asking.
    @discardableResult
    func addPages(
        to document: Document,
        images: [(data: Data, fileName: String)],
        insertAfter: Int? = nil,
        in context: ModelContext,
        engine: EngineChoice? = nil
    ) async throws -> AddPagesResult {
        guard !images.isEmpty else { return AddPagesResult(firstNewPageNumber: nil, isAppend: true) }
        let engine = engine ?? EngineChoice(configuration: OCREngineSettings.shared.configuration)
        let scans = images.map { ImportedScan(data: $0.data, fileName: $0.fileName) }
        return try await runSerially {
            try await self.importAdditionalPages(scans, into: document, insertAfter: insertAfter, context: context, engine: engine)
        }
    }

    private func importAdditionalPages(
        _ scans: [ImportedScan],
        into document: Document,
        insertAfter: Int?,
        context: ModelContext,
        engine: EngineChoice
    ) async throws -> AddPagesResult {
        // The project may have been deleted while this addition waited.
        guard document.modelContext != nil, !document.isDeleted else { throw CancellationError() }

        let lastPage = document.unwrappedPages.map(\.pageNumber).max() ?? 0
        let insertAfterNumber = min(max(insertAfter ?? lastPage, 0), lastPage)
        let insertStart = insertAfterNumber + 1
        let isAppend = insertAfterNumber >= lastPage

        let session = beginSession(for: document, isNewProject: false, engine: engine, placeholderName: nil)
        defer { endSession(session) }
        engine.begin()

        // Make room: every page from the insertion point on moves up, and so do their cache entries. The new pages' entries are added when they have been read.
        if !isAppend {
            for page in document.unwrappedPages where page.pageNumber >= insertStart {
                page.pageNumber += scans.count
            }
            TextExportCacheService.shiftEntries(from: insertStart, by: scans.count, in: document)
        }
        document.totalPages = document.unwrappedPages.count + scans.count
        session.activity.structureVersion += 1

        try await cancellable(for: document) {
            try await self.insertPendingPages(scans, startingAt: insertStart, session: session)
            try await self.read(session)
        }
        finish(session)
        return AddPagesResult(firstNewPageNumber: insertStart, isAppend: isAppend)
    }

    // MARK: Resuming

    /// Picks up imports this device started and didn't finish (the app quit, or crashed, while pages were still waiting). Called once at launch, after the store has been validated.
    ///
    /// Only projects in this device's journal are resumed. A project that arrives over iCloud with pages still pending belongs to another device's import; reading it here too would have two devices writing the same pages.
    func resumeInterruptedImports() {
        guard !AppModelContainer.isRunningTests else { return }
        let context = AppModelContainer.shared.mainContext

        for (uuid, entry) in ImportJournal.load() {
            guard let document = ProjectMaintenance.document(uuid: uuid, context: context) else {
                ImportJournal.remove(uuid)
                continue
            }
            // Interrupted before a single page went in (the scans were only in memory): there is nothing to resume and nothing to keep.
            if entry.isNewProject, document.unwrappedPages.isEmpty {
                ImportJournal.remove(uuid)
                context.delete(document)
                try? context.save()
                continue
            }

            let pending = document.pendingPages.sorted { $0.pageNumber < $1.pageNumber }
            guard !pending.isEmpty else {
                // Every page that made it in was read; only the wrap-up was missed.
                ImportJournal.remove(uuid)
                document.totalPages = document.unwrappedPages.count
                if document.textExportCache == nil {
                    TextExportCacheService.reconcile(document)
                }
                try? context.save()
                continue
            }

            // **An import is picked up again a limited number of times.** If the app died reading one of these pages, resuming at every launch would take it down at every launch — the share inbox's "attempted at most once" rule exists for the same reason. After that the pages stay "Not Recognized Yet", each with its own Recognize Text button.
            var entry = entry
            let resumes = entry.resumeCount ?? 0
            guard resumes < Self.maximumAutomaticResumes else {
                ImportJournal.remove(uuid)
                document.totalPages = document.unwrappedPages.count
                try? context.save()
                continue
            }
            entry.resumeCount = resumes + 1
            ImportJournal.set(entry, for: uuid)

            _ = schedule {
                guard document.modelContext != nil, !document.isDeleted else { return }
                let stillPending = pending.filter { Self.isLive($0) && $0.recognitionState == .pending }
                let engine = EngineChoice(configuration: ImportJournal.configuration(for: entry, settings: OCREngineSettings.shared))
                let session = self.beginSession(for: document, isNewProject: entry.isNewProject, engine: engine, placeholderName: entry.placeholderName, settings: entry)
                defer { self.endSession(session) }
                engine.begin()

                session.pages = stillPending
                session.activity.totalCount += stillPending.count
                session.activity.queuedPageIDs.formUnion(stillPending.map(\.persistentModelID))
                do {
                    try await self.cancellable(for: document) {
                        try await self.read(session)
                    }
                    self.finish(session)
                    if let placeholder = entry.placeholderName, document.name == placeholder {
                        Task(priority: .utility) { await ProjectTitleSuggester.suggestAndApply(to: document, placeholderName: placeholder) }
                    }
                } catch {
                    // Left as it is: the journal entry stays, and the next launch tries again.
                }
            }
        }
    }

    /// How many launches may pick an interrupted import up again before it is left to the user.
    static let maximumAutomaticResumes = 2

    // MARK: - Reading sessions

    /// One scan on its way into a project.
    private nonisolated struct ImportedScan: Sendable {
        let data: Data
        let fileName: String
    }

    /// The state of one job while it runs.
    private final class ReadingSession {
        let document: Document
        let activity: ImportActivity
        let engine: EngineChoice
        let smartSeparate: Bool
        let optimize: Bool
        /// Whether this session's activity entry was created by it (and so is removed with it).
        let isNewProject: Bool
        let placeholderName: String?

        /// Pages to read, in order. Smart Separate adds a page's second half right after it.
        var pages: [Page] = []
        /// Set when the engine is known.
        var configuration: OCREngineConfiguration?
        var transcriber: (any PageTranscribing)?
        /// Cache entries for the pages read, from the text while it was in memory.
        var known: [PersistentIdentifier: PageCacheEntry] = [:]
        /// Bytes this session added to the project (images, thumbnails, text, layouts), so the stored size never has to be recomputed from every page.
        var bytesAdded: Int64 = 0
        var failures = 0
        var firstFailure: String?

        init(document: Document, activity: ImportActivity, engine: EngineChoice, smartSeparate: Bool, optimize: Bool, isNewProject: Bool, placeholderName: String?) {
            self.document = document
            self.activity = activity
            self.engine = engine
            self.smartSeparate = smartSeparate
            self.optimize = optimize
            self.isNewProject = isNewProject
            self.placeholderName = placeholderName
        }
    }

    /// Opens a job on `document`: publishes its activity (joining one already there) and writes the journal entry that lets the import resume.
    /// The Smart Separate and "Optimize images on import" settings are snapshotted here, once per job, so a settings change mid-import can't switch behavior halfway through a project.
    private func beginSession(
        for document: Document,
        isNewProject: Bool,
        engine: EngineChoice,
        placeholderName: String?,
        settings: ImportJournal.Entry? = nil
    ) -> ReadingSession {
        let documentID = document.persistentModelID
        let activity = activities[documentID] ?? ImportActivity(documentID: documentID, isNewProject: isNewProject)
        activity.sessionCount += 1
        activity.phase = .adding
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
            optimize: settings?.optimize ?? UserDefaults.standard.bool(forKey: DefaultsKey.optimizeImagesOnImport),
            isNewProject: isNewProject,
            placeholderName: placeholderName
        )
        if let uuid = document.uuid, !AppModelContainer.isRunningTests {
            var entry = ImportJournal.Entry(
                configuration: engine.resolved ?? engineSettings.configuration,
                smartSeparate: session.smartSeparate,
                optimize: session.optimize,
                isNewProject: isNewProject,
                placeholderName: placeholderName
            )
            entry.resumeCount = settings?.resumeCount
            ImportJournal.set(entry, for: uuid)
        }
        return session
    }

    private func endSession(_ session: ReadingSession) {
        let activity = session.activity
        activity.sessionCount -= 1
        activity.currentPageID = nil
        if activity.sessionCount <= 0 {
            activities[activity.documentID] = nil
        }
    }

    private static func isLive(_ page: Page) -> Bool {
        page.modelContext != nil && !page.isDeleted
    }

    /// Inserts one waiting page per scan, numbered from `start`, a handful at a time: thumbnails are made off the main actor, each batch is saved (the images go to external storage), and the main actor gets a turn in between — a long PDF never blocks the interface for the whole insertion.
    private func insertPendingPages(_ scans: [ImportedScan], startingAt start: Int, session: ReadingSession) async throws {
        let document = session.document
        let context = AppModelContainer.shared.mainContext
        let activity = session.activity
        activity.totalCount += scans.count

        var number = start
        var index = 0
        while index < scans.count {
            try Task.checkCancellation()
            let batch = Array(scans[index..<min(index + Self.insertionBatchSize, scans.count)])
            index += batch.count

            let thumbnails = await OCRService.thumbnails(for: batch.map(\.data))
            guard document.modelContext != nil, !document.isDeleted else { throw CancellationError() }

            var inserted: [Page] = []
            for (scan, thumbnail) in zip(batch, thumbnails) {
                let page = Page(pending: number, imageData: scan.data, originalFileName: scan.fileName, thumbnailData: thumbnail)
                page.document = document
                document.pages?.append(page)
                inserted.append(page)
                session.bytesAdded += Int64(scan.data.count) + Int64(thumbnail?.count ?? 0)
                number += 1
            }
            // Saved before the identifiers are handed out: a model's identifier is temporary until then.
            try context.save()
            session.pages.append(contentsOf: inserted)
            activity.queuedPageIDs.formUnion(inserted.map(\.persistentModelID))
            activity.structureVersion += 1
            await Task.yield()
        }
    }

    private static let insertionBatchSize = 16

    /// Reads the session's pages in order: layout for each, and its text as soon as the engine is known. While the user hasn't answered "which model?", layout runs ahead and the pages wait for their text.
    private func read(_ session: ReadingSession) async throws {
        session.activity.phase = .reading
        var awaitingText: [Page] = []

        var index = 0
        while index < session.pages.count {
            try Task.checkCancellation()
            let page = session.pages[index]
            index += 1

            let produced = try await readLayout(of: page, session: session)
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
        try await readText(of: &awaitingText, session: session)
    }

    /// Stage 1 for one page. Returns the pages it stands for now: the page itself, or — when Smart Separate split the scan — the page and its new facing page.
    private func readLayout(of page: Page, session: ReadingSession) async throws -> [Page] {
        guard Self.isLive(page), page.recognitionState == .pending else { return [] }
        session.activity.currentPageID = page.persistentModelID

        // Resumed imports: the layout was stored before the interruption.
        if page.visionLayoutData != nil, page.visionTranscript != nil { return [page] }

        guard let data = page.sourceImageData else {
            fail(page, reason: PageSeparationError.imageUnavailable.localizedDescription, session: session)
            return []
        }
        do {
            let pass = try await OCRService.readLayout(
                of: data,
                fileName: page.originalFileName ?? page.title,
                smartSeparate: session.smartSeparate && PageSeparationService.canSeparate(page)
            )
            guard Self.isLive(page) else { return [] }
            return try apply(pass, to: page, session: session)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            fail(page, reason: error.localizedDescription, session: session)
            return []
        }
    }

    /// Stores what stage 1 found. Two regions make two pages that share one `SharedScan`: the page keeps its identity as the first, and the second is inserted right after it.
    private func apply(_ pass: OCRService.LayoutPass, to page: Page, session: ReadingSession) throws -> [Page] {
        guard pass.regions.count == 2 else {
            page.visionLayoutData = pass.regions.first?.layoutData
            page.visionTranscript = pass.regions.first?.transcript ?? ""
            return [page]
        }

        let document = session.document
        let context = AppModelContainer.shared.mainContext
        let fileName = page.originalFileName ?? page.title

        // The scan's bytes move to a record both pages share.
        let scan = SharedScan(imageData: page.imageData, originalFileName: page.originalFileName, document: document)
        context.insert(scan)
        document.sharedScans?.append(scan)
        page.imageData = nil

        // Make room right after the page.
        let firstNumber = page.pageNumber
        for other in document.unwrappedPages where other.pageNumber > firstNumber {
            other.pageNumber += 1
        }
        TextExportCacheService.shiftEntries(from: firstNumber + 1, by: 1, in: document)

        let second = Page(pending: firstNumber + 1, imageData: nil, originalFileName: nil)
        second.document = document
        document.pages?.append(second)
        document.totalPages = document.unwrappedPages.count

        for (target, region) in zip([page, second], pass.regions) {
            target.sharedScan = scan
            target.imageCrop = region.crop?.cgRect
            target.splitPosition = region.splitPosition
            target.thumbnailData = region.thumbnailData ?? target.thumbnailData
            target.originalFileName = OCRService.separatedFileName(fileName, position: region.splitPosition)
            target.visionLayoutData = region.layoutData
            target.visionTranscript = region.transcript
            session.bytesAdded += Int64(region.thumbnailData?.count ?? 0)
        }

        try context.save()
        session.activity.totalCount += 1
        session.activity.queuedPageIDs.insert(second.persistentModelID)
        session.activity.structureVersion += 1
        return [page, second]
    }

    /// Stage 2 for every page that has its layout, in order. Sets the session's engine up the first time through.
    private func readText(of pages: inout [Page], session: ReadingSession) async throws {
        guard !pages.isEmpty else { return }
        if session.configuration == nil {
            let configuration = await session.engine.value()
            session.configuration = configuration
            // One circuit breaker for the whole import (see `GuardedTranscriber`).
            session.transcriber = ModelTranscriber.make(for: configuration)
            session.activity.engineName = configuration.engineDisplayName
            if let uuid = session.document.uuid, !AppModelContainer.isRunningTests {
                ImportJournal.updateEngine(configuration, for: uuid)
            }
        }
        guard let configuration = session.configuration else { return }

        while !pages.isEmpty {
            try Task.checkCancellation()
            let page = pages.removeFirst()
            try await readText(of: page, configuration: configuration, session: session)
        }
    }

    private func readText(of page: Page, configuration: OCREngineConfiguration, session: ReadingSession) async throws {
        guard Self.isLive(page), page.recognitionState == .pending else { return }
        session.activity.currentPageID = page.persistentModelID

        let recognized: RecognizedPage
        if session.transcriber == nil || !configuration.usesTransformer {
            // Apple Vision is the engine: its transcript is already on the page.
            let transcript = page.visionTranscript ?? ""
            recognized = RecognizedPage(
                text: transcript,
                richTextData: nil,
                visionLayoutData: page.visionLayoutData,
                visionTranscript: transcript,
                ocrEngine: OCREngineKind.vision.provenanceIdentifier(modelName: nil)
            )
        } else {
            guard let source = page.imageSource else {
                fail(page, reason: PageSeparationError.imageUnavailable.localizedDescription, session: session)
                return
            }
            do {
                recognized = try await OCRService.primaryText(
                    for: source,
                    layoutData: page.visionLayoutData,
                    fileName: page.originalFileName ?? page.title,
                    configuration: configuration,
                    transcriber: session.transcriber
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                fail(page, reason: error.localizedDescription, session: session)
                return
            }
            guard Self.isLive(page) else { return }
        }

        if session.optimize {
            await optimizeStoredImage(of: page, session: session)
            guard Self.isLive(page) else { return }
        }
        commit(recognized, to: page, session: session)
    }

    /// "Optimize images on import", after the page has been read: the stored copy is re-encoded when that makes it smaller. A scan shared by two separated pages is done once, when its first page is read.
    private func optimizeStoredImage(of page: Page, session: ReadingSession) async {
        if let data = page.imageData {
            guard let optimized = await OCRService.optimizedCopy(of: data), Self.isLive(page) else { return }
            page.imageData = optimized
            session.bytesAdded -= Int64(data.count - optimized.count)
        } else if let scan = page.sharedScan, page.splitPosition == 1, let data = scan.imageData {
            guard let optimized = await OCRService.optimizedCopy(of: data), scan.modelContext != nil else { return }
            scan.imageData = optimized
            session.bytesAdded -= Int64(data.count - optimized.count)
        }
    }

    /// Writes a page's text and marks it read.
    private func commit(_ recognized: RecognizedPage, to page: Page, session: ReadingSession) {
        let text = PageRecognitionService.apply(recognized, to: page, keeping: page.unwrappedCaptures)
        page.recognitionState = text.length == 0 ? .empty : .recognized
        // "Edited since import" compares these two (`Page.hasBeenEditedOrReviewed`); the page was only now imported.
        page.createdAt = page.lastModified

        let plain = text.string.strippingAttachmentCharacters()
        session.known[page.persistentModelID] = PageCacheEntry(
            pageNumber: page.pageNumber,
            fileName: page.originalFileName,
            rtfData: page.richTextData ?? Data(),
            plainText: plain,
            wordCount: TextStatistics.wordCount(of: plain),
            charCount: plain.count,
            pageLastModified: page.lastModified
        )
        session.bytesAdded += Int64(page.richTextData?.count ?? 0) + Int64(recognized.visionLayoutData?.count ?? 0)
        markDone(page, session: session)
    }

    /// A page that couldn't be read stays in the project, without text: the image is there, and the user can add text or have it read again. One bad page doesn't cost the rest of the import.
    private func fail(_ page: Page, reason: String, session: ReadingSession) {
        // A read that was stopped because its project was deleted can end in an error of its own; there is no page left to mark.
        guard Self.isLive(page) else { return }
        page.recognitionState = .empty
        page.ocrEngine = "vision(failed: \(reason.prefix(80)))"
        session.failures += 1
        if session.firstFailure == nil { session.firstFailure = reason }
        markDone(page, session: session)
    }

    private func markDone(_ page: Page, session: ReadingSession) {
        let activity = session.activity
        activity.queuedPageIDs.remove(page.persistentModelID)
        activity.completedCount += 1
        progress = activity.fraction
        pageProgressHandler?(progress)
        // Saved page by page: what has been read survives the app quitting.
        try? AppModelContainer.shared.mainContext.save()
    }

    /// Wraps a job up: the export cache is brought in line with the pages in one write, the stored size is updated, and the journal entry goes.
    private func finish(_ session: ReadingSession) {
        let document = session.document
        guard document.modelContext != nil, !document.isDeleted else { return }

        TextExportCacheService.reconcile(document, known: session.known)
        document.totalPages = document.unwrappedPages.count
        document.cachedStorageBytes = max(0, document.cachedStorageBytes + session.bytesAdded)
        document.lastModified = Date()
        try? AppModelContainer.shared.mainContext.save()

        if let uuid = document.uuid, session.activity.sessionCount <= 1 {
            ImportJournal.remove(uuid)
        }
        if session.failures > 0 {
            notices.append(ImportNotice(
                title: String(localized: "Some Pages Couldn’t Be Read"),
                message: String(localized: "MultiScan couldn’t read \(session.failures) pages of “\(document.name)”. They were added without text.", comment: "Alert message; placeholders are a number of pages and a project name")
            ))
        }
    }

    // MARK: File scanning (off the main actor)

    /// One input file found by a scan: an image's bytes, or a PDF still to be rendered.
    private nonisolated enum ScannedItem: Sendable {
        case image(data: Data, fileName: String)
        case pdf(URL, pageCount: Int)

        var fileName: String {
            switch self {
            case .image(_, let fileName): fileName
            case .pdf(let url, _): url.lastPathComponent
            }
        }

        var pageCount: Int {
            switch self {
            case .image: 1
            case .pdf(_, let pageCount): pageCount
            }
        }
    }

    /// What a scan of the picked URLs found: the files in filename order, and a name hint.
    private nonisolated struct ScannedInput: Sendable {
        var items: [ScannedItem] = []
        var suggestedName: String?

        var estimatedPageCount: Int {
            items.reduce(0) { $0 + $1.pageCount }
        }
    }

    /// Walks files and folders, reading images and noting PDFs. Everything is sorted by filename — one list, so a PDF sits among the images where its name puts it; a single picked folder names the project.
    @concurrent
    private nonisolated static func scan(_ urls: [URL]) async -> ScannedInput {
        var result = ScannedInput()
        let fileManager = FileManager.default

        for url in urls {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }

            if isDirectory.boolValue {
                guard let enumerator = fileManager.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.contentTypeKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else { continue }
                while let fileURL = enumerator.nextObject() as? URL {
                    collect(fileURL, into: &result)
                }
            } else {
                collect(url, into: &result)
            }
        }

        result.items.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }

        if urls.count == 1, let only = urls.first {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: only.path, isDirectory: &isDirectory), isDirectory.boolValue {
                result.suggestedName = only.lastPathComponent
            }
        }
        return result
    }

    private nonisolated static func collect(_ url: URL, into result: inout ScannedInput) {
        guard let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return }

        if contentType.conforms(to: .pdf) {
            result.items.append(.pdf(url, pageCount: PDFImportService.pageCount(for: url)))
            return
        }

        guard contentType.conforms(to: .image), let data = try? Data(contentsOf: url) else { return }
        result.items.append(.image(data: data, fileName: url.lastPathComponent))
    }

    // MARK: Photos

    /// Loads one picked photo, preferring the file representation (which carries the original filename).
    private static func loadPhoto(_ item: PhotosPickerItem, index: Int) async -> (data: Data, fileName: String)? {
        do {
            if let file = try await item.loadTransferable(type: PhotoFileTransferable.self) {
                return (data: file.data, fileName: file.fileName)
            }
        } catch {
            print("Failed to load file representation: \(error)")
        }

        // Fallback: raw data without a filename
        if let data = try? await item.loadTransferable(type: Data.self) {
            return (data: data, fileName: String(localized: "Photo \(index + 1)", comment: "Fallback filename for imported photo"))
        }
        return nil
    }
}

/// Loads a photo with its original filename.
private nonisolated struct PhotoFileTransferable: Transferable {
    let data: Data
    let fileName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let fileName = received.file.lastPathComponent
            let data = try Data(contentsOf: received.file)
            return PhotoFileTransferable(data: data, fileName: fileName)
        }
    }
}

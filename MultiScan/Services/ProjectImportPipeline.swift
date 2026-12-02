//
//  ProjectImportPipeline.swift
//  MultiScan
//
//  The one import path: files/folders/Photos → page images → OCR → project. Used by the Home screen, the review views (append/insert pages), the share extension hand-off, and the "Start New Project" App Intent, so every entry point shows the same progress card.
//
//  Main-actor isolated (the project default): it owns observable in-flight state and writes SwiftData models. The heavy stages are `@concurrent` (`plan`, `scan`, `PDFImportService.renderPDF`, `OCRService` per-image work) and report back here.
//
//  ## Home's import queue
//  What Home is handed (file picker, drop, Photos picker) goes through `importProjects(from:)` / `importProject(fromPhotos:)`, which decide how many projects the input makes (`ImportPlan`: every PDF picked or dropped directly is its own project; images and folders go into one project together) and create them **one at a time**. Each project waiting for its turn is a `PendingProject` (Home shows a placeholder card), and anything the user should hear about — a file type MultiScan can't read, a PDF that wouldn't open — is an `ImportNotice`. A notice never holds the queue up: it is posted and the rest of the import carries on.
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

        var errorDescription: String? {
            switch self {
            case .noImages:
                return String(localized: "No images or pages were found.")
            }
        }
    }

    /// Projects whose OCR is still running (Home shows a progress card for these).
    private(set) var processingDocumentIDs: Set<PersistentIdentifier> = []

    /// OCR progress of the current import, 0…1.
    private(set) var progress: Double = 0

    /// Per-page progress callback for the active `createProject` call (App Intents `Progress`).
    private var pageProgressHandler: ((Double) -> Void)?

    /// Projects Home asked for that don't have a `Document` yet, in the order they will be created.
    private(set) var pendingProjects: [PendingProject] = []

    /// Notices the user hasn't dismissed yet, oldest first. Home shows the first and calls `acknowledge(_:)` when its alert is dismissed.
    private(set) var notices: [ImportNotice] = []

    /// The end of Home's import queue. Projects are created one after another: recognition reports through the single `progress`, and a PDF render is sized to use the memory there is.
    private var queueTail: Task<Void, Never>?

    private init() {}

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

        var jobs: [ImportJob] = []
        if !plan.combined.isEmpty {
            jobs.append(ImportJob(pending: PendingProject(), source: .files(plan.combined)))
        }
        for pdf in plan.pdfs {
            jobs.append(ImportJob(pending: PendingProject(name: Self.projectName(forPDF: pdf)), source: .pdf(pdf)))
        }
        await enqueue(jobs)
    }

    /// One project from Photos picker selections.
    func importProject(fromPhotos items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        await enqueue([ImportJob(pending: PendingProject(), source: .photos(items))])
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
    }

    private func enqueue(_ jobs: [ImportJob]) async {
        guard !jobs.isEmpty else { return }
        pendingProjects.append(contentsOf: jobs.map(\.pending))

        let previous = queueTail
        let task = Task {
            await previous?.value
            for job in jobs {
                await run(job)
            }
        }
        queueTail = task
        await task.value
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

            // Swap the placeholder for the project's own card: `createProject` inserts the document before its first suspension.
            removePending(job.pending)
            try await createProject(named: name, images: images, allowsAutomaticTitle: allowsAutomaticTitle)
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

    /// Creates a project, runs OCR over `images`, and fills in the pages.
    /// The document is inserted immediately (so Home can show its progress card) and deleted again if OCR fails.
    /// - Parameters:
    ///   - allowsAutomaticTitle: `true` when `name` is the date placeholder rather than a human-chosen name (picked folder, share-sheet title, intent parameter). Only then does the on-device model get to propose a title — see `ProjectTitleSuggester`.
    /// - Returns: the new project's stable identity.
    @discardableResult
    func createProject(
        named name: String,
        images: [(data: Data, fileName: String)],
        allowsAutomaticTitle: Bool = false,
        onPageProgress: ((Double) -> Void)? = nil
    ) async throws -> UUID {
        guard !images.isEmpty else { throw ImportError.noImages }
        let context = AppModelContainer.shared.mainContext

        let document = Document(name: name, totalPages: 0)
        context.insert(document)
        try context.save()

        let documentID = document.persistentModelID
        processingDocumentIDs.insert(documentID)
        pageProgressHandler = onPageProgress
        progress = 0
        defer {
            processingDocumentIDs.remove(documentID)
            pageProgressHandler = nil
        }

        do {
            let results = try await runOCR(images, startingPageNumber: 1)
            document.totalPages = results.count
            insertPages(for: results, into: document)
            document.lastModified = Date()
            document.recalculateStorageSize()
            // Build the text export cache while page text is still in memory.
            TextExportCacheService.buildInitialCache(for: document, from: document.unwrappedPages)
            try context.save()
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
            context.delete(document)
            try? context.save()
            throw error
        }
    }

    // MARK: Adding pages to an existing project

    /// Outcome of an `addPages` call, so the caller can decide where to navigate.
    nonisolated struct AddPagesResult: Sendable {
        /// Page number of the first page added, or `nil` if OCR produced nothing.
        let firstNewPageNumber: Int?
        /// Whether the pages went on the end rather than being inserted mid-project.
        let isAppend: Bool
    }

    /// Runs OCR over `images` and adds the resulting pages to an existing project, shifting the page numbers after the insertion point and keeping the export cache in sync.
    /// - Parameter insertAfter: Page number to insert after — `nil` appends to the end, `0` inserts at the beginning. Inserting at a position is an iOS-only entry point.
    @discardableResult
    func addPages(
        to document: Document,
        images: [(data: Data, fileName: String)],
        insertAfter: Int? = nil,
        in context: ModelContext
    ) async throws -> AddPagesResult {
        let insertAfterNum = insertAfter ?? document.totalPages
        let insertStart = insertAfterNum + 1
        let isAppend = insertAfterNum >= document.totalPages

        let results = try await runOCR(images, startingPageNumber: insertStart)
        let newCount = results.count

        // Shift existing pages that come after the insertion point (no-op when appending)
        for page in document.unwrappedPages where page.pageNumber >= insertStart {
            page.pageNumber += newCount
        }

        let newPages = insertPages(for: results, into: document)
        document.totalPages += newCount
        document.recalculateStorageSize()

        // Update the export cache while the new page text is still in memory
        if isAppend {
            TextExportCacheService.addEntries(for: newPages, to: document)
        } else {
            // Page numbers shifted — update cache entries in memory (no external storage loads)
            TextExportCacheService.insertEntries(for: newPages, in: document, shiftingFrom: insertStart, by: newCount)
        }

        try context.save()

        return AddPagesResult(firstNewPageNumber: newPages.first?.pageNumber, isAppend: isAppend)
    }

    // MARK: Internals

    /// OCR with progress mirrored into `progress` (and the intent's per-page handler).
    /// The engine configuration and the "Optimize images on import" setting are snapshotted here, once per batch, so a settings change mid-import can't switch behavior halfway through a project.
    private func runOCR(_ images: [(data: Data, fileName: String)], startingPageNumber: Int) async throws -> [ProcessedImage] {
        // Reset so a progress UI doesn't briefly show the previous import's final value
        progress = 0
        let configuration = OCREngineSettings.shared.configuration
        let optimize = UserDefaults.standard.bool(forKey: DefaultsKey.optimizeImagesOnImport)
        return try await OCRService.processImages(images, startingPageNumber: startingPageNumber, configuration: configuration, optimizeStoredImages: optimize) { fraction in
            progress = fraction
            pageProgressHandler?(fraction)
        }
    }

    /// Creates `Page` models for OCR results and attaches them to the document. Pages Smart Separate cut from one scan share a single `SharedScan` holding that scan's bytes; every other page keeps its image itself.
    @discardableResult
    private func insertPages(for results: [ProcessedImage], into document: Document) -> [Page] {
        var scans: [UUID: SharedScan] = [:]
        return results.map { result in
            var scan: SharedScan?
            if let scanID = result.scanID {
                scan = scans[scanID] ?? {
                    let created = SharedScan(imageData: result.imageData, originalFileName: result.scanFileName, document: document)
                    document.modelContext?.insert(created)
                    document.sharedScans?.append(created)
                    scans[scanID] = created
                    return created
                }()
            }
            let page = Page(
                pageNumber: result.pageNumber,
                text: result.recognized.text,
                imageData: scan == nil ? result.imageData : nil,
                originalFileName: result.originalFileName,
                richTextData: result.recognized.richTextData,
                visionLayoutData: result.recognized.visionLayoutData,
                visionTranscript: result.recognized.visionTranscript,
                ocrEngine: result.recognized.ocrEngine
            )
            page.thumbnailData = result.thumbnailData
            page.splitPosition = result.splitPosition
            page.imageCrop = result.crop?.cgRect
            page.document = document
            document.pages?.append(page)
            if let scan {
                page.sharedScan = scan
            }
            return page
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

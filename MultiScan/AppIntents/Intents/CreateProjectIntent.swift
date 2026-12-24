//
//  CreateProjectIntent.swift
//  MultiScan
//
//  "Start New Project": builds a project from images/PDFs handed in by Shortcuts or Siri and runs OCR through the same pipeline the Home screen uses. OCR of a long PDF easily exceeds the default intent time limit, so this is a `LongRunningIntent` reporting progress. The system can end it when the progress stands still, so everything there is to do counts and not only the pages read (`NewProjectProgress`).
//

import AppIntents
import Foundation
import UniformTypeIdentifiers

struct CreateProjectIntent: AppIntent, LongRunningIntent, CancellableIntent {
    nonisolated static let title: LocalizedStringResource = "Start New Project"
    nonisolated static let description = IntentDescription(
        "Creates a MultiScan project from images or PDFs and recognizes their text.",
        categoryName: "Projects"
    )
    nonisolated static var supportedModes: IntentModes { .background }
    nonisolated static var allowedExecutionTargets: IntentExecutionTargets { .main }

    nonisolated init() {}

    @Parameter(
        title: "Files",
        description: "Images or PDF documents to scan.",
        supportedContentTypes: [.image, .pdf]
    )
    var files: [IntentFile]

    @Parameter(title: "Name", description: "Project name. When empty, a single file gives the project its name.")
    var name: String?

    /// Which model reads the pages. Its menu in Shortcuts lists what this device offers at that moment (`RecognitionModelQuery.suggestedEntities`); left empty, the action uses the engine chosen in Settings.
    @Parameter(title: "Model", description: "Model to use for document processing. When empty, MultiScan uses the model selected in MultiScan settings.")
    var model: RecognitionModelEntity?

    nonisolated static var parameterSummary: some ParameterSummary {
        Summary("Scan \(\.$files) into a new project") {
            \.$name
            \.$model
        }
    }

    @Dependency var store: ProjectStore

    /// Conforms to `CustomLocalizedStringResourceConvertible` so Siri/Shortcuts show the real
    /// message — the framework routes thrown errors by type and genericizes a plain `Error`.
    nonisolated enum CreateProjectError: Error, CustomLocalizedStringResourceConvertible {
        case nothingToScan
        case projectUnavailable
        /// The store couldn't be loaded, or belongs to a newer version of the app (`AppModelContainer.isStoreUsable`). Shared with the other intents that write.
        case libraryUnavailable
        /// The model the shortcut names can't be used right now: Apple Intelligence is off, the model server isn't running or no longer has it, or this device doesn't have that engine at all.
        case modelUnavailable(String)

        var localizedStringResource: LocalizedStringResource {
            switch self {
            case .libraryUnavailable: "MultiScan can’t open its library right now. Open the app for details."
            case .modelUnavailable(let name): "“\(name)” isn’t available right now. Choose another model for this action in Shortcuts."
            case .nothingToScan: "No images or PDF pages were found to scan."
            case .projectUnavailable: "The project was created but could not be loaded."
            }
        }
    }

    @MainActor
    func perform() async throws -> some ReturnsValue<ProjectEntity> & ProvidesDialog {
        // With the recovery screen up, the container is an empty stand-in: a project created in it would be reported as created and be gone when the app quits.
        guard AppModelContainer.isStoreUsable else { throw CreateProjectError.libraryUnavailable }
        let stagingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("intent-import-\(UUID().uuidString)", isDirectory: true)
        defer { ImportScratch.remove(stagingDirectory) }

        let files = self.files
        let requestedName = self.name
        let progress = NewProjectProgress(self.progress)

        // No one to ask "which model?" here, nor for another one when it doesn't respond (`EngineChoice.isAttended`): the engine is the one the shortcut names, or what Settings says. A model the shortcut names is used or the action fails — before anything is imported — so a project is never quietly read by something else. (Once it is running, a model that stops answering is handled as in any import: those pages keep Apple Vision's text and say why.)
        let settings = OCREngineSettings.shared
        var configuration = settings.configuration
        if let model {
            guard let option = model.option(among: await settings.engineOptions()) else {
                throw CreateProjectError.modelUnavailable(model.name)
            }
            configuration = settings.configuration(choosing: option)
        }
        let engine = EngineChoice(configuration: configuration, isAttended: false)

        let (projectID, omissions): (UUID, [String]) = try await performBackgroundTask { @MainActor @Sendable in
            let watch = Task { await progress.followImports() }
            defer { watch.cancel() }

            // `stageFiles` is `@concurrent`, so the copy/write loop runs off the main actor.
            let urls = try await Self.stageFiles(files, in: stagingDirectory)

            let pipeline = ProjectImportPipeline.shared
            let (projectName, allowsAutomaticTitle) = Self.projectName(given: requestedName, files: urls)
            var omissions: [String] = []

            // The files are read — a PDF rendered — when this project's turn in the import queue comes, like every other import: rendered on arrival, a Shortcut's PDF went through beside whatever was already importing.
            let projectID = try await pipeline.importQueuedProject(
                placeholderName: projectName,
                engine: engine,
                onPageProgress: { progress.pagesRead($0) }
            ) {
                let prepared = try await pipeline.prepare(urls: urls)
                guard !prepared.images.isEmpty else { throw CreateProjectError.nothingToScan }
                // A PDF that came in without some of its pages: said in the result, as it is in the app.
                omissions = prepared.failures.map { "\($0.fileName): \($0.message)" }

                return ProjectImportPipeline.QueuedInput(
                    name: projectName ?? ProjectImportPipeline.defaultProjectName(),
                    images: prepared.images,
                    allowsAutomaticTitle: allowsAutomaticTitle
                )
            }
            guard let projectID else { throw CreateProjectError.nothingToScan }
            return (projectID, omissions)
        } onCancel: { _ in
            // The OCR loop observes task cancellation; the staging directory is removed by `defer`.
        }

        guard let entity = await store.projectEntity(uuid: projectID) else {
            throw CreateProjectError.projectUnavailable
        }
        guard !omissions.isEmpty else {
            return .result(
                value: entity,
                dialog: IntentDialog("Created “\(entity.name)” with \(entity.pageCount) pages.")
            )
        }
        return .result(
            value: entity,
            dialog: IntentDialog("Created “\(entity.name)” with \(entity.pageCount) pages.\n\(omissions.joined(separator: "\n"))")
        )
    }

    /// What the project is called: the name the shortcut gives it, or that of its one file, as when a PDF is imported on Home. `nil` when neither says anything; the project then goes by the date.
    ///
    /// The on-device model may only replace a name that says nothing: the date, or what a scanner calls every file. A shortcut that named the project keeps its name.
    static func projectName(given name: String?, files: [URL]) -> (name: String?, allowsAutomaticTitle: Bool) {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return (name, false) }
        guard files.count == 1, let file = files.first else { return (nil, true) }
        let fileName = ProjectImportPipeline.projectName(forPDF: file)
        return (fileName, ProjectImportPipeline.isGenericFileName(fileName))
    }

    /// Copies the incoming `IntentFile`s into a staging directory. Plain disk I/O — `@concurrent` so a large PDF handed in by Shortcuts doesn't block the main actor.
    @concurrent
    private nonisolated static func stageFiles(_ files: [IntentFile], in directory: URL) async throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var urls: [URL] = []
        var stagedNames: [String] = []
        for (index, file) in files.enumerated() {
            // The filename is whatever the shortcut made it. It becomes one path component of the staging directory (never a way out of it), and its own: two files that share a name — two photos called "image.jpg" is ordinary in Shortcuts — used to fail the run with "file exists", or, handed over as data, quietly replace one another and come in as the same page twice.
            let safeName = SharedImportInbox.fileName(SharedImportInbox.safeFileName(file.filename, fallback: "file-\(index + 1)"), ofType: file.type)
            let fileName = SharedImportInbox.uniqueFileName(for: safeName, among: stagedNames)
            stagedNames.append(fileName)
            let destination = directory.appendingPathComponent(fileName)
            if let sourceURL = file.fileURL {
                let accessed = sourceURL.startAccessingSecurityScopedResource()
                defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
                try FileManager.default.copyItem(at: sourceURL, to: destination)
            } else {
                try file.data.write(to: destination)
            }
            urls.append(destination)
        }
        return urls
    }
}

/// Drives the intent's `Progress`.
///
/// Reading the pages is most of the work and the only part whose size is known. Before it, the intent may wait for other imports to finish, and has its own PDF rendered. That can take minutes, and iOS withdraws the time it gave a long-running intent when the progress isn't updated regularly. So in that part anything an import gets done, this one or the one it waits for, moves the bar on: by less each time, so that it never uses up the part reserved for it. Reading then goes from where the bar is to the end. It never goes back.
final class NewProjectProgress {
    /// Small enough units that even the thousandth step is a step.
    static let total: Int64 = 1_000_000_000
    /// How far the bar gets before the first page is read.
    private static let shareBeforeReading = 0.3

    private let progress: Progress
    private var steps = 0.0
    private var readingStart: Double?

    init(_ progress: Progress) {
        self.progress = progress
        progress.totalUnitCount = Self.total
        show(0)
    }

    /// Something got done that isn't a page of this project being read.
    func somethingMoved() {
        guard readingStart == nil else { return }
        steps += 1
        show(Self.shareBeforeReading * steps / (steps + 60))
    }

    /// - Parameter fraction: how many of the project's pages have been read, 0…1.
    func pagesRead(_ fraction: Double) {
        let start = readingStart ?? progress.fractionCompleted
        readingStart = start
        show(max(progress.fractionCompleted, start + (1 - start) * fraction))
    }

    private func show(_ fraction: Double) {
        progress.completedUnitCount = Int64(fraction * Double(Self.total))
        // Left to itself, this would be "300,000,000 of 1,000,000,000".
        progress.localizedAdditionalDescription = fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    /// Watches the imports of this app until it is cancelled.
    func followImports() async {
        var last = Work.done
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            let now = Work.done
            if now != last { somethingMoved() }
            last = now
        }
    }

    /// What changes whenever an import gets something done.
    struct Work: Equatable {
        let pagesRendered: Int
        let pagesRead: Double
        /// Pages put into their projects.
        let insertions: Int

        static var done: Work {
            let pipeline = ProjectImportPipeline.shared
            return Work(
                pagesRendered: PDFImportService.renderedPageCount,
                pagesRead: pipeline.progress,
                insertions: pipeline.activities.values.reduce(0) { $0 + $1.structureVersion }
            )
        }
    }
}

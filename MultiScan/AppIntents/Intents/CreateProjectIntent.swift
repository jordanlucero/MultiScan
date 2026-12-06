//
//  CreateProjectIntent.swift
//  MultiScan
//
//  "Start New Project": builds a project from images/PDFs handed in by Shortcuts or Siri and runs OCR through the same pipeline the Home screen uses. OCR of a long PDF easily exceeds the default intent time limit, so this is a `LongRunningIntent` reporting per-page progress.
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

    @Parameter(title: "Name", description: "Project name. Defaults to the folder or file name.")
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
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }

        let files = self.files
        let requestedName = self.name
        let progress = self.progress

        // No one to ask "which model?" here: the engine is the one the shortcut names, or what Settings says. A model the shortcut names is used or the action fails — before anything is imported — so a project is never quietly read by something else. (Once it is running, a model that stops answering is handled as in any import: those pages keep Apple Vision's text and say why.)
        let settings = OCREngineSettings.shared
        var configuration = settings.configuration
        if let model {
            guard let option = model.option(among: await settings.engineOptions()) else {
                throw CreateProjectError.modelUnavailable(model.name)
            }
            configuration = settings.configuration(choosing: option)
        }
        let engine = EngineChoice(configuration: configuration)

        let (projectID, omissions): (UUID, [String]) = try await performBackgroundTask { @MainActor @Sendable in
            // `stageFiles` is `@concurrent`, so the copy/write loop runs off the main actor.
            let urls = try await Self.stageFiles(files, in: stagingDirectory)

            let pipeline = ProjectImportPipeline.shared
            let trimmedName = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var omissions: [String] = []
            var total: Int64 = 1

            // The files are read — a PDF rendered — when this project's turn in the import queue comes, like every other import: rendered on arrival, a Shortcut's PDF went through beside whatever was already importing.
            let projectID = try await pipeline.importQueuedProject(
                placeholderName: trimmedName.isEmpty ? nil : trimmedName,
                engine: engine,
                onPageProgress: { fraction in
                    progress.completedUnitCount = Int64((fraction * Double(total)).rounded(.down))
                }
            ) {
                let prepared = try await pipeline.prepare(urls: urls) { estimate in
                    progress.totalUnitCount = Int64(max(estimate, 1))
                }
                guard !prepared.images.isEmpty else { throw CreateProjectError.nothingToScan }
                // A PDF that came in without some of its pages: said in the result, as it is in the app.
                omissions = prepared.failures.map { "\($0.fileName): \($0.message)" }

                total = Int64(prepared.images.count)
                progress.totalUnitCount = total

                // Only a placeholder name may be replaced by the model's suggestion; a Shortcut that named the project keeps its name.
                let chosenName = trimmedName.isEmpty ? prepared.suggestedName : trimmedName
                return ProjectImportPipeline.QueuedInput(
                    name: chosenName ?? ProjectImportPipeline.defaultProjectName(),
                    images: prepared.images,
                    allowsAutomaticTitle: chosenName == nil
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
            dialog: IntentDialog("Created “\(entity.name)” with \(entity.pageCount) pages. \(omissions.joined(separator: " "))")
        )
    }

    /// Copies the incoming `IntentFile`s into a staging directory. Plain disk I/O — `@concurrent` so a large PDF handed in by Shortcuts doesn't block the main actor.
    @concurrent
    private nonisolated static func stageFiles(_ files: [IntentFile], in directory: URL) async throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var urls: [URL] = []
        var stagedNames: [String] = []
        for (index, file) in files.enumerated() {
            // The filename is whatever the shortcut made it. It becomes one path component of the staging directory (never a way out of it), and its own: two files that share a name — two photos called "image.jpg" is ordinary in Shortcuts — used to fail the run with "file exists", or, handed over as data, quietly replace one another and come in as the same page twice.
            var safeName = SharedImportInbox.safeFileName(file.filename, fallback: "file-\(index + 1)")
            // The import goes by what a file *is*, which on disk is its extension. A file handed over without one ("Scan") was passed by as unsupported.
            if (safeName as NSString).pathExtension.isEmpty, let fileExtension = file.type?.preferredFilenameExtension {
                safeName += "." + fileExtension
            }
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

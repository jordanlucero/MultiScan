//
//  SharedImportCoordinator.swift
//  MultiScan
//
//  App side of the share sheet: turns batches the share extension staged in `SharedImportInbox` into projects, through the same `ProjectImportPipeline` the Home screen and "Start New Project" intent use.
//
//  Reconcile, don't hook — `drain()` is safe to call from any trigger (launch, foregrounding, the extension's Darwin notification): it queues the batches it hasn't queued yet and returns.
//
//  **A batch is announced the moment it is found; the pipeline's queue does the waiting.** Announcing is everything the person sees: Home comes forward, the project's placeholder card appears, and — with "Always ask which model to use" on — the question is asked. The coordinator used to import one batch at a time itself and only looked at the next when the last page of the one before had been read, so something shared during another share's import showed nothing at all, and then pulled the person out of whatever they were reading, back to Home and into the question, whenever that import happened to end. The batch's *files* still aren't touched until its turn (see `importBatch`).
//

import Foundation
import Observation
import notify

@Observable
final class SharedImportCoordinator {
    static let shared = SharedImportCoordinator()

    /// A shared batch's files are being read, before its project card exists. (Home's placeholder card for it comes from the pipeline's queue, where the batch waits its turn.)
    private(set) var isPreparing = false

    /// What to say about batches the last run of the app never finished (`start`); cleared by the alert that shows it. An import that fails while the app runs is told about like Home's own, among `ProjectImportPipeline.notices`: this holds one message, and a second failure would replace one nobody has read yet.
    var errorMessage: String?

    /// The batches handed to the pipeline that haven't finished, by `Batch.id`. A batch stays in the inbox — unclaimed, so a quit loses nothing — until its turn in the import queue comes, and every pass in between finds it there again.
    private var queuedBatchIDs: Set<String> = []
    private var hasStarted = false

    private init() {}

    /// Starts listening for the share extension and imports anything already waiting. Called once the store is known to be usable (from `ContentView`), never from the recovery screen.
    func start() {
        guard !AppModelContainer.isHostingTestsOrCanvas else { return }
        // The pass at launch asks the same (`performPostLoadMaintenance`), but may not have come to it yet, and a batch can be waiting.
        guard AppModelContainer.checkForNewerData() else { return }
        if !hasStarted {
            hasStarted = true

            // A batch still claimed at launch means the previous run died importing it. Never retry it — that would crash every launch.
            if SharedImportInbox.discardInterruptedBatches() > 0 {
                errorMessage = String(localized: "MultiScan could not complete a recent import. Please try again.")
            }

            var token: Int32 = 0
            notify_register_dispatch(SharedImportInbox.didChangeNotificationName, &token, .main) { _ in
                MainActor.assumeIsolated { SharedImportCoordinator.shared.drain() }
            }
        }
        drain()
    }

    func drain() {
        // The store can become off limits while the app is running, when data from a newer version arrives. The extension's notification still gets here then, behind the recovery screen. What was shared stays in the inbox until the app has been updated.
        guard !AppModelContainer.isHostingTestsOrCanvas, AppModelContainer.isStoreUsable else { return }
        let found = SharedImportInbox.pendingBatches().filter { !queuedBatchIDs.contains($0.id) }
        guard !found.isEmpty else { return }
        queuedBatchIDs.formUnion(found.map(\.id))

        // The user just asked for a new project — show where it's appearing. Now, while that is what they are doing; not when the project's turn comes.
        AppRouter.shared.wantsHome = true

        // "Which model?" is asked here, once for the batches found together (several can be waiting when the app is opened), and says which projects it is about: this is the one question that isn't asked from the place the import was started.
        let engine = ProjectImportPipeline.shared.makeEngineChoice(subject: Self.questionSubject(forProjectsNamed: found.map(\.name)))

        // Oldest first. Each task runs straight through to its place in the pipeline's queue before the next one starts (main-actor tasks start in the order they were made), so the projects are made in the order they were shared.
        for batch in found {
            Task {
                await importBatch(batch, engine: engine)
                // Claimed and removed by now — or still there because it couldn't be claimed, in which case the next pass may try again.
                queuedBatchIDs.remove(batch.id)
            }
        }
    }

    /// What the "which model?" question is about, for the sheet that asks it: the names of the projects being made — those that have one (a single shared file names its project).
    nonisolated static func questionSubject(forProjectsNamed names: [String?]) -> String {
        let named = names
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { String(localized: "“\($0)”", comment: "A project's name in quotation marks, inside a sentence") }
        guard !named.isEmpty else {
            return String(localized: "MultiScan will use this model to read the items you shared.", comment: "Choose a Model sheet, share-sheet import: none of the projects has a name yet")
        }
        let list = named.formatted(.list(type: .and))
        guard named.count < names.count else {
            return String(localized: "MultiScan will use this model to read \(list).", comment: "Choose a Model sheet, share-sheet import; the placeholder is one or more project names in quotation marks")
        }
        return String(localized: "MultiScan will use this model to read \(list) and the other items you shared.", comment: "Choose a Model sheet, share-sheet import; the placeholder is one or more project names in quotation marks, and there are also projects without a name")
    }

    /// What to tell the user about things that were shared and that the extension had to leave out: the same alerts as for files dropped on Home. The files of a kind MultiScan can't read are named together, in one alert.
    nonisolated static func failures(for omissions: [SharedImportInbox.Omission]) -> [ProjectImportPipeline.ImportFailure] {
        var failures: [ProjectImportPipeline.ImportFailure] = []
        if let notice = ProjectImportPipeline.unsupportedFilesNotice(for: omissions.filter { $0.reason == nil }.map(\.name)) {
            // `isPartial` makes its first part the alert's title as it is, which here is the notice's own.
            failures.append(ProjectImportPipeline.ImportFailure(fileName: notice.title, message: notice.message, isPartial: true))
        }
        for omission in omissions {
            guard let reason = omission.reason else { continue }
            failures.append(ProjectImportPipeline.ImportFailure(fileName: omission.name, message: reason))
        }
        return failures
    }

    private func importBatch(_ pending: SharedImportInbox.Batch, engine: EngineChoice) async {
        let pipeline = ProjectImportPipeline.shared

        do {
            // The batch is claimed and read when the project's turn in the import queue comes, not before. Claimed and read up front, a batch that then waited behind a long import was already gone from the inbox, had no project yet and no journal entry — quitting the app in that time lost what was shared without a word. Waiting, it is simply still in the inbox at the next launch (and is asked about again then: an answer isn't kept across a quit).
            try await pipeline.importQueuedProject(placeholderName: pending.name, engine: engine) {
                // Asked again: the project may have waited in the queue for a long time.
                guard AppModelContainer.isStoreUsable, let batch = SharedImportInbox.claim(pending) else { return nil }
                // The scans are in hand when `prepare` returns: the batch has done its job. Left claimed until the last page was read, a quit in the middle of reading looked like "the import took the app down" at the next launch — an alert saying the import failed, about a project whose import the journal was resuming. A batch still claimed at launch only ever means the app died *preparing* it, which is what the alert is for. (Removing the files doesn't disturb scans read from them: see ImportScratch.swift.)
                defer { SharedImportInbox.remove(batch) }

                self.isPreparing = true
                defer { self.isPreparing = false }
                // One file that can't be read doesn't cost the rest of what was shared: it is left out and said so, as on Home.
                let prepared = try await pipeline.prepare(urls: batch.fileURLs, toleratingFailures: true, onEstimate: ProjectImportPipeline.announceEstimate)
                let failures = Self.failures(for: batch.omissions) + prepared.failures
                pipeline.report(failures)
                // Nothing usable, and the reason has been given above.
                if prepared.images.isEmpty, !failures.isEmpty { return nil }

                let chosenName = batch.name ?? prepared.suggestedName
                return ProjectImportPipeline.QueuedInput(
                    name: chosenName ?? ProjectImportPipeline.defaultProjectName(),
                    images: prepared.images,
                    allowsAutomaticTitle: chosenName == nil
                )
            }
        } catch is CancellationError {
            // The project was deleted while it was being read: that is the user stopping the import, not a failure to report.
        } catch ProjectImportPipeline.ImportError.notSaved(let project, let reason) {
            // The items were imported: the alert is about the project.
            pipeline.report(ProjectImportPipeline.ImportError.notSaved(project: project, reason: reason))
        } catch {
            if let name = pending.name {
                pipeline.report([ProjectImportPipeline.ImportFailure(fileName: name, message: error.localizedDescription)])
            } else {
                pipeline.report(error)
            }
        }
    }
}

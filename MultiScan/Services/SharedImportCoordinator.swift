//
//  SharedImportCoordinator.swift
//  MultiScan
//
//  App side of the share sheet: turns batches the share extension staged in `SharedImportInbox` into projects, through the same `ProjectImportPipeline` the Home screen and "Start New Project" intent use.
//
//  Reconcile, don't hook — `drain()` is safe to call from any trigger (launch, foregrounding, the extension's Darwin notification) and runs one pass at a time.
//

import Foundation
import Observation
import SwiftUI
import notify

@Observable
final class SharedImportCoordinator {
    static let shared = SharedImportCoordinator()

    /// A shared batch's files are being read, before its project card exists. (Home's placeholder card for it comes from the pipeline's queue, where the batch waits its turn.)
    private(set) var isPreparing = false

    /// Message of the most recent failed import; cleared by the alert that shows it.
    var errorMessage: String?

    private var isDraining = false
    private var needsAnotherPass = false
    private var hasStarted = false

    private init() {}

    /// Starts listening for the share extension and imports anything already waiting. Called once the store is known to be usable (from `ContentView`), never from the recovery screen.
    func start() {
        guard !AppModelContainer.isRunningTests else { return }
        if !hasStarted {
            hasStarted = true

            // A batch still claimed at launch means the previous run died importing it. Never retry it — that would crash every launch.
            if SharedImportInbox.discardInterruptedBatches() > 0 {
                errorMessage = String(localized: "MultiScan couldn’t finish importing the items you shared.")
            }

            var token: Int32 = 0
            notify_register_dispatch(SharedImportInbox.didChangeNotificationName, &token, .main) { _ in
                MainActor.assumeIsolated { SharedImportCoordinator.shared.drain() }
            }
        }
        drain()
    }

    func drain() {
        guard !AppModelContainer.isRunningTests else { return }
        guard !isDraining else {
            needsAnotherPass = true
            return
        }
        isDraining = true
        Task {
            repeat {
                needsAnotherPass = false
                for batch in SharedImportInbox.pendingBatches() {
                    await importBatch(batch)
                }
            } while needsAnotherPass
            isDraining = false
        }
    }

    private func importBatch(_ pending: SharedImportInbox.Batch) async {
        // The user just asked for a new project — show where it's appearing.
        AppRouter.shared.wantsHome = true

        let pipeline = ProjectImportPipeline.shared
        var pageCount = 0

        do {
            // The batch is claimed and read when the project's turn in the import queue comes, not before. Claimed and read up front, a batch that then waited behind a long import was already gone from the inbox, had no project yet and no journal entry — quitting the app in that time lost what was shared without a word. Waiting, it is simply still in the inbox at the next launch. (The app is in front for a share-sheet import, so it can ask which model to use, when Settings says to.)
            try await pipeline.importQueuedProject(placeholderName: pending.name, engine: pipeline.makeEngineChoice()) {
                guard let batch = SharedImportInbox.claim(pending) else { return nil }
                // The scans are in hand when `prepare` returns: the batch has done its job. Left claimed until the last page was read, a quit in the middle of reading looked like "the import took the app down" at the next launch — an alert saying the import failed, about a project whose import the journal was resuming. A batch still claimed at launch only ever means the app died *preparing* it, which is what the alert is for. (Removing the files doesn't disturb scans read from them: see ImportScratch.swift.)
                defer { SharedImportInbox.remove(batch) }

                self.isPreparing = true
                defer { self.isPreparing = false }
                // One file that can't be read doesn't cost the rest of what was shared: it is left out and said so, as on Home.
                let prepared = try await pipeline.prepare(urls: batch.fileURLs, toleratingFailures: true) { estimatedPageCount in
                    if estimatedPageCount > 0 {
                        AccessibilityNotification.Announcement(String(localized: "Processing \(estimatedPageCount) pages. This will take a few moments.")).post()
                    }
                }
                pipeline.report(prepared.failures)
                // Nothing usable, and the reason has been given above.
                if prepared.images.isEmpty, !prepared.failures.isEmpty { return nil }

                pageCount = prepared.images.count
                let chosenName = batch.name ?? prepared.suggestedName
                return ProjectImportPipeline.QueuedInput(
                    name: chosenName ?? ProjectImportPipeline.defaultProjectName(),
                    images: prepared.images,
                    allowsAutomaticTitle: chosenName == nil
                )
            }
            if pageCount > 0 {
                AccessibilityNotification.Announcement(String(localized: "Scan complete. \(pageCount) pages ready for review.")).post()
            }
        } catch is CancellationError {
            // The project was deleted while it was being read: that is the user stopping the import, not a failure to report.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

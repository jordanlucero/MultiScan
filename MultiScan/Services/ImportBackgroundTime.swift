//
//  ImportBackgroundTime.swift
//  MultiScan
//
//  Keeps an import going on iPhone and iPad while another app is in front or the screen is locked. The Mac needs none of this.
//
//  iOS suspends an app moments after it leaves the front, and a model reads a page in seconds to tens of seconds: a long import only got done while somebody kept touching the screen.
//
//  - **A continued processing task** (`BGContinuedProcessingTask`) is what the system has for work a person started. It is asked for when an import is queued, one for the whole queue, and the system shows its progress in a Live Activity with a button to stop it. An import picked up again at launch doesn't ask, because nobody has just started it. Start New Project has time of its own (`LongRunningIntent`), and asks for nothing while the app isn't in front.
//  - **Without one** (the system refused, hasn't started it yet, or has ended it) the import goes on for as long as the app is in front, and the screen is kept from locking by itself meanwhile.
//  - **When the time is up** the import isn't cancelled, also not when someone pressed Stop there: the system doesn't say which it was, and cancelling a new project deletes it. The app is suspended, and the import goes on when it is opened again. To stop an import for good, the project is deleted.
//
//  ## Pages read while the app wasn't in front
//  Behind another app a model can fail for reasons that have nothing to do with the page: the system's own model has a budget there (`LanguageModelError.rateLimited`), and a request that was suspended comes back broken. Taken at its word, that is a page with Apple Vision's text, and after three of them the model isn't asked again for the rest of the import. So the import waits until the app is in front, or for a moment, and reads that page again (`AppPresence`, used by `ProjectImportPipeline`). What happens in front counts.
//
//  ⚠️ Not yet tried on a device; the simulator refuses every task. If the log says that a device does too ("not permitted"), check that `BGTaskSchedulerPermittedIdentifiers` in Info.plist still has `identifierPrefix` with an asterisk. The task asks for no background GPU: that takes an entitlement, and Apple Vision and the system's model aren't documented to need it.
//

import Foundation
#if os(iOS)
import BackgroundTasks
import UIKit
import os
#endif

/// Whether the app is in front, as far as an import cares. The default is the Mac's answer: always.
struct AppPresence {
    /// How many times the app has left the front since it was started.
    var departures: () -> Int = { 0 }
    var isInFront: () -> Bool = { true }
    /// Returns when the app is in front again, or after a while: the model may work again before that.
    var waitForReturn: () async throws -> Void = {}

    /// This app's.
    static var live: AppPresence {
        #if os(iOS)
        guard !AppModelContainer.isHostingTestsOrCanvas else { return AppPresence() }
        return AppPresence(
            departures: { ImportBackgroundTime.shared.departures },
            isInFront: { ImportBackgroundTime.shared.isInFront },
            waitForReturn: { try await ImportBackgroundTime.shared.waitForReturn() }
        )
        #else
        return AppPresence()
        #endif
    }
}

/// How far the import queue has got, as one bar: every job is an equal part of it.
///
/// Before its pages are read, a job has its files read and its pages put in place, which can take minutes and has no known size. The system ends a task whose progress stands still, so whatever gets done moves the bar on a little, by less the nearer it comes to the end of that job's part. It never goes back, also when another import joins the queue.
nonisolated struct ImportQueueProgress {
    private(set) var fraction = 0.0

    /// - Parameters:
    ///   - reading: how much of the running job's pages has been read, 0…1.
    ///   - somethingGotDone: since the last call, of any kind.
    mutating func update(finishedJobs: Int, jobs: Int, reading: Double, somethingGotDone: Bool) {
        guard jobs > 0 else { return }
        let read = (Double(finishedJobs) + min(max(reading, 0), 1)) / Double(jobs)
        if read > fraction {
            fraction = min(read, 1)
        } else if somethingGotDone {
            let end = Double(finishedJobs + 1) / Double(jobs)
            fraction += max(0, end - fraction) * 0.0005
        }
    }
}

#if os(iOS)
final class ImportBackgroundTime: NSObject {
    static let shared = ImportBackgroundTime()

    /// With an asterisk after it, this is in Info.plist (`BGTaskSchedulerPermittedIdentifiers`). Each request adds something of its own: registering the same identifier twice ends the app.
    private static let identifierPrefix = "co.jservices.MultiScan.import."
    /// Small enough units that the smallest step is one.
    private static let progressUnits: Int64 = 1_000_000_000

    private let logger = Logger(subsystem: "co.jservices.MultiScan", category: "ImportBackgroundTime")

    /// The jobs since the queue was last empty.
    private var jobs = 0
    private var finishedJobs = 0
    private var progress = ImportQueueProgress()
    private var lastWork = NewProjectProgress.Work.done
    private var watch: Task<Void, Never>?

    /// The request the system hasn't answered yet.
    private var requested: String?
    private var task: BGContinuedProcessingTask?

    private(set) var departures = 0

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(appLeftTheFront), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func appLeftTheFront() {
        departures += 1
    }

    var isInFront: Bool { UIApplication.shared.applicationState != .background }

    func waitForReturn() async throws {
        let end = ContinuousClock.now + .seconds(120)
        while !isInFront, ContinuousClock.now < end {
            try await Task.sleep(for: .seconds(1))
        }
    }

    // MARK: The queue

    /// - Parameter byUser: somebody has just started this import.
    func jobWasQueued(byUser: Bool) {
        jobs += 1
        if watch == nil {
            watch = Task {
                while !Task.isCancelled {
                    update()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        if byUser, isInFront, task == nil, requested == nil { requestTask() }
    }

    func jobEnded() {
        finishedJobs += 1
        guard finishedJobs >= jobs else { return }
        jobs = 0
        finishedJobs = 0
        progress = ImportQueueProgress()
        watch?.cancel()
        watch = nil
        UIApplication.shared.isIdleTimerDisabled = false

        if let requested { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: requested) }
        requested = nil
        task?.progress.completedUnitCount = Self.progressUnits
        task?.setTaskCompleted(success: true)
        task = nil
    }

    private func update() {
        let work = NewProjectProgress.Work.done
        progress.update(finishedJobs: finishedJobs, jobs: jobs, reading: ProjectImportPipeline.shared.activities.isEmpty ? 0 : work.pagesRead, somethingGotDone: work != lastWork)
        lastWork = work
        showProgress()

        // Not while the import waits for somebody who may have put the phone down: for the answer to "which model?", or for an update of the app.
        let isWorking = ProjectImportPipeline.shared.engineRequest == nil && AppModelContainer.isStoreUsable
        UIApplication.shared.isIdleTimerDisabled = task == nil && isWorking
    }

    // MARK: The system's task

    private func requestTask() {
        let identifier = Self.identifierPrefix + UUID().uuidString
        let isPermitted = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            ImportBackgroundTime.shared.taskBegan(task)
        }
        guard isPermitted else {
            logger.error("The task identifier isn't permitted by Info.plist")
            return
        }
        requested = identifier
        let title = String(localized: "Importing Pages", comment: "Title of the Live Activity iOS shows while an import goes on in the background")
        let subtitle = self.subtitle
        Task {
            do {
                try await Self.submit(identifier, title: title, subtitle: subtitle)
            } catch {
                logger.notice("No background time: \(error.localizedDescription, privacy: .public)")
                if requested == identifier { requested = nil }
            }
        }
    }

    /// Off the main actor, as the documentation asks.
    @concurrent
    private nonisolated static func submit(_ identifier: String, title: String, subtitle: String) async throws {
        try await BGTaskScheduler.shared.submitTaskRequest(BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle))
    }

    private func taskBegan(_ begun: BGTask) {
        // The imports can have ended before the system got round to it.
        guard begun.identifier == requested, let begun = begun as? BGContinuedProcessingTask else {
            begun.setTaskCompleted(success: true)
            return
        }
        requested = nil
        task = begun
        let identifier = begun.identifier
        // Called on a queue of the system's.
        begun.expirationHandler = { @Sendable in
            Task { @MainActor in ImportBackgroundTime.shared.timeIsUp(for: identifier) }
        }
        begun.progress.totalUnitCount = Self.progressUnits
        showProgress()
    }

    /// See the file comment for why the import isn't cancelled.
    private func timeIsUp(for identifier: String) {
        guard let task, task.identifier == identifier else { return }
        task.setTaskCompleted(success: false)
        self.task = nil
    }

    private func showProgress() {
        guard let task else { return }
        task.progress.completedUnitCount = Int64(progress.fraction * Double(Self.progressUnits))
        let subtitle = self.subtitle
        if task.subtitle != subtitle { task.updateTitle(task.title, subtitle: subtitle) }
    }

    /// Jobs run one at a time, so there is one activity at most.
    private var subtitle: String {
        guard let activity = ProjectImportPipeline.shared.activities.values.first, activity.phase == .reading else {
            return String(localized: "Preparing…", comment: "Import status before the first page is being read")
        }
        return String(localized: "Pages read: \(activity.completedCount) of \(activity.totalCount)", comment: "Subtitle of the Live Activity iOS shows while an import goes on in the background")
    }
}
#endif

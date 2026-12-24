//
//  CloudSyncMonitor.swift
//  MultiScan
//
//  Knows when iCloud is *downloading* into the store, so Home can say which projects are still arriving, and so that what a download brought is looked at when it has ended (`AppModelContainer.downloadDidEnd`).
//
//  SwiftData's CloudKit mirroring is `NSPersistentCloudKitContainer` underneath, and that posts `eventChangedNotification` for each setup / import / export it runs, with a start date and — once it is over — an end date. An import event that has started and not ended is a download in progress. That is all this tracks: exports (uploads) and setup say nothing about data on its way in, and are ignored.
//
//  The notification is store-wide, not per project. `Document.isAwaitingCloudData` supplies the other half: a project whose own records say it isn't complete yet. Home shows its spinner only when both are true, so it doesn't spin on every contact with iCloud and doesn't spin on a project that already has everything.
//
//  Like the Spotlight indexer's remote-change observer, this is a deliberate use of a Core Data notification: SwiftData has no public equivalent.
//

import CoreData
import Foundation
import Observation

@Observable
final class CloudSyncMonitor {
    static let shared = CloudSyncMonitor()

    /// UserDefaults key for when iCloud last *finished* bringing changes down to this device without an error. `SchemaValidationService.mayHeal` reads it: proof that sync was working, which is what tells a project that has stopped arriving from a device that was offline.
    nonisolated static let lastSuccessfulImportKey = "multiScanLastSuccessfulCloudImport"

    /// A CloudKit import (records coming down into the local store) is running.
    private(set) var isDownloading = false

    /// Import events that have started and not finished.
    private var activeImports: Set<UUID> = []
    private var isStarted = false

    private init() {}

    /// Starts listening. Called at launch, before there is a window: the app can be started in the background by a shortcut, and a download can start before the first window is up. A no-op with iCloud sync off (nothing ever posts) and under tests.
    func start() {
        guard !isStarted, !AppModelContainer.isHostingTestsOrCanvas else { return }
        isStarted = true

        NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification,
            object: nil,
            queue: nil
        ) { notification in
            // Posted on CloudKit's own queue: take the three values needed and bring only those to the main actor.
            guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey] as? NSPersistentCloudKitContainer.Event,
                  event.type == .import else { return }
            let identifier = event.identifier
            let isRunning = event.endDate == nil
            let finishedAt = event.succeeded ? event.endDate : nil
            Task { @MainActor in
                CloudSyncMonitor.shared.record(importEvent: identifier, isRunning: isRunning, finishedAt: finishedAt)
            }
        }
    }

    private func record(importEvent identifier: UUID, isRunning: Bool, finishedAt: Date?) {
        if isRunning {
            activeImports.insert(identifier)
        } else {
            activeImports.remove(identifier)
        }
        // Not once the store is off limits: the user may have deleted it by then, and this with it (`AppModelContainer.resetStore`).
        if let finishedAt, AppModelContainer.isStoreUsable {
            UserDefaults.standard.set(finishedAt, forKey: Self.lastSuccessfulImportKey)
        }
        let downloading = !activeImports.isEmpty
        if downloading != isDownloading { isDownloading = downloading }
        if !isRunning { AppModelContainer.downloadDidEnd() }
    }
}

extension Document {
    /// Whether this project's own records show that part of it hasn't reached this device: the project says it has more pages than are here, or a separated page is here without the scan it shows.
    ///
    /// CloudKit delivers `Document`, `Page`, and `SharedScan` records separately and in no guaranteed order, so both gaps are ordinary while a project is syncing down. A `Page` record carries its image and text with it, so a page that is present is complete. Stored columns and relationship faults only — no image is read.
    var isAwaitingCloudData: Bool {
        let pages = lightweightPages()
        if totalPages > pages.count { return true }
        return pages.contains { $0.splitPosition != 0 && $0.sharedScan == nil }
    }
}

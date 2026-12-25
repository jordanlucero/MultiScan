//
//  StoreSaving.swift
//  MultiScan
//
//  Saving on the main context, for the many places that have no one to hand an error to.
//
//  A save can fail (the disk is full, the store is damaged). Written as `try? context.save()`, that went by without a trace: the interface goes on showing the change, which is still in memory, and it is gone after the app quits. `saveOrReport()` keeps the error where the interface can show it, for as long as it matters. A failed save loses nothing by itself: the changes stay in the context and the next save tries them again, so one that works ends the problem.
//
//  Most changes aren't saved by the code that makes them but by the context, a while later (autosave), which tells nobody when that fails. `StoreSaveStatus.follow(_:)` notices, so the whole app is covered and a command needs no save of its own.
//
//  The user is told by `SaveFailureBar`, and on the Mac once more when quitting (`QuitGuard`).
//
//  ## What not to do about a failed save (tried on macOS 27.4)
//  - **Don't call `rollback()`.** Memory looks right afterwards, but the next save still writes the changes that failed, deletions included, and what is in the store is no longer what is on screen.
//  - **Don't insert anything when the store may not take it.** A model that was waiting to be inserted when a save failed is inserted twice by the next one that works, and deleting it before then doesn't help. Edits and deletions are only tried again. So an operation that inserts pages asks first (`canBeWritten(with:)`), which finds out with an edit that changes nothing.
//
//  ## Data from a newer version of the app
//  It can arrive while something is under way that writes when it is done, such as a page being read by a model (`AppModelContainer.isStoreUsable`). From then on nothing is saved here, and `canBeWritten(with:)` says no, which ends such an operation before it changes anything.
//
//  Code that can stop and say what went wrong (an import, an intent, combining projects) goes on using `try context.save()`.
//

import Foundation
import Observation
import SwiftData
import os

/// Whether the last save on the main context worked. One for the whole app, because there is one main context.
@Observable
final class StoreSaveStatus {
    static let shared = StoreSaveStatus()

    /// Why the last save failed, in the system's words. `nil` from the next save that works.
    private(set) var failure: String?

    @ObservationIgnored private let logger = Logger(subsystem: "co.jservices.MultiScan", category: "StoreSaving")

    fileprivate func record(_ error: (any Error)?) {
        if let error { logger.error("Saving failed: \(error.localizedDescription, privacy: .public)") }
        // Most saves work and change nothing here; whoever watches isn't to be told each time.
        let failure = error?.localizedDescription
        if failure != self.failure { self.failure = failure }
    }

    // MARK: The context's own saves

    /// A save of `saveOrReport()` is being made. It says itself how that went.
    @ObservationIgnored fileprivate var isReportedSaveUnderWay = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// Watches what `context`, the main context, saves by itself. A save that begins and doesn't finish (`willSave` without a `didSave`, tried with autosave on macOS 27.4) has failed: the changes are still there a moment later. It is then made again with `saveOrReport()`, which learns the reason. A save that works ends the problem, whoever made it.
    func follow(_ context: ModelContext) {
        followed = context
        let center = NotificationCenter.default
        // The main context saves on the main actor.
        observers = [
            center.addObserver(forName: ModelContext.willSave, object: context, queue: nil) { [weak self] _ in
                if Thread.isMainThread { MainActor.assumeIsolated { self?.contextWillSave() } }
            },
            center.addObserver(forName: ModelContext.didSave, object: context, queue: nil) { [weak self] _ in
                if Thread.isMainThread { MainActor.assumeIsolated { self?.record(nil) } }
            }
        ]
    }

    @ObservationIgnored private weak var followed: ModelContext?

    private func contextWillSave() {
        guard !Self.shared.isReportedSaveUnderWay else { return }
        // In the next turn the save has ended, one way or the other.
        Task {
            if let followed, followed.hasChanges { followed.saveOrReport() }
        }
    }
}

extension ModelContext {
    /// Saves, and notes in `StoreSaveStatus` whether it worked. For the main context. Does nothing once the store is off limits.
    /// - Parameter isStoreUsable: whether anything may be written. Tests pass their own answer.
    /// - Returns: whether the changes are in the store now.
    @discardableResult
    func saveOrReport(isStoreUsable: Bool = AppModelContainer.isStoreUsable) -> Bool {
        guard isStoreUsable else { return false }
        StoreSaveStatus.shared.isReportedSaveUnderWay = true
        defer { StoreSaveStatus.shared.isReportedSaveUnderWay = false }
        do {
            try save()
            StoreSaveStatus.shared.record(nil)
            return true
        } catch {
            StoreSaveStatus.shared.record(error)
            ProjectLibrary.saveFailed(on: self)
            return false
        }
    }

    /// Whether the store takes a save right now, found out by making one: `document`'s row is written as it is, and everything that was waiting is saved with it. (A save with nothing to write always works.) See the top of the file for what this is for.
    func canBeWritten(with document: Document, isStoreUsable: Bool = AppModelContainer.isStoreUsable) -> Bool {
        guard isStoreUsable else { return false }
        // The whole row is written. As this object has it, that would take back what another device has changed, a new name for one.
        document.refetch()
        let name = document.name
        document.name = name
        return saveOrReport()
    }

    /// Whether the volume the store is on has room for that much more. **Ask before giving a record a big image to store**, or anything else of more than about 100 KB. Core Data writes it to a file of its own, and when that file can't be written it doesn't fail the save: it raises an exception, which Swift can't catch, and the app ends. (Failing to write the database itself is an ordinary error.)
    ///
    /// A store in memory, or a volume that doesn't say, always has room.
    /// - Parameter largest: the biggest single image among those bytes. Left out, they are taken to be one image.
    func hasRoom(forBytes bytes: Int, largest: Int? = nil) -> Bool {
        guard bytes > 0, let configuration = container.configurations.first, !configuration.isStoredInMemoryOnly,
              case let folder = configuration.url.deletingLastPathComponent() else { return true }
        let needed = Self.roomNeeded(forBytes: bytes, largest: largest ?? bytes)
        // What is free as it is comes first: nearly always enough, and known at once. What the system would clear takes 6 ms to find out, and this is asked at every save of typed text.
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity, free > needed { return true }
        guard let available = Self.availableCapacity(at: folder) else { return true }
        return available > needed
    }

    /// The bytes themselves, and to spare the largest image once more and a little for the database. What Core Data needs beyond the bytes doesn't grow with their number: between 2.5 and 4 MB for one image of 6 MB, for ten of them and for twenty of 3 MB, each saved in one go on an almost full disk (macOS 27.4). So don't ask for twice the sum: bringing back 3 GB of deleted pages was refused with 5 GB free.
    nonisolated static func roomNeeded(forBytes bytes: Int, largest: Int) -> Int64 {
        Int64(bytes) + Int64(largest) + 4_000_000
    }

    /// What the user can still store there: counts what the system would clear to make room for it. Not every kind of volume knows that figure (it is 0 there).
    private static func availableCapacity(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let capacity = values?.volumeAvailableCapacityForImportantUsage, capacity > 0 { return capacity }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }
}

//
//  ImageOptimizer.swift
//  MultiScan
//
//  Home's **Optimize Images…**: re-encodes the scans of whole projects as HEIC, one project after another (`optimizeStoredImage()` does one image, and says which are left alone).
//
//  One for the whole app and not part of `HomeView`, which is made anew each time a project is closed: a long pass would then go on unseen, and nothing would stop a second one over the same project. A project asked for while another is being optimized waits its turn, and its card shows a spinner from the moment it was asked for until it is done.
//

import Foundation
import Observation
import SwiftData

@Observable
final class ImageOptimizer {
    static let shared = ImageOptimizer()

    /// The projects asked for and not finished yet, the one being optimized included.
    private var projects: [Document] = []
    @ObservationIgnored private var isRunning = false

    /// Whether `document` is being optimized or waiting for it.
    func isOptimizing(_ document: Document) -> Bool {
        projects.contains { $0 === document }
    }

    /// Optimizes the images of `documents`, after those already asked for. The user has been told that the originals are replaced.
    func optimize(_ documents: [Document]) {
        projects += documents.filter { !isOptimizing($0) }
        guard !isRunning else { return }
        isRunning = true
        Task { await run() }
    }

    private func run() async {
        while !projects.isEmpty {
            // A project can have been deleted while it waited. One that is being imported into meanwhile lets the others go first: the import owns its pages until it ends.
            projects.removeAll { !$0.isLive }
            guard let document = projects.first(where: { !ProjectImportPipeline.shared.isImporting($0) }) else {
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            await optimizeImages(of: document)
            projects.removeAll { $0 === document }
        }
        // In the turn that found nothing left, so that nothing asked for since is missed.
        isRunning = false
    }

    /// ⚠️ Each image is a wait, and the project stays usable meanwhile: it can be deleted, a page of it can be deleted, a scan separated or rejoined, the project combined with another. So every page and scan is checked before it is touched — a deleted one traps — and what was saved is taken off the storage figure of the project it is in by then. (`optimizeStoredImage` saves each image as it goes, and keeps none of them in memory.)
    ///
    /// The project is looked up again before its figure is changed, and saved at once. A save writes its whole row, with the name this object has, and the project may have been renamed on another device in the meantime. Looking it up only helps while the object has no unsaved changes, so what was saved is added up out here (`SavedBytes`) and put into the figure once a second: at each image it was a second save for every one. Whoever quits the app in between has a figure that is a second's worth of images too high.
    private func optimizeImages(of document: Document) async {
        guard document.existsInStore, let context = document.modelContext else { return }
        // Both lists now: the project may be gone by the time the pages are done. Scans shared by separated pages are stored once, on their own records.
        let pages = document.unwrappedPages
        let scans = document.unwrappedSharedScans
        var savedBytes = SavedBytes()
        for page in pages where page.isLive {
            let saved = await page.optimizeStoredImage()
            if saved > 0, page.isLive { savedBytes.add(saved, for: page, in: page.document) }
            savedBytes.takeOffWhenDue(in: context)
        }
        for scan in scans where scan.isLive {
            let saved = await scan.optimizeStoredImage()
            if saved > 0, scan.isLive { savedBytes.add(saved, for: scan, in: scan.document) }
            savedBytes.takeOffWhenDue(in: context)
        }
        savedBytes.takeOff(in: context)
    }
}

/// What optimizing images has saved and no project's storage figure says yet.
struct SavedBytes {
    /// With the page or scan each was saved on, which can move to another project meanwhile (Combine), and the figure with it.
    private var waiting: [(project: Document, projectNow: () -> Document?, bytes: Int64)] = []
    private var lastTime = ContinuousClock.now

    mutating func add(_ bytes: Int64, for page: Page, in project: Document?) {
        guard let project else { return }
        waiting.append((project, { page.existsInStore ? page.document : nil }, bytes))
    }

    mutating func add(_ bytes: Int64, for scan: SharedScan, in project: Document?) {
        guard let project else { return }
        waiting.append((project, { scan.existsInStore ? scan.document : nil }, bytes))
    }

    mutating func takeOffWhenDue(in context: ModelContext) {
        if ContinuousClock.now - lastTime >= .seconds(1) { takeOff(in: context) }
    }

    /// Puts it into the figures. A project that has been deleted since has none.
    mutating func takeOff(in context: ModelContext) {
        lastTime = .now
        guard !waiting.isEmpty else { return }
        var totals: [ObjectIdentifier: (project: Document, bytes: Int64)] = [:]
        for (project, projectNow, bytes) in waiting {
            // One that was deleted since took off what its image had come down to. The rest is still in the figure of the project it was in.
            let project = projectNow() ?? project
            totals[ObjectIdentifier(project), default: (project, 0)].bytes += bytes
        }
        waiting = []
        for (project, bytes) in totals.values where project.existsInStore {
            project.refetch()
            project.adjustStorageSize(by: -bytes)
        }
        context.saveOrReport()
    }
}

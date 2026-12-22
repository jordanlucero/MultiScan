//
//  PageArchive.swift
//  MultiScan
//
//  A page as plain values — what makes **deleting pages** and **rejoining separated pages** undoable.
//
//  ## Why values
//  Both operations delete `Page` models (and sometimes the `SharedScan` behind them). A deleted model can't be un-deleted, and keeping it alive detached from its project would leave an orphan page in the store — which the launch-time integrity pass quarantines and which syncs to other devices as one. So the deletion is real and immediate, and what Undo needs is kept beside it: every stored field of the page, its illustrations, and the scan it showed, in a `PageStructureRecord`. Undo builds the pages again from that (`PageArchiveService.restore`); Redo simply performs the operation again.
//
//  A restored page is a new row: it has a new `PersistentIdentifier`, and the **same `Page.uuid`** — the identity everything durable goes by (printed-numbering anchors, Spotlight, deep links, saved shortcuts). Whatever refers to pages across an undo therefore names them by `uuid`.
//
//  ## Memory
//  Scans are megabytes each, and a record lives for as long as its action can be undone (until the project is closed). Their bytes are moved out of the heap into mapped, already-unlinked scratch files (`ImportScratch.spilled`) — the storage goes when the record does.
//
//  ## What restoring leaves alone
//  Only the pages of the record are written. Pages that were never part of the operation keep everything — except for the two things an operation can hand to a neighbor: a chapter mark (a deleted chapter-opening page gives its mark to the page after it) and a printed-numbering anchor. Those are put back only where they still are as the operation left them, so an edit made since is never undone along with it.
//

import Foundation
import SwiftData
import CoreGraphics

// MARK: - Archives

/// An artwork capture's stored fields.
nonisolated struct CaptureArchive: Sendable {
    let uuid: UUID
    var createdAt: Date
    var lastModified: Date
    var imageData: Data?
    var thumbnailData: Data?
    var normalizedRect: CGRect
    var pixelWidth: Int
    var pixelHeight: Int
    var isDraft: Bool
    var caption: String?

    init(_ capture: PageCapture) {
        // A capture from before identities were assigned gets one now: the page's text refers to it by this.
        if capture.uuid == nil { capture.uuid = UUID() }
        uuid = capture.uuid ?? UUID()
        createdAt = capture.createdAt
        lastModified = capture.lastModified
        imageData = capture.imageData.map(ImportScratch.spilled)
        thumbnailData = capture.thumbnailData
        normalizedRect = capture.normalizedRect
        pixelWidth = capture.pixelWidth
        pixelHeight = capture.pixelHeight
        isDraft = capture.isDraft
        caption = capture.caption
    }

    func apply(to capture: PageCapture) {
        capture.uuid = uuid
        capture.createdAt = createdAt
        capture.lastModified = lastModified
        if capture.imageData == nil { capture.imageData = imageData }
        if capture.thumbnailData == nil { capture.thumbnailData = thumbnailData }
        capture.normalizedRect = normalizedRect
        capture.pixelWidth = pixelWidth
        capture.pixelHeight = pixelHeight
        capture.isDraft = isDraft
        capture.caption = caption
    }
}

/// The scan separated pages share. Its bytes are kept only when the operation removes the scan itself (every page showing it is part of the record); a scan that stays in the project is found again by identity.
nonisolated struct SharedScanArchive: Sendable {
    let uuid: UUID
    var createdAt: Date
    var originalFileName: String?
    var imageData: Data?
}

/// Every stored field of a page.
nonisolated struct PageArchive: Sendable {
    let uuid: UUID
    /// The page's identity in the store when it was archived. A page made again gets a new one; `PageArchiveService.Outcome.identityChanges` says which, for whoever still holds the old.
    let persistentID: PersistentIdentifier
    var pageNumber: Int
    var createdAt: Date
    var lastModified: Date
    var isDone: Bool
    var thumbnailData: Data?
    var boundingBoxesData: Data?
    var rotation: Int
    var increaseContrast: Bool
    var increaseBlackPoint: Bool
    var originalFileName: String?
    var imageData: Data?
    var richTextData: Data?
    var plainText: String
    var plainTextUpdatedAt: Date?
    var visionLayoutData: Data?
    var visionTranscript: String?
    var ocrEngine: String?
    var sectionTitle: String?
    var sectionTitleIsAutomatic: Bool
    var splitPosition: Int
    var sharedScanID: UUID?
    var imageCrop: CGRect?
    var recognitionStateRaw: Int
    var captures: [CaptureArchive]

    init(_ page: Page) {
        if page.uuid == nil { page.uuid = UUID() }
        uuid = page.uuid ?? UUID()
        persistentID = page.persistentModelID
        pageNumber = page.pageNumber
        createdAt = page.createdAt
        lastModified = page.lastModified
        isDone = page.isDone
        thumbnailData = page.thumbnailData
        boundingBoxesData = page.boundingBoxesData
        rotation = page.rotation
        increaseContrast = page.increaseContrast
        increaseBlackPoint = page.increaseBlackPoint
        originalFileName = page.originalFileName
        imageData = page.imageData.map(ImportScratch.spilled)
        richTextData = page.richTextData
        plainText = page.plainText
        plainTextUpdatedAt = page.plainTextUpdatedAt
        visionLayoutData = page.visionLayoutData
        visionTranscript = page.visionTranscript
        ocrEngine = page.ocrEngine
        sectionTitle = page.sectionTitle
        sectionTitleIsAutomatic = page.sectionTitleIsAutomatic
        splitPosition = page.splitPosition
        if let scan = page.sharedScan {
            if scan.uuid == nil { scan.uuid = UUID() }
            sharedScanID = scan.uuid
        }
        imageCrop = page.imageCrop
        recognitionStateRaw = page.recognitionStateRaw
        captures = page.unwrappedCaptures.map(CaptureArchive.init)
    }

    var chapterMark: ChapterMark? {
        guard let sectionTitle, !sectionTitle.isEmpty else { return nil }
        return ChapterMark(title: sectionTitle, isAutomatic: sectionTitleIsAutomatic)
    }
}

/// A chapter mark the operation moved onto (or off) a page that stayed in the project.
nonisolated struct ChapterMarkChange: Sendable, Equatable {
    var before: ChapterMark?
    var after: ChapterMark?
}

/// What an operation that removes pages keeps so that it can be undone: the pages it touched as they were, the scans they showed, and what it changed on the pages around them.
nonisolated struct PageStructureRecord: Sendable {
    /// The pages the operation removes or rewrites, as they were before it.
    var pages: [PageArchive]
    var scans: [SharedScanArchive]

    /// The project's printed-numbering plan before the operation and after it.
    var numberingBefore: PrintedNumberingPlan?
    var numberingAfter: PrintedNumberingPlan?

    /// Chapter marks on pages *outside* the record that the operation changed, by `Page.uuid`.
    var markChanges: [UUID: ChapterMarkChange] = [:]

    /// Every page's chapter mark before the operation — only until `finish` has worked out `markChanges`.
    fileprivate var marksBefore: [UUID: ChapterMark] = [:]

    var pageIDs: [UUID] { pages.map(\.uuid) }
}

// MARK: - Capturing and restoring

enum PageArchiveService {

    /// Starts the record of an operation about to remove or rewrite `pages` — taken *before* anything changes. Call `finish` once the operation is done.
    static func record(of pages: [Page], in document: Document) -> PageStructureRecord {
        let recorded = Set(pages.map(\.persistentModelID))
        var scans: [SharedScanArchive] = []
        var seenScans = Set<PersistentIdentifier>()
        for page in pages {
            guard let scan = page.sharedScan, seenScans.insert(scan.persistentModelID).inserted else { continue }
            if scan.uuid == nil { scan.uuid = UUID() }
            // The scan goes with the operation only when nothing else shows it.
            let goesAway = scan.unwrappedPages.allSatisfy { recorded.contains($0.persistentModelID) }
            scans.append(SharedScanArchive(
                uuid: scan.uuid ?? UUID(),
                createdAt: scan.createdAt,
                originalFileName: scan.originalFileName,
                imageData: goesAway ? scan.imageData.map(ImportScratch.spilled) : nil
            ))
        }
        return PageStructureRecord(
            pages: pages.sorted { $0.pageNumber < $1.pageNumber }.map(PageArchive.init),
            scans: scans,
            numberingBefore: document.printedNumbering,
            numberingAfter: nil,
            marksBefore: marks(of: document)
        )
    }

    /// Completes a record once the operation is done: what it left of the numbering plan, and which chapter marks it moved on the pages that stayed.
    static func finish(_ record: inout PageStructureRecord, in document: Document) {
        record.numberingAfter = document.printedNumbering
        let recorded = Set(record.pageIDs)
        let marksAfter = marks(of: document)
        for id in Set(record.marksBefore.keys).union(marksAfter.keys) where !recorded.contains(id) && record.marksBefore[id] != marksAfter[id] {
            record.markChanges[id] = ChapterMarkChange(before: record.marksBefore[id], after: marksAfter[id])
        }
        record.marksBefore = [:]
    }

    private static func marks(of document: Document) -> [UUID: ChapterMark] {
        var marks: [UUID: ChapterMark] = [:]
        for page in document.unwrappedPages {
            guard let id = page.uuid, let title = page.sectionTitle, !title.isEmpty else { continue }
            marks[id] = ChapterMark(title: title, isAutomatic: page.sectionTitleIsAutomatic)
        }
        return marks
    }

    /// What `restore` did.
    struct Outcome {
        /// Pages that were in the project and now hold their recorded state again.
        var rewritten: [Page] = []
        /// Pages that had to be made again.
        var inserted: [Page] = []
        /// For each page that was made again: the identity it had when it was archived → the identity it has now. Undo entries registered before the page was deleted name it by the old one.
        var identityChanges: [PersistentIdentifier: PersistentIdentifier] = [:]
    }

    /// Puts the pages of `record` back as they were: a page that is gone is made again at its place, one that is still there gets its recorded fields back. Scans that went with the operation are made again first.
    ///
    /// A page comes back at the number it had. When the project has changed since (pages added or removed that no undo accounts for) the number is kept within the project; nothing else is renumbered beyond making room.
    @discardableResult
    static func restore(_ record: PageStructureRecord, in document: Document, context: ModelContext) -> Outcome {
        var outcome = Outcome()
        let storageBefore = document.cachedStorageBytes
        let cacheBytesBefore = Int64(document.textExportCache?.count ?? 0)

        var pagesByUUID: [UUID: Page] = [:]
        for page in document.unwrappedPages {
            if let id = page.uuid, pagesByUUID[id] == nil { pagesByUUID[id] = page }
        }
        let existing = record.pages.compactMap { pagesByUUID[$0.uuid] }
        let bytesBefore = existing.reduce(Int64(0)) { $0 + $1.storageBytes }

        // Scans first: the pages point at them.
        var scansByUUID: [UUID: SharedScan] = [:]
        for scan in document.unwrappedSharedScans {
            if let id = scan.uuid { scansByUUID[id] = scan }
        }
        var newScanBytes: Int64 = 0
        for archive in record.scans where scansByUUID[archive.uuid] == nil {
            guard let bytes = archive.imageData else { continue }
            let scan = SharedScan(imageData: bytes, originalFileName: archive.originalFileName, document: document)
            scan.uuid = archive.uuid
            scan.createdAt = archive.createdAt
            context.insert(scan)
            document.sharedScans?.append(scan)
            scansByUUID[archive.uuid] = scan
            newScanBytes += Int64(bytes.count)
        }

        // Lowest number first: each page that is made again finds the pages before it already in place.
        var touched = existing
        var remade: [(was: PersistentIdentifier, page: Page)] = []
        for archive in record.pages.sorted(by: { $0.pageNumber < $1.pageNumber }) {
            if let page = pagesByUUID[archive.uuid] {
                apply(archive, to: page, scans: scansByUUID, capturesAmong: touched, context: context)
                TextExportCacheService.replaceEntry(for: page, in: document)
                outcome.rewritten.append(page)
            } else {
                let number = min(max(archive.pageNumber, 1), document.unwrappedPages.count + 1)
                for other in document.unwrappedPages where other.pageNumber >= number {
                    other.pageNumber += 1
                }
                let page = Page(pending: number, imageData: nil, originalFileName: nil)
                context.insert(page)
                page.document = document
                document.pages?.append(page)
                document.totalPages += 1
                touched.append(page)
                pagesByUUID[archive.uuid] = page
                apply(archive, to: page, scans: scansByUUID, capturesAmong: touched, context: context)
                TextExportCacheService.insertEntries(for: [page], in: document, shiftingFrom: number, by: 1)
                outcome.inserted.append(page)
                remade.append((archive.persistentID, page))
            }
        }

        // What the operation handed to the pages around it goes back, where it still is as the operation left it.
        if record.numberingBefore != record.numberingAfter, document.printedNumbering == record.numberingAfter {
            document.printedNumbering = record.numberingBefore
        }
        for (id, change) in record.markChanges {
            guard let page = pagesByUUID[id] else { continue }
            let current = page.sectionTitle.flatMap { $0.isEmpty ? nil : ChapterMark(title: $0, isAutomatic: page.sectionTitleIsAutomatic) }
            guard current == change.after else { continue }
            page.sectionTitle = change.before?.title
            page.sectionTitleIsAutomatic = change.before?.isAutomatic ?? false
        }

        let bytesAfter = touched.reduce(Int64(0)) { $0 + $1.storageBytes }
        let cacheGrowth = Int64(document.textExportCache?.count ?? 0) - cacheBytesBefore
        document.cachedStorageBytes = max(0, storageBefore - bytesBefore + bytesAfter + newScanBytes + cacheGrowth)
        document.lastModified = Date()
        // Saved at once: a page made here has a temporary identity until it is, and navigation, the selection and the undo history go by identity.
        try? context.save()
        for (was, page) in remade where was != page.persistentModelID {
            outcome.identityChanges[was] = page.persistentModelID
        }
        return outcome
    }

    /// Writes an archive's fields into `page`. The page's number and project are the caller's to set.
    private static func apply(_ archive: PageArchive, to page: Page, scans: [UUID: SharedScan], capturesAmong candidates: [Page], context: ModelContext) {
        page.uuid = archive.uuid
        page.createdAt = archive.createdAt
        page.isDone = archive.isDone
        page.thumbnailData = archive.thumbnailData
        page.boundingBoxesData = archive.boundingBoxesData
        page.rotation = archive.rotation
        page.increaseContrast = archive.increaseContrast
        page.increaseBlackPoint = archive.increaseBlackPoint
        page.originalFileName = archive.originalFileName
        page.imageData = archive.imageData
        // The stored bytes, not the `attributedText` setter: the text is not being edited, and its dates are part of what comes back.
        page.richTextData = archive.richTextData
        page.plainText = archive.plainText
        page.plainTextUpdatedAt = archive.plainTextUpdatedAt
        page.visionLayoutData = archive.visionLayoutData
        page.visionTranscript = archive.visionTranscript
        page.ocrEngine = archive.ocrEngine
        page.sectionTitle = archive.sectionTitle
        page.sectionTitleIsAutomatic = archive.sectionTitleIsAutomatic
        page.splitPosition = archive.splitPosition
        page.imageCrop = archive.imageCrop
        page.recognitionStateRaw = archive.recognitionStateRaw
        page.lastModified = archive.lastModified

        let scan = archive.sharedScanID.flatMap { scans[$0] }
        if page.sharedScan !== scan {
            page.sharedScan?.pages?.removeAll { $0.persistentModelID == page.persistentModelID }
            page.sharedScan = scan
            if let scan, !scan.unwrappedPages.contains(where: { $0 === page }) {
                scan.pages?.append(page)
            }
        }

        // Illustrations: each one the page had is on it again — still there, taken back from the page it was moved to (a rejoin gives the surviving page both halves' illustrations), or made again. One captured since stays.
        for captureArchive in archive.captures {
            if let own = page.unwrappedCaptures.first(where: { $0.uuid == captureArchive.uuid }) {
                captureArchive.apply(to: own)
            } else if let (holder, moved) = capture(captureArchive.uuid, among: candidates, except: page) {
                holder.captures?.removeAll { $0.persistentModelID == moved.persistentModelID }
                moved.page = page
                page.captures?.append(moved)
                captureArchive.apply(to: moved)
            } else {
                let capture = PageCapture(
                    page: page,
                    imageData: captureArchive.imageData,
                    thumbnailData: captureArchive.thumbnailData,
                    normalizedRect: captureArchive.normalizedRect,
                    pixelSize: CGSize(width: captureArchive.pixelWidth, height: captureArchive.pixelHeight)
                )
                captureArchive.apply(to: capture)
                context.insert(capture)
                page.captures?.append(capture)
            }
        }
    }

    private static func capture(_ id: UUID, among pages: [Page], except page: Page) -> (Page, PageCapture)? {
        for candidate in pages where candidate !== page {
            if let found = candidate.unwrappedCaptures.first(where: { $0.uuid == id }) {
                return (candidate, found)
            }
        }
        return nil
    }
}

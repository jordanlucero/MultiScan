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
//  Scans are megabytes each, and a record lives for as long as its action can be undone (until the project is closed). Their bytes are moved out of the heap into mapped, already-unlinked scratch files (`ImportScratch.spilled`) — the storage goes when the record does. A page's image is read through a context of its own for this: read on the page object it stays with that as well (PageImageLoading.swift), and deleting two hundred pages held all their scans at once.
//
//  The scan of separated pages is always kept, also when a page that stays still shows it. That page can lose it later (rejoining what is left of the scan puts it on the page itself), and an undo that is used up without having been carried out — during an import, say — means that nothing puts it back before this one.
//
//  ## Where a restored page goes
//  Next to the pages it stood between, not to its old number. Separating scans and adding pages move every later page and can't be undone, so by the time a deletion is undone its number may belong somewhere else entirely; the page would have come back among strangers, and taken its chapter mark there. A record therefore knows the whole project's order before the operation, by `uuid` (`pageOrder`), and `restore` goes by whichever neighbors are still there (`Places`).
//
//  ## Illustrations the record doesn't know
//  An illustration can have been captured, or captured again, on a rejoined page before the rejoin is undone. It is newer than the record and is kept: with its place measured in the half it lies on, and that half's text referring to it.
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
    }
}

/// The scan separated pages share. A scan that is still in the project when the operation is undone is found again by identity; the bytes are for when it isn't.
nonisolated struct SharedScanArchive: Sendable {
    let uuid: UUID
    var createdAt: Date
    var originalFileName: String?
    var cutLine: ScanCutLine?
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
    var chapterMark: ChapterMark?
    var splitPosition: Int
    var sharedScanID: UUID?
    var imageCrop: CGRect?
    var recognitionStateRaw: Int
    var printedNumber: String?
    var printedNumberOriginRaw: Int
    var captures: [CaptureArchive]

    init(_ page: Page) {
        // Asked first, because giving the page a `uuid` is a change, too.
        let hadChanges = page.hasChanges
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
        imageData = Self.spilledImage(of: page, asInMemory: hadChanges)
        richTextData = page.richTextData
        plainText = page.plainText
        plainTextUpdatedAt = page.plainTextUpdatedAt
        visionLayoutData = page.visionLayoutData
        visionTranscript = page.visionTranscript
        ocrEngine = page.ocrEngine
        chapterMark = page.chapterMark
        splitPosition = page.splitPosition
        if let scan = page.sharedScan {
            if scan.uuid == nil { scan.uuid = UUID() }
            sharedScanID = scan.uuid
        }
        imageCrop = page.imageCrop
        recognitionStateRaw = page.recognitionStateRaw
        printedNumber = page.printedNumber
        printedNumberOriginRaw = page.printedNumberOriginRaw
        captures = page.unwrappedCaptures.map(CaptureArchive.init)
    }

    /// The page's image in a scratch file, without leaving it attached to the page.
    /// - Parameter asInMemory: the page has a change that isn't saved. That can be its image, moved to or from a scan it shares, and the store still has the old one. Undo would bring that back.
    private static func spilledImage(of page: Page, asInMemory: Bool) -> Data? {
        autoreleasepool {
            // Not in the store, or not to be had there: better in memory than missing from the record.
            let data = (asInMemory ? nil : page.imageDataInStore()) ?? page.imageData
            return data.map(ImportScratch.spilled)
        }
    }

    /// What the page counted for in its project's storage figure (`Page.storageBytes`), without reading its image again.
    var storageBytes: Int64 {
        let own = [imageData, thumbnailData, richTextData, boundingBoxesData, visionLayoutData]
        return (own + captures.flatMap { [$0.imageData, $0.thumbnailData] }).reduce(0) { $0 + Int64($1?.count ?? 0) }
    }
}

nonisolated private extension ScanStoring {
    /// The image as it is in the store, read through a short-lived context so that it doesn't stay attached to this object (see PageImageLoading.swift). `nil` also for a model that isn't in the store yet.
    func imageDataInStore() -> Data? {
        let id = persistentModelID
        guard !id.isTemporary, let container = modelContext?.container else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Self>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.imageData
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

    /// Every page of the project before the operation, in page order: what says where a page that has to be made again belongs.
    var pageOrder: [UUID]

    /// The project's printed-numbering plan before the operation and after it.
    var numberingBefore: PrintedNumberingPlan?
    var numberingAfter: PrintedNumberingPlan?

    /// Chapter marks on pages *outside* the record that the operation changed, by `Page.uuid`.
    var markChanges: [UUID: ChapterMarkChange] = [:]

    /// Every page's chapter mark before the operation — only until `finish` has worked out `markChanges`.
    fileprivate var marksBefore: [UUID: ChapterMark] = [:]

    var pageIDs: [UUID] { pages.map(\.uuid) }

    /// `Page.storageBytes` for each page of the record as it was before the operation, by the identity it had then. For counting what goes without loading every image once more.
    var storageBytes: [PersistentIdentifier: Int64] {
        Dictionary(pages.map { ($0.persistentID, $0.storageBytes) }, uniquingKeysWith: { first, _ in first })
    }

    /// How many bytes restoring the record has to write, and how big the largest piece is: what the pages and scans hold that aren't in `document` any more.
    func missingBytes(in document: Document) -> (total: Int, largest: Int) {
        let pagesThere = Set(document.unwrappedPages.compactMap(\.uuid))
        let scansThere = Set(document.unwrappedSharedScans.compactMap(\.uuid))
        var pieces = scans.filter { !scansThere.contains($0.uuid) }.map(\.imageData)
        // The page that stayed gets the picture of its half back.
        pieces += pages.filter { pagesThere.contains($0.uuid) && $0.splitPosition != 0 }.map(\.imageData)
        for page in pages where !pagesThere.contains(page.uuid) {
            pieces += [page.imageData, page.thumbnailData, page.richTextData, page.visionLayoutData, page.boundingBoxesData]
            pieces += page.captures.flatMap { [$0.imageData, $0.thumbnailData] }
        }
        let sizes = pieces.map { $0?.count ?? 0 }
        return (sizes.reduce(0, +), sizes.max() ?? 0)
    }
}

// MARK: - Capturing and restoring

enum PageArchiveService {

    /// Starts the record of an operation about to remove or rewrite `pages` — taken *before* anything changes. Call `finish` once the operation is done.
    static func record(of pages: [Page], in document: Document) -> PageStructureRecord {
        var scans: [SharedScanArchive] = []
        var seenScans = Set<PersistentIdentifier>()
        for page in pages {
            guard let scan = page.sharedScan, seenScans.insert(scan.persistentModelID).inserted else { continue }
            if scan.uuid == nil { scan.uuid = UUID() }
            scans.append(SharedScanArchive(
                uuid: scan.uuid ?? UUID(),
                createdAt: scan.createdAt,
                originalFileName: scan.originalFileName,
                cutLine: scan.cutLine,
                imageData: imageData(of: scan).map(ImportScratch.spilled)
            ))
        }
        // The archives first: they give a page without a `uuid` one, and the order goes by those.
        let archives = pages.inPageOrder().map(PageArchive.init)
        return PageStructureRecord(
            pages: archives,
            scans: scans,
            pageOrder: document.sortedPages.compactMap(\.uuid),
            numberingBefore: document.printedNumbering,
            numberingAfter: nil,
            marksBefore: marks(of: document)
        )
    }

    /// The scan's bytes, read through a context of their own: the scan may stay in the project, and would keep them in memory for as long as it is open (see PageImageLoading.swift).
    private static func imageData(of scan: SharedScan) -> Data? {
        scan.persistentModelID.isTemporary || scan.modelContext == nil ? scan.imageData : scan.imageDataInStore()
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
            if let id = page.uuid, let mark = page.chapterMark { marks[id] = mark }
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
    /// A page comes back between the pages it stood between (`Places`); nothing else is renumbered beyond making room. However many pages there are, the pages are renumbered once and the export cache is written once.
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
            scan.cutLine = archive.cutLine
            context.insert(scan)
            document.sharedScans?.append(scan)
            scansByUUID[archive.uuid] = scan
            newScanBytes += Int64(bytes.count)
        }

        // Taken before the pages change: an illustration's place is measured on the page as it is now.
        let newerCaptures = capturesNewer(than: record, on: existing)
        let newerIDs = Set(newerCaptures.map(\.capture.persistentModelID))

        // In page order: each page that is made again finds the pages before it already in place.
        var places = Places(of: document, before: record)
        var touched = existing
        var remade: [(was: PersistentIdentifier, page: Page)] = []
        for archive in record.pages {
            if let page = pagesByUUID[archive.uuid] {
                apply(archive, to: page, scans: scansByUUID, capturesAmong: touched, leaving: newerIDs, context: context)
                outcome.rewritten.append(page)
            } else {
                // Its number comes below, with everyone else's.
                let page = Page(pending: archive.pageNumber, imageData: nil, originalFileName: nil)
                context.insert(page)
                page.document = document
                document.pages?.append(page)
                document.totalPages += 1
                touched.append(page)
                pagesByUUID[archive.uuid] = page
                apply(archive, to: page, scans: scansByUUID, capturesAmong: touched, leaving: newerIDs, context: context)
                places.insert(page, archive)
                outcome.inserted.append(page)
                remade.append((archive.persistentID, page))
            }
        }
        let newNumbers = places.assignNumbers()
        place(newerCaptures, among: record.pages, of: record.scans, pages: pagesByUUID)
        TextExportCacheService.replaceEntries(for: touched, renumbering: newNumbers, in: document)

        // What the operation handed to the pages around it goes back, where it still is as the operation left it.
        if record.numberingBefore != record.numberingAfter, document.printedNumbering == record.numberingAfter {
            document.printedNumbering = record.numberingBefore
        }
        for (id, change) in record.markChanges {
            guard let page = pagesByUUID[id], page.chapterMark == change.after else { continue }
            page.chapterMark = change.before
        }

        let bytesAfter = touched.reduce(Int64(0)) { $0 + $1.storageBytes }
        let cacheGrowth = Int64(document.textExportCache?.count ?? 0) - cacheBytesBefore
        document.cachedStorageBytes = max(0, storageBefore - bytesBefore + bytesAfter + newScanBytes + cacheGrowth)
        document.lastModified = Date()
        // Saved at once: a page made here has a temporary identity until it is, and navigation, the selection and the undo history go by identity.
        context.saveOrReport()
        for (was, page) in remade where was != page.persistentModelID {
            outcome.identityChanges[was] = page.persistentModelID
        }
        return outcome
    }

    // MARK: Where the pages go

    /// The project's pages and their numbers as plain values, while pages are put back in between them. (Moving the later pages of a thousand up by one for each of two hundred restored pages took longer than everything else.)
    private struct Places {
        private struct Place {
            var id: UUID?
            var scanID: UUID?
            var page: Page
            /// `nil` for a page that is being put back.
            var oldNumber: Int?
            var number: Int
        }

        private var places: [Place]
        private let order: [UUID]
        private let positions: [UUID: Int]
        private let recorded: Set<UUID>
        /// The pages of `order` that are in the project now.
        private var present: Set<UUID>

        init(of document: Document, before record: PageStructureRecord) {
            places = document.sortedPages.map {
                Place(id: $0.uuid, scanID: $0.sharedScan?.uuid, page: $0, oldNumber: $0.pageNumber, number: $0.pageNumber)
            }
            order = record.pageOrder
            positions = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            recorded = Set(record.pageIDs)
            present = Set(places.compactMap(\.id)).intersection(order)
        }

        /// Puts `page` back in its place and moves the pages after it up by one.
        mutating func insert(_ page: Page, _ archive: PageArchive) {
            let (index, number) = place(for: archive)
            for later in places.indices[index...] { places[later].number += 1 }
            places.insert(Place(id: archive.uuid, scanID: archive.sharedScanID, page: page, oldNumber: nil, number: number), at: index)
            if positions[archive.uuid] != nil { present.insert(archive.uuid) }
        }

        private func index(of id: UUID) -> Int? {
            places.firstIndex { $0.id == id }
        }

        private func place(for archive: PageArchive) -> (index: Int, number: Int) {
            if let position = positions[archive.uuid] {
                // The page before it was part of the operation too, and is there again: a run of deleted pages stays together, and so do the halves of a scan.
                if position > 0, recorded.contains(order[position - 1]), let before = index(of: order[position - 1]) {
                    return (before + 1, places[before].number + 1)
                }
                if let next = order[(position + 1)...].first(where: present.contains), let after = index(of: next) {
                    return (after, places[after].number)
                }
                if let previous = order[..<position].last(where: present.contains), var before = index(of: previous) {
                    // That page may have been separated since. It kept its identity as the first half; the second belongs right after it.
                    while before + 1 < places.count, let scanID = places[before].scanID, places[before + 1].scanID == scanID,
                          places[before + 1].id.map({ positions[$0] == nil }) ?? true {
                        before += 1
                    }
                    return (before + 1, places[before].number + 1)
                }
            }
            // Nothing it knows is left: at the number it had, as far as there are that many.
            let number = min(max(archive.pageNumber, 1), places.count + 1)
            return (places.firstIndex { $0.number >= number } ?? places.count, number)
        }

        /// Gives every page its number.
        /// - Returns: old → new, for the pages that moved.
        func assignNumbers() -> [Int: Int] {
            var newNumbers: [Int: Int] = [:]
            for place in places where place.oldNumber != place.number {
                place.page.pageNumber = place.number
                if let oldNumber = place.oldNumber { newNumbers[oldNumber] = place.number }
            }
            return newNumbers
        }
    }

    // MARK: Illustrations the record doesn't know

    /// An illustration that was captured, captured again, or marked as a draft (or not) after the record was made.
    private struct NewerCapture {
        let capture: PageCapture
        /// Where it is on the scan, upright: what stays the same however the pages divide it.
        let onScan: CGRect
        /// The page of the record it is on, and the one it was on then.
        let holder: UUID
        let archivedOn: UUID?
    }

    private static func capturesNewer(than record: PageStructureRecord, on pages: [Page]) -> [NewerCapture] {
        var archived: [UUID: (date: Date, page: UUID)] = [:]
        for page in record.pages {
            for capture in page.captures { archived[capture.uuid] = (capture.lastModified, page.uuid) }
        }
        var newer: [NewerCapture] = []
        // Each once, however the relationship lists it.
        var seen = Set<PersistentIdentifier>()
        for page in pages {
            guard let holder = page.uuid else { continue }
            for capture in page.unwrappedCaptures where seen.insert(capture.persistentModelID).inserted {
                let known = capture.uuid.flatMap { archived[$0] }
                if let known, capture.lastModified <= known.date { continue }
                let upright = NormalizedGeometry.unrotated(capture.normalizedRect, clockwise: page.rotation)
                newer.append(NewerCapture(
                    capture: capture,
                    onScan: NormalizedGeometry.absolute(upright, in: page.imageCrop ?? NormalizedGeometry.unit),
                    holder: holder,
                    archivedOn: known?.page
                ))
            }
        }
        return newer
    }

    /// Puts each newer illustration on the page it lies on now that the pages are as they were, and has the texts refer to what their pages have.
    private static func place(_ captures: [NewerCapture], among archives: [PageArchive], of scans: [SharedScanArchive], pages: [UUID: Page]) {
        var changed = Set<UUID>()
        for newer in captures {
            guard let holder = archives.first(where: { $0.uuid == newer.holder }), let current = newer.capture.page else { continue }
            // The halves of the scan it was captured from.
            let halves = holder.sharedScanID == nil ? [holder] : archives.filter { $0.sharedScanID == holder.sharedScanID }
            let regions = halves.map { $0.imageCrop ?? NormalizedGeometry.unit }
            let index = PageSeparationService.half(
                at: CGPoint(x: newer.onScan.midX, y: newer.onScan.midY), among: regions,
                cut: scans.first { $0.uuid == holder.sharedScanID }?.cutLine
            )
            guard let page = pages[halves[index].uuid] else { continue }
            let onPage = NormalizedGeometry.relative(newer.onScan, to: regions[index])
            newer.capture.normalizedRect = NormalizedGeometry.clampedToUnit(NormalizedGeometry.rotated(onPage, clockwise: halves[index].rotation))
            if current !== page { move(newer.capture, from: current, to: page) }
            changed.insert(halves[index].uuid)
            if let archivedOn = newer.archivedOn { changed.insert(archivedOn) }
        }
        for id in changed {
            // The text of a page that hasn't been read gets its illustrations when it is.
            guard let page = pages[id], page.recognitionState != .pending,
                  let text = PageRecognitionService.reconcilingCaptureReferences(in: page.attributedText, with: page.unwrappedCaptures) else { continue }
            let wasEdited = page.isTextEditedSinceRead
            page.attributedText = text
            if !wasEdited { page.markTextAsRead() }
        }
    }

    private static func move(_ capture: PageCapture, from holder: Page, to page: Page) {
        holder.captures?.removeAll { $0.persistentModelID == capture.persistentModelID }
        capture.page = page
        page.captures?.append(capture)
    }

    // MARK: Writing a page

    /// Writes an archive's fields into `page`. The page's number and project are the caller's to set, and so is the place of the illustrations in `newer`.
    private static func apply(_ archive: PageArchive, to page: Page, scans: [UUID: SharedScan], capturesAmong candidates: [Page], leaving newer: Set<PersistentIdentifier>, context: ModelContext) {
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
        page.chapterMark = archive.chapterMark
        page.splitPosition = archive.splitPosition
        page.imageCrop = archive.imageCrop
        page.recognitionStateRaw = archive.recognitionStateRaw
        page.printedNumber = archive.printedNumber
        page.printedNumberOriginRaw = archive.printedNumberOriginRaw
        page.lastModified = archive.lastModified

        let scan = archive.sharedScanID.flatMap { scans[$0] }
        if page.sharedScan !== scan {
            page.sharedScan?.pages?.removeAll { $0.persistentModelID == page.persistentModelID }
            page.sharedScan = scan
            if let scan, !scan.unwrappedPages.contains(where: { $0 === page }) {
                scan.pages?.append(page)
            }
        }

        // Illustrations: each one the page had is on it again — still there, taken back from the page it was moved to (a rejoin gives the surviving page both halves' illustrations), or made again. What was captured since is `place`'s business.
        for captureArchive in archive.captures {
            if let own = page.unwrappedCaptures.first(where: { $0.uuid == captureArchive.uuid }) {
                if !newer.contains(own.persistentModelID) { captureArchive.apply(to: own) }
            } else if let (holder, found) = capture(captureArchive.uuid, among: candidates, except: page) {
                guard !newer.contains(found.persistentModelID) else { continue }
                move(found, from: holder, to: page)
                captureArchive.apply(to: found)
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

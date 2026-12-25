//
//  PageSeparationService.swift
//  MultiScan
//
//  Smart Separate *after* import, its inverse, and reading a page's text again.
//
//  ## Separating
//  `candidate(for:)` decides whether a page shows two facing pages, using the Vision layout stored at import when it still describes what the user sees, and reading the image again otherwise (pages imported before layouts were stored, or turned by the user since). `separate(_:in:context:)` then makes it two pages:
//  - the scan's bytes move from `Page.imageData` to a new `SharedScan`, once;
//  - the existing page becomes the first page (it keeps its identity — uuid, chapter mark, numbering anchor, Spotlight entry) and a new page is inserted right after it; each records the region it shows (`Page.imageCrop`);
//  - **each half is recognized again and its text replaced** — a spread's text interleaves two pages, there is no way to divide an edited transcript — which is why callers confirm first when a page was edited or reviewed;
//  - artwork captures stay with the half they were cut from, their rectangles re-expressed in that half, and their inline references are appended to the new text so nothing is orphaned.
//
//  ## Rejoining
//  `rejoin(_:navigationState:context:)` puts the scan back on one page. Nothing is recognized again: the pages' texts are joined in order, so every edit survives. The stored Vision layout is dropped (it described a half) and is regenerated the next time something needs it. **A rejoin can be undone**: it returns a record of the halves as they were (`PageStructureRecord`), and Undo puts both pages back exactly — their own texts, review marks, illustrations, and the scan they share.
//
//  ## When the changes can't be saved
//  Both change a dozen things across several models and save at the end, and there is no way back from that save when it fails (`StoreSaving.swift` says what happens after `rollback()`: the second page's text was gone from the store). So whatever can be found out beforehand stops the operation while nothing has changed yet (`makeSureItCanBeSaved`): whether the store takes a save at all, and whether there is room for the scan, which is written again under another record. Undoing a rejoin or a deletion asks the same.
//  Should the last save fail all the same, the operation counts as done: it is complete in memory, navigation, the editor and Undo all have to follow it, and the next save that works writes it. `StoreSaveStatus` says that it isn't saved yet. (What a separation or an undo inserted is then in the store twice, which is one more reason for asking beforehand.)
//
//  ## Coordinates
//  The cut is found on the image *as displayed* (EXIF + the user's rotation), because a spread the user turned upright by hand has to be read upright. It is stored on the upright image (before rotation), where `Page.imageCrop` lives. `NormalizedGeometry` converts.
//
//  Main-actor isolated (the project default): it writes models. Decoding, Vision, and the transformer run in `@concurrent` helpers on `Sendable` snapshots.
//

import Foundation
import SwiftData
import CoreGraphics

/// A page that Smart Separate would split, and where.
nonisolated struct SeparationCandidate: Sendable, Identifiable {
    let pageID: PersistentIdentifier
    let pageNumber: Int
    /// The two regions, in the order the pages are read (the right one first in a book read from right to left, see `PageSplitter`) — normalized, upper-left origin, in the image **as displayed** (after the page's rotation).
    let first: NormalizedBox
    let second: NormalizedBox
    /// The page's text was edited, or the page was marked reviewed: separating replaces that work.
    let wasEditedOrReviewed: Bool

    var id: PersistentIdentifier { pageID }
}

nonisolated enum PageSeparationError: LocalizedError, Equatable {
    case pageUnavailable
    case imageUnavailable
    case regionTooSmall
    /// Pages are being imported into the project: the import owns its page numbers until it finishes.
    case projectImporting
    /// The page was separated, rejoined or turned while its image was being read: what was read is no longer what it shows.
    case pageChanged
    /// The disk is too full to write the scan again.
    case notEnoughSpace
    /// The store can't be written to right now; the reason in the system's words.
    case notSaved(String)

    var errorDescription: String? {
        switch self {
        case .projectImporting: String(localized: "This can’t be done while pages are being imported into the project. Try again when the import has finished.")
        case .pageUnavailable: String(localized: "The page is no longer part of this project.")
        case .imageUnavailable: String(localized: "This page’s image isn’t available.")
        case .regionTooSmall: String(localized: "One of the two pages would be too small to use.")
        case .pageChanged: String(localized: "The page was changed while it was being read. Try again.")
        case .notEnoughSpace: String(localized: "There isn’t enough storage space left for this. Make some room and try again.")
        case .notSaved(let reason): String(localized: "The project can’t be saved right now. \(reason)", comment: "The placeholder is the system's description of the error, a full sentence")
        }
    }

    /// Nothing else can be written either: a run through several pages ends here.
    var concernsTheStore: Bool {
        switch self {
        case .notEnoughSpace, .notSaved: true
        default: false
        }
    }
}

/// The model that was asked to read a page again couldn't, and the page has a text already: that one was kept.
nonisolated struct TextKeptError: LocalizedError, Equatable {
    let problem: RecognitionProblem

    var errorDescription: String? {
        String(localized: "The page’s text was left as it was: \(problem.text).", comment: "Why Recognize Text Again changed nothing; the placeholder is a reason such as “the model took too long”")
    }
}

enum PageSeparationService {

    // MARK: - Finding two-page scans

    /// Whether Smart Separate can consider this page at all: a whole scan, not already one half of one.
    static func canSeparate(_ page: Page) -> Bool {
        page.splitPosition == 0 && !page.isSeparated
    }

    /// The split Smart Separate would make of `page`, or `nil` when the page doesn't show two facing pages (or went away, or was changed, while it was being looked at).
    /// - Throws: when the page couldn't be looked at, because its image isn't here or can't be read. That is no answer, and must not be shown as "no two pages here".
    static func candidate(for page: Page) async throws -> SeparationCandidate? {
        // Asked of the store: a whole project is looked through page by page, which takes minutes, and another device can delete some of it meanwhile.
        guard page.existsInStore, canSeparate(page) else { return nil }
        let rotation = page.rotation

        /// Nothing may be read off the page after a wait before this was asked: it can have been deleted (here, or by another device), separated by hand, or turned.
        func isAsItWas() -> Bool { page.existsInStore && canSeparate(page) && page.rotation == rotation }

        var stored: PageSplitter.Decision?
        if let layoutData = page.visionLayoutData {
            // The wait is needed as much as the work done during it: without one, a project whose layouts are all stored was looked through in a single turn of the main actor, with neither progress nor Cancel.
            stored = await decide(layoutData: layoutData, rotation: rotation)
            guard isAsItWas() else { return nil }
        }

        let decision: PageSplitter.Decision
        if let stored {
            decision = stored
        } else {
            guard let source = await page.loadImageSource() else {
                guard page.existsInStore else { return nil }
                throw PageSeparationError.imageUnavailable
            }
            decision = try await decide(source: source, rotation: rotation)
            guard isAsItWas() else { return nil }
        }

        guard case .split(let first, let second, _) = decision else { return nil }
        return SeparationCandidate(
            pageID: page.persistentModelID,
            pageNumber: page.pageNumber,
            first: first,
            second: second,
            wasEditedOrReviewed: page.hasBeenEditedOrReviewed
        )
    }

    /// A plain split down the middle, for when the user knows a scan is a spread but the text geometry doesn't show a gutter (a page of illustrations, text running into the fold).
    static func middleSplit(for page: Page) -> SeparationCandidate? {
        guard canSeparate(page) else { return nil }
        let left = NormalizedBox(x: 0, y: 0, width: 0.5, height: 1), right = NormalizedBox(x: 0.5, y: 0, width: 0.5, height: 1)
        let startsOnTheRight = PageSplitter.readsRightToLeft([page.plainText])
        return SeparationCandidate(
            pageID: page.persistentModelID,
            pageNumber: page.pageNumber,
            first: startsOnTheRight ? right : left,
            second: startsOnTheRight ? left : right,
            wasEditedOrReviewed: page.hasBeenEditedOrReviewed
        )
    }

    /// What the layout stored with a page says; `nil` when it doesn't describe the image the way it is displayed (or can't be read), and the image has to be.
    @concurrent
    private nonisolated static func decide(layoutData: Data, rotation: Int) async -> PageSplitter.Decision? {
        guard let layout = VisionDocumentLayout.decode(layoutData), (layout.recognizedAtRotation ?? 0) == rotation else { return nil }
        return PageSplitter.decide(layout: layout)
    }

    @concurrent
    private nonisolated static func decide(source: PageImageSource, rotation: Int) async throws -> PageSplitter.Decision {
        guard let image = PlatformImage.recognitionImage(from: source, userRotation: rotation) else { throw PageSeparationError.imageUnavailable }
        return PageSplitter.decide(layout: try await VisionDocumentRecognizer.recognize(image))
    }

    // MARK: - Separating

    /// One recognized half, ready to become a page.
    private nonisolated struct Half: Sendable {
        /// Region of the upright scan (what `Page.imageCrop` stores).
        let uprightRegion: CGRect
        /// The same region on the image as displayed (what captures are expressed in).
        let displayRegion: CGRect
        let recognized: RecognizedPage
        let thumbnailData: Data?
    }

    /// Splits the candidate's page in two. Returns the new second page.
    /// - Important: replaces the page's text with a fresh reading of each half. Confirm with the user first when `candidate.wasEditedOrReviewed`.
    /// - Parameters:
    ///   - configuration: the engine that reads the halves.
    ///   - transcriber: the model client to read them with. A caller separating many pages passes **one** for all of them — a client per page means a circuit breaker per page, which never sees three failures in a row, and a server that has stopped answering then costs two full timeouts for every page.
    @discardableResult
    static func separate(
        _ candidate: SeparationCandidate,
        in document: Document,
        context: ModelContext,
        configuration: OCREngineConfiguration = OCREngineSettings.shared.configuration,
        transcriber: (any PageTranscribing)? = nil
    ) async throws -> Page {
        // Checked here and not only in the menus, because a menu item is disabled only as of the moment it is drawn. The structure of a project that is importing belongs to the import (it numbers pages from a count it keeps across suspensions, and a page it is reading must stay the page it sent off).
        guard !ProjectImportPipeline.shared.isImporting(document) else { throw PageSeparationError.projectImporting }
        guard let page = document.unwrappedPages.first(where: { $0.persistentModelID == candidate.pageID }), canSeparate(page) else {
            throw PageSeparationError.pageUnavailable
        }
        guard let source = await page.loadImageSource() else { throw PageSeparationError.imageUnavailable }
        guard page.isLive else { throw PageSeparationError.pageUnavailable }
        // Before the reading, which can take minutes, and again after it.
        try makeSureItCanBeSaved(document, writing: source.data.count, in: context)

        let rotation = page.rotation
        let baseFileName = page.originalFileName ?? page.title
        let halves = try await recognizeHalves(
            source: source,
            rotation: rotation,
            displayRegions: [candidate.first.cgRect, candidate.second.cgRect],
            fileName: baseFileName,
            configuration: configuration,
            transcriber: transcriber ?? ModelTranscriber.make(for: configuration)
        )

        // The page — or its whole project — may have gone away while its halves were being read, and an import may have started. Checked here, in the same turn as the changes below.
        guard document.existsInStore, page.existsInStore, canSeparate(page), halves.count == 2 else {
            throw PageSeparationError.pageUnavailable
        }
        // The halves were cut from the page as it was turned then.
        guard page.rotation == rotation else { throw PageSeparationError.pageChanged }
        guard !ProjectImportPipeline.shared.isImporting(document) else { throw PageSeparationError.projectImporting }
        try makeSureItCanBeSaved(document, writing: source.data.count, in: context)

        // For the storage figure: what this page accounted for before, against the two pages and the scan afterwards. Counting it reads the image on the page object, which may have been waiting here for minutes.
        page.refetch()
        // And the pages after it move up a number, which writes their rows.
        document.refetchWithPages()
        let storageBefore = document.cachedStorageBytes
        let pageBytesBefore = page.storageBytes
        let cacheBytesBefore = Int64(document.textExportCache?.count ?? 0)

        // The scan's bytes move to a record both pages share.
        let scan = SharedScan(imageData: source.data, originalFileName: page.originalFileName, document: document)
        context.insert(scan)
        document.sharedScans?.append(scan)
        page.imageData = nil

        let pageNumbers = PageNumberKeeper(document)
        // Make room right after the page, then create its facing page.
        let firstNumber = page.pageNumber
        for other in document.unwrappedPages where other.pageNumber > firstNumber {
            other.pageNumber += 1
        }
        let second = Page(pageNumber: firstNumber + 1, text: "", imageData: nil)
        second.document = document
        document.pages?.append(second)
        document.totalPages += 1

        divide(page, with: second, displayRegions: halves.map(\.displayRegion))
        pageNumbers?.settle(except: [page, second])

        for (index, target) in [page, second].enumerated() {
            let half = halves[index]
            target.sharedScan = scan
            target.imageCrop = half.uprightRegion
            target.splitPosition = index + 1
            target.thumbnailData = half.thumbnailData
            target.originalFileName = OCRService.separatedFileName(baseFileName, position: index + 1)
            target.isDone = false
            let text = PageRecognitionService.apply(half.recognized, to: target, keeping: target.unwrappedCaptures)
            target.recognitionState = text.length == 0 ? .empty : .recognized
            target.markTextAsRead()
        }

        // Export cache: the first page's entry is replaced, later entries shift, the second page's entry is added — in one step. (As two — replace, then insert — a project with no cache to decode had it rebuilt by the first, already complete, and the second then shifted it again and added the second page twice.)
        TextExportCacheService.recordSeparation(of: page, into: second, in: document)

        document.lastModified = Date()
        let cacheGrowth = Int64(document.textExportCache?.count ?? 0) - cacheBytesBefore
        document.cachedStorageBytes = max(0, storageBefore - pageBytesBefore + page.storageBytes + second.storageBytes + Int64(scan.imageData?.count ?? 0) + cacheGrowth)
        // Done even if this fails, see "When the changes can't be saved" at the top.
        context.saveOrReport()
        return second
    }

    /// Stops an operation on the pages of `document` while nothing has changed yet: when there is no room for the `imageBytes` it is going to write (the `largest` of them in one piece, or all if not said), or the store can't be written to. See the top of the file.
    static func makeSureItCanBeSaved(_ document: Document, writing imageBytes: Int, largest: Int? = nil, in context: ModelContext) throws {
        guard context.hasRoom(forBytes: imageBytes, largest: largest) else { throw PageSeparationError.notEnoughSpace }
        guard context.canBeWritten(with: document) else { throw PageSeparationError.notSaved(StoreSaveStatus.shared.failure ?? "") }
    }

    /// Index of the region containing `point`, or failing that the one whose center is closest (a capture in the gutter margin still has to go somewhere).
    nonisolated static func nearestRegion(to point: CGPoint, among regions: [CGRect]) -> Int {
        if let containing = regions.firstIndex(where: { $0.contains(point) }) { return containing }
        func distance(_ region: CGRect) -> CGFloat { hypot(region.midX - point.x, region.midY - point.y) }
        return regions.indices.min { distance(regions[$0]) < distance(regions[$1]) } ?? 0
    }

    @concurrent
    private nonisolated static func recognizeHalves(
        source: PageImageSource,
        rotation: Int,
        displayRegions: [CGRect],
        fileName: String,
        configuration: OCREngineConfiguration,
        transcriber: (any PageTranscribing)?
    ) async throws -> [Half] {
        // The upright scan (plus the page's own crop, if it ever has one); halves are cut from it so their thumbnails match what the viewer will show.
        guard let upright = PlatformImage.recognitionImage(from: source, userRotation: 0) else {
            throw PageSeparationError.imageUnavailable
        }
        var halves: [Half] = []
        for displayRegion in displayRegions {
            try Task.checkCancellation()
            let uprightRegion = NormalizedGeometry.clampedToUnit(NormalizedGeometry.unrotated(displayRegion, clockwise: rotation))
            guard let cut = PlatformImage.cropped(upright, to: uprightRegion),
                  let displayed = PlatformImage.rotated(cut, clockwise: rotation) else {
                throw PageSeparationError.regionTooSmall
            }
            let recognized = try await OCRService.recognize(displayed, rotation: rotation, fileName: fileName, configuration: configuration, transcriber: transcriber)
            halves.append(Half(
                uprightRegion: uprightRegion,
                displayRegion: displayRegion,
                recognized: recognized,
                thumbnailData: PlatformImage.thumbnailData(of: cut, maxPixelSize: OCRService.thumbnailMaxPixelSize, as: .heic, quality: 0.7)
            ))
        }
        // Cancelled during the last half: `separate` must not go on and split the page.
        try Task.checkCancellation()
        return halves
    }

    // MARK: - Rejoining

    /// What a rejoin leaves: the page that now shows the whole scan, and what undoing it takes (`NavigationState.registerStructureChange`).
    struct Rejoined {
        let survivor: Page
        let change: PageStructureChange
    }

    /// Puts a separated scan back on one page: the first page of the pair survives (at its place in the project) with the whole image and the pages' texts joined in order; the other page is removed.
    ///
    /// The result carries what undoing the rejoin needs; registering that with the undo manager is the caller's to do — one rejoin by itself, or several as one action.
    @discardableResult
    static func rejoin(_ page: Page, navigationState: NavigationState, context: ModelContext) async throws -> Rejoined {
        guard let scan = page.sharedScan, let document = page.document else { throw PageSeparationError.pageUnavailable }
        // Removing the other half is a structural change, which a project that is importing refuses — and a rejoin that went ahead anyway left that half in place without its scan.
        guard !ProjectImportPipeline.shared.isImporting(document) else { throw PageSeparationError.projectImporting }
        guard let imageData = await page.loadImageSource()?.data else { throw PageSeparationError.imageUnavailable }

        // The last wait. Everything after it reads the models as they are then and changes them in one turn.
        let thumbnailData = await thumbnail(of: imageData)
        // The project was closed meanwhile. Nothing would be left to undo the rejoin with.
        try Task.checkCancellation()
        guard document.existsInStore, page.existsInStore, scan.existsInStore, page.sharedScan === scan else {
            throw PageSeparationError.pageUnavailable
        }
        return try rejoin(page, thumbnailData: thumbnailData, navigationState: navigationState, context: context)
    }

    /// The rejoin itself, in one turn, given the whole scan's thumbnail — which is what lets Redo perform it again without a wait (`thumbnailData` is then the one made the first time).
    static func rejoin(_ page: Page, thumbnailData: Data?, navigationState: NavigationState, context: ModelContext) throws -> Rejoined {
        guard let scan = page.sharedScan, let document = page.document else { throw PageSeparationError.pageUnavailable }
        guard !ProjectImportPipeline.shared.isImporting(document) else { throw PageSeparationError.projectImporting }
        // The scan's bytes move back to a page, so they are read on the object itself.
        scan.refetch()
        // And the pages' texts are joined, and the later pages renumbered: from what is in the store, which another device may have written to.
        document.refetchWithPages()
        guard let imageData = scan.imageData else { throw PageSeparationError.imageUnavailable }

        let halves = scan.unwrappedPages.sorted {
            $0.splitPosition != $1.splitPosition ? $0.splitPosition < $1.splitPosition : $0.pageNumber < $1.pageNumber
        }
        guard let survivor = halves.first else { throw PageSeparationError.pageUnavailable }
        let others = Array(halves.dropFirst())

        // What is in the editor and not saved yet is part of the text being joined.
        for half in halves { navigationState.pageTextWillBeSwapped?(half) }
        try makeSureItCanBeSaved(document, writing: imageData.count, in: context)

        // The halves as they are, and their scan: what Undo puts back.
        var record = PageArchiveService.record(of: halves, in: document)

        // For the storage figure (taken after the wait above, so nothing else moves it in between): what the halves and their scan account for now.
        let storageBefore = document.cachedStorageBytes
        let groupBytesBefore = halves.reduce(Int64(imageData.count)) { $0 + $1.storageBytes }
        let cacheBytesBefore = Int64(document.textExportCache?.count ?? 0)

        // Text: every half's text, in order. Inline capture references travel inside it.
        let font = PageTextStyle.storageFont
        let combined = NSMutableAttributedString()
        for half in halves {
            let text = half.attributedText
            guard text.length > 0 else { continue }
            if combined.length > 0, !combined.string.hasSuffix("\n") {
                combined.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            }
            combined.append(text)
        }
        let transcripts = halves.compactMap(\.visionTranscript).filter { !$0.isEmpty }

        // Captures: back into the whole scan's coordinates, as displayed with the surviving page's rotation.
        for half in halves {
            let region = half.imageCrop ?? NormalizedGeometry.unit
            for capture in half.unwrappedCaptures {
                let uprightInHalf = NormalizedGeometry.unrotated(capture.normalizedRect, clockwise: half.rotation)
                let uprightInScan = NormalizedGeometry.absolute(uprightInHalf, in: region)
                capture.normalizedRect = NormalizedGeometry.clampedToUnit(NormalizedGeometry.rotated(uprightInScan, clockwise: survivor.rotation))
                if half !== survivor {
                    half.captures?.removeAll { $0.persistentModelID == capture.persistentModelID }
                    capture.page = survivor
                    survivor.captures?.append(capture)
                }
            }
        }

        // What the removed pages carried moves to the survivor where it has room: a chapter mark, a printed-numbering anchor.
        // The page shows both halves' numbers again, those included that their neighbors gave them.
        if document.usesDetectedPageNumbers, survivor.printedNumberOrigin != .unnumbered {
            let labels = document.pageLabels()
            if survivor.printedNumberOrigin == .isNot {
                survivor.printedNumber = nil
                survivor.printedNumberOrigin = .detected
            }
            let numbers = halves.compactMap { labels[$0.pageNumber].printedLabel.flatMap { PrintedNumber($0) } }
            if let first = numbers.first, let last = numbers.last {
                let isPair = first.series == last.series && last.first == first.first + 1
                if halves.contains(where: { $0.printedNumberOrigin == .byHand }) {
                    survivor.printedNumberOrigin = .byHand
                } else {
                    survivor.printedNumberOrigin = halves.contains { $0.printedNumberOrigin == .detected && !$0.isNumberWorkedOut } ? .detected : .settled
                }
                survivor.printedNumber = (isPair ? PrintedNumber(series: first.series, first: first.first, last: last.first) : first).label
            }
        }
        for other in others {
            if survivor.chapterMark == nil { survivor.chapterMark = other.chapterMark }
            // Moved or dropped, never both: `deletePage` hands a mark still on the page it removes to the page after it, which gave the rejoined page and its successor the same chapter.
            other.chapterMark = nil
            if let removed = other.uuid, let plan = document.printedNumbering {
                let updated = plan.reanchoring(deleted: removed, to: survivor.uuid)
                document.printedNumbering = updated.ranges.isEmpty ? nil : updated
            }
        }
        let allReviewed = halves.allSatisfy(\.isDone)
        // Joining texts is not editing them: the page counts as edited afterwards only if one of its halves was.
        let anyHalfEdited = halves.contains(where: \.isTextEditedSinceRead)
        // A half can still be waiting to be read (its import was interrupted). Left waiting, the joined page would show that instead of the text it has.
        let recognitionState: PageRecognitionState = combined.length > 0 ? .recognized
            : halves.contains(where: { $0.recognitionState == .pending }) ? .pending : .empty

        // The survivor takes the scan back before the other pages go, so the scan is never without a reader's copy.
        survivor.imageData = imageData
        survivor.sharedScan = nil
        scan.pages?.removeAll { $0.persistentModelID == survivor.persistentModelID }
        survivor.imageCrop = nil
        survivor.splitPosition = 0
        survivor.originalFileName = scan.originalFileName ?? survivor.originalFileName
        survivor.thumbnailData = thumbnailData ?? survivor.thumbnailData
        survivor.visionLayoutData = nil
        survivor.visionTranscript = transcripts.isEmpty ? nil : transcripts.joined(separator: "\n")
        survivor.isDone = allReviewed
        survivor.attributedText = NSAttributedString(attributedString: combined)
        survivor.recognitionState = recognitionState
        if !anyHalfEdited { survivor.markTextAsRead() }

        let survivorID = survivor.persistentModelID
        let currentID = navigationState.currentPage?.persistentModelID
        for other in others {
            // `deletePage` renumbers, syncs the cache, and deletes the scan once its last reader is gone.
            navigationState.deletePage(other, modelContext: context)
        }
        // Only once nothing reads it any more — a half that is still there still needs its picture.
        if scan.isLive, scan.unwrappedPages.allSatisfy({ !$0.isLive }) {
            document.sharedScans?.removeAll { $0.persistentModelID == scan.persistentModelID }
            context.delete(scan)
        }

        TextExportCacheService.replaceEntry(for: survivor, in: document)
        document.lastModified = Date()
        // The halves and their scan are replaced by one page holding the scan. (This overrides the piecemeal figure `deletePage` kept while the halves went: captures had already moved to the survivor by then.)
        let cacheGrowth = Int64(document.textExportCache?.count ?? 0) - cacheBytesBefore
        document.cachedStorageBytes = max(0, storageBefore - groupBytesBefore + survivor.storageBytes + cacheGrowth)
        // Done even if this fails, see "When the changes can't be saved" at the top.
        context.saveOrReport()

        navigationState.refreshPageOrder()
        // If the viewer was on a page that just went away, show the rejoined page.
        let stillThere = document.unwrappedPages.contains { $0.persistentModelID == currentID }
        navigationState.reselectPage(withID: stillThere ? currentID : survivorID)

        PageArchiveService.finish(&record, in: document)
        let redo = PageStructureChange.Redo.rejoin(page: survivor.uuid ?? UUID(), thumbnailData: survivor.thumbnailData, joined: nil)
        return Rejoined(survivor: survivor, change: PageStructureChange(record: record, redo: redo))
    }

    @concurrent
    private nonisolated static func thumbnail(of imageData: Data) async -> Data? {
        PlatformImage.thumbnailData(from: imageData, maxPixelSize: OCRService.thumbnailMaxPixelSize, as: .heic, quality: 0.7)
    }
}

// MARK: - Reading a page again

/// Replaces a page's text with a new reading of its image — after the user turned a sideways scan, to try the configured model on one page, or to go back to Apple Vision's text.
///
/// Both ways of doing that hand back what they replaced (`PageReading`), and `restore(_:to:)` puts a reading back: that pair is what makes the replacement undoable (`NavigationState.registerTextReplacement`). Recognize Text Again asks nothing before it acts for that reason.
enum PageRecognitionService {

    /// Reads `page` again with the configured engine (Vision always runs too, refreshing the stored layout) and replaces its text. The page is read the way it is displayed: its region of the scan, turned by its rotation.
    /// - Parameter willReplaceText: called right before the new text is written, in the same main-actor turn — for the editor to save what was typed while the page was being read, so that it is part of what is returned (and comes back with an undo).
    /// - Parameter transcriber: the model client to read with. A caller reading several pages passes **one** for all of them, for the reason given at `PageSeparationService.separate`: the circuit breaker lives in the client.
    /// - Parameter isPartOfBatch: the caller reads several pages and brings the export cache up to date once for all of them (`TextExportCacheService.reconcile`): writing one page into it decodes and encodes the text of the whole project. The caller saves, too.
    /// - Returns: the page's text and reading state as they were until now.
    /// - Throws: `TextKeptError` when the model couldn't read the page and there is a text to keep. A page without any gets Apple Vision's then, and `Page.ocrEngine` says why (`RecognitionProblem.init(fallbackProvenance:)`).
    @discardableResult
    static func recognizeAgain(
        _ page: Page,
        configuration: OCREngineConfiguration = OCREngineSettings.shared.configuration,
        transcriber: (any PageTranscribing)? = nil,
        isPartOfBatch: Bool = false,
        willReplaceText: (() -> Void)? = nil
    ) async throws -> PageReading {
        guard let source = await page.loadImageSource() else { throw PageSeparationError.imageUnavailable }
        guard page.isLive else { throw PageSeparationError.pageUnavailable }
        let splitPosition = page.splitPosition
        let crop = page.imageCrop
        let recognized = try await read(
            source: source,
            rotation: page.rotation,
            fileName: page.originalFileName ?? page.title,
            configuration: configuration,
            transcriber: transcriber ?? ModelTranscriber.make(for: configuration)
        )
        guard page.existsInStore else { throw PageSeparationError.pageUnavailable }
        // A page separated or rejoined meanwhile shows a different picture: the text of the whole scan would land on one half. (Turned meanwhile, it is the same text, and the layout says which way up it was read.)
        guard page.splitPosition == splitPosition, page.imageCrop == crop else { throw PageSeparationError.pageChanged }
        // Stopped, or the project was closed, while the page was being read. A reading that finished all the same isn't wanted any more, and once the project is closed it couldn't be undone.
        try Task.checkCancellation()
        willReplaceText?()
        // The model couldn't, and what came back is Apple Vision's text. Nobody asked for that in place of a text they have, which may be corrected by hand.
        if let problem = recognized.fallback, !page.plainText.allSatisfy(\.isWhitespace) {
            throw TextKeptError(problem: problem)
        }
        return commit(recognized, to: page, isPartOfBatch: isPartOfBatch)
    }

    /// Puts Apple Vision's transcript back as the page's text. Uses the transcript stored at import when there is one (instant); otherwise reads the image with Vision.
    /// - Parameters:
    ///   - isPartOfBatch: see `recognizeAgain`.
    ///   - willReplaceText: see `recognizeAgain`.
    /// - Returns: the page's text and reading state as they were until now.
    @discardableResult
    static func restoreVisionText(_ page: Page, isPartOfBatch: Bool = false, willReplaceText: (() -> Void)? = nil) async throws -> PageReading {
        // One of many, often, and the ones before it can have taken minutes.
        guard page.existsInStore else { throw PageSeparationError.pageUnavailable }
        if let transcript = page.visionTranscript {
            willReplaceText?()
            return commit(.vision(transcript: transcript, layoutData: page.visionLayoutData), to: page, isPartOfBatch: isPartOfBatch)
        } else {
            var visionOnly = OCREngineConfiguration.default
            visionOnly.kind = .vision
            return try await recognizeAgain(page, configuration: visionOnly, isPartOfBatch: isPartOfBatch, willReplaceText: willReplaceText)
        }
    }

    /// Puts `reading` back on `page` — the text, what read it, the Vision layout and transcript, the review mark, and whether the text counts as edited by hand — and returns what it replaced, so the same call undoes itself.
    ///
    /// The page's illustrations are not part of a reading: they are the page's own, and may have been captured or removed since. The text that comes back refers to exactly the ones the page has now — a reference to one that is gone is taken out, one the text doesn't mention is appended (as a new reading does).
    /// - Parameter isPartOfBatch: see `recognizeAgain`.
    @discardableResult
    static func restore(_ reading: PageReading, to page: Page, isPartOfBatch: Bool = false) -> PageReading {
        // What another device has written meanwhile is what gets replaced, and what going back brings back.
        page.refetch()
        // The project is changed as well, and once it is, looking it up no longer tells which pages it has.
        page.document?.refetch()
        let replaced = PageReading(page)

        if let reconciled = reconcilingCaptureReferences(in: RichTextArchiver.text(from: reading.richTextData, orPlainText: reading.plainText), with: page.unwrappedCaptures) {
            page.attributedText = reconciled
        } else {
            // The bytes as they were — also for a blob this build can't decode, which a round trip through the editor's format would empty.
            page.richTextData = reading.richTextData
            page.plainText = reading.plainText
        }
        page.visionLayoutData = reading.visionLayoutData
        page.visionTranscript = reading.visionTranscript
        page.ocrEngine = reading.ocrEngine
        // After the text: writing text moves an `empty` page to `recognized`, and the reading says which it was.
        page.recognitionState = reading.recognitionState
        page.isDone = reading.isDone

        // The row changed now, whatever the text's own date was; what is kept is whether it had been edited by hand since it was read.
        let now = Date()
        page.lastModified = now
        page.plainTextUpdatedAt = now
        if reading.isTextEditedSinceRead {
            page.createdAt = min(reading.createdAt, now.addingTimeInterval(-3))
        } else {
            page.markTextAsRead()
        }

        page.document?.lastModified = now
        if !isPartOfBatch { finish(page) }
        return replaced
    }

    /// Brings the export cache up to date with a page whose text was replaced, and saves.
    private static func finish(_ page: Page) {
        if let document = page.document {
            TextExportCacheService.replaceEntry(for: page, in: document)
        }
        page.modelContext?.saveOrReport()
    }

    /// `text` with its illustration references brought in line with `captures`, the illustrations the page has: a reference to one that isn't among them is removed along with the line it stood on, and one the text doesn't refer to is appended on a line of its own. `nil` when the text already agrees — the usual case.
    static func reconcilingCaptureReferences(in text: NSAttributedString, with captures: [PageCapture]) -> NSAttributedString? {
        let existing = Set(captures.compactMap(\.uuid))
        let referenced = InlineAttachments.captureIDs(in: text)
        let gone = referenced.filter { !existing.contains($0) }
        let unmentioned = captures.filter { capture in capture.uuid.map { !referenced.contains($0) } ?? false }
        guard !gone.isEmpty || !unmentioned.isEmpty else { return nil }

        let result = NSMutableAttributedString(attributedString: text)
        for id in gone {
            InlineAttachments.removeReference(to: id, from: result)
        }
        appendReferences(to: unmentioned, in: result)
        return NSAttributedString(attributedString: result)
    }

    /// Whether the page's text came from something other than Apple Vision (so "Restore Apple Vision Text" has something to restore).
    static func textCameFromModel(_ page: Page) -> Bool {
        guard let engine = page.ocrEngine else { return false }
        return !engine.hasPrefix("vision")
    }

    @concurrent
    private nonisolated static func read(source: PageImageSource, rotation: Int, fileName: String, configuration: OCREngineConfiguration, transcriber: (any PageTranscribing)?) async throws -> RecognizedPage {
        guard let image = PlatformImage.recognitionImage(from: source, userRotation: rotation) else {
            throw PageSeparationError.imageUnavailable
        }
        return try await OCRService.recognize(image, rotation: rotation, fileName: fileName, configuration: configuration, transcriber: transcriber)
    }

    /// - Returns: what the page held before.
    private static func commit(_ recognized: RecognizedPage, to page: Page, isPartOfBatch: Bool) -> PageReading {
        // As in `restore`; the reading can have taken minutes.
        page.refetch()
        page.document?.refetch()
        let replaced = PageReading(page)
        let text = apply(recognized, to: page, keeping: page.unwrappedCaptures)
        // Read by hand, a page is no longer waiting — and a reading that finds nothing is the "No text" state, as it is at import.
        page.recognitionState = text.length == 0 ? .empty : .recognized
        page.isDone = false
        page.markTextAsRead()
        page.document?.lastModified = Date()
        if !isPartOfBatch { finish(page) }
        return replaced
    }

    /// Writes a reading into `page`: text (with the inline references of `captures` appended, so the page's illustrations aren't orphaned by the rewrite), Vision layout and transcript, and engine provenance. Does not touch the export cache or the page's `recognitionState`.
    /// - Returns: the text that was written.
    @discardableResult
    static func apply(_ recognized: RecognizedPage, to page: Page, keeping captures: [PageCapture]) -> NSAttributedString {
        let text = NSMutableAttributedString(attributedString: recognized.richTextData.map { RichTextArchiver.attributedString(from: $0) }
            ?? NSAttributedString(string: recognized.text, attributes: [.font: PageTextStyle.storageFont]))
        appendReferences(to: captures, in: text)
        let written = NSAttributedString(attributedString: text)
        page.attributedText = written
        page.visionLayoutData = recognized.visionLayoutData
        page.visionTranscript = recognized.visionTranscript
        page.ocrEngine = recognized.ocrEngine
        return written
    }

    /// Appends the inline reference of each of `captures` to `text`, oldest first, each on a line of its own.
    private static func appendReferences(to captures: [PageCapture], in text: NSMutableAttributedString) {
        for capture in captures.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard let id = capture.uuid else { continue }
            InlineAttachments.appendReference(to: id, in: text)
        }
    }
}

/// A page's text and what says how it was read, as a value: what Recognize Text Again and Restore Apple Vision Text replace, kept so that the replacement can be undone (`PageRecognitionService.restore`).
nonisolated struct PageReading: Sendable {
    /// The text as stored (`Page.richTextData`) and its plain mirror.
    var richTextData: Data?
    var plainText: String
    var visionLayoutData: Data?
    var visionTranscript: String?
    var ocrEngine: String?
    var recognitionState: PageRecognitionState
    var isDone: Bool
    /// The two dates `Page.isTextEditedSinceRead` compares.
    var createdAt: Date
    var lastModified: Date

    init(_ page: Page) {
        richTextData = page.richTextData
        plainText = page.plainText
        visionLayoutData = page.visionLayoutData
        visionTranscript = page.visionTranscript
        ocrEngine = page.ocrEngine
        recognitionState = page.recognitionState
        isDone = page.isDone
        createdAt = page.createdAt
        lastModified = page.lastModified
    }

    /// Whether the text had been written by hand since it was read, as `Page.isTextEditedSinceRead` said then.
    var isTextEditedSinceRead: Bool {
        lastModified.timeIntervalSince(createdAt) > 2
    }
}

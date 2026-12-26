//
//  Models.swift
//  MultiScan
//
//  Created by Jordan Lucero on 5/23/25.
//

import Foundation
import SwiftData
import CoreGraphics
import SwiftUI

// `nonisolated`: the project builds with default main-actor isolation, but model objects are also read on `ProjectStore`'s model actor (App Intents, Spotlight, search). SwiftData, not an actor, owns their thread-safety — a model must only be touched on the actor that owns its context.
@Model
nonisolated final class Page {
    // MARK: - CloudKit Compatibility
    // All properties must have default values for CloudKit sync. Relationships must be optional.

    var pageNumber: Int = 0
    var document: Document?
    var createdAt: Date = Date()
    var isDone: Bool = false
    var thumbnailData: Data?

    /// Legacy (1.x/2.0) encoded array of `CGRect` line boxes from `VNRecognizeTextRequest`.
    /// Nothing reads it any more, but a field that has shipped stays; new imports write the richer `visionLayoutData` instead and leave this nil.
    var boundingBoxesData: Data?
    var lastModified: Date = Date()

    /// User rotation in degrees (0, 90, 180, 270) - non-destructive, applied at display time
    var rotation: Int = 0

    /// Toggle for increased contrast display adjustment
    var increaseContrast: Bool = false

    /// Toggle for increased black point display adjustment
    var increaseBlackPoint: Bool = false

    /// Original filename for display purposes
    var originalFileName: String?

    /// Full image data stored externally for efficiency. `nil` on a page that shows a region of a `SharedScan`, unless the scan was cut at a slant (`isCutOut`).
    @Attribute(.externalStorage)
    var imageData: Data?

    /// Rich text content stored as RTF (text only) or RTFD (text + inline attachments) data for CloudKit compatibility.
    /// Pre-2.0 data (1.6) is JSON-encoded AttributedString; `RichTextArchiver` sniffs the format on read and migrates lazily (every write produces RTF/RTFD).
    /// Use the `attributedText` computed property for convenient access.
    ///
    /// Up to 1.5 the text was a property of another name, `richText`, which opening the library with any later version drops. `nil` on a page that isn't waiting to be read means just that; `TextExportCacheService.recoverText(of:)` gets the text back where a copy is left.
    @Attribute(.externalStorage)
    var richTextData: Data?

    /// Stable, device-independent identity used by App Intents, Spotlight, and `SyncableEntity`.
    /// Optional on purpose: a non-optional `UUID()` default can stamp the *same* value onto every pre-existing row during lightweight migration. `ProjectMaintenance.backfillIdentityAndPlainText` assigns missing values, the same ones on every device.
    ///
    /// Its written form is a promise to things outside the app: saved shortcuts and the Spotlight manifest store it. So neither the type nor the value of an existing row may ever change.
    var uuid: UUID?

    /// Plain-text mirror of `richTextData`, kept in sync by the `attributedText` setter (and `init`).
    /// Stored as a real column so `#Predicate` full-text search runs in SQLite, Spotlight gets `textContent` without decoding RTF, and per-keystroke page filtering never touches external storage.
    ///
    /// Tables are mirrored as text, so that their cells can be searched and counted. Illustrations are not: nothing is left of their U+FFFC placeholder characters. See `InlineAttachments.searchablePlainText(of:)`.
    ///
    /// **Encrypted in CloudKit**, as is every field with a page's words in it that could still be. Encryption is CloudKit-side only: locally it stays an ordinary SQLite column, so `#Predicate` search is unaffected. Do not add `#Index` here — CloudKit rejects indexes on encrypted fields.
    ///
    /// `.externalStorage` does not make up for it. It is about the local file only: in iCloud a value becomes a `CKAsset`, which CloudKit encrypts by itself, only when it would make the record too large. Smaller ones, which is what most pages' text is, are ordinary, readable `Data` fields. So `Data` with a page's words in it is marked just like a `String`. `richTextData` and `Document.textExportCache` are such readable fields, and stay that way: they shipped with 1.6, and CloudKit can't encrypt a field afterwards.
    @Attribute(.allowsCloudEncryption)
    var plainText: String = ""

    /// When `plainText` was last derived from `richTextData`. `nil` or older than `lastModified` means the mirror is stale (e.g., written by a build without this column) and is re-derived on backfill.
    var plainTextUpdatedAt: Date?

    // MARK: - 2.0 additive fields (no SwiftData schema-version bump needed — see the bump rules in `SchemaVersioning.swift`)

    /// Structured Vision result for this page's image: paragraphs, lines, tables, and their normalized regions, encoded as a `VisionDocumentLayout` (binary plist).
    ///
    /// **Always written by Vision, whatever OCR engine produced the page text.** When the user picks a local transformer model (Core AI / LM Studio), Vision still runs so Smart Separate, future layout features, and the `visionTranscript` fallback have the geometry they need. External storage: a dense page can carry several hundred lines.
    ///
    /// **Encrypted in CloudKit**: it repeats the whole transcript, and is small enough to be an ordinary field (see `plainText`).
    @Attribute(.externalStorage, .allowsCloudEncryption)
    var visionLayoutData: Data?

    /// Vision's plain transcript of this page's image (`DocumentObservation.Container.Text.transcript`), stored even when another engine wrote `richTextData`, so both results survive side by side. `nil` for legacy rows and for pages created before 2.0.
    ///
    /// **Encrypted in CloudKit**, like `plainText` and for the same reason: it is a complete, readable copy of the page's text in an ordinary record field. CloudKit accepts encryption only on a field that is new to the schema — this one is, as long as schema 3 has not been promoted (a development environment that already has this or another of the encrypted fields as a plain one must be reset before `-initializeCloudKitSchema` runs again). No `#Index` on it, ever. Fields that shipped with 1.x (`Document.name`, `originalFileName`, `thumbnailData`, `boundingBoxesData`) can never be converted.
    @Attribute(.allowsCloudEncryption)
    var visionTranscript: String?

    /// Identifier of the OCR engine whose output became `richTextData` at import — see `OCREngineKind.provenanceIdentifier(…)` (e.g. `"vision"`, `"server:qwen2.5-vl-7b"`). `nil` for legacy rows (which were all Vision).
    var ocrEngine: String?

    /// Non-nil when this page begins a chapter / section / part. The value is the heading shown in the thumbnail sidebar, the page grid, the Digest, and exports.
    /// Set by hand (page context menu ▸ Mark Chapter Start), or by an import whose files were in subfolders (`ProjectImportPipeline`). Reordering treats chapters as containers, so the mark can move to another page — see `ChapterSections`.
    ///
    /// **Encrypted in CloudKit**: a heading is words from the page (see `plainText`).
    @Attribute(.allowsCloudEncryption)
    var sectionTitle: String?

    /// `true` when `sectionTitle` was assigned by automatic chapter detection rather than by the user. Detection is on hold (see `ChapterDetector.swift`), so nothing sets or reads this today; it stays in the schema for marks earlier builds made and for the feature's return.
    var sectionTitleIsAutomatic: Bool = false

    /// Smart Separate: `0` = the page shows a whole scanned image; `1` / `2` = the first / second page, in reading order (left then right, or right then left in a Hebrew or Arabic book, see `PageSplitter`), of a two-page scan that was separated — at import or later (`PageSeparationService`).
    var splitPosition: Int = 0

    /// The scan this page shows a region of, when Smart Separate split it off a two-page scan. `nil` for an ordinary page, whose image is its own `imageData`. See `SharedScan.swift`.
    var sharedScan: SharedScan?

    /// The region of the image this page shows: normalized (0…1), upper-left origin, in the EXIF-upright image *before* the user's `rotation`. The default (0, 0, 1, 1) is the whole image. Four scalars rather than a blob so the fields stay plain and mergeable in CloudKit (same reasoning as `PageCapture`'s rectangle). Use `imageCrop`.
    var cropX: Double = 0
    var cropY: Double = 0
    var cropWidth: Double = 1
    var cropHeight: Double = 1

    /// Artwork / illustration captures cropped from this page's image and placed inline in its text. Cascade: deleting the page deletes its captures.
    @Relationship(deleteRule: .cascade) var captures: [PageCapture]? = []

    /// Where the page's text stands (`PageRecognitionState`'s raw value): 0 = the page has been read (every page from before this field existed), 1 = it is still waiting to be read, 2 = it was read and no text was found. Use `recognitionState`.
    var recognitionStateRaw: Int = 0

    /// The number that is printed on this page, as `PrintedNumber` writes it ("42", "xii", "42–43"): found by `PageNumberDetector`, or set by hand. `nil` when none is to be seen; what such a page is called is worked out from its neighbors (PrintedNumber.swift), and only stored once they change (`PrintedNumberOrigin.settled`). Only a project with `Document.usesDetectedPageNumbers` goes by it.
    ///
    /// **Encrypted in CloudKit**: it is read off the page (see `plainText`).
    @Attribute(.allowsCloudEncryption)
    var printedNumber: String?

    /// Where `printedNumber` comes from (`PrintedNumberOrigin`'s raw value). Use `printedNumberOrigin`.
    var printedNumberOriginRaw: Int = 0

    #Index<Page>([\.uuid])

    /// Rich text accessor that encodes/decodes `richTextData` via RichTextArchiver.
    /// This is the single funnel for local text writes. Refreshes the plain-text mirror and timestamps.
    ///
    /// Encoding picks the format: RTF when the text has no attachments, RTFD (flattened package) when it does — see `RichTextArchiver.richTextData(from:)`.
    var attributedText: NSAttributedString {
        get {
            // No data, or data this build can't read: the plain-text mirror is the copy that is left. Whoever adds something to the page's text and stores it again (an illustration, a cleanup) then adds it to that, and not to nothing.
            RichTextArchiver.text(from: richTextData, orPlainText: plainText)
        }
        set {
            // Text that can't be encoded with its attachments is stored without them; text that can't be encoded at all leaves the blob as it was. Writing `nil` here replaced a page's formatted text with nothing.
            if let data = RichTextArchiver.richTextData(from: newValue) ?? RichTextArchiver.rtfData(from: newValue) {
                richTextData = data
            }
            plainText = InlineAttachments.searchablePlainText(of: newValue)
            // Anything written into a page that was found empty (an illustration captured on it, say) ends the "No text" state.
            if recognitionState == .empty, newValue.length > 0 { recognitionState = .recognized }
            let now = Date()
            lastModified = now
            plainTextUpdatedAt = now
            document?.lastModified = now
        }
    }

    /// Creates a page from OCR output.
    /// - Parameters:
    ///   - text: plain transcript, used for `plainText` and — when `richTextData` is nil — encoded as the page's rich text on the storage font.
    ///   - richTextData: pre-encoded RTF/RTFD when the engine produced formatting (markdown-based transcribers). `nil` encodes `text`.
    init(
        pageNumber: Int,
        text: String,
        imageData: Data?,
        originalFileName: String? = nil,
        richTextData: Data? = nil,
        visionLayoutData: Data? = nil,
        visionTranscript: String? = nil,
        ocrEngine: String? = nil
    ) {
        self.pageNumber = pageNumber
        self.imageData = imageData
        self.originalFileName = originalFileName
        self.createdAt = Date()
        self.isDone = false
        self.thumbnailData = nil
        let now = Date()
        self.lastModified = now
        self.uuid = UUID()
        self.plainText = text.strippingAttachmentCharacters()
        self.plainTextUpdatedAt = now
        self.visionLayoutData = visionLayoutData
        self.visionTranscript = visionTranscript
        self.ocrEngine = ocrEngine
        self.captures = []
        // Encode directly to avoid touching lastModified via the computed setter during init
        self.richTextData = richTextData ?? RichTextArchiver.rtfData(
            from: NSAttributedString(string: text, attributes: [.font: PageTextStyle.storageFont])
        )
    }

    /// A page that is part of the project but hasn't been read yet: it has its image, no text. Created by the import pipeline, which reads these one after another (`ProjectImportPipeline`).
    init(pending pageNumber: Int, imageData: Data?, originalFileName: String?, thumbnailData: Data? = nil) {
        self.pageNumber = pageNumber
        self.imageData = imageData
        self.originalFileName = originalFileName
        self.thumbnailData = thumbnailData
        let now = Date()
        self.createdAt = now
        self.lastModified = now
        self.uuid = UUID()
        self.plainText = ""
        self.plainTextUpdatedAt = now
        self.captures = []
        self.richTextData = nil
        self.recognitionStateRaw = PageRecognitionState.pending.rawValue
    }

    /// Where the page's text stands — see `PageRecognitionState`.
    var recognitionState: PageRecognitionState {
        get { PageRecognitionState(rawValue: recognitionStateRaw) ?? .recognized }
        set { recognitionStateRaw = newValue.rawValue }
    }

    /// Where `printedNumber` comes from — see `PrintedNumberOrigin`.
    var printedNumberOrigin: PrintedNumberOrigin {
        get { PrintedNumberOrigin(rawValue: printedNumberOriginRaw) ?? .detected }
        set { printedNumberOriginRaw = newValue.rawValue }
    }

    /// Whether nothing on the page and nobody says what its number is, so that it goes by the pages around it.
    var isNumberWorkedOut: Bool {
        switch printedNumberOrigin {
        case .detected: printedNumber == nil
        case .isNot: true
        case .byHand, .unnumbered, .settled: false
        }
    }

    /// Decodes the structured Vision layout, if this page has one (2.0+ imports).
    var visionLayout: VisionDocumentLayout? {
        VisionDocumentLayout.decode(visionLayoutData)
    }

    /// Non-optional captures array for convenient read access.
    var unwrappedCaptures: [PageCapture] {
        captures ?? []
    }

    // MARK: - Image source (whole scan or a region of a shared one)

    /// The region of the image this page shows, or `nil` for the whole image. See `cropX`.
    var imageCrop: CGRect? {
        get {
            guard cropX != 0 || cropY != 0 || cropWidth != 1 || cropHeight != 1 else { return nil }
            return CGRect(x: cropX, y: cropY, width: cropWidth, height: cropHeight)
        }
        set {
            let rect = newValue ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            cropX = rect.origin.x
            cropY = rect.origin.y
            cropWidth = rect.width
            cropHeight = rect.height
        }
    }

    /// Whether Smart Separate split this page off a two-page scan.
    var isSeparated: Bool {
        sharedScan != nil
    }

    /// The image bytes this page draws from — its own, or the scan it shares with its facing page. **Every reader of a page's image goes through this (or `imageSource`), never `imageData` directly**, or separated pages show nothing.
    ///
    /// What is read here stays in memory for as long as the page object does. Code that shows or reads one page after another uses `loadImageSource()` (PageImageLoading.swift), which leaves nothing behind.
    var sourceImageData: Data? {
        imageData ?? sharedScan?.imageData
    }

    /// Bytes + crop, ready to hand to `PlatformImage.processedCGImage(from:)` off the main actor.
    var imageSource: PageImageSource? {
        guard let data = sourceImageData else { return nil }
        return PageImageSource(data: data, crop: isCutOut ? nil : imageCrop)
    }

    /// Whether `imageData` is this half of a scan by itself: it was cut at a slant, and the other page's corner is transparent (ScanCut.swift). `imageCrop` still says where on the scan the half is, and is not applied to this picture once more.
    ///
    /// Reads the image. Who only wants to show the page asks for `loadImageSource()`.
    var isCutOut: Bool {
        splitPosition != 0 && imageData != nil
    }

    /// The other page(s) cut from the same scan.
    var facingPages: [Page] {
        (sharedScan?.unwrappedPages ?? []).filter { $0 !== self }
    }

    /// `true` once the page's text has been changed since import or the page was marked reviewed — what "this will replace the page's text" confirmations key on. Imports stamp `createdAt` and `lastModified` together; every later text write moves `lastModified`.
    var hasBeenEditedOrReviewed: Bool {
        isDone || isTextEditedSinceRead
    }

    /// Whether the text has been written since it was last read from the image (import, Recognize Text Again, Restore Apple Vision Text, Smart Separate).
    var isTextEditedSinceRead: Bool {
        lastModified.timeIntervalSince(createdAt) > 2
    }

    /// The text now on the page is a reading of its image, not someone's edit. Every path that *reads* a page calls this after writing the text — writing moves `lastModified`, and without this a page read again once counted as "edited" for good, so every later confirmation warned about work that was never done.
    func markTextAsRead() {
        createdAt = lastModified
    }

    /// "Page N" by the page's place in the project, whatever is printed on it: for file names. On screen a page goes by its `displayLabel`.
    var title: String {
        PageDisplayLabel.plain(number: pageNumber, total: pageNumber).short
    }

    /// The number printed on the physical page, per the project's numbering (`PageNumbering`: detected on the pages, or counted from the ranges someone set), e.g. "iv" for front matter or "17" once counting starts. `nil` when the project has no printed numbering, or the page no number.
    ///
    /// Resolves the whole plan on every call (it has to find where each range's anchor page currently sits). Fine for one page; anything drawing many pages — the sidebar, the page grid, export — asks `Document.pageLabels()` once instead.
    var printedPageLabel: String? {
        guard let document else { return nil }
        return PageNumbering.printedLabel(forProjectPage: pageNumber, in: document)
    }

    /// How this page is named on screen — its printed number when the project has numbering, its place in the project otherwise. In a project with numbering this resolves the whole plan (see `printedPageLabel`); lists ask `Document.pageLabels()` once.
    var displayLabel: PageDisplayLabel {
        guard let document else { return .plain(number: pageNumber, total: pageNumber) }
        // Then nothing about the other pages matters but how many there are.
        guard document.hasPrintedNumbering else { return .plain(number: pageNumber, total: document.labeledPageCount) }
        return document.pageLabels()[pageNumber]
    }
}

/// Who says what `Page.printedNumber` is. Detection leaves alone what a person has said.
nonisolated enum PrintedNumberOrigin: Int, Sendable {
    /// Detection, or nobody yet.
    case detected = 0
    /// Someone set the number.
    case byHand = 1
    /// Someone said that the page has none and isn't counted ("Unnumbered Page"). `printedNumber` keeps what was there, for when the mark is taken off again.
    case unnumbered = 2
    /// Worked out from the pages around it, and stored when one of them was deleted or moved (`PageNumberKeeper`).
    case settled = 3
    /// The page shows no number, and what is known is that it is **not** `printedNumber`: that was the page beside it, which has been deleted or moved. It can still turn out to be another one. With no `printedNumber` it is none at all, whatever stands around it (`ProjectCombiner`).
    case isNot = 4
}

/// Where a page's text stands.
///
/// Stored as `Page.recognitionStateRaw`. `pending` says only that the page hasn't been read — whether something is reading it *right now* is the import pipeline's runtime state (`ImportActivity`), because a page can also be left pending by an import that was interrupted, or arrive pending from another device that is still importing.
nonisolated enum PageRecognitionState: Int, Sendable {
    /// The page has been read and has text (or had it; a page the user emptied by hand stays here).
    case recognized = 0
    /// The page is waiting to be read: it shows its image, and the text panel shows progress instead of an editor.
    case pending = 1
    /// The page has no text: none was found, it was imported without, or it couldn't be read (`Page.ocrEngine` says which). The text panel offers to add some instead of showing an empty editor.
    case empty = 2
}

@Model
nonisolated final class Document {
    // MARK: - CloudKit Compatibility
    // All properties must have default values for CloudKit sync. Relationships must be optional.

    var name: String = ""
    var totalPages: Int = 0
    var createdAt: Date = Date()
    @Relationship(deleteRule: .cascade) var pages: [Page]? = []

    /// Optional project emoji for visual customization
    var emoji: String?

    /// Cached storage size in bytes (external storage size isn't easily queryable)
    var cachedStorageBytes: Int64 = 0

    /// Pre-computed cache of all page text data for efficient export.
    /// Stored as an encoded `TextExportCache` (JSON up to 1.6, a property list since) to avoid loading individual page external storage files.
    /// See `TextExportCacheService` for cache management.
    @Attribute(.externalStorage)
    var textExportCache: Data?

    /// Stable, device-independent identity (see `Page.uuid` for why this is optional, and why it must never change).
    var uuid: UUID?

    /// Last local edit to the project itself or any of its pages (rename, emoji, page text).
    /// Optional so legacy rows fall back to the derived page dates in `lastModifiedDate`.
    var lastModified: Date?

    // MARK: - 2.0 additive fields

    /// Printed page numbering plan (`PrintedNumberingPlan`, JSON): ranges with a numbering style and start value — typically Roman front matter from the first page and Arabic numbering from the first body page, optionally more (an appendix restarting at 1). Each range is anchored to the **page it starts on** (`Page.uuid`), not to a position, so labels follow their pages through inserts, deletes, reorders, and Smart Separate. `nil` = not configured; the UI then shows project page numbers only. One small blob rather than scattered scalars so a CloudKit merge can never mix two devices' half-plans.
    ///
    /// Earlier schema-3 development builds wrote position-based ranges into this same field (plan version 1); `printedNumbering` converts those on read and `ProjectMaintenance` rewrites them at launch. See `PageNumbering.swift`.
    var printedNumberingData: Data?

    /// Pages go by the numbers detected on them (`Page.printedNumber`, `PageNumberDetector`) and not by the ranges in `printedNumberingData`, which stay stored for when this is switched off again.
    var usesDetectedPageNumbers: Bool = false

    /// The project came from a bundle file (`ProjectBundle.swift`). Its text was read by a model that this device may not have, so Recognize Text Again asks which one to use instead of taking the one in Settings, once for the project (`rereadingModel`). Pages added to a project from a bundle don't make it one.
    var isFromBundle: Bool = false

    /// What was answered then: the model as `Page.ocrEngine` names one (`OCREngineConfiguration.modelIdentifier`). `nil` until it has been asked. Synced with the project, by decision; a device that doesn't have the model asks again, and its answer takes the place of this one. See `ProjectImportPipeline.chooseEngine`.
    var rereadingModel: String?

    /// Original scans shared by pages that Smart Separate split apart (`SharedScan.swift`). Cascade: deleting the project deletes them.
    @Relationship(deleteRule: .cascade, inverse: \SharedScan.document)
    var sharedScans: [SharedScan]? = []

    #Index<Document>([\.uuid])

    init(name: String, totalPages: Int = 0) {
        self.name = name
        self.totalPages = totalPages
        self.createdAt = Date()
        self.pages = []
        self.emoji = nil
        self.cachedStorageBytes = 0
        self.uuid = UUID()
        self.lastModified = nil
    }

    // MARK: - Convenience Accessors

    /// Non-optional pages array for convenient access. Returns empty array if nil.
    var unwrappedPages: [Page] {
        pages ?? []
    }

    /// The project's pages for a caller that only needs their small columns — page number, review mark, dates, identity, file name, split position, chapter title, recognition state, printed number — and none of what makes a page row heavy.
    ///
    /// ⚠️ **Walking `pages` loads every page's whole row**, and a row holds the page's thumbnail and both plain transcripts inline (only the scan and the rich text are external files).
    ///
    /// So the pages are fetched first with only those columns (`propertiesToFetch`), and the relationship is read while they are held: SwiftData hands back the page objects it already has instead of loading them again, page by page. The result is the relationship's own array — same pages, same observation, same pending changes as `unwrappedPages`. Reading any other property of one of these pages loads that page's row. If the fetch can't run (no context yet, a store that refuses it) this is simply `unwrappedPages`.
    ///
    /// ⚠️ **It isn't as light as it is meant to be.** On macOS 27.4 `propertiesToFetch` doesn't reach the SQL: the whole rows are read from the file all the same, and only what the objects keep is small. With 25 KB thumbnails that is 4 ms per hundred pages, so it is for doing something with one project's pages, not for finding out something about them in passing. Who only wants to know something asks for `PageRow`s, which are values, or for a count (`isAwaitingCloudData`, `ProjectFigures`).
    ///
    /// Without the pages another device has deleted. They stay in the relationship until the project is fetched again, and a card on Home that was drawn in the meantime ended the app (ModelLiveness.swift). A page the fetch didn't return isn't necessarily gone, since it can have changes that aren't saved yet, so the store is asked about each of those. There normally are none.
    func lightweightPages() -> [Page] {
        guard let modelContext else { return unwrappedPages }
        let id = persistentModelID
        var descriptor = FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id))
        descriptor.propertiesToFetch = [\.pageNumber, \.isDone, \.lastModified, \.uuid, \.plainTextUpdatedAt, \.originalFileName, \.splitPosition, \.sectionTitle, \.recognitionStateRaw, \.printedNumber, \.printedNumberOriginRaw]
        guard let loaded = try? modelContext.fetch(descriptor) else { return unwrappedPages }
        return withExtendedLifetime(loaded) {
            let pages = unwrappedPages
            let loadedIDs = Set(loaded.map(\.persistentModelID))
            guard !pages.allSatisfy({ loadedIDs.contains($0.persistentModelID) }) else { return pages }
            // One question instead of one for every page.
            guard existsInStore else { return [] }
            return pages.filter { loadedIDs.contains($0.persistentModelID) || $0.existsInStore }
        }
    }

    /// Has the context look up the project and all its pages again. **Call it before changing anything about pages that have been held for a while, and before comparing what they say with what they said earlier in order to write to them** (for a single page, `refetch()` on it does). A change from another device is in the store, while an object someone is holding goes on saying what it said until its row is fetched. The comparison finds nothing new, and the save writes the whole row, whichever property was changed: marking a page as reviewed puts its old text over the correction.
    ///
    /// Two queries, however many pages there are. The project's own row says which pages it has: those deleted elsewhere are out of the list afterwards, and can't be read by mistake (ModelLiveness.swift). Fetching only the pages' small columns is enough: the rest of a row that has changed is read again when it is asked for (tried on macOS 27.4, the external files too). An object with unsaved changes stays as it is, so a project that has some goes on listing the pages deleted elsewhere. Where whole pages are read or changed, go over `pagesInStore()`, which leaves them out either way.
    func refetchWithPages() {
        refetch()
        _ = lightweightPages()
    }

    /// The project's pages in page order (`inPageOrder()`) — the order every list, export, and the Digest show.
    var sortedPages: [Page] {
        unwrappedPages.inPageOrder()
    }

    /// Typed view of `printedNumberingData`. Setting `nil` turns printed numbering off.
    /// Reads accept the position-based plan earlier development builds wrote and anchor it to the pages currently at those positions; writes always produce the current form.
    var printedNumbering: PrintedNumberingPlan? {
        get { PrintedNumberingPlan.decode(printedNumberingData, pages: sortedPages) }
        set { printedNumberingData = newValue?.encoded() }
    }

    /// Whether pages are called by a printed number at all, detected or counted from ranges.
    var hasPrintedNumbering: Bool {
        usesDetectedPageNumbers || printedNumberingData != nil
    }

    /// Every page's on-screen name, resolved once: what the sidebar, the page grid, the text panel header, the page menus, and export all show. See `PageDisplayLabel`.
    /// - Parameter sortedPages: the project's pages in order, from a caller that has them.
    func pageLabels(of sortedPages: [Page]? = nil) -> PageLabels {
        guard hasPrintedNumbering else { return PageLabels(total: labeledPageCount, isNumbered: false, printed: [:]) }
        return pageLabels(ofPagesInOrder: sortedPages ?? self.sortedPages, total: labeledPageCount)
    }

    /// The same from the rows of the store (`PageRow`), for a caller that has no use for the pages themselves: search results, the Spotlight index. As the pages were saved.
    func pageLabels(of rows: [PageRow]) -> PageLabels {
        pageLabels(ofPagesInOrder: rows.inPageOrder(), total: max(totalPages, rows.count))
    }

    private func pageLabels(ofPagesInOrder pages: [some NumberedPage], total: Int) -> PageLabels {
        if usesDetectedPageNumbers {
            return PageLabels(total: total, isNumbered: true, printed: PageNumbering.detectedLabels(of: pages))
        }
        guard let plan = PrintedNumberingPlan.decode(printedNumberingData, pages: pages) else {
            return PageLabels(total: total, isNumbered: false, printed: [:])
        }
        // Up to the highest number there is, not the number of pages: the two differ while pages are arriving, and while an insertion has moved the later pages up but not put its own in yet.
        return PageLabels(total: total, isNumbered: true, printed: plan.resolved(against: pages).labels(pageCount: pages.last?.pageNumber ?? 0))
    }

    /// The N of "Page 3 of N": the size of the project, which can be ahead of the pages that are here. An import puts its pages in a few at a time, and a project syncing down arrives page by page. Counting only what has arrived made the header read "Page 3 of 192" in a 300-page import.
    fileprivate var labeledPageCount: Int {
        max(totalPages, unwrappedPages.count)
    }

    /// Whether reading a page of this project again asks which model to use, whatever Settings says.
    var asksForRereadingModel: Bool {
        isFromBundle && rereadingModel == nil
    }

    /// Pages that are still waiting to be read.
    var pendingPages: [Page] {
        unwrappedPages.filter { $0.recognitionState == .pending }
    }

    /// Non-optional shared scans for convenient read access.
    var unwrappedSharedScans: [SharedScan] {
        sharedScans ?? []
    }

    // MARK: - Computed Properties

    /// Returns the most recently modified page (for thumbnail preview). Asked of the store, which hands over that one page and looks at no other's thumbnail or text.
    var lastModifiedPage: Page? {
        guard let modelContext else { return unwrappedPages.max(by: { $0.lastModified < $1.lastModified }) }
        // The number only decides between pages with the same date, so that the answer doesn't change from one time to the next.
        var newest = FetchDescriptor<Page>(
            predicate: Page.isPage(ofProject: persistentModelID),
            sortBy: [SortDescriptor(\.lastModified, order: .reverse), SortDescriptor(\.pageNumber)]
        )
        newest.fetchLimit = 1
        return (try? modelContext.fetch(newest))?.first
    }

    /// How many of the project's pages are marked as reviewed, counted by the store.
    var reviewedPageCount: Int {
        guard let modelContext else { return unwrappedPages.count(where: \.isDone) }
        let id = persistentModelID
        // Written like `Page.isPage(ofProject:)`.
        let reviewed = FetchDescriptor<Page>(predicate: #Predicate { $0.document != nil && $0.document!.persistentModelID == id && $0.isDone })
        return (try? modelContext.fetchCount(reviewed)) ?? 0
    }

    /// Returns the date of the most recent modification (project metadata or any page)
    var lastModifiedDate: Date {
        [lastModifiedPage?.lastModified, lastModified, createdAt].compactMap { $0 }.max() ?? createdAt
    }

    /// How much of a project has been reviewed, in percent. Rounded down, so that 100 % means every page. In whole numbers: `Int(29.0 / 100 * 100)` is 28.
    static func percentReviewed(_ reviewed: Int, of total: Int) -> Int {
        total > 0 ? reviewed * 100 / total : 0
    }

    /// Formatted storage size string (e.g., "45.2 MB")
    var formattedStorageSize: String {
        ByteCountFormatter.string(fromByteCount: cachedStorageBytes, countStyle: .file)
    }

    /// Recounts the cached storage size from every page.
    ///
    /// **Expensive: this reads every page's full-size image from external storage, on the calling actor.** Nothing in the app does that; the tests check the figure kept in small steps against it. A change to one page — deleting it, optimizing its image, separating or rejoining it, adding or removing a capture — must use `adjustStorageSize(by:)` with `Page.storageBytes` instead: recounting after deleting one page of a 300-page project used to load 300 images on the main actor.
    func recalculateStorageSize() {
        var totalBytes: Int64 = 0
        for page in unwrappedPages {
            totalBytes += page.storageBytes
        }
        // A separated scan is stored once, however many pages show it.
        for scan in unwrappedSharedScans {
            totalBytes += Int64(scan.imageData?.count ?? 0)
        }
        if let textExportCache = textExportCache {
            totalBytes += Int64(textExportCache.count)
        }
        cachedStorageBytes = totalBytes
    }

    /// Moves the cached storage size by what was just added (positive) or removed (negative).
    func adjustStorageSize(by delta: Int64) {
        cachedStorageBytes = max(0, cachedStorageBytes + delta)
    }
}

extension Document {
    /// Has the views run again that show anything of this project. For what a fetch has brought: it changes the object and tells nobody (ProjectLibrary.swift). Nothing is changed by this, and nothing has to be saved.
    ///
    /// In this file because the registrar, which `@Model` makes, is private.
    func tellViews() {
        func tell<Value>(_ property: KeyPath<Document, Value>) {
            _$observationRegistrar.withMutation(of: self, keyPath: property) {}
        }
        tell(\.name)
        tell(\.emoji)
        tell(\.totalPages)
        tell(\.lastModified)
        tell(\.cachedStorageBytes)
        tell(\.printedNumberingData)
        tell(\.usesDetectedPageNumbers)
        tell(\.pages)
        tell(\.sharedScans)
    }
}

// MARK: - Page order

nonisolated extension Sequence<Page> {
    /// The pages by page number. **The one place that says what page order is**: whatever lists, exports or renumbers pages sorts them with this, so that no two of them can disagree.
    ///
    /// Two pages can have the same number for a while: two devices that each added a page while offline both called it number 11. Those go by identity, and then by date, which come out the same on every device. When such pages are renumbered, each device gives them the same new numbers.
    ///
    /// Each number is read once and compared as a plain value. Reading a model's property is slow, and a sort's comparison would do it twice each time: 26 ms for a thousand pages against 1.5 ms, several times per page turn.
    func inPageOrder() -> [Page] {
        map { (number: $0.pageNumber, page: $0) }
            .sorted { $0.number != $1.number ? $0.number < $1.number : Self.precedes($0.page, sameNumbered: $1.page) }
            .map(\.page)
    }

    private static func precedes(_ page: Page, sameNumbered other: Page) -> Bool {
        let (id, otherID) = (page.uuid?.uuidString ?? "", other.uuid?.uuidString ?? "")
        return id != otherID ? id < otherID : page.createdAt < other.createdAt
    }
}

nonisolated extension Page {
    /// Turns the page's picture by `degrees` clockwise (a multiple of 90; non-destructive, like `rotation` itself) — and takes the rectangles of its illustrations along. A capture's `normalizedRect` is in the page *as displayed*; left behind, it pointed at the wrong part of the turned page (where Recapture… starts, and where Rejoin puts the illustration on the whole scan).
    func rotateDisplay(by degrees: Int) {
        rotation = (((rotation + degrees) % 360) + 360) % 360
        // Each capture once, however the relationship lists it: a rectangle turned twice is in the wrong place again.
        var turned = Set<PersistentIdentifier>()
        for capture in unwrappedCaptures where turned.insert(capture.persistentModelID).inserted {
            capture.normalizedRect = NormalizedGeometry.clampedToUnit(NormalizedGeometry.rotated(capture.normalizedRect, clockwise: degrees))
        }
    }

    /// What this page contributes to its project's storage figure: its own image, thumbnail, text, layout, and captures. A shared scan is not included — it belongs to the project, however many pages show it. Reads this page's blobs (one image), not the project's.
    var storageBytes: Int64 {
        var bytes = Int64(imageData?.count ?? 0)
        bytes += Int64(thumbnailData?.count ?? 0)
        bytes += Int64(richTextData?.count ?? 0)
        bytes += Int64(boundingBoxesData?.count ?? 0)
        bytes += Int64(visionLayoutData?.count ?? 0)
        for capture in unwrappedCaptures {
            bytes += capture.storageBytes
        }
        return bytes
    }
}

nonisolated extension PageCapture {
    /// The capture's pixels and thumbnail.
    var storageBytes: Int64 {
        Int64(imageData?.count ?? 0) + Int64(thumbnailData?.count ?? 0)
    }
}

// MARK: - Attachment placeholder stripping

nonisolated extension String {
    /// Removes the U+FFFC object-replacement characters that stand in for inline attachments (artwork captures, tables) in `NSAttributedString.string`, so plain-text mirrors, statistics, search, and Smart Cleanup only ever see real text.
    func strippingAttachmentCharacters() -> String {
        guard contains("\u{FFFC}") else { return self }
        return replacingOccurrences(of: "\u{FFFC}", with: "")
    }
}

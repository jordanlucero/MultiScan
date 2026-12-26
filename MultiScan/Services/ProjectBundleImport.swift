//
//  ProjectBundleImport.swift
//  MultiScan
//
//  Making pages out of a bundle file (ProjectBundle.swift). `ProjectImportPipeline` puts them into a project, new or open, in its queue with every other import. Nothing is read by a model here: the pages come with their text.
//
//  ## A stranger's file
//  A bundle can come from anybody, and its checksums only say that it is as it was written. What is in it goes into the library, is opened again every day, and syncs to every device of the user, so a page that ends the app would do that everywhere and for good. `ProjectBundle.Reader` has seen to it that the file fits together and that nothing in it is used twice. Here, for every page and off the main actor:
//  - **Identities are new**, all of them, and what refers to one is changed along with it (the text to its illustrations, the numbering to its pages). A bundle can be of a project that is still in the library, or be imported twice, and everything durable goes by `uuid` (`Page.uuid`). Nobody else gets to choose one.
//  - **Pictures** have to be something ImageIO knows. One that isn't is left out, the page stays, and the user is told. The thumbnail has to be as small as a thumbnail; otherwise it is made again.
//  - **Text** is decoded once, and has in it what this app puts there: text, its own tables, references to the page's own illustrations, and links to the web and to mail addresses. Pasting is as strict (PastedText.swift). A text with nothing else in it stays as it was written, to the byte.
//  - **Layouts** are checked for numbers that aren't places on a page: converting an infinite one to a whole number ends the app. A layout that isn't right is left out, because it can be made again.
//  - **Everything small** is brought within what the app itself would write: a turn is a quarter turn, a crop is inside the picture, a name is one line. A date in the future is now, or the project would stay the newest on Home for as long as that lasts.
//
//  ## Dates
//  The project keeps its date, which is where it stands on Home, and so do the pages. `Page.createdAt` and `lastModified` say together whether a text was edited by hand since it was read, so both are taken as they are.
//

import Foundation
import ImageIO
import SwiftData
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - A bundle that is being imported

/// An open bundle: what it says about the project, and its pages a few at a time (`batch(from:having:)`).
nonisolated final class BundledProject: Sendable {
    let name: String
    let emoji: String?
    let createdAt: Date
    let lastModified: Date
    let numbering: PrintedNumberingPlan?
    let usesDetectedPageNumbers: Bool

    var pageCount: Int { manifest.pages.count }
    /// At most this is written to the library: everything in a bundle is used once.
    var byteCount: Int { reader.fileSize }
    /// The largest single picture, for the question whether there is room.
    let largestPicture: Int

    private let reader: ProjectBundle.Reader
    private var manifest: ProjectBundle.Manifest { reader.manifest }
    /// The identities in the file, and the ones the pages get.
    private let pageIDs: [UUID: UUID]
    private let now = Date()

    /// Opens and checks the file. Throws `ProjectBundle.BundleError` when it isn't a whole bundle.
    @concurrent
    static func open(_ url: URL) async throws -> BundledProject {
        try BundledProject(ProjectBundle.Reader(url))
    }

    private init(_ reader: ProjectBundle.Reader) {
        self.reader = reader
        let manifest = reader.manifest
        let pageIDs = Dictionary(uniqueKeysWithValues: manifest.pages.map { ($0.id, UUID()) })
        self.pageIDs = pageIDs
        largestPicture = (manifest.scans.map(\.image) + manifest.pages.compactMap(\.image)).map(reader.size).max() ?? 0

        let project = manifest.project
        name = BundledText.line(project.name) ?? ProjectImportPipeline.defaultProjectName()
        // One character. One can be made of any number of combining marks.
        emoji = project.emoji?.first.flatMap { $0.unicodeScalars.count <= 16 ? String($0) : nil }
        createdAt = Self.date(project.createdAt, now: now)
        lastModified = max(Self.date(project.lastModified, now: now), createdAt)
        usesDetectedPageNumbers = project.usesDetectedPageNumbers
        numbering = PrintedNumberingPlan.decode(project.numbering, pages: [PageRow]()).flatMap { plan in
            let ranges = plan.ranges.prefix(manifest.pages.count + 1).compactMap { range -> PrintedNumberingRange? in
                guard let anchor = range.startPageID else { return PrintedNumberingRange(startPageID: nil, style: range.style, startValue: range.startValue) }
                return pageIDs[anchor].map { PrintedNumberingRange(startPageID: $0, style: range.style, startValue: range.startValue) }
            }
            return ranges.isEmpty ? nil : PrintedNumberingPlan(ranges: ranges, unnumberedPageIDs: Set(plan.unnumberedPageIDs.compactMap { pageIDs[$0] }))
        }
    }

    private static func date(_ date: Date, now: Date) -> Date {
        (Date(timeIntervalSince1970: 0)...now).contains(date) ? date : now
    }

    // MARK: Pages

    /// Some of the pages in order, and the scans they show that weren't in a batch before.
    struct Batch: Sendable {
        var pages: [BundledPage] = []
        /// By their place in the bundle, which is what `BundledPage.scan` is.
        var scans: [Int: BundledScan] = [:]
        /// What putting them in writes, and the largest piece of it.
        var bytes = 0
        var largest = 0
        /// How many pictures aren't any, or are of a kind this system can't read.
        var unreadablePictures = 0
    }

    /// As many as are saved in one go on the main actor (`ProjectImportPipeline.insertionBatchBytes` has the reason).
    private static let batchSize = 16
    private static let batchBytes = 50_000_000

    /// - Parameters:
    ///   - start: the first page, from 0.
    ///   - known: the scans that earlier batches brought.
    @concurrent
    func batch(from start: Int, limit: Int? = nil, having known: Set<Int>) async throws -> Batch {
        var batch = Batch()
        for record in manifest.pages.dropFirst(start).prefix(limit ?? Self.batchSize) {
            try Task.checkCancellation()
            guard batch.pages.isEmpty || batch.bytes < Self.batchBytes else { break }
            try autoreleasepool {
                if let place = record.scan, !known.contains(place), batch.scans[place] == nil {
                    let scan = manifest.scans[place]
                    let picture = try picture(scan.image, in: &batch)
                    batch.scans[place] = BundledScan(createdAt: Self.date(scan.createdAt, now: now), fileName: BundledText.line(scan.fileName), imageData: picture, cutLine: scan.cut.flatMap(ScanCutLine.init(values:)))
                }
                batch.pages.append(try page(record, in: &batch))
            }
        }
        return batch
    }

    private func picture(_ blob: Int?, in batch: inout Batch) throws -> Data? {
        guard let blob, let data = try contents(of: blob, in: &batch) else { return nil }
        guard Self.pictureSize(data) != nil else {
            batch.unreadablePictures += 1
            return nil
        }
        return data
    }

    private func contents(of blob: Int?, limit: Int = .max, in batch: inout Batch) throws -> Data? {
        guard let blob, let data = try reader.contents(of: blob, limit: limit) else { return nil }
        batch.bytes += data.count
        batch.largest = max(batch.largest, data.count)
        return data
    }

    /// In pixels, from the header alone. `nil` for data that isn't a picture.
    private static func pictureSize(_ data: Data) -> CGSize? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?, UTType(type)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double, let height = properties[kCGImagePropertyPixelHeight] as? Double,
              width >= 1, height >= 1 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// The stored thumbnail, if it is one: a file of a few kilobytes can be a picture that takes gigabytes to show, and a page list shows many at once.
    private func thumbnail(_ blob: Int?, in batch: inout Batch) throws -> Data? {
        guard let data = try contents(of: blob, limit: 4_000_000, in: &batch), let size = Self.pictureSize(data), max(size.width, size.height) <= 2048 else { return nil }
        return data
    }

    private func page(_ record: ProjectBundle.PageRecord, in batch: inout Batch) throws -> BundledPage {
        let image = try picture(record.image, in: &batch)
        // One half of a scan that was cut at a slant, by itself. Without its scan it is a page like any other, whose picture is shown whole.
        let isCutOut = image != nil && (1...2).contains(record.splitPosition)
        let crop = isCutOut && record.scan == nil ? nil : record.crop.flatMap(Self.unitRect)
        var thumbnail = try self.thumbnail(record.thumbnail, in: &batch)
        if thumbnail == nil, let image {
            thumbnail = crop == nil || isCutOut
                ? PlatformImage.thumbnailData(from: image, maxPixelSize: OCRService.thumbnailMaxPixelSize, as: .heic, quality: 0.7)
                : PlatformImage.recognitionImage(from: PageImageSource(data: image, crop: crop), userRotation: 0)
                    .flatMap { PlatformImage.thumbnailData(of: $0, maxPixelSize: OCRService.thumbnailMaxPixelSize, as: .heic, quality: 0.7) }
        }

        // Good for this page alone: another one can have illustrations by the same names.
        let captureIDs = Dictionary(uniqueKeysWithValues: record.captures.map { ($0.id, UUID()) })
        let captures = try record.captures.map { capture in
            let image = try picture(capture.image, in: &batch)
            // What the text leaves room for goes by it.
            let size = image.flatMap(Self.pictureSize) ?? .zero
            return BundledCapture(
                id: captureIDs[capture.id] ?? UUID(),
                createdAt: Self.date(capture.createdAt, now: now),
                lastModified: Self.date(capture.lastModified, now: now),
                imageData: image,
                thumbnailData: try self.thumbnail(capture.thumbnail, in: &batch)
                    ?? PlatformImage.thumbnailData(from: image, maxPixelSize: OCRService.thumbnailMaxPixelSize, as: .heic, quality: 0.7),
                rect: Self.unitRect(capture.rect) ?? NormalizedGeometry.unit,
                pixelSize: size,
                isDraft: capture.isDraft
            )
        }

        let state = PageRecognitionState(rawValue: record.recognitionState) ?? .recognized
        let lastModified = Self.date(record.lastModified, now: now)
        let mirror = try contents(of: record.plainText, limit: BundledText.mirrorLimit, in: &batch).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let stored = try contents(of: record.text, limit: BundledText.textLimit, in: &batch)
        let text = BundledText(stored: stored, mirror: mirror, captures: captureIDs)
        let fileName = BundledText.line(record.fileName)
        // The same as at an import: a page that was never read has no text, not an empty one.
        let hasText = state != .pending || !text.plainText.isEmpty
        let printedNumber = record.printedNumber.flatMap(PrintedNumber.init)?.label

        return BundledPage(
            id: pageIDs[record.id] ?? UUID(),
            createdAt: Self.date(record.createdAt, now: now),
            lastModified: lastModified,
            isDone: record.isDone,
            rotation: [90, 180, 270].contains(record.rotation) ? record.rotation : 0,
            increaseContrast: record.increaseContrast,
            increaseBlackPoint: record.increaseBlackPoint,
            fileName: fileName,
            chapterMark: BundledText.line(record.chapterTitle).map { ChapterMark(title: $0, isAutomatic: record.isChapterAutomatic) },
            // Without its scan, a half would count as one whose scan is still on its way from iCloud (`Document.isAwaitingCloudData`).
            splitPosition: record.scan != nil && (1...2).contains(record.splitPosition) ? record.splitPosition : 0,
            crop: crop,
            recognitionState: state,
            engine: BundledText.line(record.engine, limit: 200),
            printedNumber: printedNumber,
            printedNumberOrigin: PrintedNumberOrigin(rawValue: record.printedNumberOrigin) ?? .detected,
            imageData: image,
            scan: record.scan,
            thumbnailData: thumbnail,
            richTextData: hasText ? text.data : nil,
            plainText: text.plainText,
            transcript: try contents(of: record.transcript, limit: BundledText.mirrorLimit, in: &batch).map { String(decoding: $0, as: UTF8.self) },
            layoutData: try contents(of: record.layout, limit: BundledText.textLimit, in: &batch).flatMap { data in
                VisionDocumentLayout.decode(data)?.isPlausible == true ? data : nil
            },
            captures: captures,
            cacheEntry: state == .pending ? nil : PageCacheEntry(pageNumber: 0, fileName: fileName, attributedText: text.text, encoded: text.data, pageLastModified: lastModified)
        )
    }

    /// `nil` when those aren't four numbers. A rectangle that is inside the picture stays exactly what it is: fitted into it once more, its numbers would be rounded.
    private static func unitRect(_ values: [Double]) -> CGRect? {
        guard values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
        // A width can be so large that the sum is infinite.
        let values = values.map { min(max($0, -10), 10) }
        let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        let isInside = values[0] >= 0 && values[1] >= 0 && values[2] >= 0.001 && values[3] >= 0.001 && rect.maxX <= 1.000001 && rect.maxY <= 1.000001
        return isInside ? rect : NormalizedGeometry.clampedToUnit(rect)
    }
}

// MARK: - What goes in

/// A page, checked, as plain values.
nonisolated struct BundledPage: Sendable {
    let id: UUID
    let createdAt: Date
    let lastModified: Date
    let isDone: Bool
    let rotation: Int
    let increaseContrast: Bool
    let increaseBlackPoint: Bool
    let fileName: String?
    let chapterMark: ChapterMark?
    let splitPosition: Int
    let crop: CGRect?
    let recognitionState: PageRecognitionState
    let engine: String?
    let printedNumber: String?
    let printedNumberOrigin: PrintedNumberOrigin
    let imageData: Data?
    let scan: Int?
    let thumbnailData: Data?
    let richTextData: Data?
    let plainText: String
    let transcript: String?
    let layoutData: Data?
    let captures: [BundledCapture]
    /// For the project's text cache, made while the text was at hand. Without the page's number.
    let cacheEntry: PageCacheEntry?

    /// Puts the page into `document`.
    /// - Parameters:
    ///   - scans: the models of the scans, by their place in the bundle.
    ///   - keepsChapter: whether a chapter begins with the page if it did in the bundle.
    @MainActor
    func insert(into document: Document, as number: Int, scans: [Int: SharedScan], keepsChapter: Bool) -> Page {
        let page = Page(pending: number, imageData: imageData, originalFileName: fileName, thumbnailData: thumbnailData)
        page.uuid = id
        page.isDone = isDone
        page.rotation = rotation
        page.increaseContrast = increaseContrast
        page.increaseBlackPoint = increaseBlackPoint
        if keepsChapter { page.chapterMark = chapterMark }
        page.imageCrop = crop
        // The stored bytes, not the `attributedText` setter: nobody is editing the text, and the dates are its own.
        page.richTextData = richTextData
        page.plainText = plainText
        page.visionLayoutData = layoutData
        page.visionTranscript = transcript
        page.ocrEngine = engine
        page.recognitionState = recognitionState
        page.printedNumber = printedNumber
        page.printedNumberOrigin = printedNumberOrigin
        page.createdAt = createdAt
        page.lastModified = lastModified
        page.plainTextUpdatedAt = lastModified

        page.document = document
        document.pages?.append(page)
        if let scan = scan.flatMap({ scans[$0] }) {
            page.splitPosition = splitPosition
            page.sharedScan = scan
            if !scan.unwrappedPages.contains(where: { $0 === page }) { scan.pages?.append(page) }
        }
        for bundled in captures {
            let capture = PageCapture(page: page, imageData: bundled.imageData, thumbnailData: bundled.thumbnailData, normalizedRect: bundled.rect, pixelSize: bundled.pixelSize, isDraft: bundled.isDraft)
            capture.uuid = bundled.id
            capture.createdAt = bundled.createdAt
            capture.lastModified = bundled.lastModified
            document.modelContext?.insert(capture)
            page.captures?.append(capture)
        }
        return page
    }
}

nonisolated struct BundledCapture: Sendable {
    let id: UUID
    let createdAt: Date
    let lastModified: Date
    let imageData: Data?
    let thumbnailData: Data?
    let rect: CGRect
    let pixelSize: CGSize
    let isDraft: Bool
}

nonisolated struct BundledScan: Sendable {
    let createdAt: Date
    let fileName: String?
    let imageData: Data?
    let cutLine: ScanCutLine?

    @MainActor
    func insert(into document: Document) -> SharedScan {
        let scan = SharedScan(imageData: imageData, originalFileName: fileName, document: document)
        scan.createdAt = createdAt
        scan.cutLine = cutLine
        document.modelContext?.insert(scan)
        document.sharedScans?.append(scan)
        return scan
    }
}

// MARK: - Text

/// A page's text from a bundle, with nothing in it that the app wouldn't have put there.
nonisolated struct BundledText {
    let text: NSAttributedString
    /// `text` as it is stored: the bytes of the bundle where nothing had to be changed.
    let data: Data?
    let plainText: String

    /// Far more than fits on a page. What is larger is left out.
    static let textLimit = 64_000_000
    static let mirrorLimit = 16_000_000

    /// - Parameters:
    ///   - stored: `Page.richTextData`.
    ///   - mirror: the plain text, for when `stored` is missing or can't be read.
    ///   - captures: the page's own illustrations: the identity the text knows them by, and their new one.
    init(stored: Data?, mirror: String, captures: [UUID: UUID]) {
        guard let stored, !stored.isEmpty, let decoded = RichTextArchiver.decodedText(from: stored) else {
            text = NSAttributedString(string: mirror, attributes: [.font: PageTextStyle.storageFont])
            data = RichTextArchiver.richTextData(from: text)
            plainText = mirror
            return
        }
        let cleaned = Self.cleaned(decoded, captures: captures)
        text = cleaned ?? decoded
        data = cleaned.map { RichTextArchiver.richTextData(from: $0) } ?? stored
        plainText = InlineAttachments.searchablePlainText(of: text)
    }

    /// `nil` when there is nothing to change.
    private static func cleaned(_ decoded: NSAttributedString, captures: [UUID: UUID]) -> NSAttributedString? {
        let whole = NSRange(location: 0, length: decoded.length)
        var changes: [(range: NSRange, replacement: NSAttributedString?)] = []
        var links: [NSRange] = []

        InlineAttachments.enumerateAttachments(in: decoded) { attachment, range in
            switch InlineAttachments.kind(of: attachment) {
            case .capture(let id):
                changes.append((range, captures[id].map { reference(to: InlineAttachments.makeCaptureAttachment(captureID: $0), like: range, in: decoded) }))
            case .table(let table):
                if let replacement = replacement(for: table, at: range, in: decoded) { changes.append((range, replacement)) }
            case .image, .unknown:
                changes.append((range, nil))
            }
        }
        decoded.enumerateAttribute(.link, in: whole) { value, range, _ in
            guard let value else { return }
            let url = value as? URL ?? (value as? String).flatMap { URL(string: $0) }
            if !["http", "https", "mailto"].contains(url?.scheme?.lowercased()) { links.append(range) }
        }
        #if os(macOS)
        // The system's own tables, which the text views can't have (`TextTableRendering`).
        var hasNativeTables = false
        decoded.enumerateAttribute(.paragraphStyle, in: whole) { value, _, stop in
            guard (value as? NSParagraphStyle)?.textBlocks.isEmpty == false else { return }
            hasNativeTables = true
            stop.pointee = true
        }
        #else
        let hasNativeTables = false
        #endif

        guard !changes.isEmpty || !links.isEmpty || hasNativeTables else { return nil }
        let result = NSMutableAttributedString(attributedString: decoded)
        for range in links { result.removeAttribute(.link, range: range) }
        for change in changes.sorted(by: { $0.range.location > $1.range.location }) {
            if let replacement = change.replacement {
                result.replaceCharacters(in: change.range, with: replacement)
            } else {
                result.deleteCharacters(in: change.range)
            }
        }
        #if os(macOS)
        if hasNativeTables { return TextTableRendering.collapsingTables(in: result) }
        #endif
        return result
    }

    private static func reference(to attachment: NSTextAttachment, like range: NSRange, in text: NSAttributedString) -> NSAttributedString {
        InlineAttachments.attributedString(for: attachment, font: text.attribute(.font, at: range.location, effectiveRange: nil) as? PlatformFont ?? PageTextStyle.storageFont)
    }

    /// What to put in the place of a table that can't stay as it is: one whose rows aren't all as long as the first, which everything that shows one takes for granted, or as text one that would take minutes to lay out. `nil` for any other.
    private static func replacement(for table: TextTableModel, at range: NSRange, in text: NSAttributedString) -> NSAttributedString? {
        let columns = table.rows.map(\.count).max() ?? 0
        guard table.rowCount <= 5_000, columns <= 500, table.rowCount * columns <= 50_000 else {
            return NSAttributedString(string: "\n" + table.tabSeparatedText + "\n", attributes: [.font: PageTextStyle.storageFont])
        }
        guard table.rows.contains(where: { $0.count != columns }) else { return nil }
        return InlineAttachments.makeTableAttachment(TextTableModel(rows: table.rows, hasHeaderRow: table.hasHeaderRow)).map { reference(to: $0, like: range, in: text) }
            ?? NSAttributedString()
    }

    /// A name or title: one line, without the characters that make a text look like another (those that turn the direction of writing around can hide what a file name ends in). `nil` when nothing is left.
    static func line(_ text: String?, limit: Int = 1_000) -> String? {
        guard let text else { return nil }
        let turnsDirection: Set<Unicode.Scalar> = ["\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"]
        var line = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(limit) where !turnsDirection.contains(scalar) {
            line.append(CharacterSet.newlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar) && scalar.properties.generalCategory == .control ? " " : scalar)
        }
        let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Layouts

private nonisolated extension VisionDocumentLayout {
    /// Whether every number in it can be a place on a page. Vision's boxes can lie a little outside.
    var isPlausible: Bool {
        func isPlace(_ values: Double...) -> Bool { values.allSatisfy { (-2.0...3.0).contains($0) } }
        func isBox(_ box: NormalizedBox) -> Bool { isPlace(box.x, box.y, box.width, box.height) }
        func isLine(_ line: Line) -> Bool {
            isBox(line.box) && (line.quad?.corners.allSatisfy { isPlace($0.x, $0.y) } ?? true)
        }
        func isCell(_ cell: TableCell) -> Bool {
            isBox(cell.box) && [cell.rowStart, cell.rowEnd, cell.columnStart, cell.columnEnd].allSatisfy { (0...10_000).contains($0) }
                && cell.rowStart <= cell.rowEnd && cell.columnStart <= cell.columnEnd
        }
        return (1...1_000_000).contains(imageWidth) && (1...1_000_000).contains(imageHeight)
            && [nil, 0, 90, 180, 270].contains(recognizedAtRotation)
            && paragraphs.allSatisfy { isBox($0.box) && $0.lines.allSatisfy(isLine) }
            && tables.allSatisfy { isBox($0.box) && $0.rows.allSatisfy { $0.allSatisfy(isCell) } }
            && lists.allSatisfy { isBox($0.box) }
    }
}

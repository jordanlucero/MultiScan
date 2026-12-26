//
//  TestSupport.swift
//  MultiScanTests
//
//  In-memory SwiftData fixtures. Every test builds its own container, so suites run in parallel without sharing state. The app itself opens an in-memory store under test (`AppModelContainer.isHostingTestsOrCanvas`), so the user's real projects are never touched.
//
//  Tests that touch `UserDefaults.standard` are `.serialized` and put back what they change; preference objects get a suite of their own (`Fixtures.defaults(_:)`).
//
//  Tests that recognize text say with what: `configuration: .default`, or `EngineChoice(configuration: .default)`. The default argument is the OCR Engine setting. Under test the settings start out untouched and are kept in a suite of their own (`OCREngineSettings.shared`), and an untouched setting is Apple Intelligence wherever that is available.
//

import Foundation
import SwiftData
import Testing
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
@testable import MultiScan

enum Fixtures {
    /// A fresh in-memory container (CloudKit off).
    static func container() -> ModelContainer {
        previewContainer()
    }

    /// A project with one page per entry of `texts`, inserted, cached, and saved.
    @discardableResult
    static func makeProject(named name: String = "Test Project", texts: [String], in context: ModelContext) -> Document {
        let document = Document(name: name, totalPages: texts.count)
        context.insert(document)
        for (index, text) in texts.enumerated() {
            let page = Page(pageNumber: index + 1, text: text, imageData: nil, originalFileName: "page-\(index + 1).jpg")
            page.document = document
            document.pages?.append(page)
        }
        TextExportCacheService.buildInitialCache(for: document, from: document.unwrappedPages)
        try? context.save()
        return document
    }

    /// Pages sorted by page number.
    static func sortedPages(of document: Document) -> [Page] {
        document.unwrappedPages.sorted { $0.pageNumber < $1.pageNumber }
    }

    // MARK: Page furniture

    /// A page number or header as `DocumentStructure` hands it over: `piece`, where it stands on one of the lines of `text` (counting those that have something on them, from 0).
    static func furniture(_ piece: String, onLine line: Int, of text: String, number: Int? = nil) -> PageFurniture {
        let page = ScannedPage(pageNumber: 1, text: text)
        let string = text as NSString
        let whole = NSRange(page.lines[line].range)
        let range = string.range(of: piece, options: .literal, range: whole)
        precondition(range.location != NSNotFound, "\(piece) is not on line \(line)")
        let before = max(whole.location, range.location - PageFurniture.contextLength)
        let end = min(NSMaxRange(whole), NSMaxRange(range) + PageFurniture.contextLength)
        return PageFurniture(
            kind: (number ?? Int(piece)).map { .pageNumber($0) } ?? .runningText(nil), text: piece, range: range,
            before: string.substring(with: NSRange(location: before, length: range.location - before)),
            after: string.substring(with: NSRange(location: NSMaxRange(range), length: end - NSMaxRange(range))),
            line: line, isAtTop: line * 2 < page.lines.count, isCertain: true
        )
    }

    /// Sentences that no two pages share, for pages that have to look like a text: lines that resemble each other across pages would be headers themselves.
    nonisolated static func prose(_ page: Int, sentences: Int = 4) -> [String] {
        let subjects = ["The harbour master", "A narrow clerk", "Her eldest brother", "The surveyor", "An old lighthouse keeper", "The ferryman", "Nobody in the village", "The magistrate", "A travelling printer", "The widow next door", "Their schoolteacher", "The cook"]
        let verbs = ["examined", "refused to sign", "carried away", "had long forgotten", "quietly copied", "read aloud", "locked up", "sold", "mislaid", "wrapped in oilcloth", "handed back", "asked after"]
        let objects = ["the letter of introduction", "a chart of the shoals", "the brass sextant", "two bundles of tide tables", "the parish register", "a crate of lamp oil", "the captain's logbook", "every key in the house", "the broken barometer", "a basket of herring", "the surveying chain", "an unpaid bill"]
        let times = ["before the tide turned", "on the morning of the storm", "without a word to anyone", "as the bell was ringing", "while the lamps were lit", "after a long silence", "in the winter that followed", "with evident reluctance", "though it was nearly dark", "for the second time that week", "because the road was flooded", "when the coach had gone"]
        return (0..<sentences).map { index in
            let seed = page * 7 + index * 5
            return "\(subjects[seed % 12]) \(verbs[(seed / 3 + page) % 12]) \(objects[(page * 5 + index * 3) % 12]) \(times[(page * 11 + index * 7 + page / 12) % 12])."
        }
    }

    // MARK: Synthetic scans

    /// A white image with black text set in `columns` (each given as a normalized x-origin and width) — a stand-in for a scanned page, or for an open book when there are two columns with a gutter between them. Each column carries a distinctive heading so tests can tell which text ended up on which page.
    static func scanImage(width: Int, height: Int, columns: [(x: CGFloat, width: CGFloat, heading: String)]) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let words = "the quick brown fox jumps over the lazy dog while the patient reader turns another page of this rather ordinary printed book".split(separator: " ").map(String.init)
        for (index, column) in columns.enumerated() {
            var text = column.heading + "\n\n"
            for word in 0..<180 { text += words[(word * 7 + index * 3) % words.count] + " " }
            let font = CTFontCreateWithName("Times New Roman" as CFString, CGFloat(height) / 48, nil)
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ])
            let rect = CGRect(x: column.x * CGFloat(width), y: CGFloat(height) * 0.08, width: column.width * CGFloat(width), height: CGFloat(height) * 0.84)
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
            CTFrameDraw(frame, context)
        }
        return context.makeImage()!
    }

    /// JPEG bytes of `image`, optionally tagged with an EXIF orientation (1 = upright, 6 = stored turned, shown rotated 90° clockwise).
    static func jpegData(_ image: CGImage, exifOrientation: Int = 1) -> Data {
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: exifOrientation,
            kCGImageDestinationLossyCompressionQuality: 0.9
        ] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return output as Data
    }

    /// An open book: two pages of text side by side, headed "LEFTSIDE" and "RIGHTSIDE".
    static func spreadImage() -> CGImage {
        scanImage(width: 2400, height: 1650, columns: [(0.06, 0.38, "LEFTSIDE HEADING"), (0.56, 0.38, "RIGHTSIDE HEADING")])
    }

    /// A project with one page whose image is `imageData` (no OCR has run; the text is `text`).
    @discardableResult
    static func makeScannedProject(imageData: Data, text: String = "placeholder", extraPages: [String] = [], in context: ModelContext) -> Document {
        let document = Document(name: "Scans", totalPages: 1 + extraPages.count)
        context.insert(document)
        let page = Page(pageNumber: 1, text: text, imageData: imageData, originalFileName: "scan.jpg")
        page.document = document
        document.pages?.append(page)
        for (index, extra) in extraPages.enumerated() {
            let other = Page(pageNumber: index + 2, text: extra, imageData: nil, originalFileName: "page-\(index + 2).jpg")
            other.document = document
            document.pages?.append(other)
        }
        TextExportCacheService.buildInitialCache(for: document, from: document.unwrappedPages)
        try? context.save()
        return document
    }

    // MARK: Separating scans

    /// Separates scans as Project Options does, in a queue of the test's own, and waits until the new pages have been read by Apple Vision. For a project in the app's main context, which is where the pipeline saves.
    static func separate(_ candidates: [SeparationCandidate], in document: Document, with pipeline: ProjectImportPipeline = ProjectImportPipeline()) async throws -> ProjectImportPipeline.SeparationResult {
        let separation = try #require(pipeline.startSeparating(candidates, in: document, engine: EngineChoice(configuration: .default)))
        return await separation.value
    }

    /// Takes a project out of the app's main context again.
    static func delete(_ document: Document) {
        guard document.isLive, let context = document.modelContext else { return }
        context.delete(document)
        try? context.save()
    }

    /// How many suites `defaults(_:)` has given out under each name in this run.
    private static var suiteCounts: [String: Int] = [:]

    /// An empty UserDefaults suite of the caller's own. `name` only says what it is for: every call gets another suite, also under the same name, because tests run in parallel.
    ///
    /// Don't put anything random in the name. Every suite leaves a file in the app's container, and emptying the suite doesn't delete it. The numbers start over with each run, so the next one clears the same suites and uses them again.
    static func defaults(_ name: String) -> UserDefaults {
        let number = suiteCounts[name, default: 0] + 1
        suiteCounts[name] = number
        let suite = "co.jservices.MultiScanTests.\(name)-\(number)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

// MARK: - Importing pictures made in memory

extension ProjectImportPipeline {
    /// A new project from `images`, by way of the entry point shortcuts and shared items use.
    @discardableResult
    func createProject(named name: String, images: [(data: Data, fileName: String)], engine: EngineChoice, onPageProgress: ((Double) -> Void)? = nil) async throws -> UUID {
        let uuid = try await importQueuedProject(engine: engine, onPageProgress: onPageProgress) {
            QueuedInput(name: name, images: images.map { ImportedScan(data: $0.data, fileName: $0.fileName) }, allowsAutomaticTitle: false)
        }
        return try #require(uuid)
    }

    func addPages(to document: Document, images: [(data: Data, fileName: String)], insertAfter: Int? = nil, engine: EngineChoice) async throws {
        let anchor = insertAfter.flatMap { number in document.unwrappedPages.first { $0.pageNumber == number } }
        try await addPages(to: document, insertion: anchor.map { PageInsertion(.after, $0) }, engine: engine) { images }
    }

    func addPages(
        to document: Document,
        insertion: PageInsertion? = nil,
        evenIfIncomplete: Bool = false,
        engine: EngineChoice,
        input: @escaping @MainActor () async throws -> [(data: Data, fileName: String)]
    ) async throws {
        try await addPages(to: document, insertion: insertion, evenIfIncomplete: evenIfIncomplete, engine: engine) {
            PreparedImport(images: try await input().map { ImportedScan(data: $0.data, fileName: $0.fileName) }, suggestedName: nil)
        }
    }
}

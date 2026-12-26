//
//  TextExporter.swift
//  MultiScan
//
//  Builds the combined NSAttributedString for export with configurable separators, chapter headings, embedded artwork captures, and draft reminders.
//
//  ## Performance Architecture
//  `snapshots(for:options:)` gathers Sendable per-page inputs in one of two ways:
//
//  1. **Cache-based (preferred)**: the pre-computed `TextExportCache` (RTF/RTFD + statistics for every page) — a single external-storage read, used whenever it is still fresh against the pages.
//  2. **Direct page access (fallback)**: each page's raw `richTextData` — N external-storage reads. Only used when the cache is unavailable or stale.
//
//  Chapter titles and printed labels are stored columns (cheap in both modes). Capture pixels are external storage and are read only when `options.includeCaptures` is on — one read per capture, which is rare relative to pages.
//
//  In both modes the expensive work — decoding page RTF/RTFD, swapping reference attachments for real images, and appending into the combined string — happens off the main actor in `buildResult`. `NSMutableAttributedString.append` is O(n) per page.
//
//  `export(_:options:)` is nonisolated and runs on its caller: the export panel calls it on the main actor, `ProjectStore` on its model actor, so neither hands a `@Model` object across actors.
//
//  ## Attachments in the output
//  - Capture references → a real image attachment (JPEG bytes, bounds scaled to ≤ 400 pt wide) when `includeCaptures`; otherwise an `[Illustration]` note. Drafts additionally get an inline `[Draft — rescan page N]` marker and a list at the end when `includeDraftReminders`. The image is in the preview and the RTFD; the RTF and the plain text, which can't hold one, have the note in its place (`RichText.notingPictures(in:)`).
//  - Table references → native `NSTextTable` paragraphs on macOS (`TextTableRendering`), tab-separated text on iOS/iPadOS, which has no text tables. In the plain text a table is tab-separated on every system (`RichText.plainText(of:)`).
//
//  A table has to start a paragraph. Pages that flow into each other are joined with a space, and with that in front of it the first cell became the end of the previous page's last sentence and was missing from the table; beside a table the pages are therefore joined with a line break.
//
//  ## Headings
//  They look like headings by their font, and are marked with their level as well while the text is put together: the project's name, the chapters, the title of the list at the end (`heading(_:styledAs:level:)`) and the headings in the pages (`ExportedHeadings.markPageHeadings`). From the marks `ExportedHeadings` (RichTextSupport.swift) makes real headings in the RTF and the RTFD. The preview and the plain text have nothing of them.
//

import SwiftUI
import SwiftData
import ImageIO
import UniformTypeIdentifiers

/// The finished export: attributed text for preview plus pre-encoded share payloads.
///
/// `NSAttributedString` is not Sendable, but the instance here is built fresh inside the export task and never mutated afterward — immutable NSAttributedStrings are safe to read from any thread once ownership is transferred.
nonisolated struct TextExportResult: @unchecked Sendable {
    /// For the preview: with the pictures.
    let attributedText: NSAttributedString
    /// Without them, like `plainText`: each has a note where a picture was.
    let rtfData: Data?
    /// Flattened RTFD with embedded capture images; nil when the output has no images.
    let rtfdData: Data?
    let plainText: String
    /// Human-readable reminders for draft captures ("Illustration on page 12 (printed p. 7)"), for the export panel's notice.
    let draftReminders: [String]
    /// Project name, for the share payload's suggested filename.
    let documentName: String
    /// How many pages the text holds.
    var pageCount: Int = 0

    static let empty = TextExportResult(attributedText: NSAttributedString(), rtfData: nil, rtfdData: nil, plainText: "", draftReminders: [], documentName: "")

    /// The Sendable payload the share sheet takes (`ExportShareSheet.swift`), named after the project.
    var richText: RichText {
        RichText(rtfData: rtfData, rtfdData: rtfdData, plainText: plainText, suggestedName: documentName.isEmpty ? String(localized: "Exported Text", comment: "Default export file name") : documentName)
    }
}

nonisolated enum TextExporter {

    /// A capture's export inputs.
    struct CaptureSnapshot: Sendable {
        let id: UUID
        /// Encoded image bytes (HEIC as stored); nil when `includeCaptures` is off or the asset hasn't synced.
        let imageData: Data?
        let isDraft: Bool
        let reminder: String
    }

    /// Sendable snapshot of one page's export inputs, gathered on the actor that owns the page.
    struct PageSnapshot: Sendable {
        let pageNumber: Int
        let fileName: String?
        /// Raw persisted bytes — RTF/RTFD (current) or legacy JSON; decoded off-main.
        let textData: Data?
        /// Pre-computed statistics when coming from the cache; computed after decode otherwise.
        let wordCount: Int?
        let charCount: Int?
        /// The page's words without formatting, for when `textData` is missing or can't be decoded.
        var plainText: String = ""
        /// Chapter title when this page begins one.
        var sectionTitle: String? = nil
        /// Printed page label ("iv", "17") when the project has printed numbering configured.
        var printedLabel: String? = nil
        /// What the page is called in a separator — the same label the sidebar shows, at full length (`PageDisplayLabel.full`): "Page 7 of 180", "Page vii", "Import Page 7 of 180". `nil` (snapshots built without a project) falls back to "Page N of M".
        var displayLabel: String? = nil
        var captures: [CaptureSnapshot] = []

        /// The page's text. Decodes on every call.
        func decodedText() -> NSAttributedString {
            RichTextArchiver.text(from: textData, orPlainText: plainText)
        }
    }

    // MARK: - Export

    /// Builds the combined export result for a project — or, with `pageIDs`, for those of its pages only (a selection). Runs on the caller's actor up to the snapshot, then decodes and combines on the cooperative pool.
    ///
    /// An export of some pages is named after the project and the pages ("Field Notes — pages 3–7"), and its separators still say where each page is in the whole project ("Page 4 of 180").
    static func export(_ document: Document, options: ExportOptions, only pageIDs: Set<PersistentIdentifier>? = nil) async -> TextExportResult {
        let input = input(for: document, options: options, only: pageIDs)
        guard !input.snapshots.isEmpty else { return .empty }
        return await buildResult(from: input.snapshots, options: options, documentName: input.name)
    }

    /// Everything about a project that an export needs, read on the actor that owns it: its pages, and what the export is called. Of the options only `includeCaptures` makes a difference to it, so whoever exports again with others can keep it (`ExportPanelView`).
    static func input(for document: Document, options: ExportOptions, only pageIDs: Set<PersistentIdentifier>? = nil) -> ProjectInput {
        let snapshots = snapshots(for: document, options: options, only: pageIDs)
        let name = pageIDs == nil || snapshots.isEmpty ? document.name : Self.name(of: document, pages: snapshots.map(\.pageNumber))
        return ProjectInput(name: name, snapshots: snapshots)
    }

    /// What an export of some of a project's pages is called.
    static func name(of document: Document, pages numbers: [Int]) -> String {
        let listed = document.pageLabels().rangeDescription(ofPages: numbers)
        return numbers.count == 1
            ? String(localized: "\(document.name) — page \(listed)", comment: "Name of an export of one page: the project's name and the page's number")
            : String(localized: "\(document.name) — pages \(listed)", comment: "Name of an export of some pages: the project's name and the pages' numbers, e.g. “Field Notes — pages 3–7”")
    }

    // MARK: - Several projects

    /// One project's export inputs: its name and its pages.
    struct ProjectInput: Sendable {
        let name: String
        let snapshots: [PageSnapshot]
    }

    /// Exports several projects with the same options — a selection on Home.
    ///
    /// - `combined`: **one** result holding every project's text in the order given, each under its name as a heading (when chapter headings are on — off, the projects simply follow one another).
    /// - otherwise: one result per project, in the order given. Two projects of the same name get different file names ("Notes", "Notes 2").
    ///
    /// Projects without any text to export are left out. Everything is read from the models before the first wait, so a project deleted while the texts are put together is never looked at again.
    static func export(_ documents: [Document], options: ExportOptions, combined: Bool) async -> [TextExportResult] {
        await buildResults(from: documents.map { input(for: $0, options: options) }, options: options, combined: combined)
    }

    @concurrent
    static func buildResults(from inputs: [ProjectInput], options: ExportOptions, combined: Bool) async -> [TextExportResult] {
        let inputs = inputs.filter { !$0.snapshots.isEmpty }
        guard !inputs.isEmpty else { return [] }
        guard combined else {
            let names = uniqueNames(inputs.map(\.name))
            var results: [TextExportResult] = []
            for (input, name) in zip(inputs, names) {
                guard let built = combinedText(from: input.snapshots, options: options),
                      let result = result(from: built, pageCount: input.snapshots.count, documentName: name) else { return [] }
                results.append(result)
            }
            return results
        }

        let baseFont = PageTextStyle.storageFont
        let all = Built()
        for input in inputs {
            guard let built = combinedText(from: input.snapshots, options: options) else { return [] }
            // Each project starts a paragraph of its own.
            if all.text.length > 0 {
                all.text.append(NSAttributedString(string: all.text.mutableString.hasSuffix("\n") ? "\n" : "\n\n", attributes: [.font: baseFont]))
            }
            if options.includeChapterHeadings, !input.name.isEmpty {
                all.text.append(heading(input.name, styledAs: 1, level: 1))
            }
            all.text.append(built.text)
            // A reminder names a page; in a text of several projects it has to say whose.
            all.draftReminders.append(contentsOf: built.draftReminders.map { "\(input.name) — \($0)" })
            all.hasImages = all.hasImages || built.hasImages
        }
        let pageCount = inputs.reduce(0) { $0 + $1.snapshots.count }
        return result(from: all, pageCount: pageCount, documentName: combinedName(of: inputs.map(\.name))).map { [$0] } ?? []
    }

    /// What a text of several projects is called: "Ledger and Receipts", "Ledger and 3 more".
    static func combinedName(of names: [String]) -> String {
        guard let first = names.first else { return "" }
        switch names.count {
        case 1: return first
        case 2: return names.formatted(.list(type: .and))
        default: return String(localized: "\(first) and \(names.count - 1) more", comment: "Name of an export that holds several projects: the first project's name and how many others")
        }
    }

    /// File names that differ from one another, whatever the case: the second "Notes" is "Notes 2".
    static func uniqueNames(_ names: [String]) -> [String] {
        var taken = Set<String>()
        return names.map { name in
            var candidate = name
            var suffix = 2
            while !taken.insert(candidate.lowercased()).inserted {
                candidate = "\(name) \(suffix)"
                suffix += 1
            }
            return candidate
        }
    }

    /// Per-page inputs, from the export cache when it is fresh (one read) and from the pages otherwise (N reads). Chapter/printed-number/capture metadata always comes from the models (stored columns; capture images read only when requested).
    /// - Parameter pageIDs: when given, only these pages (still in page order).
    static func snapshots(for document: Document, options: ExportOptions = .simple(separatePages: false), only pageIDs: Set<PersistentIdentifier>? = nil) -> [PageSnapshot] {
        // The project's pages and illustrations as they are in the store: one that another device has deleted is still in this object's list, and what it holds can't be read any more.
        let pages = document.pagesInStore().inPageOrder().filter { pageIDs?.contains($0.persistentModelID) ?? true }
        // The numbering plan is resolved once for the whole export. (Asking each page for its own label resolves the plan — and sorts the project's pages — once per page.)
        let labels = document.pageLabels()

        func decorate(_ snapshot: PageSnapshot, from page: Page) -> PageSnapshot {
            var result = snapshot
            let label = labels[page.pageNumber]
            result.sectionTitle = page.sectionTitle
            result.printedLabel = label.printedLabel
            result.displayLabel = label.full
            result.captures = captures(of: page, withImages: options.includeCaptures, reminder: PageCapture.reminderDescription(for: label))
            return result
        }

        // A page or two that were typed on since the cache was written are read by themselves.
        if let data = document.textExportCache,
           let stored = TextExportCacheService.decodeCache(from: data),
           let cache = TextExportCacheService.broughtUpToDate(stored, for: document)?.cache {
            // An entry knows its page by the number, and in a fresh cache each number is there once.
            let entries = Dictionary(cache.pages.map { ($0.pageNumber, $0) }, uniquingKeysWith: { first, _ in first })
            return pages.compactMap { page in
                entries[page.pageNumber].map {
                    decorate(PageSnapshot(
                        pageNumber: $0.pageNumber,
                        fileName: $0.fileName,
                        textData: $0.rtfData,
                        wordCount: $0.wordCount,
                        charCount: $0.charCount,
                        plainText: $0.plainText
                    ), from: page)
                }
            }
        }
        // Fallback path: raw Data only — decode happens off-main. Each page by itself: two can have the same number here, and both are exported.
        return pages.map {
            decorate(PageSnapshot(
                pageNumber: $0.pageNumber,
                fileName: $0.originalFileName,
                textData: $0.richTextData,
                wordCount: nil,
                charCount: nil,
                plainText: $0.plainText
            ), from: $0)
        }
    }

    /// A page's illustrations that are still in the store. Each is asked about by itself: a page with a change that isn't saved yet goes on listing one that another device has deleted, and remembers the old picture of one that was captured again, however often the page is looked up. Reading either ends the app (ModelLiveness.swift).
    /// - Parameter reminder: for the list at the end of a whole export.
    static func captures(of page: Page, withImages: Bool = true, reminder: String = "") -> [CaptureSnapshot] {
        page.unwrappedCaptures.compactMap { capture in
            guard capture.existsInStore else { return nil }
            if withImages { capture.refetch() }
            guard let id = capture.uuid else { return nil }
            return CaptureSnapshot(id: id, imageData: withImages ? capture.imageData : nil, isDraft: capture.isDraft, reminder: reminder)
        }
    }

    /// One page's text ready to leave the app (share, copy): capture references become real images, tables become native tables (macOS) or tab text, headings are marked as such (`ExportedHeadings`). Main actor — reads the page's captures.
    ///
    /// The page may have been on screen for a while, so it is looked up again first: another device can have deleted it or its illustrations, or captured one again, and what the objects here remember of them can't be read any more. Of a page that is gone, only `liveText` is left.
    @MainActor
    static func exportableText(for page: Page, liveText: NSAttributedString? = nil, options: ExportOptions = ExportSettings.currentOptions) -> NSAttributedString {
        let exists = page.existsInStore
        if exists { page.refetch() }
        let text = liveText ?? (exists ? page.attributedText : NSAttributedString())
        let captures = exists ? captures(of: page) : []
        var hasImages = false
        let resolved = NSMutableAttributedString(attributedString: resolveAttachments(in: text, captures: captures, options: options, baseFont: PageTextStyle.storageFont, hasImages: &hasImages))
        ExportedHeadings.markPageHeadings(in: resolved, bodySize: PageTextStyle.storageFontSize)
        return resolved
    }

    // MARK: - Combining (off the main actor)

    @concurrent
    static func buildResult(from snapshots: [PageSnapshot], options: ExportOptions, documentName: String = "") async -> TextExportResult {
        guard let built = combinedText(from: snapshots, options: options) else { return .empty }
        return result(from: built, pageCount: snapshots.count, documentName: documentName) ?? .empty
    }

    /// A text as it is being put together. A class only so that it can be built up in place; it never leaves the task that made it.
    private nonisolated final class Built {
        let text = NSMutableAttributedString()
        var draftReminders: [String] = []
        var hasImages = false
    }

    /// Encodes a finished text for sharing. `nil` when the task has been cancelled: this is the longest step, and nobody is waiting for it then.
    private static func result(from built: Built, pageCount: Int, documentName: String) -> TextExportResult? {
        guard !Task.isCancelled else { return nil }
        let marked = NSAttributedString(attributedString: built.text)
        let withoutPictures = built.hasImages ? RichText.notingPictures(in: marked) : marked
        // The preview is a text one can copy from, and the marks are for the files only.
        built.text.removeAttribute(ExportedHeadings.levelAttribute, range: NSRange(location: 0, length: built.text.length))
        return TextExportResult(
            attributedText: NSAttributedString(attributedString: built.text),
            rtfData: ExportedHeadings.rtfData(from: withoutPictures),
            rtfdData: built.hasImages ? ExportedHeadings.rtfdData(from: marked) : nil,
            plainText: RichText.plainText(of: withoutPictures),
            draftReminders: built.draftReminders,
            documentName: documentName,
            pageCount: pageCount
        )
    }

    /// One project's pages as one text: separators, chapter headings, the pages, and the list of illustrations to rescan. `nil` when the task was cancelled on the way.
    private static func combinedText(from snapshots: [PageSnapshot], options: ExportOptions) -> Built? {
        let built = Built()
        let combined = built.text
        let baseFont = PageTextStyle.storageFont
        let separatorAttributes: [NSAttributedString.Key: Any] = [.font: baseFont]
        let totalPages = snapshots.count
        var draftReminders: [String] = []
        var hasImages = false
        var previousEndsWithTable = false

        for (index, snapshot) in snapshots.enumerated() {
            if Task.isCancelled { return nil }

            let decoded = snapshot.decodedText()
            let pageText = resolveAttachments(in: decoded, captures: snapshot.captures, options: options, baseFont: baseFont, hasImages: &hasImages)
            let startsWithTable = InlineAttachments.tableAttachment(at: 0, in: decoded) != nil
            // A chapter heading comes between the pages, on a paragraph of its own.
            let heading = options.includeChapterHeadings ? snapshot.sectionTitle.flatMap { $0.isEmpty ? nil : $0 } : nil

            if index > 0 || options.createVisualSeparation {
                // The page's own words, counted as the cache counts them: not the notes written in place of illustrations.
                let counted = InlineAttachments.searchablePlainText(of: decoded)
                var separator = separatorString(
                    pageNumber: snapshot.pageNumber,
                    pageLabel: snapshot.displayLabel,
                    fileName: snapshot.fileName,
                    wordCount: snapshot.wordCount ?? TextStatistics.wordCount(of: counted),
                    charCount: snapshot.charCount ?? TextStatistics.characterCount(of: counted),
                    totalPages: totalPages,
                    isFirstPage: index == 0,
                    options: options
                )
                if !options.createVisualSeparation, heading == nil, startsWithTable || previousEndsWithTable {
                    separator = combined.length == 0 || combined.mutableString.hasSuffix("\n") ? "" : "\n"
                }
                if !separator.isEmpty {
                    combined.append(NSAttributedString(string: separator, attributes: separatorAttributes))
                }
            }

            // Chapter heading on its own paragraph before the page's text.
            if let heading {
                // (`string` would copy the whole text so far, once per chapter.)
                if combined.length > 0, !combined.mutableString.hasSuffix("\n") {
                    combined.append(NSAttributedString(string: options.createVisualSeparation ? "\n" : "\n\n", attributes: separatorAttributes))
                }
                combined.append(Self.heading(heading, styledAs: 2, level: 2))
            }

            combined.append(pageText)
            // (A page without text leaves things as they are.)
            if decoded.length > 0 { previousEndsWithTable = InlineAttachments.tableAttachment(at: decoded.length - 1, in: decoded) != nil }

            if options.includeDraftReminders {
                draftReminders.append(contentsOf: snapshot.captures.filter(\.isDraft).map(\.reminder))
            }
        }

        // The "revisit these pages" list.
        if options.includeDraftReminders, !draftReminders.isEmpty {
            combined.append(NSAttributedString(string: "\n\n", attributes: separatorAttributes))
            // As a part of the project, like a chapter, though it is set smaller.
            combined.append(heading(String(localized: "Illustrations to rescan", comment: "Heading of the draft-capture reminder list at the end of an export"), styledAs: 3, level: 2))
            for reminder in draftReminders {
                combined.append(NSAttributedString(string: "• " + reminder + "\n", attributes: separatorAttributes))
            }
        }

        ExportedHeadings.markPageHeadings(in: combined, bodySize: baseFont.pointSize)
        built.draftReminders = draftReminders
        built.hasImages = hasImages
        return built
    }

    /// A heading of the export's own, on a paragraph to itself.
    /// - Parameters:
    ///   - style: how large it is set (`PageTextStyle.headingFont`).
    ///   - level: what it is in the file (`ExportedHeadings`).
    private static func heading(_ title: String, styledAs style: Int, level: Int) -> NSAttributedString {
        NSAttributedString(string: title + "\n", attributes: [
            .font: PageTextStyle.headingFont(level: style, base: PageTextStyle.storageFont),
            ExportedHeadings.levelAttribute: level
        ])
    }

    /// Swaps MultiScan's reference attachments for export-friendly content: real images (or notes) for captures; for tables, native ones on the Mac and tab-separated text on iOS.
    /// - Parameter keepingReferences: leave the references to illustrations and tables as they are — for text that stays *inside* the app (the Digest), where the editor's attachment views draw them.
    static func resolveAttachments(
        in text: NSAttributedString,
        captures: [CaptureSnapshot],
        options: ExportOptions,
        baseFont: PlatformFont,
        hasImages: inout Bool,
        keepingReferences: Bool = false
    ) -> NSAttributedString {
        guard RichTextArchiver.containsAttachments(text) else { return text }
        let capturesByID = Dictionary(captures.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        #if os(macOS)
        // Real tables on the Mac (RTF carries NSTextTable; Pages/Word/TextEdit import them).
        let result = NSMutableAttributedString(attributedString: keepingReferences ? text : TextTableRendering.expandingTableAttachments(in: text, font: baseFont))
        #else
        let result = NSMutableAttributedString(attributedString: text)
        #endif
        var replacements: [(NSRange, NSAttributedString)] = []
        let noteAttributes: [NSAttributedString.Key: Any] = [.font: baseFont.applyingTraits(bold: false, italic: true)]

        InlineAttachments.enumerateAttachments(in: result) { attachment, range in
            switch InlineAttachments.kind(of: attachment) {
            case .capture(let id):
                if keepingReferences { return }
                let capture = capturesByID[id]
                let piece = NSMutableAttributedString()
                if options.includeCaptures, let data = capture?.imageData, let image = imageAttachment(from: data, named: capture?.reminder ?? "") {
                    piece.append(InlineAttachments.attributedString(for: image, font: baseFont))
                    hasImages = true
                } else {
                    piece.append(NSAttributedString(string: RichText.illustrationNote, attributes: noteAttributes))
                }
                if options.includeDraftReminders, capture?.isDraft == true {
                    piece.append(NSAttributedString(string: " " + String(localized: "[Draft scan]", comment: "Inline marker next to a draft capture in exported text"), attributes: noteAttributes))
                }
                replacements.append((range, piece))
            case .table(let table):
                // (None are left on the Mac.)
                if keepingReferences { return }
                replacements.append((range, NSAttributedString(string: "\n" + table.tabSeparatedText + "\n", attributes: [.font: baseFont])))
            case .image:
                hasImages = true // keep as-is
            case .unknown:
                replacements.append((range, NSAttributedString(string: "", attributes: [.font: baseFont])))
            }
        }
        for (range, replacement) in replacements.reversed() {
            result.replaceCharacters(in: range, with: replacement)
        }
        return result
    }

    /// A real image attachment for export, re-encoded as JPEG (RTFD readers universally handle JPEG; HEIC support varies) and sized to ≤ 400 pt wide.
    /// - Parameter name: what the picture's file is called, which is all another app can say about it: "Illustration on page 12". Empty: "Illustration".
    static func imageAttachment(from data: Data, named name: String = "", maxWidth: CGFloat = 400) -> NSTextAttachment? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = PlatformImage.thumbnail(from: source, maxPixelSize: 1600),
              let jpeg = PlatformImage.encode(cgImage, as: .jpeg, quality: 0.85) else { return nil }
        let attachment = NSTextAttachment(data: jpeg, ofType: UTType.jpeg.identifier)
        let wrapper = FileWrapper(regularFileWithContents: jpeg)
        let baseName = name.isEmpty ? String(localized: "Illustration", comment: "Accessibility label for an inline capture") : RichText.fileBaseName(for: name)
        // The end makes it unique in the whole file: two pictures can be from one page, or from the same page of two projects.
        wrapper.preferredFilename = "\(baseName) \(UUID().uuidString.prefix(8)).jpg"
        attachment.fileWrapper = wrapper
        let aspect = CGFloat(cgImage.height) / CGFloat(max(cgImage.width, 1))
        let width = min(maxWidth, CGFloat(cgImage.width))
        attachment.bounds = CGRect(x: 0, y: 0, width: width, height: width * aspect)
        return attachment
    }

    /// Builds the separator text between pages (empty string = no separator).
    /// - Parameter pageLabel: what the page is called on screen (`PageSnapshot.displayLabel`); `nil` writes "Page N of M".
    static func separatorString(
        pageNumber: Int,
        pageLabel: String? = nil,
        fileName: String?,
        wordCount: Int,
        charCount: Int,
        totalPages: Int,
        isFirstPage: Bool,
        options: ExportOptions
    ) -> String {
        guard options.createVisualSeparation else {
            return " "
        }

        var components: [String] = []

        if options.includePageNumber {
            // The label the page goes by in the app: its printed number where the project has numbering ("Page vii"), its place in the import where it has none.
            components.append(pageLabel ?? PageDisplayLabel.plain(number: pageNumber, total: totalPages).full)
        }

        if options.includeFilename, let filename = fileName {
            components.append(filename)
        }

        if options.includeStatistics {
            components.append(String(localized: "\(wordCount) words, \(charCount) characters", comment: "Word and character count in export separator"))
        }

        if isFirstPage && options.separatorStyle == .lineBreak && components.isEmpty {
            return ""
        }

        var separator = isFirstPage ? "" : "\n\n"

        switch options.separatorStyle {
        case .lineBreak:
            if !components.isEmpty {
                separator += "[\(components.joined(separator: " | "))]"
            }

        case .hyphenatedDivider:
            separator += String(repeating: "-", count: 40)
            if !components.isEmpty {
                separator += "\n"
                separator += components.joined(separator: " | ")
            }
        }

        separator += "\n"
        return separator
    }
}

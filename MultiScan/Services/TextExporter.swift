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
//  - Capture references → a real image attachment (JPEG bytes, bounds scaled to ≤ 400 pt wide) when `includeCaptures`; otherwise an `[Illustration]` note. Drafts additionally get an inline `[Draft — rescan page N]` marker and a list at the end when `includeDraftReminders`.
//  - Table references → native `NSTextTable` paragraphs on macOS (`TextTableRendering`), tab-separated text on iOS/iPadOS, which has no text tables.
//

import SwiftUI
import SwiftData
import ImageIO
import UniformTypeIdentifiers

/// The finished export: attributed text for preview plus pre-encoded share payloads.
///
/// `NSAttributedString` is not Sendable, but the instance here is built fresh inside the export task and never mutated afterward — immutable NSAttributedStrings are safe to read from any thread once ownership is transferred.
nonisolated struct TextExportResult: @unchecked Sendable {
    let attributedText: NSAttributedString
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
        let caption: String?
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
        /// Chapter title when this page begins one.
        var sectionTitle: String? = nil
        /// Printed page label ("iv", "17") when the project has printed numbering configured.
        var printedLabel: String? = nil
        /// What the page is called in a separator — the same label the sidebar shows, at full length (`PageDisplayLabel.full`): "Page 7 of 180", "Page vii", "Import Page 7 of 180". `nil` (snapshots built without a project) falls back to "Page N of M".
        var displayLabel: String? = nil
        var captures: [CaptureSnapshot] = []
    }

    // MARK: - Export

    /// Builds the combined export result for a project — or, with `pageIDs`, for those of its pages only (a selection). Runs on the caller's actor up to the snapshot, then decodes and combines on the cooperative pool.
    ///
    /// An export of some pages is named after the project and the pages ("Field Notes — pages 3–7"), and its separators still say where each page is in the whole project ("Page 4 of 180").
    static func export(_ document: Document, options: ExportOptions, only pageIDs: Set<PersistentIdentifier>? = nil) async -> TextExportResult {
        let snapshots = snapshots(for: document, options: options, only: pageIDs)
        guard !snapshots.isEmpty else { return .empty }
        var name = document.name
        if pageIDs != nil {
            let listed = document.pageLabels().rangeDescription(ofPages: snapshots.map(\.pageNumber))
            name = snapshots.count == 1
                ? String(localized: "\(document.name) — page \(listed)", comment: "Name of an export of one page: the project's name and the page's number")
                : String(localized: "\(document.name) — pages \(listed)", comment: "Name of an export of some pages: the project's name and the pages' numbers, e.g. “Field Notes — pages 3–7”")
        }
        return await buildResult(from: snapshots, options: options, documentName: name)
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
        let inputs = documents
            .map { ProjectInput(name: $0.name, snapshots: snapshots(for: $0, options: options)) }
            .filter { !$0.snapshots.isEmpty }
        return await buildResults(from: inputs, options: options, combined: combined)
    }

    @concurrent
    static func buildResults(from inputs: [ProjectInput], options: ExportOptions, combined: Bool) async -> [TextExportResult] {
        guard !inputs.isEmpty else { return [] }
        guard combined else {
            let names = uniqueNames(inputs.map(\.name))
            var results: [TextExportResult] = []
            for (input, name) in zip(inputs, names) {
                guard let built = combinedText(from: input.snapshots, options: options) else { return [] }
                results.append(result(from: built, pageCount: input.snapshots.count, documentName: name))
            }
            return results
        }

        let baseFont = PageTextStyle.storageFont
        let all = Built()
        for input in inputs {
            guard let built = combinedText(from: input.snapshots, options: options) else { return [] }
            // Each project starts a paragraph of its own.
            if all.text.length > 0 {
                all.text.append(NSAttributedString(string: all.text.string.hasSuffix("\n") ? "\n" : "\n\n", attributes: [.font: baseFont]))
            }
            if options.includeChapterHeadings, !input.name.isEmpty {
                all.text.append(NSAttributedString(string: input.name + "\n", attributes: [.font: PageTextStyle.headingFont(level: 1, base: baseFont)]))
            }
            all.text.append(built.text)
            // A reminder names a page; in a text of several projects it has to say whose.
            all.draftReminders.append(contentsOf: built.draftReminders.map { "\(input.name) — \($0)" })
            all.hasImages = all.hasImages || built.hasImages
        }
        let pageCount = inputs.reduce(0) { $0 + $1.snapshots.count }
        return [result(from: all, pageCount: pageCount, documentName: combinedName(of: inputs.map(\.name)))]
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
        // By page number from here on: that is what a cache entry knows of its page.
        let wanted = pageIDs.map { ids in Set(document.unwrappedPages.lazy.filter { ids.contains($0.persistentModelID) }.map(\.pageNumber)) }
        func isWanted(_ pageNumber: Int) -> Bool { wanted?.contains(pageNumber) ?? true }

        let pages = document.sortedPages
        let pagesByNumber = Dictionary(pages.map { ($0.pageNumber, $0) }, uniquingKeysWith: { first, _ in first })
        // The numbering plan is resolved once for the whole export. (Asking each page for its own label resolves the plan — and sorts the project's pages — once per page.)
        let labels = document.pageLabels()

        func decorate(_ snapshot: PageSnapshot) -> PageSnapshot {
            var result = snapshot
            guard let page = pagesByNumber[snapshot.pageNumber] else { return result }
            let label = labels[page.pageNumber]
            result.sectionTitle = page.sectionTitle
            result.printedLabel = label.printedLabel
            result.displayLabel = label.full
            result.captures = page.unwrappedCaptures.compactMap { capture in
                guard let id = capture.uuid else { return nil }
                return CaptureSnapshot(
                    id: id,
                    imageData: options.includeCaptures ? capture.imageData : nil,
                    isDraft: capture.isDraft,
                    caption: capture.caption,
                    reminder: PageCapture.reminderDescription(pageNumber: page.pageNumber, printedLabel: label.printedLabel)
                )
            }
            return result
        }

        if let data = document.textExportCache,
           let cache = TextExportCacheService.decodeCache(from: data),
           TextExportCacheService.isFresh(cache, against: TextExportCacheService.fingerprints(of: document)) {
            return cache.pages
                .filter { isWanted($0.pageNumber) }
                .sorted { $0.pageNumber < $1.pageNumber }
                .map {
                    decorate(PageSnapshot(
                        pageNumber: $0.pageNumber,
                        fileName: $0.fileName,
                        textData: $0.rtfData,
                        wordCount: $0.wordCount,
                        charCount: $0.charCount
                    ))
                }
        }
        // Fallback path: raw Data only — decode happens off-main.
        return pages.filter { isWanted($0.pageNumber) }.map {
            decorate(PageSnapshot(
                pageNumber: $0.pageNumber,
                fileName: $0.originalFileName,
                textData: $0.richTextData,
                wordCount: nil,
                charCount: nil
            ))
        }
    }

    /// One page's text ready to leave the app (share, copy): capture references become real images, tables become native tables (macOS) or tab text. Main actor — reads the page's captures.
    @MainActor
    static func exportableText(for page: Page, liveText: NSAttributedString? = nil, options: ExportOptions = ExportSettings.currentOptions) -> NSAttributedString {
        let text = liveText ?? page.attributedText
        let captures = page.unwrappedCaptures.compactMap { capture -> CaptureSnapshot? in
            guard let id = capture.uuid else { return nil }
            return CaptureSnapshot(id: id, imageData: capture.imageData, isDraft: capture.isDraft, caption: capture.caption, reminder: capture.reminderDescription)
        }
        var hasImages = false
        return resolveAttachments(in: text, captures: captures, options: options, baseFont: PageTextStyle.storageFont, hasImages: &hasImages)
    }

    // MARK: - Combining (off the main actor)

    @concurrent
    static func buildResult(from snapshots: [PageSnapshot], options: ExportOptions, documentName: String = "") async -> TextExportResult {
        guard let built = combinedText(from: snapshots, options: options) else { return .empty }
        return result(from: built, pageCount: snapshots.count, documentName: documentName)
    }

    /// A text as it is being put together. A class only so that it can be built up in place; it never leaves the task that made it.
    private nonisolated final class Built {
        let text = NSMutableAttributedString()
        var draftReminders: [String] = []
        var hasImages = false
    }

    /// Encodes a finished text for sharing.
    private static func result(from built: Built, pageCount: Int, documentName: String) -> TextExportResult {
        let attributedText = NSAttributedString(attributedString: built.text)
        return TextExportResult(
            attributedText: attributedText,
            rtfData: RichTextArchiver.rtfData(from: attributedText),
            rtfdData: built.hasImages ? RichTextArchiver.rtfdData(from: attributedText) : nil,
            plainText: InlineAttachments.searchablePlainText(of: attributedText),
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

        for (index, snapshot) in snapshots.enumerated() {
            if index > 0 && index % 50 == 0 && Task.isCancelled {
                return nil
            }

            let decoded = RichTextArchiver.attributedString(from: snapshot.textData)
            let pageText = resolveAttachments(in: decoded, captures: snapshot.captures, options: options, baseFont: baseFont, hasImages: &hasImages)

            if index > 0 || options.createVisualSeparation {
                let separator = separatorString(
                    pageNumber: snapshot.pageNumber,
                    pageLabel: snapshot.displayLabel,
                    fileName: snapshot.fileName,
                    wordCount: snapshot.wordCount ?? TextStatistics.wordCount(of: pageText.string),
                    charCount: snapshot.charCount ?? TextStatistics.characterCount(of: pageText.string),
                    totalPages: totalPages,
                    isFirstPage: index == 0,
                    options: options
                )
                if !separator.isEmpty {
                    combined.append(NSAttributedString(string: separator, attributes: separatorAttributes))
                }
            }

            // Chapter heading on its own paragraph before the page's text.
            if options.includeChapterHeadings, let title = snapshot.sectionTitle, !title.isEmpty {
                if combined.length > 0, !combined.string.hasSuffix("\n") {
                    combined.append(NSAttributedString(string: options.createVisualSeparation ? "\n" : "\n\n", attributes: separatorAttributes))
                }
                combined.append(NSAttributedString(string: title + "\n", attributes: [.font: PageTextStyle.headingFont(level: 2, base: baseFont)]))
            }

            combined.append(pageText)

            if options.includeDraftReminders {
                draftReminders.append(contentsOf: snapshot.captures.filter(\.isDraft).map(\.reminder))
            }
        }

        // The "revisit these pages" list.
        if options.includeDraftReminders, !draftReminders.isEmpty {
            combined.append(NSAttributedString(string: "\n\n", attributes: separatorAttributes))
            combined.append(NSAttributedString(
                string: String(localized: "Illustrations to rescan", comment: "Heading of the draft-capture reminder list at the end of an export") + "\n",
                attributes: [.font: PageTextStyle.headingFont(level: 3, base: baseFont)]
            ))
            for reminder in draftReminders {
                combined.append(NSAttributedString(string: "• " + reminder + "\n", attributes: separatorAttributes))
            }
        }

        built.draftReminders = draftReminders
        built.hasImages = hasImages
        return built
    }

    /// Swaps MultiScan's reference attachments for export-friendly content: real images (or notes) for captures, tab-separated text for tables.
    /// - Parameter keepingCaptureReferences: leave capture references as they are — for text that stays *inside* the app (the Digest), where the editor's attachment views draw the illustration. Tables are still resolved.
    static func resolveAttachments(
        in text: NSAttributedString,
        captures: [CaptureSnapshot],
        options: ExportOptions,
        baseFont: PlatformFont,
        hasImages: inout Bool,
        keepingCaptureReferences: Bool = false
    ) -> NSAttributedString {
        guard RichTextArchiver.containsAttachments(text) else { return text }
        let capturesByID = Dictionary(captures.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let result = NSMutableAttributedString(attributedString: text)
        var replacements: [(NSRange, NSAttributedString)] = []
        let noteAttributes: [NSAttributedString.Key: Any] = [.font: baseFont.applyingTraits(bold: false, italic: true)]

        InlineAttachments.enumerateAttachments(in: result) { attachment, range in
            switch InlineAttachments.kind(of: attachment) {
            case .capture(let id):
                if keepingCaptureReferences { return }
                let capture = capturesByID[id]
                let piece = NSMutableAttributedString()
                if options.includeCaptures, let data = capture?.imageData, let image = imageAttachment(from: data) {
                    piece.append(InlineAttachments.attributedString(for: image, font: baseFont))
                    hasImages = true
                } else {
                    piece.append(NSAttributedString(string: String(localized: "[Illustration]", comment: "Placeholder written into exported text where an artwork capture sits"), attributes: noteAttributes))
                }
                if let caption = capture?.caption, !caption.isEmpty {
                    piece.append(NSAttributedString(string: "\n" + caption, attributes: noteAttributes))
                }
                if options.includeDraftReminders, capture?.isDraft == true {
                    piece.append(NSAttributedString(string: " " + String(localized: "[Draft — rescan this illustration]", comment: "Inline marker next to a draft capture in exported text"), attributes: noteAttributes))
                }
                replacements.append((range, piece))
            case .table(let table):
                #if os(macOS)
                // Real tables on the Mac (RTF carries NSTextTable; Pages/Word/TextEdit import them).
                replacements.append((range, TextTableRendering.attributedString(for: table, font: baseFont)))
                #else
                replacements.append((range, NSAttributedString(string: "\n" + table.tabSeparatedText + "\n", attributes: [.font: baseFont])))
                #endif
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
    static func imageAttachment(from data: Data, maxWidth: CGFloat = 400) -> NSTextAttachment? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = PlatformImage.thumbnail(from: source, maxPixelSize: 1600),
              let jpeg = PlatformImage.encode(cgImage, as: .jpeg, quality: 0.85) else { return nil }
        let attachment = NSTextAttachment(data: jpeg, ofType: UTType.jpeg.identifier)
        let wrapper = FileWrapper(regularFileWithContents: jpeg)
        wrapper.preferredFilename = "illustration-\(UUID().uuidString.prefix(8)).jpg"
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
            components.append(pageLabel ?? String(localized: "Page \(pageNumber) of \(totalPages)", comment: "Page number indicator in export separator"))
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

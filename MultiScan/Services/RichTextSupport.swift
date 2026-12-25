//
//  RichTextSupport.swift
//  MultiScan
//
//  `RichText`: page or project text encoded and ready to leave the app — the payload of the share sheet (`ExportShareSheet.swift`) and of every "copy page text" affordance.
//
//  It is a **Sendable value**: RTF (and RTFD, when the text carries images) is encoded eagerly, so the export pipeline can build it off the main actor and nothing downstream touches a live `NSAttributedString`.
//
//  It is deliberately *not* `Transferable`. Sharing through `ShareLink` meant choosing one order of representations for every destination — file first (Messages got an attachment) or text first (Files got nameless text). The share sheet now decides per destination; see `ExportShareSheet.swift`.
//
//  `ExportedHeadings`, below, makes the headings in both files real ones.
//

import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Export Error Types

/// Conforms to `CustomLocalizedStringResourceConvertible` as well as `LocalizedError`: the App Intents framework routes thrown errors by type and keys on the former, so a `LocalizedError` alone would surface as a generic failure in Siri/Shortcuts.
nonisolated enum RichTextExportError: LocalizedError, CustomLocalizedStringResourceConvertible {
    case rtfConversionFailed
    case emptyContent

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .rtfConversionFailed: "Failed to convert rich text to RTF."
        case .emptyContent: "There is no text to export."
        }
    }

    var errorDescription: String? {
        String(localized: localizedStringResource)
    }
}

// MARK: - Rich text payload

/// Text ready to be shared, copied, or saved: RTF, RTFD when it has images, and plain text, with the name its file should have.
nonisolated struct RichText: Sendable {
    /// Pre-encoded RTF, with a note where a picture was (`notingPictures(in:)`): RTF has no attachments. Nil when conversion failed — the RTF representation then throws at share time, and the plain text fallback still works.
    let rtfData: Data?
    /// Pre-encoded flattened RTFD with real image attachments, when the content has any. Nil for text-only content.
    let rtfdData: Data?
    let plainText: String
    /// Suggested base name for files ("My Book" → "My Book.rtf"); the project or page title.
    let suggestedName: String

    /// Wraps an attributed string, encoding RTF (and RTFD when it carries attachments) eagerly. Headings that are marked (`ExportedHeadings.levelAttribute`) become headings in both.
    init(_ attributedString: NSAttributedString, suggestedName: String = String(localized: "Exported Text", comment: "Default export file name")) {
        let withoutPictures = Self.notingPictures(in: attributedString)
        self.plainText = Self.plainText(of: withoutPictures)
        self.rtfData = ExportedHeadings.rtfData(from: withoutPictures)
        self.rtfdData = RichTextArchiver.containsAttachments(attributedString) ? ExportedHeadings.rtfdData(from: attributedString) : nil
        self.suggestedName = suggestedName
    }

    /// Wraps already-encoded content (e.g., from the export pipeline).
    init(rtfData: Data?, rtfdData: Data? = nil, plainText: String, suggestedName: String = String(localized: "Exported Text", comment: "Default export file name")) {
        self.rtfData = rtfData
        self.rtfdData = rtfdData
        self.plainText = plainText
        self.suggestedName = suggestedName
    }

    /// What stands in exported text where a picture can't.
    static var illustrationNote: String {
        String(localized: "[Illustration]", comment: "Placeholder written into exported text where an artwork capture sits")
    }

    /// `text` as the forms that can't hold a picture have it: with a note in the place of each one. RTF and plain text would leave pictures out without a trace, and whoever got the text by way of Messages, Notes or Copy, or reads it with a screen reader, couldn't know that there was one. Handed back as it is when it has none.
    ///
    /// ⚠️ On the Mac this comes before `plainText(of:)`, which makes attachments of the native tables.
    static func notingPictures(in text: NSAttributedString) -> NSAttributedString {
        var pictures: [NSRange] = []
        InlineAttachments.enumerateAttachments(in: text) { attachment, range in
            switch InlineAttachments.kind(of: attachment) {
            case .image, .capture: pictures.append(range)
            case .table, .unknown: break
            }
        }
        guard !pictures.isEmpty else { return text }
        let result = NSMutableAttributedString(attributedString: text)
        // Back to front so earlier ranges stay valid.
        for range in pictures.reversed() {
            var attributes = text.attributes(at: range.location, effectiveRange: nil)
            attributes[.attachment] = nil
            let font = attributes[.font] as? PlatformFont ?? PageTextStyle.storageFont
            attributes[.font] = font.applyingTraits(bold: font.isBold, italic: true)
            result.replaceCharacters(in: range, with: NSAttributedString(string: illustrationNote, attributes: attributes))
        }
        return result
    }

    /// The plain-text form of a text that is ready to leave the app: tables tab-separated. Pictures are left out, so `notingPictures(in:)` comes first.
    ///
    /// On the Mac the tables are native ones by then, which are one paragraph for each cell. Taken as it is, that puts every cell on a line of its own, and nobody can tell where a row ends.
    static func plainText(of attributedString: NSAttributedString) -> String {
        #if os(macOS)
        InlineAttachments.searchablePlainText(of: TextTableRendering.collapsingTables(in: attributedString))
        #else
        InlineAttachments.searchablePlainText(of: attributedString)
        #endif
    }

    /// Returns the RTF data with proper error handling.
    func rtfDataOrThrow() throws -> Data {
        guard !plainText.isEmpty else {
            throw RichTextExportError.emptyContent
        }
        guard let rtfData, !rtfData.isEmpty else {
            throw RichTextExportError.rtfConversionFailed
        }
        return rtfData
    }

    /// The richest file payload: RTFD when there are images, RTF otherwise.
    var preferredFileType: UTType { rtfdData != nil ? .rtfd : .rtf }

    /// A sanitized filename (no path separators / colons), without extension.
    var fileBaseName: String { Self.fileBaseName(for: suggestedName) }

    /// `name` made fit to be the name of a file. For every export: a title can be anything the user typed or pasted.
    static func fileBaseName(for name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        var cleaned = name.components(separatedBy: forbidden).joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        // A file whose name starts with a period is hidden: the export would be there, and nobody would see it.
        cleaned = String(cleaned.drop { $0 == "." || $0.isWhitespace })
        guard !cleaned.isEmpty else { return String(localized: "Exported Text", comment: "Default export file name") }
        // By bytes, not characters: a file name may be 255 bytes long, and 120 characters of Chinese or emoji is more than that — the export file then couldn't be written and Share did nothing.
        var name = String(cleaned.prefix(120))
        while name.utf8.count > 180 { name.removeLast() }
        return name
    }
}

// MARK: - Headings

/// Makes the headings of a text that leaves the app headings in the file as well, and not only larger bold text. Word's Navigation pane and the heading commands of a screen reader go by what a paragraph *is*, and found none.
///
/// **The levels** are 1 for a project's name, 2 for a chapter and for the list at the end, 3 for a heading in a page's own text. Whoever puts a text together marks them with `levelAttribute`, which goes no further than the encoding here.
///
/// **In the file** such a paragraph gets RTF's outline level, and beside it one of the styles "heading 1" to "heading 3". Word's Navigation pane needs only the first. The style is what a table of contents and apps that don't know outline levels go by. The styles have no formatting of their own, and don't need any: in RTF a paragraph's formatting is written out beside its style, as the system does anyway, so the text looks as it did. (That is from the RTF specification and from what the system's reader makes of the file. It hasn't been looked at in Word yet.)
///
/// **How it gets there.** The system's RTF writer has nothing for either (`NSParagraphStyle.headerLevel` is for HTML only). So each heading is encoded with a tab stop far outside any page, at a place of its own, and then the tab stop is replaced in the RTF. That puts the level exactly where a paragraph's properties are, and because the heading's style differs from its neighbors', the writer begins the paragraph after it with `\pard`, which ends the level. Without that everything up to the next change of style would be a heading. A tab stop is also never part of the words: the same letters in a page have their backslash escaped, and nothing a reader could see is added at any time.
///
/// If anything doesn't add up, the file is the one the system writes, with headings that only look like it.
///
/// Files, Copy and the text for Messages all get the same RTF. A chapter that is pasted into a report should be a heading there, too, and this app and others that read RTF with the system's reader get exactly what they got before. That reader knows neither the level nor the style.
nonisolated enum ExportedHeadings {
    /// The level of a heading, an `Int` from 1. Only on text on its way out: never in a page, and not in the export's preview.
    static let levelAttribute = NSAttributedString.Key("co.jservices.multiscan.exportedHeadingLevel")

    /// Of a heading in a page's text. All have the same: how large the engine made one says little from page to page.
    static let pageHeadingLevel = 3

    // MARK: Marking

    /// Marks the headings that are in the pages themselves: paragraphs that are bold and larger than the body text throughout, by the same measure as the editor's Headings rotor (`PageTextView.headingRanges`). Only a whole paragraph can have a level, so a heading that runs on into text, as one can where two pages are joined with a space, isn't one here. What is marked already keeps its level.
    static func markPageHeadings(in text: NSMutableAttributedString, bodySize: CGFloat) {
        let string = text.string as NSString
        func isHeadingFont(_ value: Any?) -> Bool {
            guard let font = value as? PlatformFont else { return false }
            return font.pointSize > bodySize * 1.05 && font.isBold
        }
        var headings: [NSRange] = []
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, run, _ in
            guard isHeadingFont(value) else { return }
            for paragraph in paragraphs(of: string, in: run) where paragraph != headings.last {
                var isHeading = text.attribute(levelAttribute, at: paragraph.location, effectiveRange: nil) == nil
                text.enumerateAttribute(.font, in: paragraph) { value, part, stop in
                    if !isHeadingFont(value), !isBlank(string, in: part) {
                        isHeading = false
                        stop.pointee = true
                    }
                }
                if isHeading { headings.append(paragraph) }
            }
        }
        for heading in headings { text.addAttribute(levelAttribute, value: pageHeadingLevel, range: heading) }
    }

    /// The paragraphs that `range` touches, whole and with their line breaks, without blank ones.
    private static func paragraphs(of string: NSString, in range: NSRange) -> [NSRange] {
        var result: [NSRange] = []
        var place = range.location
        while place < range.upperBound {
            let paragraph = string.paragraphRange(for: NSRange(location: place, length: 0))
            if !isBlank(string, in: paragraph) { result.append(paragraph) }
            place = max(paragraph.upperBound, place + 1)
        }
        return result
    }

    private static func isBlank(_ string: NSString, in range: NSRange) -> Bool {
        string.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted, range: range).location == NSNotFound
    }

    // MARK: Encoding

    /// `RichTextArchiver.rtfData(from:)`, with the marked headings as headings.
    static func rtfData(from text: NSAttributedString) -> Data? {
        if let (stopped, levels) = addingTabStops(to: text),
           let rtf = RichTextArchiver.rtfData(from: stopped),
           let structured = replacingTabStops(in: rtf, with: levels),
           reads(RichTextArchiver.decodeRTF(structured), as: text, or: RichTextArchiver.decodeRTF(rtf)) {
            return structured
        }
        return RichTextArchiver.rtfData(from: text)
    }

    /// `RichTextArchiver.rtfdData(from:)`, with the marked headings as headings. The text of an RTFD is an RTF file in the package.
    static func rtfdData(from text: NSAttributedString) -> Data? {
        let textFile = "TXT.rtf"
        if let (stopped, levels) = addingTabStops(to: text),
           let rtfd = RichTextArchiver.rtfdData(from: stopped),
           let package = FileWrapper(serializedRepresentation: rtfd),
           let file = package.fileWrappers?[textFile],
           let structured = file.regularFileContents.flatMap({ replacingTabStops(in: $0, with: levels) }) {
            package.removeFileWrapper(file)
            if package.addRegularFile(withContents: structured, preferredFilename: textFile) == textFile,
               let result = package.serializedRepresentation,
               reads(RichTextArchiver.decodeRTFD(result), as: text, or: RichTextArchiver.decodeRTFD(rtfd)) {
                return result
            }
        }
        return RichTextArchiver.rtfdData(from: text)
    }

    /// Whether a file still says what it should after it was edited. That is `text`, or else what it said before (`original`): the system's own files leave a few characters out. Only read when it is needed, because reading a book takes longer than everything else here.
    private static func reads(_ edited: NSAttributedString?, as text: NSAttributedString, or original: @autoclosure () -> NSAttributedString?) -> Bool {
        guard let edited else { return false }
        return edited.string == text.string || edited.string == original()?.string
    }

    /// Where the headings' tab stops begin, in points: about 35 meters. RTF counts in twentieths of a point, so the first is written `\tx2000000` and each one after it is 20 more.
    private static let firstTabStop = 100_000

    /// A copy in which every marked paragraph has its tab stop, and the levels in the same order. `nil` when nothing is marked.
    private static func addingTabStops(to text: NSAttributedString) -> (NSAttributedString, [Int])? {
        let string = text.string as NSString
        var headings: [(range: NSRange, level: Int)] = []
        text.enumerateAttribute(levelAttribute, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let level = value as? Int, (1...9).contains(level) else { return }
            for paragraph in paragraphs(of: string, in: range) where paragraph != headings.last?.range {
                headings.append((paragraph, level))
            }
        }
        guard !headings.isEmpty else { return nil }

        let result = NSMutableAttributedString(attributedString: text)
        for (index, heading) in headings.enumerated() {
            let existing = text.attribute(.paragraphStyle, at: heading.range.location, effectiveRange: nil) as? NSParagraphStyle
            guard let style = (existing ?? .default).mutableCopy() as? NSMutableParagraphStyle else { return nil }
            style.addTabStop(NSTextTab(textAlignment: .natural, location: CGFloat(firstTabStop + index), options: [:]))
            result.addAttribute(.paragraphStyle, value: style, range: heading.range)
        }
        return (result, headings.map(\.level))
    }

    /// `rtf` with a style and an outline level in place of each heading's tab stop. `nil` unless the tab stops are exactly those that were added, in their order.
    static func replacingTabStops(in rtf: Data, with levels: [Int]) -> Data? {
        // The styles come after the colors, which the system always writes, in one group or two.
        guard let colors = rtf.range(of: Data(#"{\*\expandedcolortbl"#.utf8)) ?? rtf.range(of: Data(#"{\colortbl"#.utf8)),
              let colorsEnd = rtf.range(of: Data("}".utf8), in: colors.upperBound..<rtf.endIndex)?.upperBound else { return nil }
        var styles = "\n{\\stylesheet{\\snext0 Normal;}"
        for level in Set(levels).sorted() {
            // (Levels count from 0 in RTF.)
            styles += "{\\s\(level)\\outlinelevel\(level - 1)\\sbasedon0\\snext0 heading \(level);}"
        }
        var result = rtf[..<colorsEnd] + Data((styles + "}").utf8)

        let tabStop = Data(#"\tx"#.utf8)
        var copied = colorsEnd
        var place = colorsEnd
        var found = 0
        while let match = rtf.range(of: tabStop, in: place..<rtf.endIndex) {
            var number = 0
            place = match.upperBound
            while place < rtf.endIndex, let digit = Character(Unicode.Scalar(rtf[place])).wholeNumberValue, number < 1_000_000_000 {
                number = number * 10 + digit
                place += 1
            }
            // Ordinary ones are on the page. And one after a backslash is a page's words.
            guard number >= firstTabStop * 20, rtf[match.lowerBound - 1] != UInt8(ascii: "\\") else { continue }
            guard found < levels.count, number == (firstTabStop + found) * 20 else { return nil }
            result += rtf[copied..<match.lowerBound]
            result += Data("\\s\(levels[found])\\outlinelevel\(levels[found] - 1)".utf8)
            copied = place
            found += 1
        }
        guard found == levels.count else { return nil }
        return result + rtf[copied...]
    }
}

// MARK: - Pasteboard

extension RichText {
    /// Copies RTF (+ RTFD when present) and plain text to the general pasteboard. Main actor: pasteboards are UI state.
    @MainActor
    func copyToPasteboard() {
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let rtfdData { pasteboard.setData(rtfdData, forType: .rtfd) }
        if let rtfData { pasteboard.setData(rtfData, forType: .rtf) }
        pasteboard.setString(plainText, forType: .string)
        #else
        UIPasteboard.general.items = [pasteboardItem]
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }

    #if os(iOS)
    /// The text for `UIPasteboard`, in each form it has.
    var pasteboardItem: [String: Any] {
        var item: [String: Any] = [UTType.plainText.identifier: plainText]
        if let rtfData { item[UTType.rtf.identifier] = rtfData }
        // The flattened form's own type. `UTType.rtfd` is the package on disk; under that name receivers don't recognize this data and fall back to RTF, so illustrations never pasted.
        if let rtfdData { item[UTType.flatRTFD.identifier] = rtfdData }
        return item
    }
    #endif
}

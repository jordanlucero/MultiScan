//
//  InlineAttachments.swift
//  MultiScan
//
//  The two kinds of inline object MultiScan places in page text, and how they are persisted.
//
//  ## Reference attachments
//  Both are `NSTextAttachment`s whose payload is a small file with a MultiScan-specific UTType (declared in `Info.plist` under `UTExportedTypeDeclarations`):
//
//  | Kind    | UTType                            | Extension          | Contents                        |
//  |---------|-----------------------------------|--------------------|---------------------------------|
//  | Capture | `co.jservices.multiscan.capture`  | `.multiscancapture`| the `PageCapture.uuid` (UTF-8)  |
//  | Table   | `co.jservices.multiscan.table`    | `.multiscantable`  | `TextTableModel` as JSON        |
//
//  RTFD serializes each attachment as a file inside the package and restores it as a plain `NSTextAttachment` with a `fileWrapper` — subclasses do **not** survive the round trip, which is why identity lives in the file type + contents, not in a Swift type. `kind(of:)` classifies any attachment coming out of `RichTextArchiver.decodeRTFD`.
//
//  Rendering is handled by `NSTextAttachmentViewProvider` subclasses registered per file type (`AttachmentViewProviders.swift`), so TextKit 2 asks us for a view wherever one of these appears — in the editor, the export preview, and the Digest alike. Text that leaves the app has the real thing in their place: pictures, and on the Mac `NSTextTable`s (`TextExporter.resolveAttachments`).
//
//  Why references and not pixels: see `PageCapture.swift`.
//

import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Table model

/// A simple rectangular text table — what a markdown table from a transformer OCR engine, a table pasted on the Mac, or a user edit produce. (Tables Vision finds stay part of the page's text.) Cells are plain strings; formatting inside cells is out of scope for 2.0.
nonisolated struct TextTableModel: Codable, Sendable, Equatable, Hashable {
    static let currentVersion = 1

    var version: Int = currentVersion
    /// `rows[r][c]`; every row is padded to `columnCount` on init so consumers can index freely.
    var rows: [[String]]
    /// Whether the first row is a header (markdown tables always have one).
    var hasHeaderRow: Bool

    init(rows: [[String]], hasHeaderRow: Bool = true) {
        let width = rows.map(\.count).max() ?? 0
        self.rows = rows.map { row in
            row + Array(repeating: "", count: max(0, width - row.count))
        }
        self.hasHeaderRow = hasHeaderRow
    }

    var rowCount: Int { rows.count }
    var columnCount: Int { rows.first?.count ?? 0 }
    var isEmpty: Bool { rows.isEmpty || columnCount == 0 }

    /// Tab-separated rows, newline-separated — the plain-text/iOS export form and what search should see. A row is always one line: a line break in a cell (⌥Return on the Mac) or a tab becomes a space, or everything after it would land in the wrong row or column of a spreadsheet.
    var tabSeparatedText: String {
        rows.map { cells in
            cells.map { $0.split { $0.isNewline || $0 == "\t" }.joined(separator: " ") }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    static func decode(_ data: Data?) -> TextTableModel? {
        guard let data, let table = try? JSONDecoder().decode(TextTableModel.self, from: data), table.version == currentVersion else { return nil }
        return table
    }
}

// MARK: - Attachment kinds

/// Classification of an `NSTextAttachment` found in page text.
nonisolated enum InlineAttachmentKind: Equatable {
    case capture(UUID)
    case table(TextTableModel)
    /// A real image (e.g. pasted by the user, or an exported document re-imported). Not produced by MultiScan's own UI yet.
    case image
    case unknown
}

nonisolated enum InlineAttachments {

    // MARK: Type identifiers

    static let captureTypeIdentifier = "co.jservices.multiscan.capture"
    static let captureFileExtension = "multiscancapture"
    static let tableTypeIdentifier = "co.jservices.multiscan.table"
    static let tableFileExtension = "multiscantable"

    // MARK: Creating attachments

    /// A reference to the illustration with that `PageCapture.uuid`.
    static func makeCaptureAttachment(captureID: UUID) -> NSTextAttachment {
        let contents = Data(captureID.uuidString.utf8)
        let attachment = NSTextAttachment(data: contents, ofType: captureTypeIdentifier)
        let wrapper = FileWrapper(regularFileWithContents: contents)
        wrapper.preferredFilename = "capture-\(captureID.uuidString).\(captureFileExtension)"
        attachment.fileWrapper = wrapper
        return attachment
    }

    /// A reference attachment holding `table`.
    static func makeTableAttachment(_ table: TextTableModel) -> NSTextAttachment? {
        guard let contents = table.encoded() else { return nil }
        let attachment = NSTextAttachment(data: contents, ofType: tableTypeIdentifier)
        let wrapper = FileWrapper(regularFileWithContents: contents)
        wrapper.preferredFilename = "table-\(UUID().uuidString).\(tableFileExtension)"
        attachment.fileWrapper = wrapper
        return attachment
    }

    /// Writes `table` into the table attachment that is already in the text, for a cell that was edited in place. Replacing the attachment instead would take the view being typed into away with it.
    ///
    /// ⚠️ Undo snapshots of the text share the attachment. That works because every change made here is itself in the same undo history (`PageTextController.setCell`): by the time a snapshot is restored, the changes made since have been undone. Text that has to outlive the history needs `copyingTables(in:)`.
    static func setTable(_ table: TextTableModel, of attachment: NSTextAttachment) {
        guard let contents = table.encoded() else { return }
        let wrapper = FileWrapper(regularFileWithContents: contents)
        wrapper.preferredFilename = attachment.fileWrapper?.preferredFilename ?? "table-\(UUID().uuidString).\(tableFileExtension)"
        attachment.contents = contents
        attachment.fileType = tableTypeIdentifier
        attachment.fileWrapper = wrapper
    }

    /// `text` with table attachments of its own, which `setTable` on the original doesn't reach.
    static func copyingTables(in text: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        enumerateAttachments(in: text) { attachment, range in
            if case .table(let table) = kind(of: attachment), let copy = makeTableAttachment(table) {
                result.addAttribute(.attachment, value: copy, range: range)
            }
        }
        return NSAttributedString(attributedString: result)
    }

    /// An attributed string containing just the attachment, on `font` so line height around it is sane. Insert this into page text.
    static func attributedString(for attachment: NSTextAttachment, font: PlatformFont) -> NSAttributedString {
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.font, value: font, range: NSRange(location: 0, length: result.length))
        return result
    }

    // MARK: Classifying attachments

    /// Works for attachments we just created (`contents` + `fileType`) and for attachments restored from RTFD (`fileWrapper` with filename and contents).
    static func kind(of attachment: NSTextAttachment) -> InlineAttachmentKind {
        // Read only when the type says it is one of ours, and only from a regular file: `regularFileContents` on a folder or package wrapper (which an RTFD can carry — from another app, another build, a paste) raises an Objective-C exception, which takes the app down every time the page is opened, saved or exported.
        var contents: Data? {
            if let contents = attachment.contents { return contents }
            guard let wrapper = attachment.fileWrapper, wrapper.isRegularFile else { return nil }
            return wrapper.regularFileContents
        }
        let typeIdentifier = attachment.fileType
        let fileExtension = attachment.fileWrapper?.preferredFilename.map { ($0 as NSString).pathExtension.lowercased() }
            ?? attachment.fileWrapper?.filename.map { ($0 as NSString).pathExtension.lowercased() }

        if typeIdentifier == captureTypeIdentifier || fileExtension == captureFileExtension {
            if let contents, let string = String(data: contents, encoding: .utf8), let uuid = UUID(uuidString: string.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return .capture(uuid)
            }
            return .unknown
        }
        if typeIdentifier == tableTypeIdentifier || fileExtension == tableFileExtension {
            if let table = TextTableModel.decode(contents) {
                return .table(table)
            }
            return .unknown
        }
        if attachment.image != nil {
            return .image
        }
        if let typeIdentifier, let type = UTType(typeIdentifier), type.conforms(to: .image) {
            return .image
        }
        return .unknown
    }

    /// Every capture uuid referenced by `text`, in document order.
    static func captureIDs(in text: NSAttributedString) -> [UUID] {
        var ids: [UUID] = []
        enumerateAttachments(in: text) { attachment, _ in
            if case .capture(let id) = kind(of: attachment) { ids.append(id) }
        }
        return ids
    }

    /// Range of the attachment referencing `captureID`, if present.
    static func range(ofCapture captureID: UUID, in text: NSAttributedString) -> NSRange? {
        var found: NSRange?
        enumerateAttachments(in: text) { attachment, range in
            if found == nil, case .capture(let id) = kind(of: attachment), id == captureID { found = range }
        }
        return found
    }

    /// The table attachment at `index`, if that is what stands there.
    static func tableAttachment(at index: Int, in text: NSAttributedString) -> NSTextAttachment? {
        guard index >= 0, index < text.length,
              let attachment = text.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment,
              case .table = kind(of: attachment) else { return nil }
        return attachment
    }

    // MARK: Editing references

    /// Takes the reference to `captureID` out of `text`. When it is alone on its line, a line break next to it goes along (and spaces around it): the line the illustration stood on doesn't stay behind empty. The last line goes with both of its line breaks. A line with other text on it, a caption, stays a line.
    static func removeReference(to captureID: UUID, from text: NSMutableAttributedString) {
        guard let reference = range(ofCapture: captureID, in: text) else { return }
        let plain = text.string as NSString
        func isSpace(at index: Int) -> Bool { Unicode.Scalar(plain.character(at: index)).map(CharacterSet.whitespaces.contains) ?? false }
        var removal = reference
        while removal.location > 0, isSpace(at: removal.location - 1) {
            removal.location -= 1
            removal.length += 1
        }
        while removal.upperBound < plain.length, isSpace(at: removal.upperBound) { removal.length += 1 }

        let hasLineBreakAfter = removal.upperBound < plain.length && plain.character(at: removal.upperBound) == 0x0A
        let beginsLine = removal.location == 0 || plain.character(at: removal.location - 1) == 0x0A
        guard beginsLine, hasLineBreakAfter || removal.upperBound == plain.length else { return text.deleteCharacters(in: reference) }
        if hasLineBreakAfter { removal.length += 1 }
        if !hasLineBreakAfter || removal.upperBound == plain.length, removal.location > 0, plain.character(at: removal.location - 1) == 0x0A {
            removal.location -= 1
            removal.length += 1
        }
        text.deleteCharacters(in: removal)
    }

    /// Adds a reference to `captureID` at the end of a page's stored text, on a line of its own.
    static func appendReference(to captureID: UUID, in text: NSMutableAttributedString) {
        let font = PageTextStyle.storageFont
        if text.length > 0, !text.string.hasSuffix("\n") {
            text.append(NSAttributedString(string: "\n", attributes: [.font: font]))
        }
        text.append(attributedString(for: makeCaptureAttachment(captureID: captureID), font: font))
    }

    static func enumerateAttachments(in text: NSAttributedString, _ body: (NSTextAttachment, NSRange) -> Void) {
        guard text.length > 0 else { return }
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: .longestEffectiveRangeNotRequired) { value, range, _ in
            if let attachment = value as? NSTextAttachment { body(attachment, range) }
        }
    }

    /// `text` with its tables as tab-separated text, for other apps on iOS. Handed back as it is when it has none.
    static func writingOutTables(in text: NSAttributedString) -> NSAttributedString {
        var tables: [(range: NSRange, text: String)] = []
        enumerateAttachments(in: text) { attachment, range in
            if case .table(let table) = kind(of: attachment) { tables.append((range, "\n" + table.tabSeparatedText + "\n")) }
        }
        guard !tables.isEmpty else { return text }
        let result = NSMutableAttributedString(attributedString: text)
        for table in tables.reversed() {
            var attributes = text.attributes(at: table.range.location, effectiveRange: nil)
            attributes[.attachment] = nil
            result.replaceCharacters(in: table.range, with: NSAttributedString(string: table.text, attributes: attributes))
        }
        return result
    }

    /// A page's words as plain text, for `Page.plainText` (and through it search and Spotlight) and for every word and character count: captures vanish, tables become tab-separated text (so their cells are searchable). Cheap when there are no attachments.
    static func searchablePlainText(of text: NSAttributedString) -> String {
        guard RichTextArchiver.containsAttachments(text) else { return text.string }
        let result = NSMutableString(string: text.string)
        var tables: [(range: NSRange, text: String)] = []
        enumerateAttachments(in: text) { attachment, range in
            if case .table(let table) = kind(of: attachment) { tables.append((range, "\n" + table.tabSeparatedText + "\n")) }
        }
        // Back to front so earlier ranges stay valid.
        for table in tables.reversed() {
            result.replaceCharacters(in: table.range, with: table.text)
        }
        return (result as String).strippingAttachmentCharacters()
    }
}

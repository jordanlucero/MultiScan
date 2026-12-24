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
    /// Pre-encoded RTF (attachments dropped). Nil when conversion failed — the RTF representation then throws at share time, and the plain text fallback still works.
    let rtfData: Data?
    /// Pre-encoded flattened RTFD with real image attachments, when the content has any. Nil for text-only content.
    let rtfdData: Data?
    let plainText: String
    /// Suggested base name for files ("My Book" → "My Book.rtf"); the project or page title.
    let suggestedName: String

    /// Wraps an attributed string, encoding RTF (and RTFD when it carries attachments) eagerly.
    init(_ attributedString: NSAttributedString, suggestedName: String = String(localized: "Exported Text", comment: "Default export file name")) {
        self.plainText = Self.plainText(of: attributedString)
        self.rtfData = RichTextArchiver.rtfData(from: attributedString)
        self.rtfdData = RichTextArchiver.containsAttachments(attributedString) ? RichTextArchiver.rtfdData(from: attributedString) : nil
        self.suggestedName = suggestedName
    }

    /// Wraps already-encoded content (e.g., from the export pipeline).
    init(rtfData: Data?, rtfdData: Data? = nil, plainText: String, suggestedName: String = String(localized: "Exported Text", comment: "Default export file name")) {
        self.rtfData = rtfData
        self.rtfdData = rtfdData
        self.plainText = plainText
        self.suggestedName = suggestedName
    }

    /// The plain-text form of a text that is ready to leave the app: tables tab-separated, pictures left out.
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

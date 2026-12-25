//
//  RichTextArchiver.swift
//  MultiScan
//
//  Canonical rich text persistence for the TextKit 2 text engine.
//
//  ## Storage Format
//  Page text is persisted in `Page.richTextData` as:
//  - **RTF** when the text is text-only — `NSAttributedString`'s native document format; encode/decode is one framework call on both AppKit and UIKit, and it round-trips fonts, bold/italic traits, underline/strikethrough, and paragraph styles.
//  - **RTFD** (a *flattened* RTFD package — `NSFileWrapper`'s serialized representation) when the text contains inline attachments. RTF has no way to carry attachments; RTFD stores each one as a file inside the package. MultiScan's attachments are tiny *reference* files (see `InlineAttachments.swift`): a capture attachment holds the `PageCapture` uuid, a table attachment holds the table's JSON. So an RTFD page is only slightly larger than an RTF one, and the `TextExportCache` stays small.
//  Both remain plain `Data` blobs, so CloudKit external storage (CKAsset) and the SwiftData schema are unaffected. The *format* change is what bumped `SchemaVersioning.currentVersion` to 3: a 2.0 preview build (schema 2) decodes RTFD as RTF, gets an empty string, and could write it back.
//
//  ## Legacy Migration
//  Versions prior to 2.0 stored JSON-encoded SwiftUI `AttributedString` (Codable).
//  `decodedText(from:)` sniffs the format: RTF begins with `{\rtf`, a flattened RTFD package begins with `rtfd`; anything else is tried as legacy JSON. Migration is lazy: reads accept all formats forever, writes always produce RTF/RTFD.
//
//  ⚠️ Legacy JSON has no first byte to go by. Text with formatting is an array (`[`), but **text without any — nearly every page of a 1.6 library — is a bare JSON string**, so it begins with a quotation mark. A check for `{` or `[` once turned all of those pages into blank ones.
//
//  ## Empty, or not readable?
//  `decodedText(from:)` returns `nil` for data it can't read and an empty string for a page without text. Whoever writes something down on the strength of a decode has to tell the two apart; `attributedString(from:)`, which doesn't, is for text that has nothing else to fall back on. A page has its plain-text mirror, and `text(from:orPlainText:)` takes that where the data gives nothing.
//
//  ## Text Scaling
//  The systems tag RTF with a text scaling mode, 0 for the Mac and 1 for iOS, and by default each converts the sizes of the other's files when it reads them. The Mac's 13 pt came out at 16.9 pt on iOS, and 13 pt from iOS at 10 pt on the Mac. Stored sizes are in one unit everywhere here, so nothing may be converted: files are read *and* written as standard scaling. Pages that an earlier preview build saved again on the other system carry a converted size; `undoingTextScaling(in:)` puts those right when they are read. It knows them by the exact size, 16.883 or 10.01 pt: a page pasted together from 10 or 17 pt text is one the user made.
//
//  ## Font Normalization
//  Fonts are normalized at the storage boundary so content is portable:
//  - **Storage/export font**: Helvetica Neue at 13 pt (resolvable by every word processor; the app's historical export font).
//  - **Display font**: the platform body font, applied when text is loaded into the editor. Bold/italic traits survive both directions; all other attributes — including attachments — pass through untouched.
//
//  ## Headings
//  Markdown-based OCR engines and chapter titles produce headings. They are expressed purely as font traits/sizes on the storage font (`PageTextStyle.headingFont(level:)`) so they survive RTF, every word processor, and the normalization passes (which preserve relative size via `PageTextStyle.relativeScale`). Stored text has nothing else to tell one by. Only a file that leaves the app has them as real headings: `ExportedHeadings` in RichTextSupport.swift.
//

import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Platform Typealiases

#if os(macOS)
typealias PlatformFont = NSFont
typealias PlatformColor = NSColor
#else
typealias PlatformFont = UIFont
typealias PlatformColor = UIColor
#endif

// MARK: - Text Style Configuration

/// Font configuration for page text at each boundary of the pipeline.
/// `nonisolated`: fonts are created wherever text is encoded — on the main actor, inside `@concurrent` export work, and on `ProjectStore`.
nonisolated enum PageTextStyle {
    /// Font family stored in RTF and used for export. Chosen for word processor
    /// compatibility (system fonts encode as private names like ".SFNS" that other
    /// apps cannot resolve).
    static let storageFontName = "Helvetica Neue"
    static let storageFontSize: CGFloat = 13

    /// The canonical font written to persisted RTF and exported documents.
    static var storageFont: PlatformFont {
        PlatformFont(name: storageFontName, size: storageFontSize)
            ?? .systemFont(ofSize: storageFontSize)
    }

    /// The font used for on-screen editing — platform body metrics so the editor
    /// feels native on each device.
    static var displayFont: PlatformFont {
        #if os(macOS)
        return .systemFont(ofSize: NSFont.systemFontSize)
        #else
        return .preferredFont(forTextStyle: .body)
        #endif
    }

    /// The color text is shown in, light or dark with the system.
    static var displayColor: PlatformColor {
        #if os(macOS)
        .labelColor
        #else
        .label
        #endif
    }

    /// How text typed into an empty page is set.
    ///
    /// iOS: without the bold trait, as text that is loaded has it (`normalizedFont`). With Bold Text on in Settings the body font may count as bold, and what is bold on screen is stored as bold.
    static var displayAttributes: [NSAttributedString.Key: Any] {
        #if os(macOS)
        [.font: displayFont, .foregroundColor: displayColor]
        #else
        [.font: displayFont.applyingTraits(bold: false, italic: false), .foregroundColor: displayColor]
        #endif
    }

    /// Size multipliers for heading levels relative to the body size (1 = largest). Level 0 / unknown = body.
    /// Kept modest: these are scanned documents, not a design tool, and the storage font is 13 pt.
    static func relativeScale(forHeadingLevel level: Int) -> CGFloat {
        switch level {
        case 1: 1.6
        case 2: 1.35
        case 3: 1.15
        case 4...6: 1.0
        default: 1.0
        }
    }

    /// A heading font on `base`: bold, scaled by `relativeScale(forHeadingLevel:)`.
    static func headingFont(level: Int, base: PlatformFont) -> PlatformFont {
        let scaled = base.withSize(base.pointSize * relativeScale(forHeadingLevel: level))
        return scaled.applyingTraits(bold: true, italic: scaled.isItalic)
    }

    /// Font for a run that was `existing` in a different base: keeps bold/italic and the run's *relative* size (so headings stay headings when switching between the display and storage fonts).
    static func normalizedFont(from existing: PlatformFont?, baseSizeOfExisting: CGFloat, to baseFont: PlatformFont) -> PlatformFont {
        guard let existing else { return baseFont }
        let scale = baseSizeOfExisting > 0 ? existing.pointSize / baseSizeOfExisting : 1
        // Snap near-1 scales to exactly the base size so ordinary body text never drifts by rounding.
        let size = abs(scale - 1) < 0.05 ? baseFont.pointSize : baseFont.pointSize * scale
        return baseFont.withSize(size).applyingTraits(bold: existing.isBold, italic: existing.isItalic)
    }
}

// MARK: - Font Trait Helpers

nonisolated extension PlatformFont {
    var isBold: Bool {
        #if os(macOS)
        fontDescriptor.symbolicTraits.contains(.bold)
        #else
        fontDescriptor.symbolicTraits.contains(.traitBold)
        #endif
    }

    var isItalic: Bool {
        #if os(macOS)
        fontDescriptor.symbolicTraits.contains(.italic)
        #else
        fontDescriptor.symbolicTraits.contains(.traitItalic)
        #endif
    }

    /// Returns a copy of this font with the given traits applied or removed.
    /// Falls back to the original font if the family has no matching face.
    func applyingTraits(bold: Bool, italic: Bool) -> PlatformFont {
        #if os(macOS)
        var traits = fontDescriptor.symbolicTraits
        if bold { traits.insert(.bold) } else { traits.remove(.bold) }
        if italic { traits.insert(.italic) } else { traits.remove(.italic) }
        let descriptor = fontDescriptor.withSymbolicTraits(traits)
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
        #else
        var traits = fontDescriptor.symbolicTraits
        if bold { traits.insert(.traitBold) } else { traits.remove(.traitBold) }
        if italic { traits.insert(.traitItalic) } else { traits.remove(.traitItalic) }
        guard let descriptor = fontDescriptor.withSymbolicTraits(traits) else { return self }
        return UIFont(descriptor: descriptor, size: pointSize)
        #endif
    }

    #if os(macOS)
    /// UIKit has `withSize(_:)`; AppKit spells it differently. One name for the normalization code.
    func withSize(_ size: CGFloat) -> NSFont {
        NSFont(descriptor: fontDescriptor, size: size) ?? NSFont.systemFont(ofSize: size)
    }
    #endif
}

// MARK: - Archiver

/// `nonisolated`: encoding and decoding run on whichever actor holds the text — the editor on the main actor, `TextExporter.buildResult` on the cooperative pool, `ProjectStore` on its model actor.
nonisolated enum RichTextArchiver {

    // MARK: Encoding

    /// Encodes page text for persistence, choosing RTF for text-only content and flattened RTFD when the string carries attachments. This is what `Page.attributedText`'s setter calls.
    static func richTextData(from attributedString: NSAttributedString) -> Data? {
        containsAttachments(attributedString) ? rtfdData(from: attributedString) : rtfData(from: attributedString)
    }

    /// Encodes an attributed string as RTF data. Attachments are dropped by RTF — callers with attachments use `richTextData(from:)` / `rtfdData(from:)`. Returns nil only if the framework conversion fails (should not happen for text-only content).
    static func rtfData(from attributedString: NSAttributedString) -> Data? {
        try? attributedString.data(
            from: NSRange(location: 0, length: attributedString.length),
            documentAttributes: documentAttributes(for: .rtf)
        )
    }

    /// Encodes an attributed string (with attachments) as a *flattened* RTFD package — one `Data` blob, readable back with `decodeRTFD` on both platforms.
    static func rtfdData(from attributedString: NSAttributedString) -> Data? {
        try? attributedString.data(
            from: NSRange(location: 0, length: attributedString.length),
            documentAttributes: documentAttributes(for: .rtfd)
        )
    }

    /// See "Text Scaling" at the top of the file.
    private static func documentAttributes(for type: NSAttributedString.DocumentType) -> [NSAttributedString.DocumentAttributeKey: Any] {
        [
            .documentType: type,
            .textScaling: NSTextScalingType.standard.rawValue,
            .sourceTextScaling: NSTextScalingType.standard.rawValue
        ]
    }

    /// Whether any run carries an `NSTextAttachment`.
    static func containsAttachments(_ attributedString: NSAttributedString) -> Bool {
        guard attributedString.length > 0 else { return false }
        var found = false
        attributedString.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributedString.length), options: .longestEffectiveRangeNotRequired) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    // MARK: Decoding (format-sniffing)

    /// Decodes persisted text for showing it. Returns an empty string for nil or undecodable data; see `decodedText(from:)` for telling them apart.
    static func attributedString(from data: Data?) -> NSAttributedString {
        decodedText(from: data) ?? NSAttributedString()
    }

    /// A page's text: the stored data, or the plain-text mirror when there is no data or none that can be read. Then the mirror is the copy that is left, and everything that shows, exports or adds to a page has to start from it. (A page without text has data that decodes to an empty string.)
    static func text(from data: Data?, orPlainText mirror: String) -> NSAttributedString {
        if let data, !data.isEmpty, let decoded = decodedText(from: data) { return decoded }
        return NSAttributedString(string: mirror, attributes: [.font: PageTextStyle.storageFont])
    }

    /// Decodes persisted page text, accepting the current RTF/RTFD formats and the legacy JSON-encoded `AttributedString` format.
    /// - Returns: an empty string when there is no data, `nil` when there is data that can't be decoded. In that case the page's text isn't empty but unknown, and nothing may be stored as if it were.
    static func decodedText(from data: Data?) -> NSAttributedString? {
        guard let data, !data.isEmpty else { return NSAttributedString() }

        if isRTF(data), let decoded = decodeRTF(data) {
            return decoded
        }
        if isRTFD(data), let decoded = decodeRTFD(data) {
            return decoded
        }
        if let legacy = decodeLegacyJSON(data) {
            return legacy
        }
        // Last resort: an RTFD whose serialized header we didn't recognize.
        if let decoded = decodeRTFD(data) {
            return decoded
        }
        print("⚠️ RichTextArchiver: unrecognized rich text data format (\(data.count) bytes)")
        return nil
    }

    /// RTF documents always begin with the ASCII bytes `{\rtf`.
    static func isRTF(_ data: Data) -> Bool {
        hasPrefix(data, [0x7B, 0x5C, 0x72, 0x74, 0x66]) // "{\rtf"
    }

    /// A flattened RTFD package (`FileWrapper.serializedRepresentation`) begins with the ASCII bytes `rtfd`.
    /// REVIEW: verify the magic against a real `data(from:documentAttributes: [.documentType: .rtfd])` payload on device; `attributedString(from:)` falls back to trying the RTFD decoder anyway, so a wrong magic only costs a failed RTF/JSON attempt first.
    static func isRTFD(_ data: Data) -> Bool {
        hasPrefix(data, [0x72, 0x74, 0x66, 0x64]) // "rtfd"
    }

    private static func hasPrefix(_ data: Data, _ magic: [UInt8]) -> Bool {
        guard data.count >= magic.count else { return false }
        return data.prefix(magic.count).elementsEqual(magic)
    }

    /// Decodes RTF data. Safe off the main thread (RTF import does not use WebKit).
    static func decodeRTF(_ data: Data) -> NSAttributedString? {
        try? undoingTextScaling(in: NSAttributedString(data: data, options: readingOptions(for: .rtf), documentAttributes: nil))
    }

    /// Decodes a flattened RTFD package. Attachments come back as plain `NSTextAttachment`s carrying their `fileWrapper` (filename + contents), which is what `InlineAttachments.kind(of:)` tells the app's own by.
    static func decodeRTFD(_ data: Data) -> NSAttributedString? {
        try? undoingTextScaling(in: NSAttributedString(data: data, options: readingOptions(for: .rtfd), documentAttributes: nil))
    }

    /// See "Text Scaling" at the top of the file. Without both options, iOS converts even a file that is marked as standard.
    private static func readingOptions(for type: NSAttributedString.DocumentType) -> [NSAttributedString.DocumentReadingOptionKey: Any] {
        [
            .documentType: type,
            .sourceTextScaling: NSTextScalingType.standard.rawValue,
            .targetTextScaling: NSTextScalingType.standard.rawValue
        ]
    }

    /// The two factors by which a preview build could have changed a page's sizes: a Mac page saved again on iOS, and the other way round.
    private static let convertedScales: [CGFloat] = [1 / 0.77, 0.77]

    /// How far, in points, a page's body text may be from exactly the converted size. RTF keeps thousandths of a point. ⚠️ No wider: 10 pt is only a hundredth away from 10.01, and text pasted at 10 pt would be made 13 pt for good.
    private static let convertedSizeTolerance: CGFloat = 0.005

    /// Brings a page whose sizes were converted from one system's text scaling to the other's (see the top of the file) back to the storage size. Told by the size most of the page's text has: a single run can be a level 2 heading, which is 1.35 times the body size and too close to 1.3 to judge by itself.
    private static func undoingTextScaling(in text: NSAttributedString) -> NSAttributedString {
        let fullRange = NSRange(location: 0, length: text.length)
        var lengths: [CGFloat: Int] = [:]
        text.enumerateAttribute(.font, in: fullRange) { value, range, _ in
            if let font = value as? PlatformFont { lengths[font.pointSize, default: 0] += range.length }
        }
        guard let bodySize = lengths.max(by: { $0.value < $1.value })?.key,
              let scale = convertedScales.first(where: { abs(bodySize - PageTextStyle.storageFontSize * $0) < convertedSizeTolerance }) else { return text }

        let result = NSMutableAttributedString(attributedString: text)
        text.enumerateAttribute(.font, in: fullRange) { value, range, _ in
            guard let font = value as? PlatformFont else { return }
            // To a tenth of a point, which is finer than any size the app sets, so that body text is exactly 13 again.
            result.addAttribute(.font, value: font.withSize((font.pointSize / scale * 10).rounded() / 10), range: range)
        }
        return result
    }

    /// A page's words from persisted data, as `Page.plainText` mirrors them: tables as text, no attachment placeholders. `nil` when the data can't be decoded.
    static func plainText(from data: Data?) -> String? {
        decodedText(from: data).map(InlineAttachments.searchablePlainText)
    }

    // MARK: Legacy JSON Decoding (pre-2.0 format)

    /// Decodes the pre-2.0 JSON-encoded SwiftUI `AttributedString` format and converts
    /// it to an `NSAttributedString` on the canonical storage font. Bold/italic come
    /// from `inlinePresentationIntent` (Markdown-style) or the SwiftUI `Font` attribute
    /// (set by the old formatting toolbar); underline/strikethrough map directly.
    static func decodeLegacyJSON(_ data: Data) -> NSAttributedString? {
        (try? JSONDecoder().decode(AttributedString.self, from: data)).map(storageText)
    }

    /// The text of a 1.x page as it is stored now. Also what the text of a 1.5 library is recovered with (`TextExportCacheService.recoverText(of:)`).
    static func storageText(from legacy: AttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseFont = PageTextStyle.storageFont

        for run in legacy.runs {
            let text = String(legacy[run.range].characters)
            var bold = false
            var italic = false

            if let intent = run.inlinePresentationIntent {
                if intent.contains(.stronglyEmphasized) { bold = true }
                if intent.contains(.emphasized) { italic = true }
            }

            if !bold, !italic, let font = run.font {
                let resolved = font.resolve(in: EnvironmentValues().fontResolutionContext)
                bold = resolved.isBold
                italic = resolved.isItalic
            }

            var attributes: [NSAttributedString.Key: Any] = [
                .font: baseFont.applyingTraits(bold: bold, italic: italic)
            ]
            if run.underlineStyle != nil {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if run.strikethroughStyle != nil {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }

            result.append(NSAttributedString(string: text, attributes: attributes))
        }

        return result
    }

    // MARK: Font Normalization

    /// Returns a copy with every run's font replaced by `baseFont` carrying that run's
    /// bold/italic traits and relative size (headings), and display-only colors stripped. All other attributes
    /// (underline, strikethrough, paragraph styles, attachments) pass through.
    /// - Parameter baseSizeOfExisting: the body size the incoming text was normalized to, so a 1.6× heading stays 1.6× in the new base.
    static func normalizing(_ attributedString: NSAttributedString, to baseFont: PlatformFont, baseSizeOfExisting: CGFloat) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: attributedString)
        let fullRange = NSRange(location: 0, length: result.length)

        result.removeAttribute(.foregroundColor, range: fullRange)
        result.removeAttribute(.backgroundColor, range: fullRange)

        // A text has a handful of fonts and thousands of runs, and making a font is slow: most of the time it took to set a whole book for the Digest.
        var known: [PlatformFont?: PlatformFont] = [:]
        result.enumerateAttribute(.font, in: fullRange) { value, range, _ in
            let existing = value as? PlatformFont
            let normalized = known[existing] ?? PageTextStyle.normalizedFont(
                from: existing,
                baseSizeOfExisting: baseSizeOfExisting,
                to: baseFont
            )
            known[existing] = normalized
            result.addAttribute(.font, value: normalized, range: range)
        }

        return result
    }

    /// Normalizes editor content for persistence (canonical storage font).
    /// - Parameter displayBaseSize: the body size the text was normalized to **when it was put on screen**. On iOS the display font follows Dynamic Type, so "the display font's size right now" is not necessarily that: text shown at 17 pt and saved after the user raised the text size to 23 pt was taken for 0.74× body text and stored at 9.6 pt instead of 13. The editor passes the size it actually used; the default is for text that was just normalized.
    static func normalizedForStorage(_ attributedString: NSAttributedString, displayBaseSize: CGFloat = PageTextStyle.displayFont.pointSize) -> NSAttributedString {
        normalizing(attributedString, to: PageTextStyle.storageFont, baseSizeOfExisting: displayBaseSize)
    }

    /// Normalizes persisted content for on-screen editing (platform body font + label color).
    static func normalizedForDisplay(_ attributedString: NSAttributedString) -> NSAttributedString {
        applyingDisplayColor(normalizing(attributedString, to: PageTextStyle.displayFont, baseSizeOfExisting: PageTextStyle.storageFontSize))
    }

    /// Stamps the dynamic label color onto every run. Text views render runs without a
    /// `.foregroundColor` attribute in default black regardless of appearance, so display
    /// paths must set it explicitly; the dynamic system color then adapts to light/dark
    /// at draw time. `normalizedForStorage` strips it again, so it never persists.
    static func applyingDisplayColor(_ attributedString: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: attributedString)
        result.addAttribute(.foregroundColor, value: PageTextStyle.displayColor, range: NSRange(location: 0, length: result.length))
        return result
    }
}

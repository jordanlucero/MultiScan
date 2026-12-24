//
//  PastedText.swift
//  MultiScan
//
//  Rich text from the clipboard or a drop, made into page text before it goes into the editor. The same on both systems; the text views call it (`PageTextView.swift`) through `PageTextController.preparedForPasting(_:)`, which adds what only the page knows: whose illustrations the text refers to.
//
//  - **Pictures and files are taken out.** They aren't a supported attachment, and nothing after this drops one: its full bytes would be stored in the page's text and again in the project's export cache. A folder or package is worse (see `InlineAttachments.kind(of:)`). The same goes for Genmoji and stickers, which the stored formats lose. MultiScan's own references stay, so an illustration can be moved by cut and paste.
//  - **Tables become the app's** (macOS). A native one in the text view costs every illustration on the page (`TextTableRendering`).
//  - **It gets the editor's font and color.** Sizes are stored relative to the body text, and what is pasted has a body size of its own: 13 pt text copied with the page header's button, pasted into a 17 pt editor on an iPhone, was stored at 9.9 pt for good. What was copied in this app says what its body size is (below). Of other text it has to be found out (`bodySize(of:)`), and larger text stays larger by as much. Text without a color would be black on black in Dark Mode.
//
//  ## The app's own form
//  Page text goes on the clipboard in a form only this app reads, too, beside those for other apps (`PageTextView.writeSelection`, `clipboardItem(for:)`), and a paste takes that one. It keeps what the others can't: tables as they are, with the line breaks in their cells, and the sizes. Without it, a heading that was moved together with a shorter line under it counted as the body text, and both came out smaller for good.
//

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

nonisolated enum PastedText {
    /// What the app's own form is called on the clipboard: RTFD with the app's references, on the storage font and at its size.
    static let referencesType = "co.jservices.multiscan.page-text"

    /// Marks text that was read from that form, until `prepared(_:)` has made page text of it. An attribute, because on iOS UIKit hands the text on in between.
    private static let isPageText = NSAttributedString.Key("co.jservices.multiscan.is-page-text")

    /// `text` in the app's own form.
    /// - Parameter bodySize: the size of the body text in the view it is from, `nil` when that isn't known.
    static func references(from text: NSAttributedString, bodySize: CGFloat?) -> Data? {
        RichTextArchiver.rtfdData(from: RichTextArchiver.normalizedForStorage(text, displayBaseSize: bodySize ?? self.bodySize(of: text)))
    }

    /// The text in `data`, which is in the app's own form, for `prepared(_:)`.
    static func text(fromReferences data: Data) -> NSAttributedString? {
        guard let text = RichTextArchiver.decodeRTFD(data) else { return nil }
        let marked = NSMutableAttributedString(attributedString: text)
        marked.addAttribute(isPageText, value: true, range: NSRange(location: 0, length: marked.length))
        return marked
    }

    static func prepared(_ pasted: NSAttributedString) -> NSAttributedString {
        #if os(macOS)
        let result = NSMutableAttributedString(attributedString: TextTableRendering.collapsingTables(in: pasted))
        #else
        let result = NSMutableAttributedString(attributedString: pasted)
        #endif

        var foreign: [NSRange] = []
        InlineAttachments.enumerateAttachments(in: result) { attachment, range in
            switch InlineAttachments.kind(of: attachment) {
            case .capture, .table: break
            case .image, .unknown: foreign.append(range)
            }
        }
        result.enumerateAttribute(.adaptiveImageGlyph, in: NSRange(location: 0, length: result.length)) { value, range, _ in
            if value != nil, !foreign.contains(range) { foreign.append(range) }
        }
        for range in foreign.sorted(by: { $0.location > $1.location }) {
            result.deleteCharacters(in: range)
        }

        let bodySize = bodySize(of: result)
        result.removeAttribute(isPageText, range: NSRange(location: 0, length: result.length))
        return RichTextArchiver.applyingDisplayColor(
            RichTextArchiver.normalizing(result, to: PageTextStyle.displayFont, baseSizeOfExisting: bodySize)
        )
    }

    /// The size that counts as body text in `text`: the one most of it has. With these exceptions, because a heading can be longer than what was copied along with it:
    /// - The app's own form has the storage size.
    /// - Text set the way this app sets a page (one size, and larger bold text at the sizes its headings have) has the size those headings belong to. That is so for headings without any body text, too.
    /// - In other text, when all that has the most common size is bold, lines of smaller text under it are the body text: a headline and who wrote the article.
    static func bodySize(of text: NSAttributedString) -> CGFloat {
        let whole = NSRange(location: 0, length: text.length)
        let string = text.string as NSString
        var marked = NSRange(location: 0, length: 0)
        if text.length > 0, text.attribute(isPageText, at: 0, longestEffectiveRange: &marked, in: whole) != nil, marked == whole {
            return PageTextStyle.storageFontSize
        }

        var lengths: [CGFloat: Int] = [:]
        var sizesNotBold: Set<CGFloat> = []
        text.enumerateAttributes(in: whole) { attributes, range, _ in
            guard attributes[.attachment] == nil, let font = attributes[.font] as? PlatformFont else { return }
            lengths[font.pointSize, default: 0] += range.length
            if !font.isBold, !string.substring(with: range).allSatisfy(\.isWhitespace) { sizesNotBold.insert(font.pointSize) }
        }
        // Of two sizes with as much text, the smaller: the other is the heading.
        guard let mostCommon = lengths.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) })?.key else { return PageTextStyle.displayFont.pointSize }

        for body in [PageTextStyle.displayFont.pointSize, PageTextStyle.storageFontSize] + lengths.keys.sorted() {
            let isSetByThisApp = lengths.keys.allSatisfy { size in
                abs(size - body) < 0.02 || !sizesNotBold.contains(size) && (1...3).contains { abs(size - body * PageTextStyle.relativeScale(forHeadingLevel: $0)) < 0.02 }
            }
            if isSetByThisApp { return body }
        }

        guard !sizesNotBold.contains(mostCommon) else { return mostCommon }
        var smallerLines: [CGFloat: Int] = [:]
        // Lines, not any smaller text: the number of a footnote in the headline isn't the body text. Each size in a line counts for itself: a line can begin with a page marker, which is smaller yet.
        string.enumerateSubstrings(in: whole, options: .byParagraphs) { _, line, _, _ in
            var sizes: [CGFloat: Int] = [:]
            var isSmaller = true
            text.enumerateAttribute(.font, in: line) { value, range, _ in
                guard let font = value as? PlatformFont, !string.substring(with: range).allSatisfy(\.isWhitespace) else { return }
                if font.pointSize >= mostCommon { isSmaller = false }
                if !font.isBold { sizes[font.pointSize, default: 0] += range.length }
            }
            if isSmaller { smallerLines.merge(sizes, uniquingKeysWith: +) }
        }
        return smallerLines.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) })?.key ?? mostCommon
    }

    /// Whether `text` has headings, or anything else that isn't at `bodySize`.
    static func hasOtherSizes(_ text: NSAttributedString, than bodySize: CGFloat) -> Bool {
        var found = false
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            guard let font = value as? PlatformFont, abs(font.pointSize - bodySize) >= 0.02 else { return }
            found = true
            stop.pointee = true
        }
        return found
    }
}

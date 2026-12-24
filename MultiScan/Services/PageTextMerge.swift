//
//  PageTextMerge.swift
//  MultiScan
//
//  What to do when a page's text was changed in two places: in the editor, and behind it, by another window or another device whose changes arrived over iCloud.
//
//  The editor holds the whole page and saves the whole page. Without this, one keystroke in an editor that was opened earlier put the old text back over everything written since. `PageTextController` remembers what the page said when it last read or wrote it (`PageTextVersion`), and brings both sets of changes together here when the page says something else by the time it saves.
//
//  Each side's changes count as one stretch of the text, from the first difference to the last.
//  - Different stretches: the result has both changes.
//  - The same stretch: **both texts are kept**, the editor's paragraphs first and the other ones after them. That is more than anyone wants on the page, but it is in plain sight and easily deleted. Text that was dropped is gone, and nobody would know. (Asking was the alternative. The save this belongs to can be the last one before the app quits.)
//
//  Only words, illustrations and tables are compared. Where two versions differ in formatting alone, the editor's stays.
//

import Foundation

/// What a page's text said at some moment, to tell later what changed since. A copy: the editor changes tables in place.
nonisolated struct PageTextVersion {
    fileprivate let characters: [unichar]
    fileprivate let attachments: [Int: InlineAttachmentKind]

    init(_ text: NSAttributedString) {
        characters = Array(text.string.utf16)
        var attachments: [Int: InlineAttachmentKind] = [:]
        InlineAttachments.enumerateAttachments(in: text) { attachment, range in
            for index in range.location..<range.upperBound { attachments[index] = InlineAttachments.kind(of: attachment) }
        }
        self.attachments = attachments
    }

    /// Whether the two say the same at these places.
    fileprivate func matches(_ other: PageTextVersion, at index: Int, _ otherIndex: Int) -> Bool {
        characters[index] == other.characters[otherIndex] && attachments[index] == other.attachments[otherIndex]
    }

    /// The stretch of this text that `other` has something else for, and what it has there. `nil` when they say the same.
    fileprivate func change(to other: PageTextVersion) -> (from: Range<Int>, to: Range<Int>)? {
        let shorter = min(characters.count, other.characters.count)
        var start = 0
        while start < shorter, matches(other, at: start, start) { start += 1 }
        guard start < characters.count || start < other.characters.count else { return nil }
        var end = 0
        while end < shorter - start, matches(other, at: characters.count - 1 - end, other.characters.count - 1 - end) { end += 1 }
        // Not through the middle of a character that takes two units.
        if start > 0, UTF16.isLeadSurrogate(characters[start - 1]) { start -= 1 }
        if end > 0, UTF16.isTrailSurrogate(characters[characters.count - end]) { end -= 1 }
        return (start..<characters.count - end, start..<other.characters.count - end)
    }
}

nonisolated enum PageTextMerge {
    struct Result {
        let text: NSAttributedString
        /// What was put into the editor's text: this stretch of it was replaced with so many characters.
        let replaced: NSRange
        let replacementLength: Int

        /// Where a selection in the editor's text is now.
        func moved(_ selection: NSRange) -> NSRange {
            func moved(_ location: Int) -> Int {
                if location <= replaced.location { return location }
                if location >= replaced.upperBound { return location + replacementLength - replaced.length }
                return min(location, replaced.location + replacementLength)
            }
            let start = moved(selection.location), end = moved(selection.upperBound)
            return NSRange(location: start, length: end - start)
        }
    }

    /// - Parameters:
    ///   - base: what both started from.
    ///   - mine: the editor's text.
    ///   - theirs: what the page says now.
    static func merging(_ theirs: NSAttributedString, into mine: NSAttributedString, since base: PageTextVersion) -> Result {
        let mineNow = PageTextVersion(mine), theirsNow = PageTextVersion(theirs)
        func result(putting piece: NSAttributedString, at range: NSRange) -> Result {
            let text = NSMutableAttributedString(attributedString: mine)
            text.replaceCharacters(in: range, with: piece)
            return Result(text: NSAttributedString(attributedString: text), replaced: range, replacementLength: piece.length)
        }
        let unchanged = result(putting: NSAttributedString(), at: NSRange(location: 0, length: 0))

        guard let theirChange = base.change(to: theirsNow), mineNow.change(to: theirsNow) != nil else { return unchanged }
        // The editor's change may be one that isn't looked at here (formatting alone).
        let myChange = base.change(to: mineNow) ?? (0..<0, 0..<0)
        let myGrowth = myChange.to.count - myChange.from.count
        let theirPiece = theirs.attributedSubstring(from: NSRange(theirChange.to))

        if myChange.from.isEmpty, myChange.to.isEmpty {
            return result(putting: theirPiece, at: NSRange(theirChange.from))
        }
        // Right next to each other counts as the same place: with a paragraph deleted there, what was just typed at its end here would be left standing alone.
        if theirChange.from.upperBound < myChange.from.lowerBound {
            return result(putting: theirPiece, at: NSRange(theirChange.from))
        }
        if theirChange.from.lowerBound > myChange.from.upperBound {
            return result(putting: theirPiece, at: NSRange(location: theirChange.from.lowerBound + myGrowth, length: theirChange.from.count))
        }

        // The same stretch. Whole paragraphs, so that neither text begins in the middle of a sentence of the other.
        let baseText = String(decoding: base.characters, as: UTF16.self) as NSString
        let both = min(myChange.from.lowerBound, theirChange.from.lowerBound)..<max(myChange.from.upperBound, theirChange.from.upperBound)
        let paragraphs = baseText.paragraphRange(for: NSRange(both))
        let theirGrowth = theirChange.to.count - theirChange.from.count
        let piece = NSMutableAttributedString(attributedString: theirs.attributedSubstring(from: NSRange(location: paragraphs.location, length: paragraphs.length + theirGrowth)))
        // An illustration is on the page once.
        for id in InlineAttachments.captureIDs(in: piece) where InlineAttachments.range(ofCapture: id, in: mine) != nil {
            InlineAttachments.removeReference(to: id, from: piece)
        }
        guard !piece.string.allSatisfy(\.isWhitespace) else { return unchanged }

        let place = paragraphs.upperBound + myGrowth
        let attributes = piece.attributes(at: 0, effectiveRange: nil).filter { $0.key != .attachment }
        let lineBreak = NSAttributedString(string: "\n", attributes: attributes)
        if place > 0, !isLineBreak(mineNow.characters[place - 1]) { piece.insert(lineBreak, at: 0) }
        if place < mineNow.characters.count, let last = piece.string.utf16.last, !isLineBreak(last) { piece.append(lineBreak) }
        return result(putting: piece, at: NSRange(location: place, length: 0))
    }

    private static func isLineBreak(_ unit: unichar) -> Bool {
        Unicode.Scalar(unit).map(CharacterSet.newlines.contains) ?? false
    }
}

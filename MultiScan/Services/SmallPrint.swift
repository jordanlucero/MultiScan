//
//  SmallPrint.swift
//  MultiScan
//
//  Where the smaller type at the foot of a page begins, as a place in the page's text. Footnotes are set smaller than the text, and that says something the words can't: that the lines above the first marker are the *rest of a note from the page before* (`FootnoteFinder`). In a book with long notes that is one page in four.
//
//  Taken from Vision's stored layout, which has a box for every line whatever engine wrote the text. The height of those boxes is no use — it goes with the letters a line happens to have, and with the page's slant. **How wide a character is on average** is steady to within a few percent for lines of twenty letters or more, and so is the extra space above the first line of the notes.
//
//  The line is then looked up in the page's text by its letters, allowing for a different reading of it: the text may be a model's, or corrected by hand.
//
//  Reading a layout costs an external read and a decode, which is why this is asked for a page at a time (the Debug sheet) and is not part of the analysis of a whole project. Should something need it for every page, gather it off the main actor (`ProjectStore`) and hand it to `DocumentStructure.analyze(_:smallPrint:)`.
//

import Foundation

nonisolated enum SmallPrint {
    /// The UTF-16 offset in `text` where the small print at the foot of the page starts; `nil` when there is none, or it can't be told: a page in columns, a page with little on it, a text that doesn't have those words.
    static func start(in layout: VisionDocumentLayout, text: String) -> Int? {
        guard let line = firstLine(of: layout) else { return nil }
        return offset(of: line, in: text)
    }

    /// The first line of the small print, top to bottom.
    static func firstLine(of layout: VisionDocumentLayout) -> String? {
        struct Row { var text: String; var top: Double; var left: Double; var right: Double; var width: Double }
        // Lines long enough for their letters to average out.
        let rows = layout.allLines.filter { $0.text.count >= 20 }.map { line in
            Row(text: line.text, top: line.box.minY, left: line.box.minX, right: line.box.maxX, width: line.box.width * Double(layout.imageWidth) / Double(line.text.count))
        }.sorted { $0.top < $1.top }
        guard rows.count >= 8 else { return nil }
        // Columns: lines side by side.
        let sideBySide = zip(rows, rows.dropFirst()).count { $1.left > $0.right || $0.left > $1.right }
        guard sideBySide * 5 < rows.count else { return nil }

        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        let body = median(rows.prefix(max(5, rows.count / 2)).map(\.width))
        let pitch = median(zip(rows, rows.dropFirst()).map { $1.top - $0.top })

        // The split with small type below it and the text's type above: every line speaks for a place or against it, by which of the two sizes it is closer to.
        var best: (index: Int, score: Double)?
        for index in rows.indices where index >= 3 {
            let small = median(rows[index...].map(\.width))
            let gap = (rows[index].top - rows[index - 1].top) / max(pitch, 0.0001)
            // Clearly smaller. A book that sets its notes nearly as large as its text can't be told by this.
            guard small <= body * 0.87 else { continue }
            let middle = (body + small) / 2
            let below = rows[index...].reduce(0.0) { $0 + ($1.width < middle ? 1 : -1.5) }
            let above = rows[..<index].suffix(6).reduce(0.0) { $0 + ($1.width >= middle ? 1 : -1.5) }
            let score = below + above + (gap >= 1.35 ? 2.5 : 0)
            if below > 0, above > 0, best == nil || score > best!.score { best = (index, score) }
        }
        return best.map { rows[$0.index].text }
    }

    /// Where a line begins in a text that may read it a little differently: the place in the lower part of the page that comes closest to its first forty letters.
    static func offset(of line: String, in text: String) -> Int? {
        let page = ScannedPage(pageNumber: 0, text: text)
        var positions: [Int32] = []
        let whole = page.key(of: 0..<page.units.count, limit: .max, positions: &positions).bytes.map(UInt16.init)
        let printed = ScannedPage(pageNumber: 0, text: line)
        let pattern = printed.key(of: 0..<printed.units.count, limit: 40).bytes.map(UInt16.init)
        guard pattern.count >= 10, whole.count >= pattern.count else { return nil }
        let costs = LineGuideText.startCosts(of: pattern, inReversed: whole.reversed())
        guard let least = costs.min(), Int(least) <= pattern.count / 4, let index = costs.lastIndex(of: least), index < positions.count else { return nil }
        // Back to the beginning of the word, and over a marker in front of it, which isn't part of a key.
        var start = Int(positions[index])
        let table = CharacterTable.shared.entries
        while start > 0, table[Int(page.units[start - 1])] & CharacterTable.alphanumeric != 0 { start -= 1 }
        return start
    }
}

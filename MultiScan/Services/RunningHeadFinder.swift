//
//  RunningHeadFinder.swift
//  MultiScan
//
//  The texts that run along the top and the bottom of a project's pages — a book's title on the left, the chapter's on the right — part of `DocumentStructure`, which says what for.
//
//  ## How
//  1. The outermost few lines of every page, without their page numbers, are **candidates** (`collect`). Lines are compared by their key (`LineKey`), which leaves out what misreading changes.
//  2. Candidates that read alike on pages near each other form a **cluster** (`group`). Each is compared with the texts of the last dozen pages only, which keeps the work linear, and with the latest readings of a text, not the first: "EXODUS II" turns into "EXODUS XXXIV" step by step.
//  3. A cluster is a running head when **nothing but page furniture stands between it and the edge of the page** (`judge`). That is what tells it from a line that repeats for another reason: a speaker's name, a refrain, the heading of a table have text outside them. It also has to be on enough of the pages it covers — of one side of the book, if it keeps to one — and must not carry something new each time ("Lesson 4", "TOTAL 24.50"; `carriesData`).
//  4. A chapter's title is printed over the chapter and then runs along its pages. The first is the text's own title and stays out of it (`findOpenings`). "Chapter 1", "Chapter 2" are one text with several such openings.
//  5. Pages that lack the header their neighbors have are looked at again: it may have come out in several lines, stuck to the first paragraph, or at the other end of the page (`findParts`).
//  6. What stands beside the page number, in a stretch where something always does, is a header even if no other page has it: the catchwords of a dictionary, a line misread beyond recognition (`findPlaced`).
//
//  **Left and right** pages of a book have different headers and mirrored layouts. After Smart Separate they simply alternate, and nothing here needs to be told: texts are found on their own, and a gap of one page is normal. On a scan that still shows both pages, the second one's header is in the middle of the text; it is found beside the second page number (`Edge.inner`).
//

import Foundation

/// A piece of a page that is a running head or foot: which text, and where it stands.
nonisolated struct FoundHead: Sendable, Equatable {
    /// How it was recognized, from the plainest evidence to the least.
    enum Evidence: Sendable {
        /// The line is (nearly) the same as on other pages.
        case repeated
        /// Part of a repeated text — the header came out in several lines — or the whole of it stuck to the page's first paragraph.
        case part
        /// Not legible as any repeated text, or different on every page, but it stands beside the page number where the pages around it have theirs.
        case placed
    }
    /// Index into `Result.texts`; −1 for a head that is on this page alone.
    var text: Int
    var line: Int
    var range: Range<Int>
    var evidence: Evidence
}

/// A text that runs along the top or the bottom of several pages.
nonisolated struct FoundRunningText: Sendable, Equatable {
    /// The best reading. Numbers that change from page to page are left out: "CHAP. … OF THE ROMAN EMPIRE".
    var display: String
    /// The longest stretch that is the same on every page: "OF THE ROMAN EMPIRE". What a title can be made of.
    var core: String
    var key: LineKey
    /// How many of its last words are numbers ("CALIBER .30, M1", "CHAP. XXXVII"): they are not in `key`.
    var trailingNumbers = 0
    /// Page indices, ascending.
    var pages: [Int]
    /// Plainly a running head or foot, and not merely words that several pages have at the same end: beside the page numbers, or set like a header on page after page. What nobody is asked about may only act on these.
    var isCertain: Bool
    /// The pages where the same words are a title and not a running copy of it: the title page, or a chapter's opening page. Several where the text is numbered ("Chapter 1", "Chapter 2"). Not in `pages`.
    var openings: [Int]
    /// `openings`, and the pages before one that have the title too: a half-title, a heading over the list of characters. The header isn't looked for on them.
    var titlePages: [Int]
    var isAtTop: Bool
}

nonisolated struct RunningHeadFinder {
    static let edgeDepth = 5
    static let longestLine = PageNumberFinder.longestHeadLine
    /// Pages further apart than this don't vouch for each other. Left and right pages have different headers, chapters begin without one, and plates come in between.
    static let window = 12

    /// Which edge of a page a line belongs to. `inner`: the edges in the middle of an unseparated two-page scan, known by the page number printed there. `either`: on a page with nothing else but the page number (a plate) a line is at the top and at the bottom. It is the header or the footer, whichever the other pages have it as, and only `group` sees this value.
    enum Edge: UInt8 { case top, bottom, inner, either }

    struct Candidate {
        var page: Int
        var line: Int
        /// Lines between it and the edge.
        var rank: Int
        var edge: Edge
        var range: Range<Int>
        var key: LineKey
        /// The page number is on the same line, or on the line next to it — at the foot of the page only on the line above: the last line of the text always stands over the number there.
        var hasNumber: Bool
        var cluster = -1
    }

    struct Cluster {
        var edge: Edge
        var members: [Int] = []
        var lastPage = 0
        var readings = 1
        var isAccepted = false
        /// The members that are the title itself, not a copy of it — and those of them the running copies begin after.
        var titles: [Int] = []
        var openings: [Int] = []
    }

    /// One reading of a cluster's text, as the next pages are compared with it. Flat: this array is walked for every candidate.
    struct Reading {
        var signature: SIMD4<UInt64>
        var length: Int32
        var cluster: Int32
        /// The candidate whose key it is.
        var candidate: Int32
        var edge: Edge
    }

    struct Result: Sendable {
        /// Per page, ascending by position.
        var heads: [[FoundHead]]
        var texts: [FoundRunningText]
    }

    let pages: [ScannedPage]
    let numbers: PageNumberFinder.Result
    /// The numbers a line can be known by. A doubtful one may be a chapter's, and then the line under it is the chapter's title and no header. (Where nothing confirms any number, on a page or two, they are all there is to go by.)
    let sureNumbers: [[FoundPageNumber]]
    var candidates: [Candidate] = []
    var firstCandidate: [Int] = []
    var clusters: [Cluster] = []
    var distance = KeyDistance()

    static func find(in pages: [ScannedPage], numbers: PageNumberFinder.Result) -> Result {
        var finder = RunningHeadFinder(pages: pages, numbers: numbers)
        finder.collect()
        finder.group()
        finder.judge()
        finder.findOpenings()
        var result = finder.assemble()
        finder.findParts(into: &result)
        finder.findPlaced(into: &result)
        for index in result.heads.indices where result.heads[index].count > 1 {
            result.heads[index].sort { $0.range.lowerBound < $1.range.lowerBound }
        }
        return result
    }

    /// Letters on the page in the middle, when the pages are put in order of how much is on them.
    var typicalLetters = 0

    private init(pages: [ScannedPage], numbers: PageNumberFinder.Result) {
        self.pages = pages
        self.numbers = numbers
        let sure = numbers.numbers.map { $0.filter(\.isCertain) }
        sureNumbers = sure.contains { !$0.isEmpty } ? sure : numbers.numbers
        let amounts = pages.indices.map { letters(on: $0) }.filter { $0 > 0 }.sorted()
        typicalLetters = amounts.isEmpty ? 0 : amounts[amounts.count / 2]
    }

    /// How many edits two readings of one text may be apart.
    static func allowedEdits(_ length: Int) -> Int {
        switch length {
        case ..<4: 0
        case 4...6: 1
        case 7...11: 2
        case 12...22: length * 22 / 100
        default: 4 + (length - 22) / 8
        }
    }

    // MARK: Candidates

    /// What is left of a line when the page numbers on it are taken out.
    static func pieces(of line: ScannedLine, at index: Int, without numbers: [FoundPageNumber]) -> [Range<Int>] {
        var pieces = [line.range]
        for number in numbers where number.line == index {
            if number.isWholeLine { return [] }
            pieces = cutting(number.range, from: pieces)
        }
        return pieces
    }

    private static func cutting(_ range: Range<Int>, from pieces: [Range<Int>]) -> [Range<Int>] {
        pieces.flatMap { piece -> [Range<Int>] in
            guard piece.overlaps(range) else { return [piece] }
            return [piece.lowerBound..<max(piece.lowerBound, range.lowerBound), min(piece.upperBound, range.upperBound)..<piece.upperBound].filter { !$0.isEmpty }
        }
    }

    private mutating func collect() {
        let beginnings = sharedBeginnings()
        for (index, page) in pages.enumerated() {
            firstCandidate.append(candidates.count)
            let count = page.lines.count
            let found = numbers.numbers[index], sure = sureNumbers[index]
            func add(_ lineIndex: Int, edge: Edge, rank: Int) {
                let line = page.lines[lineIndex]
                guard line.length <= Self.longestLine, line.letters >= 3, !isPicture(line, on: page) else { return }
                for piece in Self.pieces(of: line, at: lineIndex, without: found) {
                    let key = page.key(of: piece)
                    guard key.count >= 3, !isSentence(piece, key: key, on: page) else { continue }
                    candidates.append(Candidate(page: index, line: lineIndex, rank: rank, edge: edge, range: page.trimmed(piece), key: key, hasNumber: sure.contains { $0.line == lineIndex || $0.line == lineIndex - 1 || (edge != .bottom && $0.line == lineIndex + 1) }))
                }
            }
            // A first line too long to be a header may begin with one.
            if let shared = beginnings[index] {
                let line = page.lines[shared.line]
                for piece in [page.trimmed(shared.range)] {
                    candidates.append(Candidate(page: index, line: shared.line, rank: 0, edge: .top, range: piece, key: page.key(of: piece), hasNumber: sure.contains { $0.line == shared.line && $0.range.lowerBound <= Int(line.start) + 2 }))
                }
            }
            let depth = Self.edgeDepth
            func rank(_ line: Int) -> Int { min(line, count - 1 - line) }
            let isAlone = count == 2 && found.contains { $0.isWholeLine }
            // Beside a page number that is not at an edge of its own: the second page of a scan of two.
            var inner: [Int: Int] = [:]
            for number in found where rank(number.line) >= 3 {
                for line in max(0, number.line - 3)...min(count - 1, number.line + 3) where rank(line) >= 3 {
                    inner[line] = min(inner[line] ?? .max, max(abs(line - number.line) - 1, 0))
                }
            }
            for line in 0..<count where rank(line) < depth || inner[line] != nil {
                if let rank = inner[line] { add(line, edge: .inner, rank: rank) } else { add(line, edge: isAlone ? .either : line <= count - 1 - line ? .top : .bottom, rank: rank(line)) }
            }
        }
        firstCandidate.append(candidates.count)
    }

    /// Where line breaks are gone — a header stuck to the first paragraph, on page after page — there is no line to compare. But the pages still *begin* alike: what two of them near each other have in common at the start, up to the end of a word, is the header.
    private func sharedBeginnings() -> [(line: Int, range: Range<Int>)?] {
        struct Beginning { var line: Int; var bytes: [UInt8]; var positions: [Int32] }
        let long: [Beginning?] = pages.indices.map { index in
            let page = pages[index]
            guard let line = page.lines.indices.prefix(2).first(where: { page.lines[$0].letters > 2 }), page.lines[line].length > Self.longestLine else { return nil }
            var positions: [Int32] = []
            let key = page.key(of: page.lines[line].range, limit: 90, positions: &positions)
            return Beginning(line: line, bytes: key.bytes, positions: positions)
        }
        var result: [(line: Int, range: Range<Int>)?] = Array(repeating: nil, count: pages.count)
        /// How far a page goes along with another, in whole words.
        func common(_ a: Beginning, _ b: Beginning, on page: Int) -> Int {
            var length = zip(a.bytes, b.bytes).prefix { $0 == $1 }.count
            let table = CharacterTable.shared.entries, units = pages[page].units
            while length > 0, length < a.positions.count, a.positions[length] == a.positions[length - 1] + 1 || table[Int(units[Int(a.positions[length - 1]) + 1])] & CharacterTable.alphanumeric != 0 { length -= 1 }
            return length
        }
        for index in pages.indices {
            guard let own = long[index] else { continue }
            // The shortest stretch any of them shares, not the longest: two texts may both go on with "The".
            var shared: Int?
            for other in max(0, index - 6)...min(pages.count - 1, index + 6) where other != index {
                guard let beginning = long[other] else { continue }
                let length = common(own, beginning, on: index)
                if length >= 8 { shared = min(shared ?? .max, length) }
            }
            guard var length = shared, length < own.positions.count else { continue }
            // And where the header is in capitals, no further than they go.
            let table = CharacterTable.shared.entries, units = pages[index].units
            let capitals = own.positions.prefix(length).prefix { table[Int(units[Int($0)])] & CharacterTable.lowercase == 0 }.count
            if capitals >= 8, capitals < length {
                length = capitals
                // Back over the capital the next word begins with.
                while length > 0, own.positions[length] == own.positions[length - 1] + 1 { length -= 1 }
                guard length >= 8 else { continue }
            }
            result[index] = (own.line, Int(own.positions[0])..<(Int(own.positions[length - 1]) + 1))
        }
        return result
    }

    /// What a model writes where the page has a picture (`OCREngineConfiguration.defaultPrompt`). On an illustrated book it stands at the top of page after page.
    private func isPicture(_ line: ScannedLine, on page: ScannedPage) -> Bool {
        line.length == Self.picture.count && page.units[line.range].elementsEqual(Self.picture)
    }

    private static let picture = Array("[Illustration]".utf16)

    /// Long, and with a full stop: no header. (A sentence takes fewer characters in a script without spaces.)
    private func isSentence(_ range: Range<Int>, key: LineKey, on page: ScannedPage) -> Bool {
        guard key.count > (key.bytes[0] >= 0x80 ? 12 : 45), let last = page.trimmed(range).last else { return false }
        return CharacterTable.shared.entries[Int(page.units[last])] & CharacterTable.sentenceEnd != 0
    }

    func candidateIndices(on page: Int) -> Range<Int> { firstCandidate[page]..<firstCandidate[page + 1] }

    // MARK: Grouping

    /// Puts candidates that read alike, on pages near each other, into clusters. Each is compared with the texts of the last pages, not with every line of the document — that is what keeps this linear.
    private mutating func group() {
        var recent: [Reading] = []
        for index in candidates.indices {
            let page = candidates[index].page, edge = candidates[index].edge
            let signature = candidates[index].key.signature, length = Int32(candidates[index].key.count)
            if index == firstCandidate[page] {
                recent.removeAll { reading in
                    let cluster = Int(reading.cluster)
                    return page - clusters[cluster].lastPage > (clusters[cluster].members.count >= 4 ? 2 * Self.window : Self.window)
                }
            }
            var best: (cluster: Int, edits: Int)?
            for reading in recent {
                // The inner edges of a spread have the headers of either side.
                guard reading.edge == edge || edge == .inner || reading.edge == .inner || edge == .either || reading.edge == .either else { continue }
                var limit = Self.allowedEdits(Int(min(reading.length, length)))
                if let best { limit = min(limit, best.edits - 1) }
                guard abs(reading.length - length) <= limit, LineKey.mayBeWithin(limit, reading.signature, signature) else { continue }
                guard let edits = distance.distance(candidates[Int(reading.candidate)].key.bytes, candidates[index].key.bytes, limit: limit) else { continue }
                best = (Int(reading.cluster), edits)
                if edits == 0 { break }
            }
            let reading = Reading(signature: signature, length: length, cluster: Int32(best?.cluster ?? clusters.count), candidate: Int32(index), edge: edge)
            if let best {
                candidates[index].cluster = best.cluster
                clusters[best.cluster].members.append(index)
                clusters[best.cluster].lastPage = page
                // The first line whose edge is plain tells where the others are.
                if clusters[best.cluster].edge == .either, edge == .top || edge == .bottom {
                    clusters[best.cluster].edge = edge
                    for position in recent.indices where recent[position].cluster == reading.cluster && recent[position].edge == .either { recent[position].edge = edge }
                }
                if best.edits > 0 {
                    // The first reading and the latest three: those are what the next page is most like.
                    if clusters[best.cluster].readings >= 4, let oldest = recent.indices.filter({ recent[$0].cluster == reading.cluster }).dropFirst().first {
                        recent.remove(at: oldest)
                    } else {
                        clusters[best.cluster].readings += 1
                    }
                    recent.append(reading)
                }
            } else {
                candidates[index].cluster = clusters.count
                clusters.append(Cluster(edge: edge, members: [index], lastPage: page))
                recent.append(reading)
            }
        }
        // A line that is alone wherever it is found is a header.
        for index in clusters.indices where clusters[index].edge == .either { clusters[index].edge = .top }
        for index in candidates.indices where candidates[index].edge == .either { candidates[index].edge = clusters[candidates[index].cluster].edge == .bottom ? .bottom : .top }
    }

    // MARK: Judging

    /// Which clusters are running heads. The rule that does the work: **nothing but page furniture stands between a running head and the edge of the page.** A line that is repeated further in — a speaker's name, a refrain, "Table 1" — has text outside it.
    private mutating func judge() {
        let repeated = clusters.indices.filter { clusters[$0].members.count >= 2 }
        var changed = true
        while changed {
            changed = false
            for index in repeated where !clusters[index].isAccepted {
                if isRunningHead(clusters[index]) {
                    clusters[index].isAccepted = true
                    changed = true
                }
            }
        }
    }

    /// Whether everything between a line and the edge is a page number, an accepted head, or a speck.
    func isOutermost(_ candidate: Candidate) -> Bool {
        let page = pages[candidate.page]
        let outside: Range<Int>
        switch candidate.edge {
        case .top, .either: outside = 0..<candidate.line
        case .bottom: outside = (candidate.line + 1)..<page.lines.count
        case .inner:
            // From the line to the page number in the middle of the scan.
            guard let number = numbers.numbers[candidate.page].map(\.line).min(by: { abs($0 - candidate.line) < abs($1 - candidate.line) }) else { return false }
            outside = min(number, candidate.line + 1)..<max(number, candidate.line)
        }
        return outside.allSatisfy { isFurniture(line: $0, on: candidate.page) }
    }

    private func isFurniture(line: Int, on page: Int) -> Bool {
        pages[page].lines[line].alphanumerics <= 2 || isNumberOrHead(line: line, on: page, numbers: numbers.numbers)
    }

    private func isNumberOrHead(line: Int, on page: Int, numbers: [[FoundPageNumber]]) -> Bool {
        if numbers[page].contains(where: { $0.line == line && $0.isWholeLine }) { return true }
        return candidateIndices(on: page).contains { candidates[$0].line == line && candidates[$0].cluster >= 0 && clusters[candidates[$0].cluster].isAccepted }
    }

    private func isRunningHead(_ cluster: Cluster) -> Bool {
        let members = cluster.members.map { candidates[$0] }
        var pageList: [Int] = []
        for member in members where pageList.last != member.page { pageList.append(member.page) }
        let count = pageList.count
        guard count >= 2 else { return false }
        let outermost = members.count { isOutermost($0) }
        guard outermost * 10 >= members.count * 6 else { return false }
        let withNumber = members.count { $0.hasNumber }
        // The pages it could have been on: every other one, when it has kept to one side of the book.
        let isOneSided = pageList.allSatisfy { ($0 - pageList[0]) % 2 == 0 }
        let span = (pageList.last! - pageList.first!) / (isOneSided ? 2 : 1) + 1
        if count >= 3, !carriesData(members) {
            // Chapter openings, plates, and headers that came out differently leave gaps; beside the page number, wider ones will do. At the foot fewer: notes end there, and some of them alike.
            let isDense = withNumber * 2 >= members.count ? count * 5 >= span : (cluster.edge == .bottom ? count * 2 >= span : count * 5 >= span * 2)
            // Regular enough beside the page number, it is a header even in a play, where its words are also a speaker's name.
            return isDense && (withNumber * 10 >= members.count * 6 || !isAlsoInside(cluster, pageList))
        }
        guard count == 2 else { return false }
        // Twice is little: beside a page number both times and with no other header there, or the first thing on two pages close together — and long enough not to be chance, short enough not to be a sentence.
        if carriesData(members) { return false }
        let shortest = members.map(\.key.count).min() ?? 0, longest = members.map(\.key.count).max() ?? 0
        guard longest <= 50, !members.contains(where: { hasAcceptedHead($0.page, $0.edge) }), !isPieceOfAcceptedHead(members[0]) else { return false }
        if withNumber == members.count { return shortest >= 4 }
        return cluster.edge == .top && shortest >= 6 && span <= 5 && outermost == members.count && members.allSatisfy { $0.rank <= 1 } && !isAlsoInside(cluster, pageList)
    }

    /// Whether the line is the same words with something new each time — "Lesson 4", "Invoice No. 1001", "TOTAL 24.50" — and so says something about its page. The chapters in a Bible's header ("EXODUS II") change as well, but only ever go up, and not by one on every page.
    private func carriesData(_ members: [Candidate]) -> Bool {
        let numbered = members.filter { !$0.key.numbers.isEmpty }
        guard members.count >= 2, numbered.count * 10 >= members.count * 8 else { return false }
        let values = numbered.map(\.key.numbers)
        guard Set(values).count * 10 >= numbered.count * 8 else { return false }
        if isCounter(members[0]) { return true }
        // At the foot of the page a changing number is a sum, a date, a count.
        if members[0].edge == .bottom { return true }
        // Beside the page number, a number that changes is a chapter or a section.
        if numbered.count(where: { $0.hasNumber }) * 2 >= numbered.count { return false }
        // In front, and one more on every page: items, a page each. (Behind the words it can be the chapter: "RUTH I", "RUTH II".)
        let leading = numbered.count { pages[$0.page].word(from: $0.range.lowerBound, limit: $0.range.upperBound)?.isNumber ?? false }
        let steps = zip(numbered, numbered.dropFirst()).count { Int($1.key.numbers[0] - $0.key.numbers[0]) == $1.page - $0.page }
        if leading * 10 >= numbered.count * 8, steps * 10 >= (numbered.count - 1) * 8 { return true }
        let last = values.map { $0[$0.count - 1] }
        // (A misread numeral goes down now and then; sums and dates do every other time.)
        return zip(last, last.dropFirst()).count { $0 > $1 } * 4 > last.count
    }

    /// Whether a line is made of a word that counts something and next to nothing else.
    private func isCounter(_ candidate: Candidate) -> Bool {
        let page = pages[candidate.page]
        let words = page.words(in: candidate.range, maximum: 6).filter { $0.digits == 0 && PageNumbering.value(ofRomanNumeral: page.string($0.core)) == nil }
        return !words.isEmpty && words.count <= 3 && words.contains { PageNumberFinder.isCounterWord($0, on: page) }
    }

    /// Whether it is a part of a header the pages around it have in one piece; `findParts` puts those together.
    private func isPieceOfAcceptedHead(_ candidate: Candidate) -> Bool {
        var distance = KeyDistance()
        for page in max(0, candidate.page - Self.window)...min(pages.count - 1, candidate.page + Self.window) {
            for other in candidateIndices(on: page).lazy.map({ candidates[$0] }) where other.cluster >= 0 && clusters[other.cluster].isAccepted && other.key.count > candidate.key.count {
                if Self.contains(candidate.key.bytes, in: other.key.bytes, distance: &distance) { return true }
            }
        }
        return false
    }

    private func hasAcceptedHead(_ page: Int, _ edge: Edge) -> Bool {
        candidateIndices(on: page).contains { candidates[$0].edge == edge && candidates[$0].cluster >= 0 && clusters[candidates[$0].cluster].isAccepted }
    }

    /// Whether the text is about as often found away from the edges of the same pages, where a running head never is: a speaker's name, a signature under every note, the heading of a table.
    private func isAlsoInside(_ cluster: Cluster, _ pageList: [Int]) -> Bool {
        let example = candidates[cluster.members[cluster.members.count / 2]]
        let letters = Int32(example.key.count)
        var found = 0, looked = 0
        for page in pageList.prefix(16) {
            looked += 1
            let edges = Set(cluster.members.lazy.map { candidates[$0] }.filter { $0.page == page }.map(\.line))
            for (index, line) in pages[page].lines.enumerated() where abs(line.letters - letters) <= 1 && line.length <= Self.longestLine && !edges.contains(index) {
                if pages[page].key(of: line.range).bytes == example.key.bytes { found += 1; break }
            }
        }
        return found * 3 >= looked
    }

    // MARK: Titles

    /// Finds, for each text, the page on which it is the title itself. A book prints a chapter's title at the head of the chapter and repeats it over the pages that follow; cleaning up the copies must leave the original where it is.
    ///
    /// Only the first page can be it, and it gives itself away by not looking like the others: no page number up there where they have one, a chapter's number above it, or next to nothing else on the page. In the middle of a book, where a new text takes over from the last one, the first page is taken for the title unless it has a page number beside it like the rest or its text goes on from the page before — books leave the header off a page that opens with the title.
    private mutating func findOpenings() {
        // "Chapter 2" first: where a chapter opens with that, its name doesn't open on the page after.
        let running = clusters.indices.filter { clusters[$0].isAccepted && clusters[$0].edge == .top }
        let labels = running.filter { index in clusters[index].members.prefix(3).contains { isChapterLabel(line: candidates[$0].line, on: candidates[$0].page) } }
        var opened: Set<Int> = []
        for index in labels + running.filter({ !labels.contains($0) }) {
            defer { opened.formUnion(clusters[index].openings.map { candidates[$0].page }) }
            let members = clusters[index].members.map { candidates[$0] }
            // The title may come more than once before it runs: in the table of contents, on a half-title, over the chapter. Everything up to the last of those is no running head.
            let front = members.prefix(4)
            // What stands over the text on every page is no chapter's number: a manual prints the paragraph's there.
            func hasLabel(_ candidate: Candidate) -> Bool {
                candidate.line > 0 && !candidate.hasNumber && !isNumberOrHead(line: candidate.line - 1, on: candidate.page, numbers: sureNumbers) && isChapterLabel(line: candidate.line - 1, on: candidate.page)
            }
            let isLabelTelling = members.count(where: hasLabel) <= max(2, members.count / 10)
            let lastTitle = front.indices.last { position in
                let candidate = members[position]
                if isTitlePage(candidate.page) { return true }
                // (An opening has pages after it that carry the text on.)
                if isLabelTelling, hasLabel(candidate), position + 1 < members.count { return true }
                let others = members[(position + 1)...].filter { $0.page != candidate.page }
                guard !others.isEmpty, !candidate.hasNumber, position == 0 else { return false }
                if others.count(where: { $0.hasNumber }) * 10 >= others.count * 7 { return true }
                // Numbers are at the foot, or nowhere: the look of the line doesn't tell.
                return others.count >= 2 && beginsAnew(after: candidate) && !opened.contains(candidate.page - 1) && clusters.contains { other in
                    other.isAccepted && other.edge == .top && other.members.count >= 2 && (1...2 * Self.window).contains(candidate.page - candidates[other.members.last!].page)
                }
            }
            if let lastTitle {
                clusters[index].titles = Array(clusters[index].members.prefix(lastTitle + 1))
                clusters[index].openings = [clusters[index].members[lastTitle]]
            }
            // "Chapter 1" and "Chapter 2" are one text with another number, and each has an opening of its own: the first page with the new number, if it doesn't look like those after it. Only where the line is no more than that: "EXODUS II" and "CALIBER .30, M1" open nothing.
            for position in members.indices.dropFirst(lastTitle.map { $0 + 1 } ?? 0) where !members[position].hasNumber && !members[position].key.numbers.isEmpty && (position == 0 || members[position].key.numbers != members[position - 1].key.numbers) {
                guard isChapterLabel(line: members[position].line, on: members[position].page) else { continue }
                let stretch = members[(position + 1)...].prefix { $0.key.numbers == members[position].key.numbers }
                let numbered = stretch.count { $0.hasNumber }
                guard !stretch.isEmpty, numbered * 10 >= stretch.count * 7 || (numbered == 0 && stretch.count >= 2 && beginsAnew(after: members[position])) else { continue }
                clusters[index].titles.append(clusters[index].members[position])
                clusters[index].openings.append(clusters[index].members[position])
            }
            // Nothing left that runs.
            if clusters[index].titles.count == clusters[index].members.count { clusters[index].isAccepted = false }
        }
    }

    /// A title page, a half-title, a plate with its caption: a few words where the other pages have many, and no page number.
    func isTitlePage(_ page: Int) -> Bool {
        sureNumbers[page].isEmpty && letters(on: page) < min(150, typicalLetters / 3)
    }

    private func letters(on page: Int) -> Int { pages[page].lines.reduce(0) { $0 + Int($1.letters) } }

    /// Whether the text under a line starts with a capital, as a chapter does — and as a page that continues a sentence doesn't.
    private func beginsAnew(after candidate: Candidate) -> Bool {
        let page = pages[candidate.page]
        guard page.lines.indices.contains(candidate.line + 1) else { return true }
        for position in page.lines[candidate.line + 1].range {
            let entry = CharacterTable.shared.entries[Int(page.units[position])]
            if entry & CharacterTable.alphanumeric != 0 { return entry & CharacterTable.lowercase == 0 }
        }
        return true
    }

    /// "CHAPTER III", "III", "Part Two": what stands over a chapter's title.
    func isChapterLabel(line index: Int, on page: Int) -> Bool {
        let line = pages[page].lines[index]
        guard line.length <= 40 else { return false }
        let words = pages[page].words(in: line.range, maximum: 5)
        guard let first = words.first, words.count <= 4 else { return false }
        let text = pages[page].string(first.core).lowercased()
        if words.count == 1 { return first.isNumber && first.digits <= 3 && !sureNumbers[page].contains { $0.line == index } || PageNumbering.value(ofRomanNumeral: text) != nil }
        return Self.chapterWords.contains(text)
    }

    static let chapterWords: Set<String> = [
        "chapter", "chap", "part", "book", "section", "lesson", "unit", "act", "scene", "canto", "appendix", "volume",
        "capítulo", "capitulo", "cap", "parte", "libro", "sección", "seccion", "lección", "leccion", "unidad", "acto", "escena", "tomo",
        "chapitre", "partie", "livre", "leçon", "acte", "scène", "kapitel", "teil", "buch", "abschnitt", "lektion", "akt", "szene",
        "capitolo", "lezione", "atto", "capítol", "hoofdstuk", "deel", "kapitola", "rozdział", "глава", "часть"
    ]

    // MARK: Results

    private mutating func assemble() -> Result {
        var result = Result(heads: Array(repeating: [], count: pages.count), texts: [])
        for index in clusters.indices where clusters[index].isAccepted {
            let cluster = clusters[index]
            let text = result.texts.count
            var pageList: [Int] = []
            for member in cluster.members where !cluster.titles.contains(member) {
                let candidate = candidates[member]
                if pageList.last != candidate.page { pageList.append(candidate.page) }
                result.heads[candidate.page].append(FoundHead(text: text, line: candidate.line, range: candidate.range, evidence: .repeated))
            }
            let (display, core, key) = bestReading(of: cluster)
            result.texts.append(FoundRunningText(display: display, core: core, key: key, trailingNumbers: trailingNumbers(of: cluster), pages: pageList, isCertain: isCertain(cluster, pages: pageList.count), openings: cluster.openings.map { candidates[$0].page },
                // One that has a page number beside it after all, or stands in the middle of a sentence, is a copy: the header of the pages before a plate that shows the title.
                titlePages: cluster.titles.filter { cluster.openings.contains($0) || !(candidates[$0].hasNumber || continuesSentence(candidates[$0].page)) }.map { candidates[$0].page }, isAtTop: cluster.edge != .bottom))
        }
        return result
    }

    private func trailingNumbers(of cluster: Cluster) -> Int {
        // As most of its readings have it.
        let counts = cluster.members.prefix(12).map { member in
            let candidate = candidates[member], page = pages[candidate.page]
            return page.words(in: candidate.range).reversed().prefix { page.key(of: $0.core).bytes.isEmpty }.count
        }.sorted()
        return counts[counts.count / 2]
    }

    private func isCertain(_ cluster: Cluster, pages count: Int) -> Bool {
        let members = cluster.members.map { candidates[$0] }
        if members.count(where: { $0.hasNumber }) * 2 >= members.count { return count >= 2 }
        let table = CharacterTable.shared.entries
        // Set like a header: in capitals, or with every word of any length capitalized, and no sentence. A script without capitals doesn't show it either way.
        let isCaseless = !members.contains { member in member.range.contains { table[Int(pages[member.page].units[$0])] & (CharacterTable.uppercase | CharacterTable.lowercase) != 0 } }
        let looksLikeHeader = members.count { member in
            let page = pages[member.page]
            let words = page.words(in: member.range, maximum: 20)
            let capitalized = words.count { word in word.letters == 0 || table[Int(page.units[word.coreStart])] & CharacterTable.uppercase != 0 || word.letters <= 3 }
            let capitals = member.range.count { table[Int(page.units[$0])] & CharacterTable.uppercase != 0 }
            let letters = member.range.count { table[Int(page.units[$0])] & CharacterTable.letter != 0 }
            let isCapitals = capitals * 10 >= letters * 7
            let last = page.units[member.range.upperBound - 1]
            // "Dear Mother,": something follows.
            if Self.leadsOn.contains(last) { return false }
            let endsSentence = table[Int(last)] & CharacterTable.sentenceEnd != 0
            return isCapitals || ((isCaseless || capitalized == words.count) && !endsSentence)
        }
        guard looksLikeHeader * 10 >= members.count * 7, count >= (cluster.edge == .bottom || isCaseless ? 5 : 3), members[0].key.count >= 5 else { return false }
        // In a stack of letters a name looks like that too. What it can't do is stand in the middle of a sentence: a text that runs on over the page breaks has been interrupted by it. Asked for where the line itself says little — at the foot, where names stand, and without capitals — and where no page has a number, as nothing shows then that this is a book.
        guard cluster.edge == .bottom || isCaseless || !sureNumbers.contains(where: { !$0.isEmpty }) else { return true }
        let breaks = Set(members.map { cluster.edge == .bottom ? $0.page : $0.page - 1 }).filter { $0 >= 0 && $0 + 1 < pages.count }
        let running = breaks.count { runsOn(after: $0) }
        // (More of them without capitals, where each says less.)
        return running >= 2 && running * (isCaseless ? 2 : 4) >= breaks.count
    }

    /// , : and their relatives.
    private static let leadsOn: Set<UInt16> = [0x2C, 0x3A, 0x060C, 0x3001, 0xFF0C, 0xFF1A]

    /// Whether a page's text goes on on the next page in the middle of a sentence: it doesn't end like one, and the next page begins with a small letter.
    ///
    /// Without capitals the next page doesn't say, and a missing full stop alone says little: a form ends in a sum, a slide in an item, a letter in a name. There the page itself has to look like text that was cut off: sentences that go on from line to line, and a last line as long as the longest. (Where every paragraph is one line, that is rare, and the header stays uncertain.)
    private func runsOn(after page: Int) -> Bool {
        guard pages.indices.contains(page), let last = outermostText(on: page, atEnd: true), let begins = beginning(of: page + 1) else { return false }
        let table = CharacterTable.shared.entries, scanned = pages[page]
        func isStopped(_ range: Range<Int>) -> Bool { table[Int(scanned.units[range.upperBound - 1])] & (CharacterTable.sentenceEnd | CharacterTable.closing) != 0 }
        guard !isStopped(last), begins & CharacterTable.letter != 0, begins & CharacterTable.uppercase == 0 else { return false }
        if begins & CharacterTable.lowercase != 0 { return true }
        let others = scanned.lines.filter { !$0.range.overlaps(last) && $0.letters > 2 }
        return others.count >= 3 && last.count * 4 >= (others.map(\.length).max() ?? 0) * 3
            && others.count { !isStopped($0.range) } * 2 >= others.count && hasSentences(scanned)
    }

    /// Whether a page's text begins in the middle of a sentence.
    private func continuesSentence(_ page: Int) -> Bool {
        (beginning(of: page) ?? 0) & CharacterTable.lowercase != 0 || runsOn(after: page - 1)
    }

    /// What the first letter or digit of a page's text is.
    private func beginning(of page: Int) -> UInt16? {
        guard pages.indices.contains(page), let first = outermostText(on: page, atEnd: false) else { return nil }
        return first.lazy.map { CharacterTable.shared.entries[Int(pages[page].units[$0])] }.first { $0 & CharacterTable.alphanumeric != 0 }
    }

    /// Whether a sentence ends anywhere on a page: a stop behind a word, with no letter or digit on its other side unless the script has no spaces. ("3.50" and "Ph.D" are none.)
    private func hasSentences(_ page: ScannedPage) -> Bool {
        let table = CharacterTable.shared.entries, units = page.units
        return units.indices.dropFirst(2).contains { position in
            table[Int(units[position])] & CharacterTable.sentenceEnd != 0
                && table[Int(units[position - 1])] & CharacterTable.letter != 0 && table[Int(units[position - 2])] & CharacterTable.letter != 0
                && (units[position] > 0x2FFF || position + 1 == units.count || table[Int(units[position + 1])] & CharacterTable.alphanumeric == 0)
        }
    }

    /// The first or the last piece of a page's text: a line, or what a header and a page number leave of it.
    private func outermostText(on page: Int, atEnd: Bool) -> Range<Int>? {
        let scanned = pages[page], table = CharacterTable.shared.entries
        let heads = candidateIndices(on: page).map { candidates[$0] }.filter { $0.cluster >= 0 && clusters[$0.cluster].isAccepted }
        func text(in line: Int) -> Range<Int>? {
            var pieces = Self.pieces(of: scanned.lines[line], at: line, without: numbers.numbers[page])
            for head in heads where head.line == line { pieces = Self.cutting(head.range, from: pieces) }
            pieces = pieces.map { scanned.trimmed($0) }.filter { piece in piece.count { table[Int(scanned.units[$0])] & CharacterTable.alphanumeric != 0 } > 2 }
            return atEnd ? pieces.last : pieces.first
        }
        return atEnd ? scanned.lines.indices.reversed().lazy.compactMap(text).first : scanned.lines.indices.lazy.compactMap(text).first
    }

    /// The reading that is closest to all the others: with a header misread differently on every page, that is the one with the fewest mistakes of its own.
    private mutating func bestReading(of cluster: Cluster) -> (display: String, core: String, key: LineKey) {
        var readings: [String: (count: Int, member: Int)] = [:]
        for member in cluster.members {
            readings[pages[candidates[member].page].string(candidates[member].range), default: (0, member)].count += 1
        }
        // The most frequent ones are enough to compare.
        let considered = readings.sorted { ($1.value.count, $0.key) < ($0.value.count, $1.key) }.prefix(16).map(\.value)
        var best: (member: Int, cost: Int)?
        for reading in considered {
            var cost = 0
            for other in considered {
                cost += other.count * (distance.distance(candidates[reading.member].key.bytes, candidates[other.member].key.bytes, limit: 60) ?? 60)
            }
            if best == nil || cost < best!.cost { best = (reading.member, cost) }
        }
        guard let best else { return ("", "", LineKey()) }
        let candidate = candidates[best.member], page = pages[candidate.page]
        let full = page.string(candidate.range)

        // Do its numbers change?
        let numbers = candidate.key.numbers
        guard !numbers.isEmpty else { return (full, full, candidate.key) }
        let same = cluster.members.count { candidates[$0].key.numbers == numbers }
        guard same * 10 < cluster.members.count * 8 else { return (full, full, candidate.key) }
        var stretches: [Range<Int>] = []
        var start = candidate.range.lowerBound
        for word in page.words(in: candidate.range) where word.isNumber || page.key(of: word.core).bytes.isEmpty {
            stretches.append(start..<word.start)
            start = word.end
        }
        stretches.append(start..<candidate.range.upperBound)
        let texts = stretches.map { page.string(page.trimmed($0)) }
        let isText: (String) -> Bool = { $0.contains(where: \.isLetter) }
        let core = texts.filter(isText).max { $0.count < $1.count } ?? full
        var display = ""
        for (index, text) in texts.enumerated() {
            if index > 0, !display.hasSuffix("…") { display += display.isEmpty ? "…" : " …" }
            if isText(text) { display += (display.isEmpty ? "" : " ") + text }
        }
        return (display, core, candidate.key)
    }

    // MARK: Parts

    /// The texts found on the pages around `page`, nearest first.
    private func nearbyTexts(_ page: Int, in result: Result) -> [Int] {
        var texts: [Int] = []
        for offset in 1...8 {
            for other in [page - offset, page + offset] where pages.indices.contains(other) {
                for head in result.heads[other] where head.text >= 0 && head.evidence == .repeated && !texts.contains(head.text) { texts.append(head.text) }
            }
        }
        return texts
    }

    /// A header the neighboring pages have, on a page where it came out differently: broken into several lines, or run into the first paragraph.
    private mutating func findParts(into result: inout Result) {
        for page in pages.indices {
            let lines = pages[page].lines
            guard !lines.isEmpty, !isTitlePage(page) else { continue }
            // Only where a page lacks a header at an edge its neighbors have one at.
            var hasTop = result.heads[page].contains { $0.text >= 0 && result.texts[$0.text].isAtTop }
            var hasFoot = result.heads[page].contains { $0.text >= 0 && !result.texts[$0.text].isAtTop }
            if hasTop && hasFoot { continue }
            let texts = nearbyTexts(page, in: result).filter { result.texts[$0].isAtTop ? !hasTop : !hasFoot }.filter { !result.texts[$0].titlePages.contains(page) }
            /// (On a page with next to nothing on it, the line may be a head already, of a text at the other edge.)
            func take(_ heads: [FoundHead]) -> Bool {
                guard !heads.isEmpty, !heads.contains(where: { head in result.heads[page].contains { $0.range.overlaps(head.range) } }) else { return false }
                result.heads[page] += heads
                return true
            }
            for text in texts {
                let key = result.texts[text].key
                let isAtTop = result.texts[text].isAtTop
                guard key.count >= 5, isAtTop ? !hasTop : !hasFoot else { continue }
                var isFound = isAtTop
                    ? take(brokenHead(key, text: text, on: page) ?? []) || take(attachedHead(key, text: text, on: page, in: result).map { [$0] } ?? [])
                    : take(attachedFoot(key, text: text, on: page, in: result).map { [$0] } ?? [])
                if !isFound, !hasTop, !hasFoot { isFound = take(strayHead(key, text: text, on: page).map { [$0] } ?? []) }
                guard isFound else { continue }
                if isAtTop { hasTop = true } else { hasFoot = true }
                if hasTop && hasFoot { break }
            }
        }
        for (page, heads) in result.heads.enumerated() {
            for head in heads where head.evidence == .part && head.text >= 0 {
                if let index = result.texts[head.text].pages.firstIndex(where: { $0 >= page }) {
                    if result.texts[head.text].pages[index] != page { result.texts[head.text].pages.insert(page, at: index) }
                } else {
                    result.texts[head.text].pages.append(page)
                }
            }
        }
    }

    /// The whole text at an edge where its neighbors don't have it: a page with a picture turned on its side is read in another order.
    private mutating func strayHead(_ key: LineKey, text: Int, on page: Int) -> FoundHead? {
        for candidate in candidateIndices(on: page).map({ candidates[$0] }) where candidate.rank <= 2 && isOutermost(candidate) {
            if distance.distance(candidate.key.bytes, key.bytes, limit: Self.allowedEdits(key.count) / 2) != nil {
                return FoundHead(text: text, line: candidate.line, range: candidate.range, evidence: .part)
            }
        }
        return nil
    }

    /// The key, put together from two or three of the page's first lines.
    private mutating func brokenHead(_ key: LineKey, text: Int, on page: Int) -> [FoundHead]? {
        var bytes: [UInt8] = []
        var parts: [FoundHead] = []
        for candidate in candidateIndices(on: page).map({ candidates[$0] }) where candidate.edge == .top {
            guard candidate.cluster < 0 || !clusters[candidate.cluster].isAccepted, candidate.key.count <= key.count + 2 else { continue }
            // In either order: lines side by side on the paper are sometimes read right to left.
            for joined in [bytes + candidate.key.bytes, candidate.key.bytes + bytes] {
                if let _ = distance.distance(joined, key.bytes, limit: Self.allowedEdits(key.count)), !parts.isEmpty {
                    return parts + [FoundHead(text: text, line: candidate.line, range: candidate.range, evidence: .part)]
                }
            }
            // It has to fit somewhere in the key to be a part of it.
            guard Self.contains(candidate.key.bytes, in: key.bytes, distance: &distance) else { continue }
            bytes += candidate.key.bytes
            parts.append(FoundHead(text: text, line: candidate.line, range: candidate.range, evidence: .part))
        }
        // One part alone counts when it is a good piece of the text and stands at the edge.
        if parts.count == 1, bytes.count * 10 >= key.count * 4, bytes.count >= 6, parts[0].line <= 2 { return parts }
        return parts.count >= 2 && bytes.count * 10 >= key.count * 7 ? parts : nil
    }

    private static func contains(_ part: [UInt8], in whole: [UInt8], distance: inout KeyDistance) -> Bool {
        guard part.count >= 3, part.count <= whole.count else { return false }
        let limit = allowedEdits(part.count)
        for start in 0...(whole.count - part.count) where distance.distance(part, Array(whole[start..<(start + part.count)]), limit: limit) != nil { return true }
        return false
    }

    /// The key at the beginning of a line that goes on: "THE WIND IN THE WILLOWS to be resting yourself…".
    private mutating func attachedHead(_ key: LineKey, text: Int, on page: Int, in result: Result) -> FoundHead? {
        let scanned = pages[page]
        // The first line that isn't the page number.
        guard let lineIndex = scanned.lines.indices.prefix(3).first(where: { index in !numbers.numbers[page].contains { $0.line == index && $0.isWholeLine } && scanned.lines[index].letters > 2 }) else { return nil }
        let line = scanned.lines[lineIndex]
        // A page number in front of it is not part of the text.
        let start = numbers.numbers[page].filter { $0.line == lineIndex && $0.range.lowerBound <= Int(line.start) + 2 }.map(\.range.upperBound).max() ?? Int(line.start)
        var positions: [Int32] = []
        let beginning = scanned.key(of: start..<Int(line.end), limit: key.count + 12, positions: &positions)
        guard beginning.count > key.count - 3, let match = distance.prefix(of: beginning.bytes, matching: key.bytes, limit: Self.allowedEdits(key.count) * 2 / 3), match.length > 0 else { return nil }
        var end = Int(positions[match.length - 1]) + 1
        // The numbers it ends with.
        for _ in 0..<result.texts[text].trailingNumbers {
            guard let word = scanned.word(from: end, limit: Int(line.end)), scanned.key(of: word.core).bytes.isEmpty else { break }
            end = word.end
        }
        // It ends where a word ends, …
        guard end >= Int(line.end) || CharacterTable.shared.entries[Int(scanned.units[end])] & CharacterTable.letter == 0 else { return nil }
        // … and is set like the header: capitals against the text's small letters.
        guard isSetApart(start..<end, letters: match.length, from: end < Int(line.end) ? scanned.units[end] : nil, on: scanned, pages: result.texts[text].pages.count) else { return nil }
        return FoundHead(text: text, line: lineIndex, range: scanned.trimmed(start..<end), evidence: .part)
    }

    /// Whether a header can be told from the text it is stuck to: by its capitals, or, in a script that has none, by the space between them — which says less, so more pages have to have the header.
    private func isSetApart(_ range: Range<Int>, letters: Int, from neighbor: UInt16?, on page: ScannedPage, pages count: Int) -> Bool {
        let table = CharacterTable.shared.entries
        let capitals = range.count { table[Int(page.units[$0])] & CharacterTable.uppercase != 0 }
        if capitals * 10 >= letters * 6 { return true }
        guard count >= 5, !range.contains(where: { table[Int(page.units[$0])] & (CharacterTable.uppercase | CharacterTable.lowercase) != 0 }) else { return false }
        return neighbor.map { table[Int($0)] & CharacterTable.space != 0 } ?? true
    }

    /// The same at the end of the page's last line.
    private mutating func attachedFoot(_ key: LineKey, text: Int, on page: Int, in result: Result) -> FoundHead? {
        let scanned = pages[page]
        guard let lineIndex = scanned.lines.indices.suffix(3).last(where: { index in !numbers.numbers[page].contains { $0.line == index && $0.isWholeLine } && scanned.lines[index].letters > 2 }) else { return nil }
        let line = scanned.lines[lineIndex]
        let end = numbers.numbers[page].filter { $0.line == lineIndex && $0.range.upperBound >= Int(line.end) - 2 }.map(\.range.lowerBound).min() ?? Int(line.end)
        var positions: [Int32] = []
        // The last stretch of the line, long enough to hold it.
        let whole = scanned.key(of: max(Int(line.start), end - key.count * 2 - 40)..<end, limit: 400, positions: &positions)
        guard whole.count > key.count - 3, let match = distance.prefix(of: Array(whole.bytes.reversed()), matching: Array(key.bytes.reversed()), limit: Self.allowedEdits(key.count) * 2 / 3), match.length > 0 else { return nil }
        let start = Int(positions[positions.count - match.length])
        guard start == 0 || CharacterTable.shared.entries[Int(scanned.units[start - 1])] & CharacterTable.letter == 0 else { return nil }
        guard isSetApart(start..<end, letters: match.length, from: start > Int(line.start) ? scanned.units[start - 1] : nil, on: scanned, pages: result.texts[text].pages.count) else { return nil }
        return FoundHead(text: text, line: lineIndex, range: scanned.trimmed(start..<end), evidence: .part)
    }

    // MARK: Placed

    /// Headers no other page repeats — the catchwords of a dictionary, a case's name on its only page, a line misread beyond recognition — known by where they are: beside the page number, in a stretch where that is what stands beside the page number.
    private func findPlaced(into result: inout Result) {
        /// What stands beside the page number of each page: the line's index, and whether it is known to be a head already.
        var beside: [(line: Int, range: Range<Int>, isKnown: Bool)?] = Array(repeating: nil, count: pages.count)
        for page in pages.indices {
            for number in sureNumbers[page] {
                let lines = pages[page].lines
                let isTop = number.line < Self.edgeDepth && number.line <= lines.count - 1 - number.line
                if !number.isWholeLine {
                    // On the same line: what else the line holds.
                    guard let piece = Self.pieces(of: lines[number.line], at: number.line, without: numbers.numbers[page]).map({ pages[page].trimmed($0) }).max(by: { $0.count < $1.count }), piece.count <= 80, !piece.isEmpty else { continue }
                    beside[page] = (number.line, piece, result.heads[page].contains { $0.line == number.line })
                    break
                }
                guard isTop else { continue }
                // On the next line, or the one before.
                let neighbors = [number.line + 1, number.line - 1].filter { lines.indices.contains($0) && lines[$0].letters >= 2 }
                if let known = neighbors.first(where: { line in result.heads[page].contains { $0.line == line } }) {
                    beside[page] = (known, lines[known].range, true)
                } else if let line = neighbors.first(where: { isShort(line: $0, on: page) }) {
                    beside[page] = (line, lines[line].range, false)
                }
                break
            }
        }
        for page in pages.indices {
            guard let own = beside[page], !own.isKnown, !isChapterLabel(line: own.line, on: page),
                  !result.texts.contains(where: { $0.openings.contains(page) }) else { continue }
            // Every page around it that shows its number has something there.
            var numbered = 0, filled = 0, known = 0
            for other in max(0, page - 8)...min(pages.count - 1, page + 8) where other != page && !numbers.numbers[other].isEmpty {
                numbered += 1
                if let beside = beside[other] { filled += 1; if beside.isKnown { known += 1 } }
            }
            guard filled >= 4, filled * 4 >= numbered * 3 else { continue }
            // Where half of them have a header there, this is one too. Where nobody knows what stands there, it has to be a catchword, a fraction of a line.
            guard known * 2 >= numbered || pages[page].lines[own.line].range != own.range || isShort(line: own.line, on: page, share: 0.4) else { continue }
            result.heads[page].append(FoundHead(text: -1, line: own.line, range: own.range, evidence: .placed))
        }
    }

    /// Clearly shorter than the lines of the page's text: at most `share` of them. In a poem, where every line is short, nothing is.
    private func isShort(line index: Int, on page: Int, share: Double = 0.6) -> Bool {
        let lines = pages[page].lines
        guard lines[index].length <= 50 else { return false }
        let others = lines.enumerated().filter { abs($0.offset - index) > 1 }.prefix(14).map(\.element.length).sorted()
        guard others.count >= 3 else { return false }
        return Double(lines[index].length) <= Double(others[others.count / 2]) * share
    }
}

nonisolated extension ScannedPage {
    /// `range` without the spaces at its ends.
    func trimmed(_ range: Range<Int>) -> Range<Int> {
        let table = CharacterTable.shared.entries
        var low = range.lowerBound, high = range.upperBound
        while low < high, table[Int(units[low])] & (CharacterTable.space | CharacterTable.lineBreak) != 0 { low += 1 }
        while high > low, table[Int(units[high - 1])] & (CharacterTable.space | CharacterTable.lineBreak) != 0 { high -= 1 }
        return low..<high
    }
}

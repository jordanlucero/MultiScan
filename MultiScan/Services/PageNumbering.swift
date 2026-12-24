//
//  PageNumbering.swift
//  MultiScan
//
//  Printed (physical) page numbers, as opposed to MultiScan's own 1…N project page numbers.
//
//  A scanned book rarely starts counting at its first scanned page: front matter is numbered in Roman numerals (or not at all), a partial scan might begin at printed page 41, and an appendix may restart at 1. The model is a **plan of ranges**: each range says "from this page onward, print in style X starting at value V" and applies until the next range starts. Most books need two ranges — Roman front matter from the first page, Arabic from the first body page — and the settings sheet shows exactly that; additional ranges live behind a disclosure so the common case stays simple.
//
//  ## Two forms of the same plan
//  - **`PrintedNumberingPlan`** is what is *stored* (`Document.printedNumberingData`, JSON). Each range is anchored to the **page it starts on**, by `Page.uuid` — "this physical page is printed 1" is a fact about that page, so it has to survive the page moving. Position-based anchors (the first implementation) silently shifted every label whenever a page was inserted, deleted, reordered, or split by Smart Separate. A range may instead have *no* anchor page, meaning "from the first page of the project, whichever page that is" — the front-matter case, where a page added at the front should simply become "i".
//  - **`ResolvedPrintedNumbering`** is the plan *placed* against the project's current page order: every range knows the project page number it currently starts on. Labels and the settings sheet (which talks to the user in project page numbers) all work on this form. `plan.resolved(positions:)` goes one way, `resolved.anchored(to:)` the other.
//
//  A range whose anchor page isn't in the project (deleted on another device, or its record hasn't synced yet) is skipped while resolving and left in storage, so it comes back by itself if the page arrives. Deleting an anchor page locally hands the range to the page that takes its place (`PrintedNumberingPlan.reanchoring(deleted:to:)`, called by whatever removes the page: `NavigationState.removePages`, and rejoining separated pages) — every remaining page keeps counting from the same value, exactly as when a non-anchor page is deleted.
//
//  Two ranges can end up starting on the same page: the last front-matter page is deleted, or the body's first page is moved to the front, and "from the first page of the project" now names the page the body is anchored to. **The range anchored to the page wins**, whichever was made first: it is a statement about that page. The front-matter range stays in storage and applies again to a page added at the front.
//
//  ## Stored versions
//  Plan version 1 (schema-3 development builds only, never shipped) stored `startPage` positions. `decode(_:pages:)` reads it and anchors each range to the page currently at that position; `ProjectMaintenance` rewrites such blobs at launch. Same field, same SwiftData/CloudKit schema — no schema version bump.
//
//  ## Unnumbered pages
//  A single page can be marked as carrying no printed number (`PrintedNumberingPlan.unnumberedPageIDs`) — a plate, an insert, a scan that was imported twice. Such a page is **left out of the count**: 12, (unnumbered), 13. It is a fact about that page, so it is stored by `Page.uuid` like a range's anchor, and it follows the page through reorders.
//
//  ## What a page is called on screen
//  `PageDisplayLabel` is the one answer to "what is this page called": its printed number when the project has numbering ("Page vii"), its place in the project when it has none ("Page 7"), and "Import Page 7 of 180" for a page the numbering leaves out. The sidebar, the page grid, the text panel's header, the page menus, and export separators all show it, through `Document.pageLabels()`, and the page search looks for it. Several pages are named together by `PageLabels.rangeDescription(ofPages:)`. Page numbers are written without a thousands separator (`PageDisplayLabel.numeral(_:)`): it is a name, not an amount, and no book prints "page 1,234".
//
//  ## Quick edits
//  `PageNumbering.startNumbering(at:…)`, `setPrintedLabel(_:for:…)`, and `setUnnumbered(_:page:…)` back the page-number submenu of the page context menu: "this page is printed 1", "this page is printed 41", "this page has no number" — without opening the numbering sheet.
//
//  Labels show up in the thumbnail sidebar, the page grid, the Digest, context-menu headers, and in draft-capture reminders ("revisit printed page 7"), where the physical number is the one the user actually needs.
//
//  Pure value types and functions, `nonisolated`: used from the models (any actor) and the UI.
//

import Foundation

/// How a range of pages is numbered.
nonisolated enum PrintedNumberingStyle: String, CaseIterable, Codable, Sendable {
    /// 1, 2, 3…
    case arabic
    /// i, ii, iii… (lowercase Roman numerals, the convention for front matter).
    case roman
    /// No printed number.
    case none

    var label: LocalizedStringResource {
        switch self {
        case .arabic: LocalizedStringResource("Numbers (1, 2, 3)", comment: "Printed page numbering style")
        case .roman: LocalizedStringResource("Roman numerals (i, ii, iii)", comment: "Printed page numbering style")
        case .none: LocalizedStringResource("Unnumbered", comment: "Printed page numbering style")
        }
    }
}

// MARK: - Stored plan (anchored to pages)

/// One stretch of printed numbering as stored: from its anchor page until the next range begins.
nonisolated struct PrintedNumberingRange: Sendable, Equatable, Hashable, Identifiable {
    var id: UUID
    /// `Page.uuid` of the page this range starts on. `nil` = the first page of the project, whichever page that currently is.
    var startPageID: UUID?
    var style: PrintedNumberingStyle
    /// The printed value on the anchor page (ignored for `.none`).
    var startValue: Int

    init(id: UUID = UUID(), startPageID: UUID?, style: PrintedNumberingStyle, startValue: Int = 1) {
        self.id = id
        self.startPageID = startPageID
        self.style = style
        self.startValue = PageNumbering.clampedStartValue(startValue)
    }
}

/// The whole document's printed numbering, as stored.
nonisolated struct PrintedNumberingPlan: Sendable, Equatable {
    static let currentVersion = 2

    var ranges: [PrintedNumberingRange]

    /// `Page.uuid`s of pages that carry no printed number and are left out of the count (see the file comment).
    var unnumberedPageIDs: Set<UUID>

    init(ranges: [PrintedNumberingRange], unnumberedPageIDs: Set<UUID> = []) {
        self.ranges = ranges
        self.unnumberedPageIDs = unnumberedPageIDs
    }

    /// Places every range at its anchor page's current position. `positions` maps `Page.uuid` → project page number (`PageNumbering.positions(of:)`). Ranges whose anchor page is missing are skipped; if two ranges land on the same page, one anchored to that page wins over the one for "the first page of the project" (see the file comment), and otherwise the later one in `ranges`. Unnumbered pages that aren't in the project (yet) are skipped the same way.
    func resolved(positions: [UUID: Int]) -> ResolvedPrintedNumbering {
        var byStartPage: [Int: ResolvedPrintedNumbering.Range] = [:]
        for range in ranges.filter({ $0.startPageID == nil }) + ranges.filter({ $0.startPageID != nil }) {
            let startPage: Int
            if let anchor = range.startPageID {
                guard let position = positions[anchor] else { continue }
                startPage = position
            } else {
                startPage = 1
            }
            byStartPage[startPage] = ResolvedPrintedNumbering.Range(id: range.id, startPage: startPage, style: range.style, startValue: range.startValue)
        }
        return ResolvedPrintedNumbering(ranges: Array(byStartPage.values), unnumberedPages: Set(unnumberedPageIDs.compactMap { positions[$0] }))
    }

    func resolved(against pages: [Page]) -> ResolvedPrintedNumbering {
        resolved(positions: PageNumbering.positions(of: pages))
    }

    /// The plan after the page `deleted` leaves the project: a range anchored to it moves to `successor` (the page taking its place) and keeps its start value, so the pages after it count exactly as before. The range is dropped when there is no successor, or when the successor already starts a range of its own.
    func reanchoring(deleted: UUID, to successor: UUID?) -> PrintedNumberingPlan {
        // A page that is gone no longer needs its "unnumbered" mark.
        var remainingUnnumbered = unnumberedPageIDs
        remainingUnnumbered.remove(deleted)
        guard ranges.contains(where: { $0.startPageID == deleted }) else {
            return PrintedNumberingPlan(ranges: ranges, unnumberedPageIDs: remainingUnnumbered)
        }
        let successorIsTaken = successor.map { id in ranges.contains { $0.startPageID == id } } ?? true
        var updated: [PrintedNumberingRange] = []
        for var range in ranges {
            if range.startPageID == deleted {
                guard let successor, !successorIsTaken else { continue }
                range.startPageID = successor
            }
            updated.append(range)
        }
        return PrintedNumberingPlan(ranges: updated, unnumberedPageIDs: remainingUnnumbered)
    }

    // MARK: Persistence

    /// The JSON shape on disk, covering both stored versions: version 2 ranges carry `startPageID` (absent = first page), version 1 ranges carried `startPage` (a project page number).
    private struct Wire: Codable {
        struct Range: Codable {
            var id: UUID
            var startPageID: UUID?
            var startPage: Int?
            var style: PrintedNumberingStyle
            var startValue: Int
        }
        var version: Int
        var ranges: [Range]
        /// Absent in plans written before pages could be marked unnumbered.
        var unnumbered: [UUID]?
    }

    func encoded() -> Data? {
        let wire = Wire(
            version: Self.currentVersion,
            ranges: ranges.map {
                Wire.Range(id: $0.id, startPageID: $0.startPageID, startPage: nil, style: $0.style, startValue: $0.startValue)
            },
            // Sorted so the same plan always encodes to the same bytes.
            unnumbered: unnumberedPageIDs.isEmpty ? nil : unnumberedPageIDs.sorted { $0.uuidString < $1.uuidString }
        )
        return try? JSONEncoder().encode(wire)
    }

    /// Version number inside a stored blob, or `nil` if it isn't a plan at all. `ProjectMaintenance` uses it to find version-1 blobs to rewrite.
    static func storedVersion(of data: Data?) -> Int? {
        guard let data, let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return nil }
        return wire.version
    }

    /// Decodes a stored plan. `pages` is only consulted for a version-1 (position-based) blob, whose ranges are anchored to the pages currently at those positions; a range whose page has no `uuid` yet is left out until the launch backfill has assigned one. Returns `nil` for no data, an unknown version, or an empty plan.
    static func decode(_ data: Data?, pages: @autoclosure () -> [Page]) -> PrintedNumberingPlan? {
        guard let data, let wire = try? JSONDecoder().decode(Wire.self, from: data), !wire.ranges.isEmpty else { return nil }
        switch wire.version {
        case currentVersion:
            return PrintedNumberingPlan(
                ranges: wire.ranges.map {
                    PrintedNumberingRange(id: $0.id, startPageID: $0.startPageID, style: $0.style, startValue: $0.startValue)
                },
                unnumberedPageIDs: Set(wire.unnumbered ?? [])
            )
        case 1:
            let legacy = ResolvedPrintedNumbering(ranges: wire.ranges.map {
                ResolvedPrintedNumbering.Range(id: $0.id, startPage: $0.startPage ?? 1, style: $0.style, startValue: $0.startValue)
            })
            let plan = legacy.anchored(to: pages())
            return plan.ranges.isEmpty ? nil : plan
        default:
            return nil
        }
    }
}

// MARK: - Resolved plan (placed against the current page order)

/// A numbering plan with every range placed at the project page it currently starts on. This is the form labels are computed from and the form the settings sheet edits.
nonisolated struct ResolvedPrintedNumbering: Sendable, Equatable {
    /// One stretch of printed numbering: from `startPage` (project page, 1-based) until the next range begins.
    struct Range: Sendable, Equatable, Hashable, Identifiable {
        var id: UUID
        var startPage: Int
        var style: PrintedNumberingStyle
        /// The printed value on `startPage` (ignored for `.none`).
        var startValue: Int

        init(id: UUID = UUID(), startPage: Int, style: PrintedNumberingStyle, startValue: Int = 1) {
            self.id = id
            self.startPage = max(1, startPage)
            self.style = style
            self.startValue = PageNumbering.clampedStartValue(startValue)
        }
    }

    /// Sorted by `startPage`; a later range takes over from the page it starts on.
    var ranges: [Range]

    /// Project page numbers of the pages that carry no printed number. They are left out of the count: the page after one continues where the page before it left off.
    var unnumberedPages: Set<Int>

    init(ranges: [Range], unnumberedPages: Set<Int> = []) {
        self.ranges = ranges.sorted { $0.startPage < $1.startPage }
        self.unnumberedPages = unnumberedPages
    }

    /// The common two-range shape: front matter (Roman or unnumbered) from page 1, then Arabic numbering from `startPage` at `startValue`. When `startPage == 1` the front-matter range is omitted.
    static func simple(startPage: Int, startValue: Int, frontMatter: PrintedNumberingStyle) -> ResolvedPrintedNumbering {
        var ranges: [Range] = []
        if startPage > 1 {
            ranges.append(Range(startPage: 1, style: frontMatter == .arabic ? .roman : frontMatter, startValue: 1))
        }
        ranges.append(Range(startPage: startPage, style: .arabic, startValue: startValue))
        return ResolvedPrintedNumbering(ranges: ranges)
    }

    /// The range in force on `projectPage`, if any.
    func range(forProjectPage projectPage: Int) -> Range? {
        ranges.last { $0.startPage <= projectPage }
    }

    /// The label printed on `projectPage`, or nil when unnumbered / before the first range.
    func label(forProjectPage projectPage: Int) -> String? {
        guard !unnumberedPages.contains(projectPage), let range = range(forProjectPage: projectPage) else { return nil }
        // Unnumbered pages between the range's start and this page don't count.
        let skipped = unnumberedPages.count { $0 >= range.startPage && $0 < projectPage }
        return Self.label(style: range.style, value: range.startValue + (projectPage - range.startPage) - skipped)
    }

    private static func label(style: PrintedNumberingStyle, value: Int) -> String? {
        switch style {
        case .arabic: return String(value)
        case .roman: return PageNumbering.romanNumeral(value).lowercased()
        case .none: return nil
        }
    }

    /// Labels for pages 1…`pageCount` in one pass, keyed by project page number (unnumbered pages are absent).
    func labels(pageCount: Int) -> [Int: String] {
        guard pageCount > 0, !ranges.isEmpty else { return [:] }
        var result: [Int: String] = [:]
        for (index, range) in ranges.enumerated() where range.startPage <= pageCount {
            let end = index + 1 < ranges.count ? min(ranges[index + 1].startPage - 1, pageCount) : pageCount
            guard range.style != .none, range.startPage <= end else { continue }
            var value = range.startValue
            for page in range.startPage...end where !unnumberedPages.contains(page) {
                result[page] = Self.label(style: range.style, value: value)
                value += 1
            }
        }
        return result
    }

    // MARK: Simple-shape decomposition (for the settings sheet)

    /// The Arabic range the simple controls edit: the first `.arabic` range.
    var mainRange: Range? {
        ranges.first { $0.style == .arabic }
    }

    /// Style of the pages before `mainRange` (the leading range starting at page 1, when it is not the main range itself).
    var frontMatterStyle: PrintedNumberingStyle {
        guard let first = ranges.first, first.style != .arabic else { return .none }
        return first.style
    }

    /// Ranges beyond the simple two: everything after the main Arabic range (an appendix restarting at 1, a second Roman section…).
    var additionalRanges: [Range] {
        guard let main = mainRange, let mainIndex = ranges.firstIndex(of: main) else { return [] }
        return Array(ranges[(mainIndex + 1)...])
    }

    // MARK: Anchoring

    /// The storable plan: each range anchored to the page currently at its start position.
    ///
    /// A range that starts on page 1 *counting from 1* is anchored to "the first page of the project" rather than to that particular page — it means "numbering begins at the beginning", so a page later added at the front becomes 1 / i. A range on page 1 with any other start value ("this scan begins at printed page 41") is a statement about that page and is anchored to it. Ranges past the last page, or on a page without a `uuid`, are dropped.
    func anchored(to pages: [Page]) -> PrintedNumberingPlan {
        anchored(toPageIDs: PageNumbering.pageIDs(of: pages))
    }

    /// The same, for a page order that was noted down earlier (`PageNumbering.pageIDs(of:)`): `idsByPosition` is `Page.uuid` by project page number.
    func anchored(toPageIDs idsByPosition: [Int: UUID]) -> PrintedNumberingPlan {
        let stored: [PrintedNumberingRange] = ranges.compactMap { range in
            if range.startPage == 1, range.startValue == 1 || range.style == .none {
                return PrintedNumberingRange(id: range.id, startPageID: nil, style: range.style, startValue: range.startValue)
            }
            guard let anchor = idsByPosition[range.startPage] else { return nil }
            return PrintedNumberingRange(id: range.id, startPageID: anchor, style: range.style, startValue: range.startValue)
        }
        return PrintedNumberingPlan(ranges: stored, unnumberedPageIDs: Set(unnumberedPages.compactMap { idsByPosition[$0] }))
    }
}

// MARK: - What a page is called on screen

/// The name a page goes by in the interface and in exports. One type so every surface agrees.
nonisolated enum PageDisplayLabel: Equatable, Sendable {
    /// The project has no printed numbering: the page goes by its place in the project.
    case plain(number: Int, total: Int)
    /// The page's printed number ("vii", "12"), per the project's numbering.
    case printed(String, number: Int, total: Int)
    /// The project has printed numbering and this page has none (marked unnumbered, in an unnumbered range, or before numbering starts): it falls back to its place in the project, said in a way that can't be mistaken for a printed number.
    case unnumbered(number: Int, total: Int)

    /// The page's place in the project (1-based).
    var number: Int {
        switch self {
        case .plain(let number, _), .printed(_, let number, _), .unnumbered(let number, _): number
        }
    }

    var total: Int {
        switch self {
        case .plain(_, let total), .printed(_, _, let total), .unnumbered(_, let total): total
        }
    }

    var printedLabel: String? {
        if case .printed(let label, _, _) = self { return label }
        return nil
    }

    /// A page number as it is written everywhere in the app: digits alone, no thousands separator. **Never put the number itself into a localized string**: there 1234 becomes "1,234" (or "1.234"), which isn't what the page is called anywhere else, and a search for "page 1234" doesn't find it.
    static func numeral(_ pageNumber: Int) -> String {
        String(pageNumber)
    }

    /// The page's number and nothing else, for a sentence or a range of pages: "7", "vii". For a page the numbering leaves out it is the place in the project, which the sentence around it has to say.
    var bare: String {
        printedLabel ?? Self.numeral(number)
    }

    /// Under a thumbnail: "Page 7", "Page vii", "Import Page 7 of 180".
    var short: String {
        switch self {
        case .plain, .printed:
            String(localized: "Page \(bare)", comment: "What a page is called, under its thumbnail and elsewhere: its number in the project, or the number printed on the physical page, e.g. Page 7, Page vii")
        case .unnumbered:
            importOrder
        }
    }

    /// Where there is room — the text panel's header, the page menu, export separators: "Page 7 of 180", "Page vii", "Import Page 7 of 180".
    var full: String {
        switch self {
        case .plain(let number, let total):
            String(localized: "Page \(Self.numeral(number)) of \(Self.numeral(total))", comment: "Page number indicator in export separator: the page's number and the number of pages")
        case .printed, .unnumbered:
            short
        }
    }

    /// The page's place in the project, always: "Import Page 7 of 180".
    var importOrder: String {
        String(localized: "Import Page \(Self.numeral(number)) of \(Self.numeral(total))", comment: "A page's position in the project, as opposed to the number printed on it")
    }

    /// Whether a search for `query` (already lowercased) is a search for this page by what it is called.
    ///
    /// Only what the lists show counts: in a project with printed numbering "page 12" is the page printed 12, not the twelfth one. A query with a digit in it may be the beginning of a number (1 finds 1, 10 and 21); one without has to be the whole name ("vii", "page vii"), because the letters of "Page" are in every page's label — a search for "age" used to list the whole project.
    func matches(lowercasedQuery query: String) -> Bool {
        guard query.contains(where: \.isNumber) else {
            return printedLabel != nil && (query == bare.lowercased() || query == short.lowercased())
        }
        switch self {
        case .plain, .printed:
            return short.lowercased().contains(query)
        case .unnumbered:
            // From its start: "import page 7" is this page, but "180" and "of 180" would be all of them.
            return bare.contains(query) || importOrder.lowercased().hasPrefix(query)
        }
    }
}

/// Every page's `PageDisplayLabel` for one project, resolved once (`Document.pageLabels()`).
nonisolated struct PageLabels: Sendable, Equatable {
    let total: Int
    /// Whether the project has printed numbering at all.
    let isNumbered: Bool
    /// Printed labels by project page number; pages without one are absent.
    let printed: [Int: String]

    subscript(pageNumber: Int) -> PageDisplayLabel {
        guard isNumbered else { return .plain(number: pageNumber, total: total) }
        if let label = printed[pageNumber] { return .printed(label, number: pageNumber, total: total) }
        return .unnumbered(number: pageNumber, total: total)
    }
}

nonisolated extension PageLabels {
    /// Several pages named together, for a sentence: "10", "3–7 and 12", "vii–ix and 4", "import 9" — each page by what it is called on screen, consecutive pages as a range. A range never runs over a jump in the printed numbers: pages printed 12 and 41 that follow each other in the project are "12 and 41".
    ///
    /// A page the numbering leaves out goes by its place in the project and says so ("import 9"), so that it can't be read as a printed number. Past `maximumRuns` runs the rest are counted ("1, 3, 5, and 37 more").
    /// - Parameter pageNumbers: project page numbers, in any order.
    func rangeDescription(ofPages pageNumbers: [Int], maximumRuns: Int = 4) -> String {
        /// What keeps two neighboring pages in one run: the same kind of name…
        enum Kind: Equatable { case plain, printedDigits, printedRoman, unnumbered }
        struct Run { var kind: Kind; var first: Int; var last: Int; var lastValue: Int? }

        /// …and a number that is one more than the last page's.
        func place(of number: Int) -> (kind: Kind, value: Int?) {
            switch self[number] {
            case .plain: (.plain, number)
            case .printed(let label, _, _): Int(label).map { (.printedDigits, $0) } ?? (.printedRoman, PageNumbering.value(ofRomanNumeral: label))
            case .unnumbered: (.unnumbered, number)
            }
        }

        var runs: [Run] = []
        for number in Set(pageNumbers).sorted() {
            let (kind, value) = place(of: number)
            if let last = runs.last, last.kind == kind, last.last == number - 1, let value, last.lastValue == value - 1 {
                runs[runs.count - 1].last = number
                runs[runs.count - 1].lastValue = value
            } else {
                runs.append(Run(kind: kind, first: number, last: number, lastValue: value))
            }
        }

        func text(of run: Run) -> String {
            let range = run.first == run.last ? self[run.first].bare : "\(self[run.first].bare)–\(self[run.last].bare)"
            return run.kind == .unnumbered
                ? String(localized: "import \(range)", comment: "Names pages by their place in the import rather than a printed number, inside a list of pages: “pages vii–ix and import 12”")
                : range
        }

        var parts = runs.prefix(maximumRuns).map(text)
        if runs.count > maximumRuns {
            // One run fewer than there is room for, and the rest as a count.
            parts = runs.prefix(maximumRuns - 1).map(text)
            let remaining = runs.dropFirst(maximumRuns - 1).reduce(0) { $0 + $1.last - $1.first + 1 }
            parts.append(String(localized: "\(remaining) more", comment: "Closes a list of page numbers that is too long to give in full: “pages 1, 3, 5, and 37 more”"))
        }
        return parts.formatted(.list(type: .and))
    }
}

nonisolated enum PageNumbering {

    /// The largest value a range may start at. No book is numbered anywhere near it; it exists because labels are computed by counting up from the start value, and a start value near `Int.max` (nineteen digits typed into "Set Printed Page Number…") overflowed there — a trap every time the project's page list was drawn, stored in the plan and synced to every device.
    static let maximumStartValue = 999_999

    /// A range's start value, kept to 1…`maximumStartValue`. Applied wherever a range is made, so a plan that was already stored with a wild value is tamed when it is read.
    static func clampedStartValue(_ value: Int) -> Int {
        min(max(1, value), maximumStartValue)
    }

    /// The label printed on project page `projectPage`, or `nil` when the project has no printed-numbering plan (or the page is unnumbered).
    ///
    /// Example — plan `ResolvedPrintedNumbering.simple(startPage: 9, startValue: 1, frontMatter: .roman)`:
    /// page 1 → "i", page 8 → "viii", page 9 → "1", page 20 → "12".
    static func printedLabel(forProjectPage projectPage: Int, in document: Document) -> String? {
        resolvedPlan(for: document)?.label(forProjectPage: projectPage)
    }

    /// The document's plan placed against its current page order, or `nil` when printed numbering is off.
    static func resolvedPlan(for document: Document) -> ResolvedPrintedNumbering? {
        let pages = document.sortedPages
        guard let plan = PrintedNumberingPlan.decode(document.printedNumberingData, pages: pages) else { return nil }
        return plan.resolved(against: pages)
    }

    /// `Page.uuid` → project page number, the lookup `PrintedNumberingPlan.resolved(positions:)` takes.
    static func positions(of pages: [Page]) -> [UUID: Int] {
        var positions: [UUID: Int] = [:]
        for page in pages {
            if let uuid = page.uuid { positions[uuid] = page.pageNumber }
        }
        return positions
    }

    /// The other way round: project page number → `Page.uuid`, what `ResolvedPrintedNumbering.anchored(toPageIDs:)` takes.
    static func pageIDs(of pages: [Page]) -> [Int: UUID] {
        var ids: [Int: UUID] = [:]
        for page in pages {
            if let uuid = page.uuid { ids[page.pageNumber] = uuid }
        }
        return ids
    }

    // MARK: Quick edits (the page-number submenu)

    /// Starts a numbering range on `page`: from here on, pages count from `startValue` in `style`, until the next range begins. Replaces a range already starting on this page; the page is no longer unnumbered.
    @MainActor
    static func startNumbering(at page: Page, style: PrintedNumberingStyle, startValue: Int = 1, in document: Document) {
        guard let pageID = page.uuid else { return }
        var plan = document.printedNumbering ?? PrintedNumberingPlan(ranges: [])
        let isFirstPage = !document.unwrappedPages.contains { $0.pageNumber < page.pageNumber }

        // Whatever started here before gives way — for the first page that includes the "from the first page of the project" range.
        plan.ranges.removeAll { $0.startPageID == pageID || (isFirstPage && $0.startPageID == nil) }
        plan.unnumberedPageIDs.remove(pageID)

        // Same rule as `ResolvedPrintedNumbering.anchored(to:)`: counting from 1 on the first page means "numbering begins at the beginning", not "this particular page".
        let anchor: UUID? = isFirstPage && (startValue == 1 || style == .none) ? nil : pageID
        plan.ranges.append(PrintedNumberingRange(startPageID: anchor, style: style, startValue: startValue))
        store(plan, in: document)
    }

    /// Says what is printed on `page`, from what the user typed — for getting the count back on track after a page the scan skipped. Digits ("41") start an Arabic range at that value, a Roman numeral ("xii") a Roman one.
    /// - Returns: `false`, with nothing changed, for anything else ("A-3", "12a", nothing at all): there is no telling what comes after it. The caller has to say so.
    @MainActor
    @discardableResult
    static func setPrintedLabel(_ text: String, for page: Page, in document: Document) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(trimmed), value >= 1 {
            startNumbering(at: page, style: .arabic, startValue: value, in: document)
        } else if let value = value(ofRomanNumeral: trimmed) {
            startNumbering(at: page, style: .roman, startValue: value, in: document)
        } else {
            return false
        }
        return true
    }

    /// Marks `page` as carrying no printed number (left out of the count) or takes the mark off. Marking a page in a project without numbering turns numbering on, counting from the first page — the count is what the mark is an exception to.
    @MainActor
    static func setUnnumbered(_ isUnnumbered: Bool, page: Page, in document: Document) {
        guard let pageID = page.uuid else { return }
        var plan = document.printedNumbering ?? PrintedNumberingPlan(ranges: [])
        if isUnnumbered {
            if plan.ranges.isEmpty {
                plan.ranges.append(PrintedNumberingRange(startPageID: nil, style: .arabic, startValue: 1))
            }
            plan.unnumberedPageIDs.insert(pageID)
        } else {
            plan.unnumberedPageIDs.remove(pageID)
        }
        store(plan, in: document)
    }

    /// Whether `page` is individually marked as unnumbered (as opposed to sitting in an unnumbered range).
    static func isMarkedUnnumbered(_ page: Page, in document: Document) -> Bool {
        guard let pageID = page.uuid, let plan = document.printedNumbering else { return false }
        return plan.unnumberedPageIDs.contains(pageID)
    }

    @MainActor
    private static func store(_ plan: PrintedNumberingPlan, in document: Document) {
        document.printedNumbering = plan.ranges.isEmpty ? nil : plan
        document.lastModified = Date()
        document.modelContext?.saveOrReport()
    }

    /// Uppercase Roman numeral for 1…3999 (the range any front matter realistically needs). Values outside it fall back to Arabic digits rather than producing nonsense.
    static func romanNumeral(_ value: Int) -> String {
        guard value >= 1, value <= 3999 else { return String(value) }
        let table: [(Int, String)] = [
            (1000, "M"), (900, "CM"), (500, "D"), (400, "CD"),
            (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
            (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")
        ]
        var remaining = value
        var result = ""
        for (number, numeral) in table {
            while remaining >= number {
                result += numeral
                remaining -= number
            }
        }
        return result
    }

    /// Parses a Roman numeral (either case); `nil` for anything that isn't one.
    static func value(ofRomanNumeral text: String) -> Int? {
        let values: [Character: Int] = ["I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000]
        let upper = text.uppercased()
        guard !upper.isEmpty, upper.allSatisfy({ values[$0] != nil }) else { return nil }
        var total = 0
        var previous = 0
        for character in upper.reversed() {
            let current = values[character]!
            if current < previous {
                total -= current
            } else {
                total += current
                previous = current
            }
        }
        // Reject malformed sequences ("IIII", "VX") by round-tripping.
        return romanNumeral(total) == upper ? total : nil
    }
}

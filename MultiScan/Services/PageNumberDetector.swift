//
//  PageNumberDetector.swift
//  MultiScan
//
//  Calls a project's pages by the numbers printed on them, without anyone saying where the counting starts. This is Smart Cleanup's analysis put to another use: `DocumentStructure` finds the page numbers in the pages' text in order to take them out, and here they become what the pages are called.
//
//  ## Two ways of numbering, side by side
//  A project's printed numbers come either from **ranges** that someone set ("Roman numerals from page 1, numbers from page 9", see PageNumbering.swift) or from **detection**. `Document.usesDetectedPageNumbers` says which. Neither touches what the other has stored, so a project can be switched to ranges and back in Project Options ▸ Page Numbering.
//
//  A range is a statement about all pages behind it. A detected number is one about a single page: it is stored on the page (`Page.printedNumber`), moves with it, and stays right where a scan is missing or was made twice. Pages that show no number get one from the pages around them, or go by their place in the import (PrintedNumber.swift has the rules).
//
//  ## When
//  - **After the import of a new project**, if "Detect page numbers" is on in Settings, and if the numbers are convincing (`isConvincing`): from then on every page without a number is called "Import Page 7 of 180", which would be a poor trade for the four numbers found in a photo album.
//  - **In a project that uses detection already**: when pages were added, read again or separated. The setting has no say in that.
//  - **When someone turns it on** in Project Options ▸ Page Numbering. Then whatever is found is taken.
//  Never in a project someone has given ranges, and never for older projects by itself.
//
//  **While an import runs** the numbers seen so far are shown beside the pages as they are read (`preview`, `ImportActivity.seenPageNumbers`). They are shown and nothing else: half a book says less than a whole one, and what is stored is only decided after the last page.
//
//  ## Whose reading
//  The page's own text, whichever model wrote it. The larger models leave a page number out now and then, and Smart Cleanup may have taken them out of the text since. So where the text has none, Apple Vision's transcript is looked at, which is stored with every page. Its number only counts if it goes with the numbers before and after it.
//
//  ## When a page's neighbors go
//  A page that shows no number has it from the pages around it, and keeps it when one of those is deleted or moved away, or another put in between (`PageNumberKeeper`, at the end of this file).
//
//  ## What is never overwritten
//  The number a page goes by, whoever says so: someone who set it, the page itself, or the pages around it. Looking at a project once more only gives numbers to pages that have none, also to those that were read again: a reading that finds another number is likelier to be the wrong one, and a page called something else all of a sudden is worse than a page without a number. What isn't found any more isn't taken away either. (Pages an import has just added are read for the first time. They go by what is printed on them, even where the pages around them would have it otherwise.)
//
//  Only turning detection on starts afresh, and even that leaves alone what someone has set or marked.
//

import Foundation
import SwiftData

nonisolated enum PageNumberDetector {

    /// Whether new projects get their numbers this way (Settings ▸ Import & Storage). On unless it was turned off.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: DefaultsKey.detectPageNumbers) == nil || defaults.bool(forKey: DefaultsKey.detectPageNumbers)
    }

    /// What there is to read on a page.
    struct Reading: Sendable {
        var text: String
        /// Apple Vision's transcript, also where another model wrote `text`.
        var visionTranscript: String?
    }

    // MARK: Finding

    /// The numbers printed on a project's pages, given in page order. Those of pages that show none are not worked out here.
    static func numbers(on pages: [Reading]) -> [PrintedNumber?] {
        withoutStrays(numbersOfBoth(on: pages))
    }

    private static func numbersOfBoth(on pages: [Reading]) -> [PrintedNumber?] {
        var numbers = printedNumbers(in: pages.map(\.text))
        guard zip(pages, numbers).contains(where: { $1 == nil && $0.visionTranscript != nil && $0.visionTranscript != $0.text }) else { return numbers }

        let seenByVision = printedNumbers(in: pages.map { $0.visionTranscript ?? $0.text })
        // What the text says about the pages behind each page; what it says about those before is gathered on the way.
        var following = [PrintedNumber?](repeating: nil, count: pages.count)
        var next: PrintedNumber?
        for index in pages.indices.reversed() {
            following[index] = next
            next = numbers[index] ?? next
        }
        var previous: PrintedNumber?
        for index in pages.indices {
            if numbers[index] == nil, let number = seenByVision[index], isBetween(number, previous, following[index]) { numbers[index] = number }
            previous = numbers[index] ?? previous
        }
        return numbers
    }

    private static func printedNumbers(in texts: [String]) -> [PrintedNumber?] {
        DocumentStructure.analyze(texts.enumerated().map { DocumentStructure.Source(pageNumber: $0.offset + 1, text: $0.element) }).pages.map(\.printedNumber)
    }

    /// Whether `number` can stand between `previous` and `next`. Inside a count it has to be of that count. Where one count ends and another begins it goes on with the first, leads up to the second, or belongs to neither.
    private static func isBetween(_ number: PrintedNumber, _ previous: PrintedNumber?, _ next: PrintedNumber?) -> Bool {
        let goesOn = previous.map { $0.series == number.series && $0.last < number.first } ?? false
        let leadsUp = next.map { $0.series == number.series && number.last < $0.first } ?? false
        if let previous, let next, previous.series == next.series, previous.last < next.first { return goesOn && leadsUp }
        return goesOn || leadsUp || (previous?.series != number.series && next?.series != number.series)
    }

    /// The numbers without those that are out of step with the ones around them. Next to the pages of a count there can be a number that only looks like a part of it: "Introduction … vii" at the foot of the table of contents, two pages before page vii. Smart Cleanup only offers to remove such a number; here the pages before it would be counted back from it.
    ///
    /// Out of step is a number that isn't more than the one before it or less than the one after it, and that doesn't count on to either, while the one it disagrees with does. So a page scanned twice keeps its number both times (36, 37, 37, 38), and a count that starts over is a count.
    private static func withoutStrays(_ numbers: [PrintedNumber?]) -> [PrintedNumber?] {
        let places = numbers.indices.filter { numbers[$0] != nil }
        func isAscending(_ a: Int, _ b: Int) -> Bool { numbers[a]!.series != numbers[b]!.series || numbers[a]!.last < numbers[b]!.first }
        /// From one page to the next with a number, exactly the pages in between are missing from the count.
        func countsOn(_ a: Int, _ b: Int) -> Bool {
            let (first, second) = (numbers[a]!, numbers[b]!)
            let missing = second.first - first.last - 1
            return first.series == second.series && (missing == b - a - 1 || (missing == 2 * (b - a - 1) && (first.isSpread || second.isSpread)))
        }
        let isCounted = places.indices.map { index in
            (index > 0 && countsOn(places[index - 1], places[index])) || (index + 1 < places.count && countsOn(places[index], places[index + 1]))
        }
        var result = numbers
        for index in places.indices where !isCounted[index] {
            if (index > 0 && isCounted[index - 1] && !isAscending(places[index - 1], places[index]))
                || (index + 1 < places.count && isCounted[index + 1] && !isAscending(places[index], places[index + 1])) { result[places[index]] = nil }
        }
        return result
    }

    /// Whether these numbers are the project's page numbers, as far as that can be said without asking: at least half of the pages have one, counting those the others give one to, and they are not the same few again and again (a stack of letters, each with its own page 1 and 2).
    static func isConvincing(_ numbers: [PrintedNumber?]) -> Bool {
        let labels = PrintedNumber.completing(numbers.map { $0.map { .printed($0) } ?? .unknown }).compactMap { $0?.label }
        return !labels.isEmpty && labels.count * 2 >= numbers.count && Set(labels).count * 4 >= labels.count * 3
    }

    // MARK: Projects

    /// What was found in a project.
    struct Found: Sendable, Equatable {
        /// `PrintedNumber.label` by `Page.uuid`, for the pages that show a number.
        var labels: [UUID: String] = [:]
        var isConvincing = false
    }

    /// Reads the pages of a project as they are in the store, off the main actor: what isn't saved yet isn't seen. `nil` when they can't be read.
    @concurrent
    static func find(inProject id: PersistentIdentifier, in container: ModelContainer) async -> Found? {
        let context = ModelContext(container)
        return pages(ofProject: id, in: context).map(found)
    }

    /// What the pages of a project would be called by what can be seen on them now, by `Page.uuid`: found and worked out as `find` and `apply` do it, without storing anything. Off the main actor, like `find`.
    /// - Parameter added: see `changes(from:to:added:)`.
    @concurrent
    static func preview(ofProject id: PersistentIdentifier, in container: ModelContainer, added: Set<UUID>?) async -> [UUID: String]? {
        let context = ModelContext(container)
        guard let pages = pages(ofProject: id, in: context) else { return nil }
        let labels = PageNumbering.detectedLabels(of: pages, with: changes(from: found(on: pages).labels, to: pages, added: added))
        var names: [UUID: String] = [:]
        for page in pages {
            if let uuid = page.uuid, let label = labels[page.pageNumber] { names[uuid] = label }
        }
        return names
    }

    private static func pages(ofProject id: PersistentIdentifier, in context: ModelContext) -> [Page]? {
        var descriptor = FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id), sortBy: [SortDescriptor(\.pageNumber)])
        // Without the thumbnails, which are the heavy part of a page's row.
        descriptor.propertiesToFetch = [\.pageNumber, \.uuid, \.plainText, \.visionTranscript, \.printedNumber, \.printedNumberOriginRaw]
        return try? context.fetch(descriptor)
    }

    private static func found(on pages: [Page]) -> Found {
        let numbers = numbers(on: pages.map { Reading(text: $0.plainText, visionTranscript: $0.visionTranscript) })
        var found = Found(isConvincing: isConvincing(numbers))
        for (page, number) in zip(pages, numbers) {
            if let uuid = page.uuid, let number { found.labels[uuid] = number.label }
        }
        return found
    }

    @MainActor
    static func find(in document: Document) async -> Found? {
        guard document.existsInStore, !document.persistentModelID.isTemporary, let container = document.modelContext?.container else { return nil }
        return await find(inProject: document.persistentModelID, in: container)
    }

    /// Which of `labels` are news to `pages`, by the rules in the file comment.
    /// - Parameters:
    ///   - pages: all pages of the project, in page order.
    ///   - added: the pages that were read for the first time, in a project that goes by detected numbers already: the others keep the number they have. `nil` to start afresh.
    static func changes(from labels: [UUID: String], to pages: [Page], added: Set<UUID>? = nil) -> [UUID: String] {
        let names = added == nil ? [:] : PageNumbering.detectedLabels(of: pages)
        var changes: [UUID: String] = [:]
        for page in pages where page.printedNumberOrigin != .byHand && page.printedNumberOrigin != .unnumbered {
            guard let uuid = page.uuid, let label = labels[uuid], page.isNumberWorkedOut || label != page.printedNumber else { continue }
            // Seeing the number a page has from its neighbors is news too: it no longer depends on them.
            if let added, !added.contains(uuid), let name = names[page.pageNumber], name != label { continue }
            changes[uuid] = label
        }
        return changes
    }

    /// Writes what was found to the pages and has the project go by it. The caller saves.
    /// - Parameter added: see `changes(from:to:added:)`.
    @MainActor
    static func apply(_ labels: [UUID: String], to document: Document, added: Set<UUID>? = nil) {
        // Writing one property writes the page's whole row: it has to be the one that is in the store by now.
        document.refetchWithPages()
        let pages = document.lightweightPages().inPageOrder()
        let changes = changes(from: labels, to: pages, added: added)
        // A number on a page that had none can speak for the pages beside it, but not against them.
        let pageNumbers = added == nil ? nil : PageNumberKeeper(document)
        for page in pages {
            // Not `lastModified`: the page's text is what it was, and the export cache is still good.
            guard let label = page.uuid.flatMap({ changes[$0] }) else { continue }
            page.printedNumber = label
            page.printedNumberOrigin = .detected
        }
        if let added { pageNumbers?.settle(except: pages.filter { $0.uuid.map(added.contains) ?? false }) }
        guard !changes.isEmpty || !document.usesDetectedPageNumbers else { return }
        document.usesDetectedPageNumbers = true
        document.lastModified = Date()
    }

    /// Whether a project that was just imported may be numbered: nobody has given it numbers in the meantime (it can be opened and edited while its pages are read).
    @MainActor
    static func mayNumberNewProject(_ document: Document, defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults) && document.printedNumberingData == nil && !document.usesDetectedPageNumbers
    }

    /// Looks through a project that goes by its detected numbers once more, after pages of it were read again: one that had no number may show one now. Does nothing in any other project.
    @MainActor
    static func refresh(_ document: Document) async {
        guard document.existsInStore, document.usesDetectedPageNumbers, let found = await find(in: document) else { return }
        // Deleted, switched to ranges, or put off limits meanwhile.
        guard document.existsInStore, document.usesDetectedPageNumbers, AppModelContainer.isStoreUsable else { return }
        apply(found.labels, to: document, added: [])
        document.modelContext?.saveOrReport()
    }
}

// MARK: - Keeping numbers

/// Sees to it that pages are called the same after pages of the project were deleted, moved, added, separated or read again. Made before the change; `settle()` comes after it, in the same turn. The caller saves.
///
/// It is about the pages that show no number and have it from their neighbors: page 101, between 100 and 102, was very likely right, and has to stay page 101 when page 102 is deleted. Its number is stored then (`PrintedNumberOrigin.settled`). Only the pages that would otherwise change are touched; all others go on being worked out.
///
/// A page that had *no* number may get one: that is how a gap closes when a superfluous page goes. But not the number of a page beside it that has gone. With page 13 deleted, the plate in front of it would be all there is between 12 and 14, and become page 13. So it is stored that the plate isn't page 13 (`PrintedNumberOrigin.isNot`), which stays true whatever happens next.
///
/// Not for undoing a change. What was stored is true in the old order as well, and everything else is worked out as it was before. Done once more, a page would keep the number it only had in the place it is leaving.
struct PageNumberKeeper {
    private let document: Document
    /// What the pages were called, by `Page.uuid`.
    private var names: [UUID: String] = [:]
    /// For a page without a number: those of the nearest pages before and after it that have one.
    private var numbersBeside: [UUID: Set<String>] = [:]

    /// `nil` in a project that doesn't go by detected numbers: there is nothing to keep.
    init?(_ document: Document) {
        guard document.usesDetectedPageNumbers else { return nil }
        self.document = document
        let pages = document.sortedPages
        let labels = PageNumbering.detectedLabels(of: pages)
        for order in [pages, pages.reversed()] {
            var last: String?
            for page in order {
                guard let uuid = page.uuid else { continue }
                if let label = labels[page.pageNumber] {
                    names[uuid] = label
                    last = label
                } else {
                    numbersBeside[uuid, default: []].formUnion(Self.parts(of: last))
                }
            }
        }
    }

    /// - Parameter rewritten: pages the change is about, which are read anew: the halves of a scan that was separated.
    func settle(except rewritten: [Page] = []) {
        let pages = document.sortedPages
        // By identity and not looked for in the list each time: after a large import both are the whole project.
        let rewritten = Set(rewritten.map(ObjectIdentifier.init))
        // A number that is stored can say something about the pages beside it, so they are looked at once more. Every round stores at least one.
        for _ in 0...pages.count {
            let labels = PageNumbering.detectedLabels(of: pages)
            var isSettled = true
            for page in pages where page.isNumberWorkedOut && !rewritten.contains(ObjectIdentifier(page)) {
                guard let uuid = page.uuid else { continue }
                let label = labels[page.pageNumber]
                if let name = names[uuid] {
                    guard label != name else { continue }
                    page.printedNumber = name
                    page.printedNumberOrigin = .settled
                } else {
                    guard let beside = numbersBeside[uuid], !beside.isDisjoint(with: Self.parts(of: label)) else { continue }
                    page.printedNumber = label
                    page.printedNumberOrigin = .isNot
                }
                isSettled = false
            }
            if isSettled { return }
        }
    }

    private static func parts(of label: String?) -> [String] {
        label.flatMap { PrintedNumber($0) }?.parts ?? []
    }
}

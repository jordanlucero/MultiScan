//
//  PageNumberingTests.swift
//  MultiScanTests
//

import Foundation
import Testing
import SwiftData
@testable import MultiScan

@Suite("Printed page numbering")
struct PageNumberingTests {
    let container = Fixtures.container()

    @Test func romanNumerals() {
        #expect(PageNumbering.romanNumeral(1) == "I")
        #expect(PageNumbering.romanNumeral(4) == "IV")
        #expect(PageNumbering.romanNumeral(9) == "IX")
        #expect(PageNumbering.romanNumeral(14) == "XIV")
        #expect(PageNumbering.romanNumeral(1994) == "MCMXCIV")
        #expect(PageNumbering.romanNumeral(0) == "0")
        #expect(PageNumbering.value(ofRomanNumeral: "xii") == 12)
        #expect(PageNumbering.value(ofRomanNumeral: "IIII") == nil)
        #expect(PageNumbering.value(ofRomanNumeral: "Chapter") == nil)
    }

    @Test func simplePlanLabelsBeforeAndAfterTheStart() {
        let roman = ResolvedPrintedNumbering.simple(startPage: 9, startValue: 1, frontMatter: .roman)
        #expect(roman.label(forProjectPage: 1) == "i")
        #expect(roman.label(forProjectPage: 8) == "viii")
        #expect(roman.label(forProjectPage: 9) == "1")
        #expect(roman.label(forProjectPage: 20) == "12")
        #expect(roman.frontMatterStyle == .roman)
        #expect(roman.mainRange?.startPage == 9)
        #expect(roman.additionalRanges.isEmpty)

        let unnumbered = ResolvedPrintedNumbering.simple(startPage: 5, startValue: 41, frontMatter: .none)
        #expect(unnumbered.label(forProjectPage: 3) == nil)
        #expect(unnumbered.label(forProjectPage: 7) == "43")

        // Starting on page 1 needs no front-matter range at all.
        let fromStart = ResolvedPrintedNumbering.simple(startPage: 1, startValue: 1, frontMatter: .roman)
        #expect(fromStart.ranges.count == 1)
        #expect(fromStart.frontMatterStyle == .none)
    }

    @Test func additionalRangesRestartNumbering() throws {
        // Roman front matter, body from page 5, an appendix restarting at 1 on page 20, then unnumbered plates from page 25.
        var plan = ResolvedPrintedNumbering.simple(startPage: 5, startValue: 1, frontMatter: .roman)
        plan.ranges.append(ResolvedPrintedNumbering.Range(startPage: 20, style: .arabic, startValue: 1))
        plan.ranges.append(ResolvedPrintedNumbering.Range(startPage: 25, style: .none))
        plan = ResolvedPrintedNumbering(ranges: plan.ranges) // re-sort
        #expect(plan.label(forProjectPage: 19) == "15")
        #expect(plan.label(forProjectPage: 20) == "1")
        #expect(plan.label(forProjectPage: 24) == "5")
        #expect(plan.label(forProjectPage: 26) == nil)
        #expect(plan.additionalRanges.map(\.startPage) == [20, 25])

        // The one-pass label table agrees with the per-page lookup.
        let labels = plan.labels(pageCount: 30)
        for page in 1...30 {
            #expect(labels[page] == plan.label(forProjectPage: page))
        }
    }

    @Test func documentSettingsDriveTheModel() {
        let document = Fixtures.makeProject(texts: Array(repeating: "x", count: 12), in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages[0].printedPageLabel == nil) // not configured

        document.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 4, startValue: 1, frontMatter: .roman).anchored(to: pages)
        #expect(pages[0].printedPageLabel == "i")
        #expect(pages[2].printedPageLabel == "iii")
        #expect(pages[3].printedPageLabel == "1")
        #expect(pages[11].printedPageLabel == "9")
        #expect(document.pageLabels().printed[12] == "9")

        document.printedNumbering = nil
        #expect(pages[3].printedPageLabel == nil)
        #expect(document.printedNumberingData == nil)
        #expect(document.pageLabels().printed.isEmpty)
    }

    // MARK: Anchoring to pages

    /// Six pages; counting starts ("1") on the page with text "body-1", Roman front matter before it.
    private func numberedProject() -> (Document, NavigationState) {
        let document = Fixtures.makeProject(texts: ["front-1", "front-2", "body-1", "body-2", "body-3", "body-4"], in: container.mainContext)
        document.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 3, startValue: 1, frontMatter: .roman)
            .anchored(to: Fixtures.sortedPages(of: document))
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("numbering")))
        state.setupNavigation(for: document)
        return (document, state)
    }

    private func label(of text: String, in document: Document) -> String? {
        document.unwrappedPages.first { $0.plainText == text }?.printedPageLabel
    }

    @Test func storedPlanIsAnchoredToPagesNotPositions() throws {
        let (document, _) = numberedProject()
        let plan = try #require(document.printedNumbering)
        let bodyStart = try #require(document.unwrappedPages.first { $0.plainText == "body-1" }?.uuid)
        // Front matter is "from the first page, whichever it is"; the body is anchored to its page.
        #expect(plan.ranges.contains { $0.startPageID == nil && $0.style == .roman })
        #expect(plan.ranges.contains { $0.startPageID == bodyStart && $0.style == .arabic && $0.startValue == 1 })
        // Round trip through storage.
        #expect(PrintedNumberingPlan.decode(plan.encoded(), pages: [Page]()) == plan)
        #expect(PrintedNumberingPlan.decode(Data("nope".utf8), pages: [Page]()) == nil)
        #expect(PrintedNumberingPlan.storedVersion(of: document.printedNumberingData) == PrintedNumberingPlan.currentVersion)
    }

    @Test func labelsFollowTheirPagesThroughReorders() {
        let (document, state) = numberedProject()
        // Move a front-matter page into the body: the body still starts on "body-1", which is now project page 2.
        let front2 = document.unwrappedPages.first { $0.plainText == "front-2" }!
        let body2 = document.unwrappedPages.first { $0.plainText == "body-2" }!
        state.applyReorder(of: [front2.persistentModelID], before: body2.persistentModelID)

        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == ["front-1", "body-1", "front-2", "body-2", "body-3", "body-4"])
        #expect(label(of: "front-1", in: document) == "i")
        #expect(label(of: "body-1", in: document) == "1")
        #expect(label(of: "front-2", in: document) == "2")
        #expect(label(of: "body-4", in: document) == "5")
    }

    @Test func insertingAndDeletingPagesKeepsCountingOnTheSamePage() async throws {
        let (document, state) = numberedProject()
        let context = container.mainContext

        // A page added at the very front becomes "i"; counting still starts on "body-1".
        for page in document.unwrappedPages { page.pageNumber += 1 }
        let cover = Page(pageNumber: 1, text: "cover", imageData: nil)
        cover.document = document
        document.pages?.append(cover)
        document.totalPages += 1
        TextExportCacheService.shiftEntries(from: 1, by: 1, in: document)
        TextExportCacheService.replaceEntries(for: [cover], in: document)
        state.refreshPageOrder()
        #expect(label(of: "cover", in: document) == "i")
        #expect(label(of: "front-2", in: document) == "iii")
        #expect(label(of: "body-1", in: document) == "1")

        // Deleting a front-matter page doesn't move the start of counting either.
        state.deletePage(document.unwrappedPages.first { $0.plainText == "front-1" }!, modelContext: context)
        #expect(label(of: "front-2", in: document) == "ii")
        #expect(label(of: "body-1", in: document) == "1")
        #expect(label(of: "body-4", in: document) == "4")

        // Deleting the page counting starts on hands the start to the page that takes its place.
        state.deletePage(document.unwrappedPages.first { $0.plainText == "body-1" }!, modelContext: context)
        #expect(label(of: "body-2", in: document) == "1")
        #expect(label(of: "body-4", in: document) == "3")
        #expect(label(of: "front-2", in: document) == "ii")
    }

    /// Without its front matter the body starts on the first page, where the front matter's range is also "from the first page of the project". The body's range stands, in whichever order the two were made.
    @Test(arguments: [true, false])
    func theBodyKeepsCountingWhenItsFrontMatterIsGone(bodyFirst: Bool) throws {
        let document = Fixtures.makeProject(texts: ["front", "body-1", "body-2", "body-3"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        if bodyFirst { PageNumbering.startNumbering(at: pages[1], style: .arabic, in: document) }
        PageNumbering.startNumbering(at: pages[0], style: .roman, in: document)
        if !bodyFirst { PageNumbering.startNumbering(at: pages[1], style: .arabic, in: document) }
        #expect(pages.map(\.printedPageLabel) == ["i", "1", "2", "3"])

        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("numbering")))
        state.setupNavigation(for: document)
        state.deletePage(pages[0], modelContext: container.mainContext)

        #expect(Fixtures.sortedPages(of: document).map(\.printedPageLabel) == ["1", "2", "3"])
        #expect(document.pageLabels().printed == [1: "1", 2: "2", 3: "3"])
    }

    @Test func rangeWithMissingAnchorIsSkippedNotLost() throws {
        let (document, _) = numberedProject()
        var plan = try #require(document.printedNumbering)
        // An anchor that isn't in the project (its page hasn't synced yet, say).
        plan.ranges.append(PrintedNumberingRange(startPageID: UUID(), style: .arabic, startValue: 100))
        document.printedNumbering = plan
        #expect(label(of: "body-4", in: document) == "4")
        // …and it is still stored, so it applies once that page shows up.
        #expect(document.printedNumbering?.ranges.count == 3)
    }

    @Test func positionBasedPlansFromEarlierBuildsAreConverted() throws {
        let document = Fixtures.makeProject(texts: Array(repeating: "x", count: 10), in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        // What a schema-3 development build wrote: plan version 1, ranges by project page number.
        let legacy = """
        {"version":1,"ranges":[{"id":"\(UUID().uuidString)","startPage":1,"style":"roman","startValue":1},{"id":"\(UUID().uuidString)","startPage":4,"style":"arabic","startValue":1}]}
        """
        document.printedNumberingData = Data(legacy.utf8)
        #expect(PrintedNumberingPlan.storedVersion(of: document.printedNumberingData) == 1)

        // Read as-is…
        #expect(pages[0].printedPageLabel == "i")
        #expect(pages[3].printedPageLabel == "1")
        #expect(pages[9].printedPageLabel == "7")

        // …and rewritten in the page-anchored form by the launch maintenance.
        #expect(ProjectMaintenance.migratePrintedNumbering(of: document))
        #expect(PrintedNumberingPlan.storedVersion(of: document.printedNumberingData) == PrintedNumberingPlan.currentVersion)
        #expect(document.printedNumbering?.ranges.contains { $0.startPageID == pages[3].uuid } == true)
        #expect(pages[9].printedPageLabel == "7")
        #expect(!ProjectMaintenance.migratePrintedNumbering(of: document)) // idempotent
    }

    // MARK: Unnumbered pages

    @Test func anUnnumberedPageIsLeftOutOfTheCount() {
        // Body from page 1; page 3 is a plate with no number: 1, 2, –, 3, 4.
        var plan = ResolvedPrintedNumbering(ranges: [ResolvedPrintedNumbering.Range(startPage: 1, style: .arabic, startValue: 1)], unnumberedPages: [3])
        #expect((1...5).map { plan.label(forProjectPage: $0) } == ["1", "2", nil, "3", "4"])
        #expect(plan.labels(pageCount: 5) == [1: "1", 2: "2", 4: "3", 5: "4"])

        // Two in a row, and the first page of a range: the count starts on the first page that has a number.
        plan = ResolvedPrintedNumbering(ranges: [ResolvedPrintedNumbering.Range(startPage: 2, style: .roman, startValue: 1)], unnumberedPages: [2, 3])
        #expect((1...5).map { plan.label(forProjectPage: $0) } == [nil, nil, nil, "i", "ii"])
        #expect(plan.labels(pageCount: 5) == [4: "i", 5: "ii"])
    }

    @Test func unnumberedMarksAreStoredByPageAndFollowIt() throws {
        let (document, state) = numberedProject()
        let plate = try #require(document.unwrappedPages.first { $0.plainText == "body-2" })

        PageNumbering.setUnnumbered(true, page: plate, in: document)
        #expect(PageNumbering.isMarkedUnnumbered(plate, in: document))
        #expect(label(of: "body-1", in: document) == "1")
        #expect(label(of: "body-2", in: document) == nil)
        #expect(label(of: "body-3", in: document) == "2")
        #expect(label(of: "body-4", in: document) == "3")

        // It survives being stored and read back…
        let stored = try #require(document.printedNumbering)
        #expect(PrintedNumberingPlan.decode(stored.encoded(), pages: [Page]()) == stored)

        // …and moves with the page: after moving it down one, the page that took its place is numbered.
        state.movePage(plate, by: 1)
        #expect(label(of: "body-3", in: document) == "2")
        #expect(label(of: "body-2", in: document) == nil)
        #expect(label(of: "body-4", in: document) == "3")

        // Deleting the page drops the mark with it.
        state.deletePage(plate, modelContext: container.mainContext)
        #expect(document.printedNumbering?.unnumberedPageIDs.isEmpty == true)
        #expect(label(of: "body-4", in: document) == "3")

        PageNumbering.setUnnumbered(false, page: try #require(document.unwrappedPages.first), in: document)
        #expect(document.printedNumbering != nil)
    }

    @Test func markingAPageUnnumberedInAnUnnumberedProjectTurnsNumberingOn() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)

        PageNumbering.setUnnumbered(true, page: pages[1], in: document)

        #expect(pages.map(\.printedPageLabel) == ["1", nil, "2"])
    }

    // MARK: Quick edits

    @Test func quickEditsStartRangesOnThePage() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c", "d", "e", "f"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)

        // "Start numbers here" on the third page: the pages before it have no number yet.
        PageNumbering.startNumbering(at: pages[2], style: .arabic, in: document)
        #expect(pages.map(\.printedPageLabel) == [nil, nil, "1", "2", "3", "4"])

        // Roman numerals from the first page: anchored to "the first page of the project", not to that page.
        PageNumbering.startNumbering(at: pages[0], style: .roman, in: document)
        #expect(pages.map(\.printedPageLabel) == ["i", "ii", "1", "2", "3", "4"])
        #expect(document.printedNumbering?.ranges.contains { $0.startPageID == nil && $0.style == .roman } == true)

        // "This page is printed 41" counts on from there.
        #expect(PageNumbering.setPrintedLabel("41", for: pages[4], in: document))
        #expect(pages.map(\.printedPageLabel) == ["i", "ii", "1", "2", "41", "42"])

        // Digits are digits, a Roman numeral is Roman; anything else changes nothing, and is reported.
        PageNumbering.setPrintedLabel("xii", for: pages[1], in: document)
        #expect(pages.map(\.printedPageLabel) == ["i", "xii", "1", "2", "41", "42"])
        PageNumbering.setPrintedLabel(" 7 ", for: pages[3], in: document)
        #expect(pages[3].printedPageLabel == "7")
        for refused in ["seven", "A-3", "12a", "IIII", "0", " ", ""] {
            #expect(!PageNumbering.setPrintedLabel(refused, for: pages[3], in: document), "\(refused)")
            #expect(pages[3].printedPageLabel == "7")
        }

        // Starting a range on a page replaces the one that started there, and un-marks the page.
        PageNumbering.setUnnumbered(true, page: pages[2], in: document)
        #expect(pages[2].printedPageLabel == nil)
        PageNumbering.startNumbering(at: pages[2], style: .arabic, startValue: 5, in: document)
        #expect(pages[2].printedPageLabel == "5")
        #expect(document.printedNumbering?.ranges.filter { $0.startPageID == pages[2].uuid }.count == 1)
    }

    // MARK: What a page is called

    @Test func aPageGoesByItsPrintedNumberOnceThereIsNumbering() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c", "d"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)

        // No numbering: the page's place in the project.
        var labels = document.pageLabels()
        #expect(!labels.isNumbered)
        #expect(labels[2] == .plain(number: 2, total: 4))
        #expect(labels[2].short == "Page 2")
        #expect(labels[2].full == "Page 2 of 4")
        #expect(pages[1].displayLabel == labels[2])

        // Roman front matter, an unnumbered page, the body from page 4.
        PageNumbering.startNumbering(at: pages[0], style: .roman, in: document)
        PageNumbering.setUnnumbered(true, page: pages[2], in: document)
        PageNumbering.startNumbering(at: pages[3], style: .arabic, in: document)
        labels = document.pageLabels()
        #expect(labels.isNumbered)
        #expect(labels[2] == .printed("ii", number: 2, total: 4))
        #expect(labels[2].short == "Page ii")
        #expect(labels[2].full == "Page ii")
        #expect(labels[2].importOrder == "Import Page 2 of 4")
        // A page the numbering leaves out falls back to its place in the import, said so it can't be taken for a printed number.
        #expect(labels[3] == .unnumbered(number: 3, total: 4))
        #expect(labels[3].short == "Import Page 3 of 4")
        #expect(labels[4].short == "Page 1")
        #expect(document.pageLabels().printed == [1: "i", 2: "ii", 4: "1"])
    }

    /// A page asked by itself, and a list that has the pages in order already, name them like everything else does. Also while the project is larger than what has arrived of it.
    @Test func aPageIsCalledTheSameWhoeverAsks() {
        let document = Fixtures.makeProject(texts: ["a", "b", "c"], in: container.mainContext)
        document.totalPages = 9
        let pages = Fixtures.sortedPages(of: document)
        func check() {
            let labels = document.pageLabels()
            #expect(document.pageLabels(of: pages) == labels && labels.total == 9)
            #expect(pages.map(\.displayLabel) == pages.map { labels[$0.pageNumber] })
        }
        check()
        PageNumbering.startNumbering(at: pages[1], style: .arabic, startValue: 5, in: document)
        check()
        document.usesDetectedPageNumbers = true
        pages[0].printedNumber = "xi"
        pages[2].printedNumber = "13"
        check()
        // A plan that can't be read is no numbering.
        document.usesDetectedPageNumbers = false
        document.printedNumberingData = Data("no plan".utf8)
        check()
    }

    /// A page number is a name: 1234, never 1,234 — whatever the language puts between thousands.
    @Test func pageNumbersHaveNoThousandsSeparator() {
        let plain = PageDisplayLabel.plain(number: 1234, total: 1500)
        #expect(plain.short.contains("1234"))
        #expect(plain.full.contains("1234") && plain.full.contains("1500"))
        let unnumbered = PageDisplayLabel.unnumbered(number: 1234, total: 1500)
        #expect(unnumbered.short.contains("1234") && unnumbered.short.contains("1500"))
        #expect(plain.bare == "1234" && unnumbered.bare == "1234")
        #expect(PageDisplayLabel.printed("vii", number: 7, total: 9).bare == "vii")
    }

    // MARK: The Page Numbering pane

    /// A plan the sheet's controls can't express (Roman numerals only) is previewed as it is and saved as it is.
    @Test func theSheetPreviewsThePlanItWouldSave() {
        let document = Fixtures.makeProject(texts: ["cover", "blank", "a", "b", "c"], in: container.mainContext)
        PageNumbering.startNumbering(at: Fixtures.sortedPages(of: document)[2], style: .roman, in: document)

        var draft = PageNumberingDraft(document: document)
        #expect((1...5).map { draft.plan.label(forProjectPage: $0) } == [nil, nil, "i", "ii", "iii"])
        #expect(!draft.hasUnsavedChanges)

        // Touching a control is what replaces it, and the preview follows.
        draft.startPage = 3
        #expect(draft.hasUnsavedChanges)
        #expect(draft.plan.label(forProjectPage: 3) == "1")
        // Back where it was: the stored plan again.
        draft.startPage = 1
        #expect(!draft.hasUnsavedChanges)
        #expect(draft.plan.label(forProjectPage: 3) == "i")
    }

    /// The page numbers in the sheet are those of the moment it opened: what is set on "page 3" belongs to the page that was the third then, wherever it is on Save.
    @Test func theSheetAnchorsToThePagesItWasOpenedWith() throws {
        let (document, _) = numberedProject()
        PageNumbering.setUnnumbered(true, page: try #require(document.unwrappedPages.first { $0.plainText == "body-3" }), in: document)
        var draft = PageNumberingDraft(document: document)
        draft.startPage = 4 // "body-2"
        draft.startValue = 10

        // Two pages arrive at the front while the sheet is open.
        for page in document.unwrappedPages { page.pageNumber += 2 }
        for number in 1...2 {
            let page = Page(pageNumber: number, text: "new-\(number)", imageData: nil)
            page.document = document
            document.pages?.append(page)
        }
        document.totalPages += 2
        document.printedNumbering = draft.planToStore(replacing: document.printedNumbering)

        #expect(label(of: "body-1", in: document) == "v")
        #expect(label(of: "body-2", in: document) == "10")
        #expect(label(of: "body-3", in: document) == nil)
        #expect(label(of: "body-4", in: document) == "11")
    }

    /// A range and a mark whose page hasn't arrived aren't in the sheet, and aren't lost by saving it.
    @Test func theSheetKeepsWhatBelongsToMissingPages() throws {
        let (document, _) = numberedProject()
        let missingStart = UUID(), missingPlate = UUID()
        var stored = try #require(document.printedNumbering)
        stored.ranges.append(PrintedNumberingRange(startPageID: missingStart, style: .arabic, startValue: 100))
        stored.unnumberedPageIDs = [missingPlate, try #require(document.unwrappedPages.first { $0.plainText == "body-4" }?.uuid)]
        document.printedNumbering = stored

        // Nothing changed: there is nothing to write.
        var draft = PageNumberingDraft(document: document)
        #expect(!draft.hasUnsavedChanges)

        // Only the marks cleared: the ranges stay to the letter, and so does the mark that wasn't shown.
        draft.unnumberedPages = []
        #expect(draft.hasUnsavedChanges)
        let unmarked = try #require(draft.planToStore(replacing: stored))
        #expect(unmarked.ranges == stored.ranges)
        #expect(unmarked.unnumberedPageIDs == [missingPlate])

        // The ranges changed: what the sheet couldn't show is carried over.
        draft.startValue = 7
        let renumbered = try #require(draft.planToStore(replacing: stored))
        #expect(renumbered.ranges.contains { $0.startPageID == missingStart && $0.startValue == 100 })
        #expect(renumbered.unnumberedPageIDs == [missingPlate])
        document.printedNumbering = renumbered
        #expect(label(of: "body-1", in: document) == "7")

        // Switched off: all of it goes.
        draft.isEnabled = false
        #expect(draft.hasUnsavedChanges)
        #expect(draft.planToStore(replacing: stored) == nil)
    }

    /// A number is typed digit by digit, and the first digits of one that is allowed can be less than is allowed.
    @Test func aTypedNumberIsBroughtWithinItsLimits() throws {
        let document = Fixtures.makeProject(texts: Array(repeating: "x", count: 60), in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        PageNumbering.startNumbering(at: pages[9], style: .arabic, in: document)
        PageNumbering.startNumbering(at: pages[29], style: .arabic, in: document)
        var draft = PageNumberingDraft(document: document)
        let id = try #require(draft.additionalRanges.first?.id)

        // "4", "41" on the way to page 41: left alone while it is typed.
        draft.enter(4, for: .rangeStartPage(id))
        #expect(draft[.rangeStartPage(id)] == 4)
        draft.enter(41, for: .rangeStartPage(id))
        draft.endTyping()
        #expect(draft[.rangeStartPage(id)] == 41)
        // Left at "4": the first page the range can begin on.
        draft.enter(4, for: .rangeStartPage(id))
        draft.endTyping()
        #expect(draft[.rangeStartPage(id)] == 11)

        // Too large is never let in: the preview counts up from it.
        draft.enter(.max, for: .startValue)
        #expect(draft.startValue == PageNumbering.maximumStartValue)
        draft.enter(0, for: .startValue)
        #expect(draft.startValue == 1)
        draft.enter(999, for: .startPage)
        #expect(draft.startPage == 60)
        // No page is left for the range then. What wasn't typed stays where it is, for when the start moves back.
        draft.endTyping()
        #expect(draft[.rangeStartPage(id)] == 11)
        draft.enter(70, for: .rangeStartPage(id))
        draft.endTyping()
        #expect(draft[.rangeStartPage(id)] == 60)
        #expect(!draft.isInEffect(draft.additionalRanges[0]))
    }

    /// Deleting 412 with Backspace goes by way of 41 and 4. An empty field is no number, and those weren't meant.
    @Test func anEmptiedFieldHasTheNumberItHadBefore() {
        let document = Fixtures.makeProject(texts: Array(repeating: "x", count: 60), in: container.mainContext)
        PageNumbering.startNumbering(at: Fixtures.sortedPages(of: document)[11], style: .arabic, in: document)
        var draft = PageNumberingDraft(document: document)
        #expect(draft.startPage == 12)
        draft.enter(1, for: .startPage)
        draft.clear(.startPage)
        #expect(draft.startPage == 12)
        // Emptied on the way to another number.
        draft.enter(1, for: .startPage)
        draft.clear(.startPage)
        draft.enter(3, for: .startPage)
        draft.enter(30, for: .startPage)
        draft.endTyping()
        #expect(draft.startPage == 30)
        // What was typed before counts once the typing has ended.
        draft.clear(.startPage)
        #expect(draft.startPage == 30)
    }

    /// A range the start of counting has moved past is marked as not in effect in the sheet, exactly when Save leaves it out.
    @Test func aRangeBeforeTheStartOfCountingIsNotInEffect() throws {
        let document = Fixtures.makeProject(texts: Array(repeating: "x", count: 12), in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        PageNumbering.startNumbering(at: pages[4], style: .arabic, in: document)
        PageNumbering.startNumbering(at: pages[7], style: .arabic, in: document)

        var draft = PageNumberingDraft(document: document)
        let appendix = try #require(draft.additionalRanges.first)
        #expect(appendix.startPage == 8)
        #expect(draft.isInEffect(appendix))
        for start in [8, 9] {
            draft.startPage = start
            #expect(!draft.isInEffect(appendix))
            #expect(draft.planToStore(replacing: document.printedNumbering)?.ranges.count { $0.style == .arabic } == 1)
        }
        // It is still there when the start moves back.
        draft.startPage = 6
        #expect(draft.isInEffect(appendix))
        #expect(draft.plan.label(forProjectPage: 8) == "1")
    }

    @Test func aStartValueNoBookHasIsKeptInRange() {
        // Nineteen digits typed into "Set Printed Page Number…" used to overflow where the labels count up from it.
        let range = PrintedNumberingRange(startPageID: nil, style: .arabic, startValue: .max)
        #expect(range.startValue == PageNumbering.maximumStartValue)
        #expect(ResolvedPrintedNumbering.Range(startPage: 1, style: .arabic, startValue: .max).startValue == PageNumbering.maximumStartValue)
        #expect(PrintedNumberingRange(startPageID: nil, style: .arabic, startValue: -4).startValue == 1)

        let plan = PrintedNumberingPlan(ranges: [range]).resolved(positions: [:])
        let labels = plan.labels(pageCount: 3)
        #expect(labels == [1: "999999", 2: "1000000", 3: "1000001"])
        #expect(plan.label(forProjectPage: 3) == "1000001")
    }
}

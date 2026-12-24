//
//  TextEditingTests.swift
//  MultiScanTests
//
//  PageTextController without a text view (programmatic edits still land in the model) and SmartCleanupModel's model-side edits.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Page text controller")
struct PageTextControllerTests {
    let container = Fixtures.container()

    @Test func programmaticEditsSaveToThePageAndCache() {
        let document = Fixtures.makeProject(texts: ["Line one\nLine two"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let controller = PageTextController(page: page)
        #expect(controller.wordCount == 4)
        #expect(controller.charCount == 17)
        #expect(controller.plainText == "Line one\nLine two")

        controller.removeLineBreaks()

        #expect(!controller.hasUnsavedChanges)
        #expect(page.plainText == "Line one Line two")
        #expect(page.attributedText.string == "Line one Line two")
        #expect(controller.attributedTextForExport.string == "Line one Line two")
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.first?.plainText == "Line one Line two")
    }

    @Test func removingFurnitureGoesThroughPerformEdit() {
        let text = "42\nChapter One\nBody"
        let document = Fixtures.makeProject(texts: [text], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let controller = PageTextController(page: page)

        controller.removeFurniture([Fixtures.furniture("42", onLine: 0, of: text)], actionName: "Remove Page Number")
        #expect(page.plainText == "Chapter One\nBody")

        controller.removeFurniture([Fixtures.furniture("Chapter One", onLine: 1, of: text)], actionName: "Remove Header")
        #expect(page.plainText == "Body")

        // No-op edits don't dirty the page
        let before = page.lastModified
        controller.removeFurniture([Fixtures.furniture("42", onLine: 0, of: text)], actionName: "Nothing")
        #expect(page.lastModified == before)
    }

    @Test func savedTextUsesTheStorageFont() {
        let document = Fixtures.makeProject(texts: ["Plain"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let controller = PageTextController(page: page)
        controller.removeLineBreaks() // no change → nothing saved
        #expect(!controller.hasUnsavedChanges)

        let font = page.attributedText.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont
        #expect(font?.fontName.hasPrefix("HelveticaNeue") == true)
    }
}

@Suite("Smart Cleanup edits")
struct SmartCleanupModelTests {
    let container = Fixtures.container()

    private let texts = [
        "1\nHeader\nBody one\nEnd one",
        "2\nHeader\nBody two\nEnd two",
        "3\nHeader\nBody three\nEnd three"
    ]

    /// The suggestions for a page, the way the model makes them.
    private func options(for document: Document, page: Int) throws -> [SmartCleanupOption] {
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        return SmartCleanupOption.options(from: DocumentStructure.analyze(cache), forPage: page, labels: document.pageLabels())
    }

    /// Applies `option` the way `ReviewView` does: with an analysis of the pages as they are now.
    @discardableResult
    private func apply(_ option: SmartCleanupOption, to document: Document, currentPageNumber: Int, liveController: PageTextController? = nil) async -> SmartCleanupChange? {
        let model = SmartCleanupModel(document: document)
        _ = await model.structure()
        // The analysis that follows is of no interest here, and mustn't outlive the test's store.
        defer { model.scheduleAnalysis(forPage: nil) }
        return model.apply(option, currentPageNumber: currentPageNumber, liveController: liveController)
    }

    @Test func aPageIsOfferedItsNumberItsHeaderAndTheProjectsNumbers() throws {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let options = try options(for: document, page: 2)
        #expect(options.map(\.label) == [
            "Remove page number (2) from this page",
            "Remove \"Header\" from this page",
            "Remove \"Header\" from pages 1–3",
            "Remove detected page numbers from the entire document"
        ])
        #expect(options.map { $0.pieces.keys.sorted() } == [[2], [2], [1, 2, 3], [1, 2, 3]])
        #expect(Set(options.map(\.id)).count == options.count)
        #expect(SmartCleanupOption.options(from: DocumentStructure(), forPage: 1, labels: document.pageLabels()).isEmpty)
    }

    /// In a project with printed numbering, "page 1" is the page printed 1. The option has to mean the same pages by it as the page list does.
    @Test func theRangeOfAHeaderIsNamedByThePrintedNumbers() throws {
        let document = Fixtures.makeProject(texts: ["Title page", "Contents of the book"] + texts, in: container.mainContext)
        PageNumbering.startNumbering(at: Fixtures.sortedPages(of: document)[2], style: .arabic, in: document)
        let option = try #require(try options(for: document, page: 4).first { $0.id.hasPrefix("headers-") })
        #expect(option.label == "Remove \"Header\" from pages 1–3")
        #expect(option.pieces.keys.sorted() == [3, 4, 5])
    }

    @Test func removingAPageNumberWithoutALiveEditorEditsTheModel() async throws {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let option = try #require(try options(for: document, page: 2).first)

        let change = try #require(await apply(option, to: document, currentPageNumber: 2))

        // The page on screen was rewritten, so its editor has to be made anew.
        let pages = Fixtures.sortedPages(of: document)
        #expect(change.covers(pages[1]))
        #expect(!change.covers(pages[0]))
        #expect(pages[1].plainText == "Header\nBody two\nEnd two")
        #expect(pages[0].plainText == texts[0])
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages[1].plainText == "Header\nBody two\nEnd two")
    }

    /// The editor of the page on screen gets the edit, so it can be undone there.
    @Test func editingTheCurrentPageGoesThroughItsEditor() async throws {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let controller = PageTextController(page: Fixtures.sortedPages(of: document)[1])
        let option = try options(for: document, page: 2)[1]

        #expect(await apply(option, to: document, currentPageNumber: 2, liveController: controller) == nil)
        #expect(controller.plainText == "2\nBody two\nEnd two")
        #expect(Fixtures.sortedPages(of: document)[1].plainText == "2\nBody two\nEnd two")
    }

    /// Only the pages that have the header are edited — not one that lies between them without it.
    @Test func rangeRemovalEditsEveryPageThatHasTheHeader() async throws {
        var texts = (1...6).map { "\($0)\nThe Great Book\n" + Fixtures.prose($0).joined(separator: "\n") }
        texts[2] = "3\n" + Fixtures.prose(3).joined(separator: "\n")
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let option = try #require(try options(for: document, page: 2).first { $0.label.hasPrefix("Remove \"The Great Book\" from pages") })
        #expect(option.pieces.keys.sorted() == [1, 2, 4, 5, 6])

        let change = try #require(await apply(option, to: document, currentPageNumber: 2))

        #expect(!change.covers(Fixtures.sortedPages(of: document)[2]))
        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == (1...6).map { "\($0)\n" + Fixtures.prose($0).joined(separator: "\n") })
        #expect(TextExportCacheService.loadFreshCache(from: document) != nil)
        // Nothing of it is on page 3, so page 3 isn't offered it.
        #expect(try options(for: document, page: 3).allSatisfy { !$0.label.contains("Great Book") })
    }

    @Test func removeAllPageNumbersSpansTheDocument() async throws {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let option = try #require(try options(for: document, page: 1).last)

        #expect(await apply(option, to: document, currentPageNumber: 1)?.pages.count == 3)
        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == [
            "Header\nBody one\nEnd one",
            "Header\nBody two\nEnd two",
            "Header\nBody three\nEnd three"
        ])
    }

    /// Turning pages costs nothing: the suggestions of another page come from the analysis that is there, at once. An edit makes a new one.
    @Test func onePageTurnNeedsNoNewAnalysis() async throws {
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let model = SmartCleanupModel(document: document)
        #expect(await model.structure() != nil)

        model.scheduleAnalysis(forPage: 2)
        #expect(model.options.first?.label == "Remove page number (2) from this page")
        #expect(!model.isAnalyzing)
        model.scheduleAnalysis(forPage: 3)
        #expect(model.options.first?.label == "Remove page number (3) from this page")
        model.scheduleAnalysis(forPage: 3, enabled: false)
        #expect(model.options.isEmpty)

        let page = Fixtures.sortedPages(of: document)[2]
        PageTextController(page: page).removeFurniture([Fixtures.furniture("3", onLine: 0, of: texts[2])], actionName: "")
        let structure = try #require(await model.structure())
        #expect(structure[page: 3]?.furniture.contains { $0.isPageNumber } == false)
    }
}

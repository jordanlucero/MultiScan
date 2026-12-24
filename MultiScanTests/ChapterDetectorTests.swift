//
//  ChapterDetectorTests.swift
//  MultiScanTests
//

import Foundation
import Testing
import SwiftData
@testable import MultiScan

@Suite("Chapter titles")
struct ChapterDetectorTests {
    let container = Fixtures.container()

    // Automatic chapter detection is on hold (see ChapterDetector.swift), so its tests are parked with it. They are kept, not deleted: they document what the heuristic detector was expected to do and come back with the feature.
    /*
    @Test func explicitChapterLines() {
        #expect(ChapterDetector.explicitChapterTitle(fromLine: "Chapter 7", nextLine: "The Return") == "Chapter 7: The Return")
        #expect(ChapterDetector.explicitChapterTitle(fromLine: "CHAPTER SEVEN", nextLine: "It was late.") == "CHAPTER SEVEN")
        #expect(ChapterDetector.explicitChapterTitle(fromLine: "Part II — Winter", nextLine: nil) == "Part II — Winter")
        #expect(ChapterDetector.explicitChapterTitle(fromLine: "XIV", nextLine: "A New Hope") == "XIV: A New Hope")
        #expect(ChapterDetector.explicitChapterTitle(fromLine: "Chapter books are great", nextLine: nil) == nil)
        #expect(ChapterDetector.explicitChapterTitle(fromLine: "He opened the part of the box", nextLine: nil) == nil)
    }

    @Test func detectsFromLinesAndHeaderRuns() {
        var pages: [ChapterDetector.PageInput] = []
        for number in 1...12 {
            var text = "Running Title\nBody of page \(number)\n\(number)"
            if number == 2 { text = "CHAPTER ONE\nThe Beginning\nBody\n2" }
            if number == 8 { text = "Chapter 2\nBody\n8" }
            pages.append(ChapterDetector.PageInput(pageNumber: number, plainText: text, visionTitle: number == 5 ? "Running Title" : nil))
        }
        let candidates = ChapterDetector.detect(pages: pages, cache: nil)
        #expect(candidates.map(\.pageNumber) == [2, 8])
        #expect(candidates[0].title == "CHAPTER ONE: The Beginning")
        #expect(candidates[0].source == .explicitLine)
    }

    @Test func headerRunsBecomeChaptersButBookTitlesDoNot() {
        // "The Book" is on every page (a running book title); "Part A" on pages 1–5, "Part B" on 6–10.
        let texts = (1...10).map { n in
            "The Book\n\(n <= 5 ? "Part A" : "Part B")\nBody line that is different on page \(n)\n\(n)"
        }
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let cache = TextExportCacheService.loadFreshCache(from: document)
        let inputs = Fixtures.sortedPages(of: document).map { ChapterDetector.PageInput(pageNumber: $0.pageNumber, plainText: $0.plainText, visionTitle: nil) }
        let candidates = ChapterDetector.detect(pages: inputs, cache: cache)
        #expect(candidates.map(\.pageNumber) == [1, 6])
        #expect(candidates.map(\.title) == ["Part A", "Part B"])
        #expect(!candidates.contains { $0.title == "The Book" })

        let changed = ChapterDetector.apply(to: document)
        #expect(changed == 2)
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages[0].sectionTitle == "Part A" && pages[0].sectionTitleIsAutomatic)
        #expect(pages[5].sectionTitle == "Part B")

        // A manual title survives re-detection.
        pages[5].sectionTitle = "My Part"
        pages[5].sectionTitleIsAutomatic = false
        ChapterDetector.apply(to: document)
        #expect(pages[5].sectionTitle == "My Part")
    }

    @Test func mergeCollapsesNeighborsAndPrefersStrongerSources() {
        let candidates = [
            ChapterDetector.Candidate(pageNumber: 3, title: "Header", source: .headerRun),
            ChapterDetector.Candidate(pageNumber: 3, title: "Chapter 1", source: .explicitLine),
            ChapterDetector.Candidate(pageNumber: 4, title: "Vision", source: .visionTitle),
            ChapterDetector.Candidate(pageNumber: 9, title: "Chapter 2", source: .explicitLine)
        ]
        let merged = ChapterDetector.merge(candidates)
        #expect(merged.map(\.pageNumber) == [3, 9])
        #expect(merged[0].title == "Chapter 1")
    }
    */

    @Test func titleSuggesterDossierIsCompact() async {
        let texts = ["THE GREAT BOOK\nby Someone\n\n1", "The Great Book\nChapter One\nBody\n2", "The Great Book\nMore body\n3", "The Great Book\nThe End\n4"]
        let document = Fixtures.makeProject(texts: texts, in: container.mainContext)
        let dossier = await ProjectTitleSuggester.completedDossier(from: ProjectTitleSuggester.evidence(for: document))
        #expect(dossier.firstPageLines.first == "THE GREAT BOOK")
        #expect(dossier.pageCount == 4)
        #expect(dossier.repeatedHeaders.contains("The Great Book"))
        let prompt = ProjectTitleSuggester.prompt(for: dossier)
        #expect(prompt.count <= 1800)
        #expect(prompt.contains("THE GREAT BOOK"))
        #expect(ProjectTitleSuggester.cleanTitle("“Untitled”") == "")
        #expect(ProjectTitleSuggester.cleanTitle("  \"The  Great Book\" ") == "The Great Book")
    }

    // MARK: Suggestions while renaming

    /// "Automatically title projects" governs the suggestions too; it is on until someone turns it off.
    @Test func nameSuggestionsFollowTheSetting() {
        let defaults = Fixtures.defaults("nameSuggestionsSetting")
        #expect(ProjectTitleSuggester.isEnabled(in: defaults))
        defaults.set(false, forKey: DefaultsKey.autoTitleProjects)
        #expect(!ProjectTitleSuggester.isEnabled(in: defaults))
    }

    /// While the model is still writing, its last name may be half a name and is held back; the rest are tidied, never repeated, and never the name the project already has.
    @Test func nameSuggestionsAreOfferedOnceTheyAreFinished() {
        let current = "Import May 10, 2026"
        #expect(ProjectTitleSuggester.suggestions(in: ["The Pioneer", "Can’t We All Li"], isComplete: false, excluding: current) == ["The Pioneer"])
        #expect(ProjectTitleSuggester.suggestions(in: ["The Pioneer"], isComplete: false, excluding: current).isEmpty)
        #expect(ProjectTitleSuggester.suggestions(in: ["The Pioneer"], isComplete: true, excluding: current) == ["The Pioneer"])

        let answer = ["\"The Pioneer\"", "the pioneer", "Untitled", "  Newspaper   Archive ", "THE PIONEER", "import may 10, 2026", "Whitman College", "One Too Many"]
        #expect(ProjectTitleSuggester.suggestions(in: answer, isComplete: true, excluding: current) == ["The Pioneer", "Newspaper Archive", "Whitman College"])
        #expect(ProjectTitleSuggester.suggestions(in: ["The Pioneer", "Newspaper Archive"], isComplete: true, excluding: "the pioneer") == ["Newspaper Archive"])
    }

    /// A name written all in capitals, or all in lower case, is put in title case; anything else is taken as meant.
    @Test func aNameInOneCaseIsPutInTitleCase() {
        #expect(ProjectTitleSuggester.cleanTitle("THE WIND IN THE WILLOWS") == "The Wind in the Willows")
        #expect(ProjectTitleSuggester.cleanTitle("the wind in the willows") == "The Wind in the Willows")
        #expect(ProjectTitleSuggester.cleanTitle("KX-450 OWNER'S MANUAL") == "KX-450 Owner's Manual")
        #expect(ProjectTitleSuggester.cleanTitle("A WELL-KNOWN TALE OF") == "A Well-Known Tale Of")
        #expect(ProjectTitleSuggester.cleanTitle("NASA") == "NASA")
        #expect(ProjectTitleSuggester.cleanTitle("WARRANTY") == "Warranty")
        #expect(ProjectTitleSuggester.cleanTitle("The Pioneer") == "The Pioneer")
        #expect(ProjectTitleSuggester.cleanTitle("iPhone User Guide") == "iPhone User Guide")
        #expect(ProjectTitleSuggester.cleanTitle("書類 2026") == "書類 2026")
        #expect(ProjectTitleSuggester.cleanTitle("Can't We All Live In The Same House ?") == "Can't We All Live In The Same House?")
        // Roman numerals stay numerals, whichever case they came in; words that only look like one don't become one.
        #expect(ProjectTitleSuggester.cleanTitle("HISTORY OF WORLD WAR II") == "History of World War II")
        #expect(ProjectTitleSuggester.cleanTitle("history of world war ii") == "History of World War II")
        #expect(ProjectTitleSuggester.cleanTitle("HENRY VIII'S WIVES (PART IV)") == "Henry VIII's Wives (Part IV)")
        #expect(ProjectTitleSuggester.cleanTitle("THE GREAT MIX") == "The Great Mix")
        #expect(ProjectTitleSuggester.cleanTitle("THE POETRY OF LI BAI") == "The Poetry of Li Bai")
        #expect(ProjectTitleSuggester.cleanTitle("LIV AND INGMAR") == "Liv and Ingmar")
        #expect(ProjectTitleSuggester.cleanTitle("L'AMOUR IN XI'AN") == "L'amour in Xi'an")
        // A subtitle begins after a colon.
        #expect(ProjectTitleSuggester.cleanTitle("CHAPTER III: THE WILD WOOD") == "Chapter III: The Wild Wood")
    }

    /// Quotation marks go when they enclose the whole name, and stay when they are part of it.
    @Test func onlyEnclosingQuotationMarksAreRemoved() {
        #expect(ProjectTitleSuggester.cleanTitle("“The Pioneer”") == "The Pioneer")
        #expect(ProjectTitleSuggester.cleanTitle("'Can't We All Live Here'") == "Can't We All Live Here")
        #expect(ProjectTitleSuggester.cleanTitle("\"“The Pioneer”\"") == "The Pioneer")
        #expect(ProjectTitleSuggester.cleanTitle("« Les Misérables »") == "Les Misérables")
        #expect(ProjectTitleSuggester.cleanTitle("The Story of “O”") == "The Story of “O”")
        #expect(ProjectTitleSuggester.cleanTitle("“A” Is for “Alibi”") == "“A” Is for “Alibi”")
        #expect(ProjectTitleSuggester.cleanTitle("'Tis Pity She's a Whore") == "'Tis Pity She's a Whore")
        #expect(ProjectTitleSuggester.cleanTitle("\"").isEmpty)
    }

    /// A number that is still in a running header's title belongs to it.
    @Test func aRunningHeadersOwnNumberIsKept() {
        #expect(ChapterDetector.cleanedTitle("  FAHRENHEIT   451 ") == "FAHRENHEIT 451")
        #expect(ChapterDetector.cleanedTitle("Chapter 3") == "Chapter 3")
        #expect(ChapterDetector.cleanedTitle(String(repeating: "a", count: 90)).count == 80)
    }

    /// Names are handed over one by one, so what was offered for a shorter answer must still open the list for a longer one.
    @Test func aLongerAnswerOnlyAddsNames() {
        let whole = ["The Pioneer", "the pioneer", "Can’t We All Live in the Same House?", "", "Newspaper Archive", "Whitman College"]
        var offered: [String] = []
        for count in 0...whole.count {
            let now = ProjectTitleSuggester.suggestions(in: Array(whole.prefix(count)), isComplete: false, excluding: "Scans")
            #expect(Array(now.prefix(offered.count)) == offered)
            offered = now
        }
        #expect(offered.count <= ProjectTitleSuggester.maximumSuggestions)
    }

    /// The request for several names closes with its own instruction, however much evidence there is.
    @Test func theSuggestionsPromptKeepsItsInstruction() {
        var dossier = ProjectTitleSuggester.Dossier()
        dossier.pageCount = 300
        dossier.firstPageLines = Array(repeating: String(repeating: "A long line of a title page. ", count: 6), count: 8)
        dossier.repeatedHeaders = Array(repeating: String(repeating: "Running header ", count: 6), count: 6)
        let prompt = ProjectTitleSuggester.prompt(for: dossier, instruction: ProjectTitleSuggester.suggestionsInstruction)
        #expect(prompt.hasSuffix(ProjectTitleSuggester.suggestionsInstruction))
        #expect(prompt.count <= 1800)
        #expect(ProjectTitleSuggester.prompt(for: dossier).hasSuffix(ProjectTitleSuggester.titleInstruction))
    }

    // MARK: How the model is asked (the Debug requests)

    /// What ships: each request's standard, which closes the prompt exactly as before the requests could be edited.
    @Test func theStandardRequestsAreWhatAReleaseBuildAsksWith() {
        let title = ProjectTitleSuggester.Request.standard(for: .automaticTitle)
        let names = ProjectTitleSuggester.Request.standard(for: .renameSuggestions)
        #expect(title.instructions == ProjectTitleSuggester.titleSessionInstructions)
        #expect(names.instructions == ProjectTitleSuggester.suggestionsSessionInstructions)
        #expect(title.options == .guidedStandard)
        #expect(title.includesSchemaInPrompt)
        #expect(title.minimumConfidence == 55)

        var dossier = ProjectTitleSuggester.Dossier()
        dossier.pageCount = 4
        dossier.firstPageLines = ["THE GREAT BOOK"]
        #expect(ProjectTitleSuggester.prompt(for: dossier, instruction: "\n" + title.closingInstruction) == ProjectTitleSuggester.prompt(for: dossier))
        #expect(ProjectTitleSuggester.prompt(for: dossier, instruction: "\n" + names.closingInstruction) == ProjectTitleSuggester.prompt(for: dossier, instruction: ProjectTitleSuggester.suggestionsInstruction))
    }

    /// An edited request is stored per feature and is what the next request is asked with; the standard is stored as nothing at all.
    @Test func anEditedRequestIsStoredForItsOwnFeature() {
        let defaults = Fixtures.defaults("titleRequests")
        #expect(ProjectTitleSuggester.Request.stored(for: .automaticTitle, defaults: defaults) == .standard(for: .automaticTitle))

        var edited = ProjectTitleSuggester.Request.standard(for: .automaticTitle)
        edited.instructions = "Name the document."
        edited.options.sampling = .topK
        edited.options.temperature = 0.4
        edited.includesSchemaInPrompt = false
        edited.minimumConfidence = 80
        ProjectTitleSuggester.Request.store(edited, for: .automaticTitle, defaults: defaults)
        #expect(ProjectTitleSuggester.Request.stored(for: .automaticTitle, defaults: defaults) == edited)
        // Tests are a Debug build, where what is stored is what is asked with.
        #expect(ProjectTitleSuggester.Request.current(for: .automaticTitle, defaults: defaults) == edited)
        // The other feature has its own.
        #expect(ProjectTitleSuggester.Request.stored(for: .renameSuggestions, defaults: defaults) == .standard(for: .renameSuggestions))

        ProjectTitleSuggester.Request.store(.standard(for: .automaticTitle), for: .automaticTitle, defaults: defaults)
        #expect(defaults.object(forKey: ProjectTitleSuggester.Feature.automaticTitle.defaultsKey) == nil)
    }

    /// A request stored by a build with other fields keeps what the two have in common, and the standard for the rest.
    @Test func aRequestStoredByAnotherBuildKeepsWhatItHasInCommon() {
        let defaults = Fixtures.defaults("titleRequests")
        defaults.set(Data(#"{"closingInstruction":"Answer in one line.","minimumConfidence":250,"tone":"formal","options":{"sampling":"sideways","topK":7}}"#.utf8), forKey: ProjectTitleSuggester.Feature.renameSuggestions.defaultsKey)
        let request = ProjectTitleSuggester.Request.stored(for: .renameSuggestions, defaults: defaults)
        #expect(request.closingInstruction == "Answer in one line.")
        #expect(request.instructions == ProjectTitleSuggester.suggestionsSessionInstructions)
        #expect(request.minimumConfidence == 100)
        #expect(request.options.topK == 7)
        #expect(request.options.sampling == .greedy)
        // Nonsense where a request should be: the standard.
        defaults.set(Data("not a request".utf8), forKey: ProjectTitleSuggester.Feature.renameSuggestions.defaultsKey)
        #expect(ProjectTitleSuggester.Request.stored(for: .renameSuggestions, defaults: defaults) == .standard(for: .renameSuggestions))
    }

    /// The confidence bar is the request's.
    @Test func aTitleIsUsedOnlyAboveTheRequestsConfidence() {
        var request = ProjectTitleSuggester.Request.standard(for: .automaticTitle)
        let answer = ProjectTitleSuggester.TitleAnswer(rawTitle: "THE GREAT BOOK", title: "The Great Book", confidence: 60)
        #expect(ProjectTitleSuggester.accepted(answer, request: request) == "The Great Book")
        request.minimumConfidence = 75
        #expect(ProjectTitleSuggester.accepted(answer, request: request) == nil)
        // Nothing usable is never a title, however sure the model says it is.
        #expect(ProjectTitleSuggester.accepted(ProjectTitleSuggester.TitleAnswer(rawTitle: "Untitled", title: "", confidence: 100), request: request) == nil)
    }

    /// The real thing, where Apple Intelligence is available: the standard request names a book whose title is on its first page and in its running header.
    @Test(.enabled(if: ProjectTitleSuggester.isModelAvailable), .timeLimit(.minutes(5)))
    func theSystemModelTitlesABook() async throws {
        var dossier = ProjectTitleSuggester.Dossier()
        dossier.pageCount = 212
        dossier.firstPageLines = ["THE WIND IN THE WILLOWS", "by Kenneth Grahame", "Methuen & Co.", "London"]
        dossier.secondPageLines = ["The Wind in the Willows", "CHAPTER I", "THE RIVER BANK"]
        dossier.visionTitles = ["THE WIND IN THE WILLOWS"]
        dossier.repeatedHeaders = ["The Wind in the Willows"]
        dossier.chapterTitles = ["The River Bank", "The Open Road"]
        // The standard request, never the default argument: that is this machine's Debug setting.
        let request = ProjectTitleSuggester.Request.standard(for: .automaticTitle)
        let answer = try #require(try await ProjectTitleSuggester.titleAnswer(from: dossier, request: request))
        #expect(answer.title.localizedCaseInsensitiveContains("Wind in the Willows"), "answered \(answer.rawTitle) (\(answer.confidence))")
        #expect((0...100).contains(answer.confidence))
        #expect(answer.inputTokens > 0)
        // Nothing to go on: nothing is asked.
        #expect(try await ProjectTitleSuggester.titleAnswer(from: ProjectTitleSuggester.Dossier(), request: request) == nil)
    }

    /// A project with nothing to go on gets no suggestions, and the stream ends — with or without the model on this machine.
    @Test func aProjectWithoutTextGetsNoSuggestions() async {
        let document = Fixtures.makeProject(named: "Blank Scans", texts: [""], in: container.mainContext)
        let evidence = ProjectTitleSuggester.evidence(for: document)
        var names: [String] = []
        for await name in ProjectTitleSuggester.titleSuggestions(from: evidence, excluding: document.name, request: .standard(for: .renameSuggestions)) {
            names.append(name)
        }
        #expect(names.isEmpty)
    }

    /// The real thing, where Apple Intelligence is available: a scanned book's names come from the system model, one to three of them, none repeated, none the name it already has.
    @Test(.enabled(if: ProjectTitleSuggester.isModelAvailable), .timeLimit(.minutes(5)))
    func theSystemModelSuggestsNames() async {
        let texts = [
            "THE WIND IN THE WILLOWS\nby Kenneth Grahame\n\nMethuen & Co.\nLondon",
            "The Wind in the Willows\nCHAPTER I\nTHE RIVER BANK\nThe Mole had been working very hard all the morning, spring-cleaning his little home.\n2",
            "The Wind in the Willows\nFirst with brooms, then with dusters; then on ladders and steps and chairs, with a brush and a pail of whitewash.\n3",
            "The Wind in the Willows\nSpring was moving in the air above and in the earth below and around him.\n4"
        ]
        let document = Fixtures.makeProject(named: "Import May 10, 2026", texts: texts, in: container.mainContext)
        let evidence = ProjectTitleSuggester.evidence(for: document)
        var names: [String] = []
        for await name in ProjectTitleSuggester.titleSuggestions(from: evidence, excluding: document.name, request: .standard(for: .renameSuggestions)) {
            names.append(name)
        }
        #expect((1...ProjectTitleSuggester.maximumSuggestions).contains(names.count))
        #expect(Set(names.map { $0.lowercased() }).count == names.count)
        #expect(!names.contains(document.name))
        #expect(names.first?.localizedCaseInsensitiveContains("Wind in the Willows") == true)
    }

    // MARK: Where the suggestions go

    /// Under the field when there is room; above it when the bottom edge — or the keyboard — is too close; and never past the sides.
    @Test func suggestionsGoUnderTheFieldOrAboveIt() {
        let size = CGSize(width: 240, height: 110)
        let container = CGSize(width: 400, height: 600)
        let gap = RenameSuggestionPlacement.gap
        let margin = RenameSuggestionPlacement.margin

        let high = CGRect(x: 60, y: 200, width: 180, height: 22)
        let under = RenameSuggestionPlacement.origin(for: size, beside: high, in: container)
        #expect(under.y == high.maxY + gap)
        #expect(under.x == high.minX - RenameSuggestionPlacement.leadingOutset)

        let low = CGRect(x: 60, y: 520, width: 180, height: 22)
        let over = RenameSuggestionPlacement.origin(for: size, beside: low, in: container)
        #expect(over.y + size.height == low.minY - gap)

        // One name so far, with room under the field for it but not for three: above from the start, sitting on the field.
        let middling = CGRect(x: 60, y: 470, width: 180, height: 22)
        let one = CGSize(width: 240, height: 34)
        #expect(RenameSuggestionPlacement.origin(for: one, beside: middling, in: container).y == middling.maxY + gap)
        let early = RenameSuggestionPlacement.origin(for: one, reserving: 110, beside: middling, in: container)
        #expect(early.y + one.height == middling.minY - gap)

        // No room either way: under it, as usual.
        let cramped = RenameSuggestionPlacement.origin(for: size, beside: CGRect(x: 60, y: 60, width: 180, height: 22), in: CGSize(width: 400, height: 150))
        #expect(cramped.y == 82 + gap)

        // A field near the trailing edge: the capsules move in until they fit.
        let trailing = RenameSuggestionPlacement.origin(for: size, beside: CGRect(x: 300, y: 200, width: 90, height: 22), in: container)
        #expect(trailing.x + size.width == container.width - margin)
        // A field at the very leading edge: the margin is kept.
        let leading = RenameSuggestionPlacement.origin(for: size, beside: CGRect(x: 2, y: 200, width: 90, height: 22), in: container)
        #expect(leading.x == margin)
    }
}

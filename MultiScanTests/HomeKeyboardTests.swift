//
//  HomeKeyboardTests.swift
//  MultiScanTests
//
//  Home without a pointer: going from card to card with the arrow keys, choosing several projects one by one (Space, and VoiceOver's Select), moving a project in the order to combine or export, going through the suggested names with the arrow keys, and what VoiceOver says a search found.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Home from the keyboard")
struct HomeKeyboardTests {
    let container = Fixtures.container()

    private func makeProjects(_ names: [String]) -> [Document] {
        names.map { Fixtures.makeProject(named: $0, texts: ["\($0) text"], in: container.mainContext) }
    }

    /// What Space on a card and the card's Select command do.
    @Test func projectsAreSelectedOneByOne() {
        let documents = makeProjects(["A", "B", "C"])
        let home = HomeSelectionContext(selection: ProjectSelection(), documents: documents, geometry: ProjectGridGeometry(), actions: ProjectSelectionActions())

        home.choose(documents[2], modifiers: .command)
        home.choose(documents[0], modifiers: .command)
        #expect(home.selectedDocuments.map(\.name) == ["A", "C"])
        #expect(home.showsSelectionMenu(for: documents[0]))

        home.choose(documents[2], modifiers: .command)
        #expect(home.selectedDocuments.map(\.name) == ["A"])
    }

    @Test func arrowKeysFollowTheGrid() {
        // 0 1 2 | 3 4 5 | 6 7
        let grid = ProjectGridArrangement(count: 8, columns: 3)
        #expect(grid.destination(from: 1, .down) == 4)
        #expect(grid.destination(from: 4, .up) == 1)
        #expect(grid.destination(from: 2, .next) == 3)
        #expect(grid.destination(from: 3, .previous) == 2)
        // Nothing right below, but there is a row: its last card.
        #expect(grid.destination(from: 5, .down) == 7)
        // The edges.
        #expect(grid.destination(from: 6, .down) == nil)
        #expect(grid.destination(from: 1, .up) == nil)
        #expect(grid.destination(from: 0, .previous) == nil)
        #expect(grid.destination(from: 7, .next) == nil)

        // One column, one row, nothing.
        #expect(ProjectGridArrangement(count: 3, columns: 1).destination(from: 1, .down) == 2)
        #expect(ProjectGridArrangement(count: 3, columns: 5).destination(from: 1, .down) == nil)
        #expect(ProjectGridArrangement(count: 0, columns: 3).destination(from: 0, .next) == nil)
        // A project that has left the list since.
        #expect(grid.destination(from: 8, .up) == nil)
    }

    /// Imports that have no project yet take up the first places.
    @Test func arrowKeysPassPlaceholdersBy() {
        // – – 0 | 1 2 3 | 4
        let grid = ProjectGridArrangement(placeholders: 2, count: 5, columns: 3)
        #expect(grid.destination(from: 0, .down) == 3)
        #expect(grid.destination(from: 3, .up) == 0)
        // Below a placeholder: the first project of that row.
        #expect(grid.destination(from: 1, .up) == 0)
        #expect(grid.destination(from: 0, .previous) == nil)
        #expect(grid.destination(from: 0, .next) == 1)

        // – – – | 0 1
        #expect(ProjectGridArrangement(placeholders: 3, count: 2, columns: 3).destination(from: 1, .up) == nil)
    }

    /// Against what the grid does with cards of 200 to 260 points and 24 between them.
    @Test(arguments: [(200, 1), (423, 1), (424, 2), (647, 2), (648, 3), (871, 3), (872, 4), (1096, 5), (2000, 9)])
    func columnsAreCountedFromWhatWasMeasured(gridWidth: Int, columns: Int) {
        let width = CGFloat(gridWidth)
        let cardWidth = min(260, (width - CGFloat(columns - 1) * 24) / CGFloat(columns))
        #expect(ProjectGridArrangement.columnCount(gridWidth: width, cardWidth: cardWidth, spacing: 24) == columns)
        #expect(ProjectGridArrangement.columnCount(gridWidth: 0, cardWidth: 0, spacing: 24) == 1)
    }

    @Test func arrowKeysThatComeFasterThanCardsGoOnFromTheOneAskedFor() {
        let ids = makeProjects(["A", "B", "C"]).map(\.persistentModelID)
        let focus = ProjectGridFocus()
        #expect(focus.current == nil)
        focus.cardHasFocus(ids[0])
        focus.request(ids[1])
        focus.request(ids[2])
        #expect(focus.current == ids[2])

        // B gets there after C was asked for.
        focus.cardHasFocus(ids[1])
        #expect(focus.current == ids[2])

        focus.cardHasFocus(ids[2])
        #expect(focus.requested == nil)
        #expect(focus.current == ids[2])

        // Its name is edited: the arrow keys are the field's.
        focus.focusIsInsideACard()
        #expect(focus.current == nil)
    }

    @Test func aProjectMovesInTheOrder() {
        var projects = makeProjects(["A", "B", "C"])
        let a = projects[0].persistentModelID

        projects.move(a, by: 1)
        #expect(projects.map(\.name) == ["B", "A", "C"])
        projects.move(a, by: 1)
        #expect(projects.map(\.name) == ["B", "C", "A"])
        // At the end it stays.
        projects.move(a, by: 1)
        #expect(projects.map(\.name) == ["B", "C", "A"])
        projects.move(projects[0].persistentModelID, by: -1)
        #expect(projects.map(\.name) == ["B", "C", "A"])

        // One that has left the list moves nothing.
        projects.removeLast()
        projects.move(a, by: -1)
        #expect(projects.map(\.name) == ["B", "C"])
    }

    @Test func arrowKeysStepThroughTheSuggestedNames() {
        var steps = RenameSuggestionSteps()
        let titles = ["One", "Two"]

        // Nothing above what was typed.
        #expect(steps.step(-1, from: "Typed", through: titles) == nil)
        #expect(steps.step(1, from: "Typed", through: titles) == "One")
        #expect(steps.step(1, from: "One", through: titles) == "Two")
        #expect(steps.step(1, from: "Two", through: titles) == nil)
        // And back to what was typed.
        #expect(steps.step(-1, from: "Two", through: titles) == "One")
        #expect(steps.step(-1, from: "One", through: titles) == "Typed")

        // A name that was typed on is what was typed from then on.
        #expect(steps.step(1, from: "Typed", through: titles) == "One")
        #expect(steps.step(1, from: "One more", through: titles) == "One")
        #expect(steps.step(-1, from: "One", through: titles) == "One more")
    }

    @Test func aNameThatArrivesLaterIsTheNextStep() {
        var steps = RenameSuggestionSteps()
        #expect(steps.step(1, from: "", through: ["One"]) == "One")
        #expect(steps.step(1, from: "One", through: ["One"]) == nil)
        #expect(steps.step(1, from: "One", through: ["One", "Two"]) == "Two")
        // The names of another rename.
        #expect(steps.step(1, from: "Other", through: ["Three"]) == "Three")
        #expect(steps.step(-1, from: "Three", through: ["Three"]) == "Other")
    }

    @Test func theSearchSaysWhatItFound() {
        let project = ProjectSearchHit(id: UUID(), name: "A", emoji: nil, pageCount: 3)
        let page = PageSearchHit(id: UUID(), projectID: UUID(), projectName: "A", projectEmoji: nil, pageNumber: 1, label: "Page 1", snippet: "a")

        let both = SearchResults(term: "a", projects: [project, project], pages: Array(repeating: page, count: 14)).announcement
        #expect(both.contains("2") && both.contains("14"))
        // Nothing about what there is none of.
        let onlyPages = SearchResults(term: "a", projects: [], pages: Array(repeating: page, count: 14)).announcement
        #expect(!onlyPages.contains("0"))
        #expect(both.contains(onlyPages))
        // More than are listed isn't said as if it were all.
        let more = SearchResults(term: "a", projects: [], pages: Array(repeating: page, count: 14), hasMorePages: true).announcement
        #expect(more.contains("14") && more != onlyPages)
        #expect(!SearchResults(term: "a", projects: [], pages: []).announcement.isEmpty)
    }
}

//
//  ChapterTitleSuggester.swift
//  MultiScan
//
//  Proposes names for a chapter while its title is being typed in the page list (`ChapterTitleField`), using the on-device Apple Foundation Model — the chapter's counterpart of the names offered while a project is renamed on Home.
//
//  ## What the model is shown
//  A chapter's name is printed where the chapter begins, and usually again at the top of the pages that follow. So the dossier is:
//  - **the text of the page the chapter starts on** and **the top of the page after it** — the heading itself, and the first running header;
//  - the lines Vision marked as titles on those two pages;
//  - **what Smart Cleanup found**: lines that repeat across pages (`DocumentStructure`, the same analysis the Smart Cleanup pane runs). The ones that begin with this chapter are its running header — the strongest candidate there is; the ones that run through the rest of the document as well are the document's title, and are given as what the chapter is *not* called;
//  - the project's name and the other chapters' titles, also as what not to answer.
//
//  ## How it is asked
//  Exactly like the names for a project: a `ProjectTitleSuggester.Request` (feature `.chapterSuggestions` — the standard here, editable in a Debug build under that setting, in Settings ▸ Editor), a `@Generable` answer of one to three names, streamed, each name handed over when the model has finished writing it (`ProjectTitleSuggester.nameSuggestions`). Its own setting — Settings ▸ Editor ▸ **Suggest chapter titles** (`isEnabled`, on until someone turns it off) — and the model's availability. Nothing is applied by itself; the person choosing is the check.
//
//  The main actor only gathers (`evidence(forChapterStartingAt:)`: two pages' stored text, two small layout blobs, one read of the export cache); decoding the cache and the header analysis happen off it, while the model loads.
//
//  The dossier, the header sorting and the prompt are plain Swift and unit-tested (`ChapterTitleTests`).
//

import Foundation
import SwiftData
import FoundationModels

nonisolated enum ChapterTitleSuggester {

    /// The compact evidence handed to the model.
    struct Dossier: Sendable, Equatable {
        /// Which chapter of the document this is, counting the chapters marked before it.
        var chapterNumber = 1
        var documentName: String?
        var documentPageCount = 0
        /// The page the chapter begins on, from its top.
        var openingPageText = ""
        /// The top of the page after it.
        var followingPageText = ""
        var visionTitles: [String] = []
        /// Lines repeated on this chapter's pages and not before it: its running header.
        var chapterHeaders: [String] = []
        /// Lines repeated through the document at large: its title, not the chapter's.
        var documentHeaders: [String] = []
        var otherChapterTitles: [String] = []

        var isEmpty: Bool {
            openingPageText.isEmpty && followingPageText.isEmpty && visionTitles.isEmpty && chapterHeaders.isEmpty
        }
    }

    /// What the main actor hands to the background work. `Sendable`; no model objects.
    struct Evidence: Sendable {
        var dossier: Dossier
        /// The chapter's pages, as project page numbers: from the page that opens it to the page before the next chapter (or the last page).
        var chapterPages: ClosedRange<Int>
        /// Whether `chapterPages` ends at another chapter's mark. Without one — the usual case while chapters are being marked front to back — everything after the opening page counts as this chapter's, and "it also appears after the chapter" can't be told.
        var endsAtNextChapter: Bool
        /// The encoded export cache (decoded and analyzed off the main actor) and the page fingerprints to check it against.
        var cacheData: Data?
        var fingerprints: [Int: Date]
        /// Names never to offer: the title the chapter has, the project's name, the other chapters' titles.
        var excludedNames: [String]
    }

    // MARK: Dossier

    /// How much of the opening page and of the page after it the model is shown, in characters.
    static let openingPageLimit = 1400
    static let followingPageLimit = 600

    /// Gathers the evidence for the chapter that starts on `page`, inside an open project (its pages are loaded). `nil` when there is nothing to read: the page isn't in a project, or its text hasn't been recognized yet.
    @MainActor
    static func evidence(forChapterStartingAt page: Page) -> Evidence? {
        guard page.existsInStore, let document = page.document, page.recognitionState != .pending else { return nil }
        // The page after it is read as well, and what a deleted page holds can't be.
        let pages = document.pagesInStore().inPageOrder()
        guard let index = pages.firstIndex(where: { $0.persistentModelID == page.persistentModelID }) else { return nil }
        let following = pages.indices.contains(index + 1) ? pages[index + 1] : nil
        let nextChapter = pages[(index + 1)...].first { $0.sectionTitle?.isEmpty == false }
        let lastPageNumber = nextChapter.map { $0.pageNumber - 1 } ?? (pages.last?.pageNumber ?? page.pageNumber)

        var dossier = Dossier()
        dossier.chapterNumber = ChapterSections.defaultChapterNumber(forChapterStartingAt: page, in: pages)
        dossier.documentName = document.name
        dossier.documentPageCount = pages.count
        dossier.openingPageText = excerpt(of: page.plainText, limit: openingPageLimit)
        // A page that opens the next chapter says nothing about this one.
        if let following, following.sectionTitle?.isEmpty != false, following.recognitionState != .pending {
            dossier.followingPageText = excerpt(of: following.plainText, limit: followingPageLimit)
        }
        var titledPages = [page]
        if let following, following.sectionTitle?.isEmpty != false { titledPages.append(following) }
        for titled in titledPages {
            let title = titled.visionLayout?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !title.isEmpty, !dossier.visionTitles.contains(title) { dossier.visionTitles.append(title) }
        }

        // The other chapters' names, without the ones that are still "Chapter N": those say nothing about how this document names its chapters.
        var others: [String] = []
        for other in pages where other.persistentModelID != page.persistentModelID {
            if let title = other.sectionTitle, !title.isEmpty { others.append(title) }
        }
        let placeholders = Set((1...(others.count + 1)).map { ChapterSections.defaultTitle(forChapterNumber: $0) })
        dossier.otherChapterTitles = Array(others.filter { !placeholders.contains($0) }.prefix(8))

        // A page that is being typed on is saved without the cache, which would then count for nothing.
        TextExportCacheService.catchUp(document)

        return Evidence(
            dossier: dossier,
            chapterPages: page.pageNumber...max(page.pageNumber, lastPageNumber),
            endsAtNextChapter: nextChapter != nil,
            cacheData: document.textExportCache,
            fingerprints: TextExportCacheService.fingerprints(of: document),
            excludedNames: [page.sectionTitle ?? "", document.name] + others
        )
    }

    /// A page's text as the model is shown it: its non-empty lines, without the ones that are only a page number, cut at a line's end within `limit` characters.
    static func excerpt(of text: String, limit: Int) -> String {
        var result = ""
        for line in text.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, TextManipulationService.extractPageNumber(from: line) == nil else { continue }
            let addition = result.isEmpty ? line : "\n" + line
            guard result.count + addition.count <= limit else {
                // A first line longer than the limit is still worth its beginning.
                if result.isEmpty { result = String(line.prefix(limit)) }
                break
            }
            result += addition
        }
        return result
    }

    /// How far into a chapter its running header may first appear: opening pages rarely carry one, and a spread or two can pass before it does.
    static let headerSearchDepth = 8

    /// Sorts what Smart Cleanup found into the chapter's running headers and the document's. A line counts for the chapter when it is first seen within `headerSearchDepth` pages of the chapter's start and nowhere outside the chapter; it is the document's when it also appears before the chapter, after it (when the chapter's end is known), or over more than half the document. Lines that never appear on the chapter's pages say nothing and are left out.
    ///
    /// **Of the chapter's candidates only the earliest counts, with any that begin on the same page or the next** (a number on left pages, a title on right ones). While chapters are being marked front to back the chapter has no known end, and the next line to start repeating is the *next* chapter's header — it was offered as a name for this one (seen in the simulator).
    ///
    /// Better than any of that is a text whose own title stands on the page the chapter opens with (`RunningText.openingPages`): that is the chapter's name, in print, and it comes first.
    static func runningHeaders(
        in texts: [RunningText],
        chapterPages: ClosedRange<Int>,
        endsAtNextChapter: Bool,
        documentPageCount: Int
    ) -> (chapter: [String], document: [String]) {
        var chapter: [(first: Int, text: String)] = []
        var document: [(count: Int, text: String)] = []
        for running in texts {
            let text = ChapterDetector.cleanedTitle(running.title)
            // Where it stands as a title counts like the pages it runs on.
            let pages = running.openingPages + running.pages
            guard running.isName, text.count >= 3, let first = pages.filter(chapterPages.contains).min() else { continue }
            let appearsBefore = pages.contains { $0 < chapterPages.lowerBound }
            let appearsAfter = endsAtNextChapter && pages.contains { $0 > chapterPages.upperBound }
            let span = (pages.max() ?? first) - (pages.min() ?? first) + 1
            let isWidespread = documentPageCount >= 10 && span * 2 > documentPageCount
            if appearsBefore || appearsAfter || isWidespread {
                document.append((running.pages.count, text))
            } else if first <= chapterPages.lowerBound + headerSearchDepth {
                chapter.append((first, text))
            }
        }
        func unique(_ texts: [String], limit: Int) -> [String] {
            Array(texts.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.prefix(limit))
        }
        let earliest = chapter.map(\.first).min() ?? 0
        chapter.removeAll { $0.first > earliest + 1 }
        return (
            unique(chapter.sorted { $0.first < $1.first }.map(\.text), limit: 3),
            unique(document.sorted { $0.count > $1.count }.map(\.text), limit: 2)
        )
    }

    /// Finishes the dossier off the main actor: decodes the export cache and finds the running headers in it.
    @concurrent
    static func completedDossier(from evidence: Evidence) async -> Dossier {
        var dossier = evidence.dossier
        if let data = evidence.cacheData,
           let structure = await DocumentStructure.analysis(ofCache: data, fingerprints: evidence.fingerprints) {
            let headers = runningHeaders(
                in: structure.runningTexts,
                chapterPages: evidence.chapterPages,
                endsAtNextChapter: evidence.endsAtNextChapter,
                documentPageCount: dossier.documentPageCount
            )
            dossier.chapterHeaders = headers.chapter
            dossier.documentHeaders = headers.document
        }
        return dossier
    }

    // MARK: Prompt

    private static let promptLimit = 3200

    /// The prompt body: the evidence, then `instruction`. It is the evidence that gives way to the limit, never the instruction after it.
    static func prompt(for dossier: Dossier, instruction: String = "\n" + closingInstruction) -> String {
        func list(_ name: String, _ lines: [String]) -> String {
            guard !lines.isEmpty else { return "" }
            return "\(name):\n" + lines.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        func text(_ name: String, _ text: String) -> String {
            guard !text.isEmpty else { return "" }
            return "\(name):\n\"\"\"\n\(text)\n\"\"\"\n"
        }
        let introduction = "A person is naming chapter \(dossier.chapterNumber) of a scanned \(dossier.documentPageCount)-page document. The chapter begins on the first page shown below. Find what this chapter is called.\n\n"

        // Short and decisive first: should the limit cut anything, it is the tail of the page text.
        var evidence = list("Lines repeated at the top of this chapter's pages (its running header)", dossier.chapterHeaders)
        evidence += list("Lines Vision marked as titles on these pages", dossier.visionTitles)
        var documentNames: [String] = []
        for name in [dossier.documentName ?? ""] + dossier.documentHeaders where !name.isEmpty {
            if !documentNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { documentNames.append(name) }
        }
        evidence += list("The document's own name and running title (NOT this chapter's title)", documentNames)
        evidence += list("Titles of the document's other chapters (never repeat one)", dossier.otherChapterTitles)
        evidence += text("Text of the page the chapter begins on", dossier.openingPageText)
        evidence += text("Top of the page after it", dossier.followingPageText)

        let budget = max(0, promptLimit - introduction.count - instruction.count)
        return introduction + String(evidence.prefix(budget)) + instruction
    }

    /// What the session is told.
    static let sessionInstructions = """
        You name the chapters of scanned documents. Answer with the names a person would give this chapter in a table of contents, the best first.
        First comes the chapter's own title as it is printed where the chapter begins: the first main heading on the page, not a subsection under it. Prefer a heading that is also the running header of the chapter's pages.
        Then, only if the evidence has one, another heading from the page that could stand for the whole chapter.
        Last, if that leaves fewer than three names, a plain description of what the chapter is about, in two to five words.
        Write every name in title case. The document's own title is never a chapter's name. A sentence from the text is never a name. Never repeat a name.
        """

    /// What closes the prompt, after the evidence.
    static let closingInstruction = "Answer with one to three different names for this chapter, the best first, each as it would appear in a table of contents: in title case, without a page number. Never answer with the document's own title, another chapter's title, or a sentence from the text."

    // MARK: Model

    /// Whether Settings ▸ Editor ▸ Suggest chapter titles is on (it is until someone turns it off). Separate from "Automatically title projects", which is about a project's name.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: DefaultsKey.suggestChapterTitles) == nil || defaults.bool(forKey: DefaultsKey.suggestChapterTitles)
    }

    @Generable(description: "Names proposed for one chapter of a scanned document")
    struct ChapterTitleCandidates {
        @Guide(description: "One to three different names for the chapter, the best first. Each is at most 60 characters and written in title case.", .count(1...3))
        var titles: [String]
    }

    /// Up to three names for the chapter the evidence was gathered from, each delivered as soon as the model has finished writing it. The stream just ends — with fewer names, or none — when the model isn't available, finds nothing to go on, fails, or runs past the deadline. Dropping the stream (the typing ended) stops the model.
    static func titleSuggestions(from evidence: Evidence, request: ProjectTitleSuggester.Request = .current(for: .chapterSuggestions)) -> AsyncStream<String> {
        ProjectTitleSuggester.nameSuggestions(
            generating: ChapterTitleCandidates.self,
            names: { $0.titles },
            excluding: evidence.excludedNames,
            request: request
        ) {
            // Asked for after the session has been made: the cache decode and the header analysis are the model's head start.
            let dossier = await completedDossier(from: evidence)
            guard !dossier.isEmpty else { return nil }
            return prompt(for: dossier, instruction: "\n" + request.closingInstruction)
        }
    }
}

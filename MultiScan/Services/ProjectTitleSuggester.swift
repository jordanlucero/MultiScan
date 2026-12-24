//
//  ProjectTitleSuggester.swift
//  MultiScan
//
//  Proposes a project name from the scanned text, using the on-device Apple Foundation Model.
//
//  ## How a title is chosen
//  The model never sees whole pages (the on-device context window is 4096 tokens and OCR output is noisy). Instead MultiScan assembles a short *dossier* of the strings most likely to be the title, then asks the model to pick/compose one:
//  - the first non-empty lines of the first two pages (title pages, half-titles) and of the last page (colophons often restate the title);
//  - Vision's `title` detections on the first three pages;
//  - lines that repeat across many pages — running headers, found by the same analysis Smart Cleanup uses (`DocumentStructure`); a book's own title typically alternates with chapter titles in the header;
//  - chapter starts already detected (`Page.sectionTitle`), as negative examples: those are chapters, not the book;
//  - the folder/file name hint, if any.
//  Guided generation (`@Generable`) returns a `title` plus a confidence; low confidence or an empty answer leaves the default name in place.
//
//  ## When it runs
//  By itself, only on a **new import** whose name is the placeholder ("Import <date>"), when the user has the setting on and `SystemLanguageModel.default.availability == .available`. Never on renames, never on existing projects, never when the import came with a human-chosen name (a picked folder, the share sheet's title).
//
//  ## Suggestions while renaming
//  When a project's name is being edited on Home (`DocumentCardName`), the same dossier is put to the model again — this time for up to three names, most likely first (`titleSuggestions(from:excluding:)`). The answer is streamed, and each name is handed over as soon as the model has finished writing it, so they appear one after another beside the name field (`RenameSuggestions.swift`); choosing one renames the project. Same setting, same availability check; nothing is asked while the project is still importing. Nothing is applied by itself and there is no confidence bar: the person choosing is the check.
//
//  ## It must never hold up the app
//  The project is usable under its date-based name the moment the import finishes; the title arrives later, in the background, or not at all. Three rules keep it that way:
//  1. **The main actor only gathers and applies.** `evidence(for:)` reads stored columns and one blob (cheap, bounded); `suggestAndApply` writes two fields at the end. Everything between — decoding the export cache, finding running headers, creating the model session, generating — is in `@concurrent` functions on the cooperative pool. (A plain `nonisolated async` function runs on its *caller's* actor in this project, so "it's async" was not enough: the header analysis ran synchronously on the main actor, and on a long project that analysis took many minutes — the app was frozen until it finished. Whether the framework's own session setup blocks is not something this file can know, which is the other reason it stays off the main actor.)
//  2. **Nothing is held across the wait.** Only the project's `uuid` crosses it. Afterwards the project is fetched again: it may have been deleted, or renamed by hand (then the user's name stands).
//  3. **There is a deadline** (`deadline`). On a machine under memory pressure the on-device model can take arbitrarily long; a title that late isn't worth the memory it is holding. Past the deadline the project just keeps its name.
//
//  ## How the model is asked
//  Each of the two requests — the automatic title, the names while renaming — is a `Request`: what the session is told (`instructions`), what closes the prompt after the evidence (`closingInstruction`), and how the request is run (`AppleIntelligenceOptions`: greedy sampling, so the same evidence gives the same name). `Request.standard(for:)` is what every Release build asks with. **In Debug builds each is editable** in Settings ▸ Import and Storage, in its own section under "Automatically title projects" (`Views/IntelligenceDebugSections.swift`), and `Request.current(for:)` is what is stored there.
//  - The evidence goes in the **prompt**, never in the instructions: it is text from a scan, and the model follows instructions over prompts.
//  - Both answers are `@Generable` types, with the schema included in the prompt (Apple's default and recommendation; a Debug switch leaves it out). Guided generation always runs the system's default guardrails, whatever a request's options say.
//  - **The session is made and warmed before the evidence is ready** (`LanguageModelSession.prewarm`): finishing the dossier takes anything from milliseconds to seconds, which is exactly the head start prewarming wants. For the names while renaming that is the moment the field opens.
//  - No answer limit by default: a limit cuts a `@Generable` answer off mid-structure, and the request then fails.
//
//  The dossier builder is plain Swift and unit-tested.
//

import Foundation
import SwiftData
import os
import FoundationModels

nonisolated enum ProjectTitleSuggester {
    private static let logger = Logger(subsystem: "co.jservices.MultiScan", category: "ProjectTitleSuggester")

    /// The compact evidence handed to the model.
    struct Dossier: Sendable, Equatable {
        var firstPageLines: [String] = []
        var secondPageLines: [String] = []
        var lastPageLines: [String] = []
        var visionTitles: [String] = []
        var repeatedHeaders: [String] = []
        var chapterTitles: [String] = []
        var fileNameHint: String?
        var pageCount: Int = 0

        var isEmpty: Bool {
            firstPageLines.isEmpty && visionTitles.isEmpty && repeatedHeaders.isEmpty && lastPageLines.isEmpty
        }
    }

    // MARK: Dossier

    /// What the main actor hands to the background work: the parts of the dossier that are plain stored columns, plus the raw export cache for the header analysis. `Sendable`; no model objects.
    struct Evidence: Sendable {
        var dossier: Dossier
        /// The encoded export cache (decoded and analyzed off the main actor) and the page fingerprints to check it against.
        var cacheData: Data?
        var fingerprints: [Int: Date]
    }

    /// Gathers the evidence, on whichever actor the project belongs to: stored columns of a handful of pages, the Vision title of the first three, and one read of the export cache blob. No analysis happens here.
    ///
    /// After an import that is the main actor, where the project's pages are loaded anyway. For a rename on Home they are not, and every page has to be looked at (the cache is checked against each page's date) — so there the evidence is gathered by `ProjectStore.titleEvidence(uuid:)`, off the main actor. The pages are asked for by their small columns (`Document.lightweightPages()`); only the first three and the last are read in full.
    static func evidence(for document: Document) -> Evidence {
        let pages = document.lightweightPages().inPageOrder()
        var dossier = Dossier()
        dossier.pageCount = pages.count
        dossier.fileNameHint = pages.first?.originalFileName

        if let first = pages.first { dossier.firstPageLines = leadingLines(of: first.plainText, limit: 8) }
        if pages.count > 1 { dossier.secondPageLines = leadingLines(of: pages[1].plainText, limit: 5) }
        if let last = pages.last, pages.count > 2 { dossier.lastPageLines = leadingLines(of: last.plainText, limit: 5) }
        dossier.visionTitles = pages.prefix(3).compactMap { $0.visionLayout?.title?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        dossier.chapterTitles = Array(pages.compactMap(\.sectionTitle).prefix(8))

        return Evidence(
            dossier: dossier,
            cacheData: document.textExportCache,
            // While `pages` is held, the relationship hands back the same lightly loaded objects.
            fingerprints: withExtendedLifetime(pages) { TextExportCacheService.fingerprints(of: document) }
        )
    }

    /// Finishes the dossier off the main actor: decodes the export cache and finds the running headers in it.
    @concurrent
    static func completedDossier(from evidence: Evidence) async -> Dossier {
        var dossier = evidence.dossier
        if let data = evidence.cacheData,
           let structure = await DocumentStructure.analysis(ofCache: data, fingerprints: evidence.fingerprints) {
            dossier.repeatedHeaders = repeatedHeaders(in: structure)
        }
        return dossier
    }

    /// The texts that run along the pages, most widespread first — the running-header candidates. What is certain to be a header comes before what merely repeats.
    static func repeatedHeaders(in structure: DocumentStructure, limit: Int = 6) -> [String] {
        structure.runningTexts
            .filter(\.isName)
            .sorted { ($0.isCertain ? 1 : 0, $0.pages.count) > ($1.isCertain ? 1 : 0, $1.pages.count) }
            .map { ChapterDetector.cleanedTitle($0.title) }
            .filter { $0.count >= 3 }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .prefix(limit)
            .map { $0 }
    }

    /// First `limit` non-empty, non-page-number lines, each trimmed and capped at 120 characters.
    static func leadingLines(of text: String, limit: Int) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && TextManipulationService.extractPageNumber(from: $0) == nil }
            .prefix(limit)
            .map { String($0.prefix(120)) }
    }

    /// The prompt body. Kept well under ~1500 characters so the whole exchange fits the 4096-token on-device window with room for the schema.
    static func prompt(for dossier: Dossier, instruction: String = titleInstruction) -> String {
        func section(_ name: String, _ lines: [String]) -> String {
            guard !lines.isEmpty else { return "" }
            return "\(name):\n" + lines.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        let introduction = "A person scanned a \(dossier.pageCount)-page printed document. Pick the document's real title from the evidence below.\n\n"

        var evidence = section("First page, first lines", dossier.firstPageLines)
        evidence += section("Second page, first lines", dossier.secondPageLines)
        evidence += section("Last page, first lines", dossier.lastPageLines)
        evidence += section("Lines Vision marked as titles", dossier.visionTitles)
        evidence += section("Lines repeated on many pages (running headers)", dossier.repeatedHeaders)
        evidence += section("Chapter titles (NOT the document title)", dossier.chapterTitles)
        if let hint = dossier.fileNameHint { evidence += "File name: \(hint)\n" }

        // It is the evidence that gives way to the limit, never the instruction after it. Cutting the whole prompt at the limit dropped the closing instruction — and with it the rule to answer "no title" — exactly when there was a lot of text to be wrong about.
        let budget = max(0, promptLimit - introduction.count - instruction.count)
        return introduction + String(evidence.prefix(budget)) + instruction
    }

    private static let promptLimit = 1800

    /// What closes the prompt when one title is wanted (the automatic title of a new import).
    static let titleInstruction = "\nAnswer with the title as it would appear on the cover, in title case, without the author or a subtitle unless the title alone is ambiguous. If nothing here is clearly a title, answer with an empty title and confidence 0."

    /// What closes the prompt when names to choose from are wanted (the suggestions while renaming).
    static let suggestionsInstruction = "\nAnswer with one to three different names for this document, the best first, each as it would appear on a cover: in title case, without the author. Never answer with a sentence from the text, a file name, a date, or a page number."

    // MARK: Requests

    /// The things asked of the model with a `Request`: the two of this file, and the names for a chapter (`ChapterTitleSuggester.swift`), which is asked the same way.
    enum Feature: String, CaseIterable, Sendable {
        case automaticTitle
        case renameSuggestions
        case chapterSuggestions

        /// Where a Debug build keeps its edited request.
        var defaultsKey: String { "titleSuggesterDebugRequest." + rawValue }
    }

    /// How one of them is asked. **Editing it is a Debug feature**: a Release build always asks with `standard(for:)`.
    struct Request: Equatable, Sendable {
        /// What the session is told: the model's role, and how to choose.
        var instructions: String
        /// What closes the prompt, after the evidence: the form of the answer.
        var closingInstruction: String
        /// How the request is run.
        var options = AppleIntelligenceOptions.guidedStandard
        /// Whether the answer type's schema is part of the prompt. Apple's default, and its advice unless the session has seen examples.
        var includesSchemaInPrompt = true
        /// The automatic title only: below this confidence (0–100, the model's own figure) the project keeps its name.
        var minimumConfidence = 55

        static func standard(for feature: Feature) -> Request {
            switch feature {
            case .automaticTitle:
                Request(instructions: titleSessionInstructions, closingInstruction: titleInstruction.trimmingCharacters(in: .whitespacesAndNewlines))
            case .renameSuggestions:
                Request(instructions: suggestionsSessionInstructions, closingInstruction: suggestionsInstruction.trimmingCharacters(in: .whitespacesAndNewlines))
            case .chapterSuggestions:
                Request(instructions: ChapterTitleSuggester.sessionInstructions, closingInstruction: ChapterTitleSuggester.closingInstruction)
            }
        }

        /// What a request made now is asked with: the standard — or, in a Debug build, what its Debug section has stored. Read from UserDefaults directly so it can be asked for from any isolation.
        static func current(for feature: Feature, defaults: UserDefaults = .standard) -> Request {
            #if DEBUG
            stored(for: feature, defaults: defaults)
            #else
            standard(for: feature)
            #endif
        }

        /// The request a Debug section has stored for `feature`, with the standard's value for anything that isn't there (or can't be read).
        static func stored(for feature: Feature, defaults: UserDefaults = .standard) -> Request {
            var request = standard(for: feature)
            guard let data = defaults.data(forKey: feature.defaultsKey),
                  let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return request }
            if let instructions = stored.instructions { request.instructions = instructions }
            if let closingInstruction = stored.closingInstruction { request.closingInstruction = closingInstruction }
            if let options = stored.options { request.options = options }
            if let includesSchemaInPrompt = stored.includesSchemaInPrompt { request.includesSchemaInPrompt = includesSchemaInPrompt }
            if let minimumConfidence = stored.minimumConfidence { request.minimumConfidence = min(max(minimumConfidence, 0), 100) }
            return request
        }

        /// Stores `request` for `feature` — or nothing at all when it is the standard, so a later build's better standard isn't shadowed by a copy of this one's.
        static func store(_ request: Request, for feature: Feature, defaults: UserDefaults = .standard) {
            guard request != standard(for: feature) else {
                defaults.removeObject(forKey: feature.defaultsKey)
                return
            }
            let stored = Stored(
                instructions: request.instructions, closingInstruction: request.closingInstruction, options: request.options,
                includesSchemaInPrompt: request.includesSchemaInPrompt, minimumConfidence: request.minimumConfidence
            )
            defaults.set(try? JSONEncoder().encode(stored), forKey: feature.defaultsKey)
        }

        /// Every field optional: a value stored by a build with other fields keeps what the two have in common.
        private struct Stored: Codable {
            var instructions: String?
            var closingInstruction: String?
            var options: AppleIntelligenceOptions?
            var includesSchemaInPrompt: Bool?
            var minimumConfidence: Int?
        }
    }

    /// What the session is told when one title is wanted.
    static let titleSessionInstructions = """
        You name scanned documents. You only ever answer with the document's title taken from the evidence; you never invent one. Prefer a line that appears both on the first page and in the running headers.
        """

    /// What the session is told when names to choose from are wanted.
    static let suggestionsSessionInstructions = """
        You name scanned documents. Answer with the names a person would file this document under, the best first.
        First comes the document's own title, taken from the evidence; prefer a line that appears both on the first page and in the running headers.
        Then, only if the evidence has one, another title or headline that could stand for the whole document, such as a newspaper's name beside its lead headline.
        Last, if that leaves fewer than three names, one plain description of what kind of document it is, in two to four words.
        Write every name in title case. A sentence from the text is never a name. Never repeat a name.
        """

    // MARK: Model

    /// Whether the on-device model can run here right now.
    static var isModelAvailable: Bool { AppleIntelligence.isAvailable }

    /// What the model answered when asked for one title, before the confidence bar is applied — and what the request took. For the log, the tests and the playgrounds.
    struct TitleAnswer: Sendable, Equatable {
        /// The title as the model wrote it.
        var rawTitle: String
        /// The title tidied (`cleanTitle`); empty when there is nothing usable.
        var title: String
        var confidence: Int
        var inputTokens = 0
        var outputTokens = 0
        var seconds = 0.0
    }

    @Generable(description: "A document title proposal")
    struct TitleSuggestion {
        @Guide(description: "The document's title in title case, at most 60 characters. Empty when no title is evident.")
        var title: String
        @Guide(description: "Confidence from 0 (guess) to 100 (the title appears verbatim in the evidence).", .range(0...100))
        var confidence: Int
    }

    /// The model and a session for `request`, with the model's loading already asked for. Made before the evidence is ready: finishing the dossier is the head start prewarming needs.
    private static func warmedSession(for request: Request) -> (model: SystemLanguageModel, session: LanguageModelSession) {
        let model = request.options.makeModel()
        let session = LanguageModelSession(model: model, instructions: request.instructions)
        session.prewarm()
        return (model, session)
    }

    /// One title for the dossier, asked through `session`. Throws what the model throws.
    private static func title(for dossier: Dossier, request: Request, model: SystemLanguageModel, session: LanguageModelSession) async throws -> TitleAnswer {
        let promptText = prompt(for: dossier, instruction: "\n" + request.closingInstruction)
        let started = ContinuousClock.now
        // Builder form: a `String` expression inside the closure becomes the Prompt (a bare String isn't a `Prompt` argument).
        let response = try await session.respond(
            generating: TitleSuggestion.self,
            options: request.options.generationOptions,
            contextOptions: request.options.contextOptions(for: model, includesSchemaInPrompt: request.includesSchemaInPrompt)
        ) {
            promptText
        }
        let suggestion = response.content
        let answer = TitleAnswer(
            rawTitle: suggestion.title,
            title: cleanTitle(suggestion.title),
            confidence: suggestion.confidence,
            inputTokens: response.usage.input.totalTokenCount,
            outputTokens: response.usage.output.totalTokenCount,
            seconds: (ContinuousClock.now - started) / .seconds(1)
        )
        logger.info("Title asked of \(model.variant.displayName, privacy: .public): confidence \(answer.confidence) in \(answer.seconds, format: .fixed(precision: 1)) s — prompt \(answer.inputTokens) tokens, answer \(answer.outputTokens)")
        return answer
    }

    /// The model's answer when asked for one title, with nothing held back: no confidence bar (`accepted`), no deadline, and the error is thrown. For the tests and the playgrounds; an import goes through `proposeTitle`. `nil` where there is no model to ask or nothing to go on.
    @concurrent
    static func titleAnswer(from dossier: Dossier, request: Request = .current(for: .automaticTitle)) async throws -> TitleAnswer? {
        guard !dossier.isEmpty else { return nil }
        guard isModelAvailable else { return nil }
        let (model, session) = warmedSession(for: request)
        return try await title(for: dossier, request: request, model: model, session: session)
    }

    /// The title to use from an answer, if it clears the request's confidence bar.
    static func accepted(_ answer: TitleAnswer, request: Request) -> String? {
        guard !answer.title.isEmpty, answer.confidence >= request.minimumConfidence else { return nil }
        return answer.title
    }

    /// Trims whitespace and the quotation marks around the whole name, rejects placeholders, puts a name written all in capitals or all in lower case into title case, caps length.
    static func cleanTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        title = withoutEnclosingQuotationMarks(title)
        title = title.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        // OCR sets a question mark or a colon off from its word ("Same House ?").
        for mark in ["?", "!", ":", ";", ","] {
            title = title.replacingOccurrences(of: " " + mark, with: mark)
        }
        title = titleCased(title)
        let rejected: Set<String> = ["", "untitled", "unknown", "document", "title", "none", "n/a"]
        if rejected.contains(title.lowercased()) || !title.contains(where: { $0.isLetter || $0.isNumber }) { return "" }
        if title.count > 60 { title = String(title.prefix(59)) + "…" }
        return title
    }

    /// `title` without quotation marks that enclose all of it (“The Pioneer”). Marks that belong to the name stay: The Story of “O”, “A” Is for “Alibi”, ’Tis Pity She’s a Whore.
    static func withoutEnclosingQuotationMarks(_ title: String) -> String {
        let pairs: [(opening: Character, closing: Character)] = [("\"", "\""), ("“", "”"), ("„", "“"), ("'", "'"), ("‘", "’"), ("«", "»")]
        var title = title[...]
        while title.count >= 2, let pair = pairs.first(where: { $0.opening == title.first && $0.closing == title.last }) {
            let inside = title.dropFirst().dropLast()
            // One of the two marks further in means that they are not a pair, unless it is an apostrophe (‘Can’t We All’).
            let isEnclosing = inside.indices.allSatisfy { index in
                guard inside[index] == pair.opening || inside[index] == pair.closing else { return true }
                return (pair.closing == "'" || pair.closing == "’")
                    && index > inside.startIndex && inside[inside.index(before: index)].isLetter
                    && inside.index(after: index) < inside.endIndex && inside[inside.index(after: index)].isLetter
            }
            guard isEnclosing else { break }
            title = inside
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A name the model wrote in one case throughout, in title case; any other name as it is.
    ///
    /// The instructions ask for title case and the model doesn't reliably deliver it: it copies a title page's capitals, or — told not to — answers all in lower case (both seen with the same evidence). Mixed case is taken to be deliberate and left alone, as is a single short word in capitals (an acronym) and any word with a digit in it (a model number). Roman numerals are written in capitals (World War II, Henry VIII).
    static func titleCased(_ title: String) -> String {
        let upper = title.uppercased(), lower = title.lowercased()
        guard upper != lower, title == upper || title == lower else { return title }
        let words = title.split(separator: " ")
        if title == upper, words.count == 1, title.count <= 5 { return title }

        let minor: Set<String> = ["a", "an", "and", "as", "at", "but", "by", "for", "in", "of", "on", "or", "the", "to", "vs", "with"]
        return words.enumerated().map { index, word in
            if word.contains(where: \.isNumber) { return String(word) }
            let plain = word.lowercased()
            // Not after a colon: a subtitle begins there.
            if index > 0, index < words.count - 1, !words[index - 1].hasSuffix(":"), minor.contains(plain) { return plain }
            // Each part of a hyphenated word, from its first letter (which may follow a bracket or a quote).
            return plain.split(separator: "-", omittingEmptySubsequences: false).map { part -> String in
                guard let first = part.firstIndex(where: \.isLetter) else { return String(part) }
                let letters = part[first...].prefix(while: \.isLetter)
                // The numeral by itself, or with a possessive: "(ii)", "viii's".
                if ["", "s"].contains(part[letters.endIndex...].filter(\.isLetter)), !wordsLikeNumerals.contains(String(letters)),
                   PageNumbering.value(ofRomanNumeral: String(letters)) != nil {
                    return part[..<first] + letters.uppercased() + part[letters.endIndex...]
                }
                return part[..<first] + part[first...].prefix(1).uppercased() + part[first...].dropFirst()
            }.joined(separator: "-")
        }.joined(separator: " ")
    }

    /// Words that are also well-formed Roman numerals and in a title are the word: "mix", Spanish "mi", Italian "di", French "dix", and the names Li and Liv.
    private static let wordsLikeNumerals: Set<String> = ["mix", "mi", "di", "dix", "li", "liv"]

    // MARK: Apply

    /// How long a title may take. The answer normally arrives in seconds; under memory pressure the on-device model can take far longer, and by then the title isn't worth what it costs.
    static let deadline: TimeInterval = 180

    /// The background part, start to finish: complete the dossier, ask the model, give up at the deadline. Returns nil for "leave the name alone".
    @concurrent
    static func proposeTitle(from evidence: Evidence, request: Request = .current(for: .automaticTitle)) async -> String? {
        guard isModelAvailable else { return nil }
        do {
            return try await ModelTranscriber.withTimeout(deadline) {
                // The session first: the model loads while the dossier is finished.
                let (model, session) = warmedSession(for: request)
                let dossier = await completedDossier(from: evidence)
                try Task.checkCancellation()
                guard !dossier.isEmpty else { return nil }
                return accepted(try await title(for: dossier, request: request, model: model, session: session), request: request)
            }
        } catch {
            logger.info("No automatic title: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Whether Settings ▸ Automatically title projects is on (it is until someone turns it off). It governs the automatic title of a new import and the suggestions while renaming alike. (The names suggested for a chapter have a setting of their own: `ChapterTitleSuggester.isEnabled`.)
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: DefaultsKey.autoTitleProjects) == nil || defaults.bool(forKey: DefaultsKey.autoTitleProjects)
    }

    /// Full flow for a freshly imported project: gather the evidence, get a title in the background, rename if the project is still there and still carries its placeholder name. Fire-and-forget; the caller never waits on it and the project is fully usable meanwhile.
    @MainActor
    static func suggestAndApply(to document: Document, placeholderName: String) async {
        guard isEnabled() else { return }
        // A long import has just ended, and another device can have deleted the project, or some of its pages, without this object knowing.
        guard document.existsInStore, let uuid = document.uuid, let context = document.modelContext else { return }
        document.refetchWithPages()
        let evidence = evidence(for: document)

        // From here until the answer is back, nothing of the project is held — only its identity.
        guard let title = await proposeTitle(from: evidence) else { return }
        guard AppModelContainer.isStoreUsable else { return } // data from a newer version of the app came in meanwhile

        var descriptor = FetchDescriptor<Document>(predicate: #Predicate { $0.uuid == uuid })
        descriptor.fetchLimit = 1
        guard let current = try? context.fetch(descriptor).first else { return } // deleted meanwhile
        guard current.name == placeholderName else { return } // renamed meanwhile: the user's name stands
        guard title.lowercased() != current.name.lowercased() else { return }
        current.name = title
        current.lastModified = Date()
        context.saveOrReport()
        MultiScanShortcuts.updateAppShortcutParameters()
        logger.info("Auto-titled project as \(title, privacy: .private)")
    }

    // MARK: Suggestions while renaming

    /// How many names are offered at most.
    static let maximumSuggestions = 3

    /// How long the suggestions may take. Someone is looking at an open text field; names that arrive a minute later are no use to them.
    static let suggestionsDeadline: TimeInterval = 60

    @Generable(description: "Names proposed for a scanned document")
    struct TitleCandidates {
        @Guide(description: "One to three different names for the document, the best first. Each is at most 60 characters and written in title case.", .count(1...3))
        var titles: [String]
    }

    /// The names in an answer that can be offered: tidied, without repeats, without the name the project already has, at most `maximumSuggestions`. While the model is still writing (`isComplete` is `false`) its last name is left out — it may be half a name.
    ///
    /// A longer answer only ever adds to the end of this list, which is what lets the names be handed over one by one as they are finished.
    static func suggestions(in titles: [String], isComplete: Bool, excluding currentName: String) -> [String] {
        suggestions(in: titles, isComplete: isComplete, excluding: [currentName])
    }

    /// The same, with several names that must not be offered (a chapter is never offered its project's name, or another chapter's).
    static func suggestions(in titles: [String], isComplete: Bool, excluding names: [String]) -> [String] {
        func key(_ name: String) -> String {
            name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        var seen = Set(names.map { key(cleanTitle($0)) })
        var result: [String] = []
        for raw in isComplete ? titles : Array(titles.dropLast()) {
            let title = cleanTitle(raw)
            guard !title.isEmpty, seen.insert(key(title)).inserted else { continue }
            result.append(title)
            if result.count == maximumSuggestions { break }
        }
        return result
    }

    /// Up to three names for the project the evidence was gathered from, each delivered as soon as the model has finished writing it. The stream just ends — with fewer names, or none — when the model isn't available, finds nothing to go on, fails, or runs past the deadline. Dropping the stream (the rename ended) stops the model.
    static func titleSuggestions(from evidence: Evidence, excluding currentName: String, request: Request = .current(for: .renameSuggestions)) -> AsyncStream<String> {
        titleSuggestions(excluding: currentName, request: request) { evidence }
    }

    /// The same, for evidence that still has to be gathered: `evidence` is asked for *after* the session has been made and the model told to load, so the gathering is the model's head start. This is the form to call when a name field opens.
    static func titleSuggestions(excluding currentName: String, request: Request = .current(for: .renameSuggestions), evidence: @escaping @Sendable () async -> Evidence?) -> AsyncStream<String> {
        nameSuggestions(generating: TitleCandidates.self, names: { $0.titles }, excluding: [currentName], request: request) {
            guard let evidence = await evidence() else { return nil }
            let dossier = await completedDossier(from: evidence)
            guard !dossier.isEmpty else { return nil }
            return prompt(for: dossier, instruction: "\n" + request.closingInstruction)
        }
    }

    /// Up to three names, each delivered as soon as the model has finished writing it — the stream behind every "names beside a field being typed in" (a project's on Home, a chapter's in the page list). `Candidates` is the answer's type and `names` reads the list out of a partial answer; `prompt` is asked for *after* the session has been made and the model told to load, and answers `nil` when there is nothing to go on. Dropping the stream stops the model.
    static func nameSuggestions<Candidates: Generable>(
        generating type: Candidates.Type,
        names: @escaping @Sendable (Candidates.PartiallyGenerated) -> [String]?,
        excluding excluded: [String],
        request: Request,
        prompt: @escaping @Sendable () async -> String?
    ) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task(priority: .userInitiated) {
                await generateNames(generating: type, names: names, excluding: excluded, request: request, prompt: prompt) { continuation.yield($0) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The work behind `nameSuggestions`, on the cooperative pool like every other use of the model here.
    @concurrent
    private static func generateNames<Candidates: Generable>(
        generating type: Candidates.Type,
        names: @escaping @Sendable (Candidates.PartiallyGenerated) -> [String]?,
        excluding excluded: [String],
        request: Request,
        prompt: @escaping @Sendable () async -> String?,
        deliver: @escaping @Sendable (String) -> Void
    ) async {
        guard isModelAvailable else { return }
        do {
            try await ModelTranscriber.withTimeout(suggestionsDeadline) {
                // The session first: the model loads while the evidence is gathered and the prompt made.
                let (model, session) = warmedSession(for: request)
                guard let promptText = await prompt() else { return }
                try Task.checkCancellation()

                let stream = session.streamResponse(
                    generating: Candidates.self,
                    options: request.options.generationOptions,
                    contextOptions: request.options.contextOptions(for: model, includesSchemaInPrompt: request.includesSchemaInPrompt)
                ) {
                    promptText
                }

                // Each snapshot is the whole answer so far. Every name but the one still being written is finished; the last one is finished when the stream is.
                var answer: [String] = []
                var delivered = 0
                func deliverFinished(isComplete: Bool) {
                    let finished = suggestions(in: answer, isComplete: isComplete, excluding: excluded)
                    for title in finished.dropFirst(delivered) { deliver(title) }
                    delivered = max(delivered, finished.count)
                }
                for try await snapshot in stream {
                    answer = names(snapshot.content) ?? answer
                    deliverFinished(isComplete: false)
                }
                deliverFinished(isComplete: true)
            }
        } catch {
            logger.info("No more name suggestions: \(error.localizedDescription, privacy: .public)")
        }
    }
}

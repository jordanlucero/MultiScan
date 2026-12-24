//
//  AppleIntelligenceTranscriber.swift
//  MultiScan
//
//  The **Quality** OCR engine: the system's on-device language model (Foundation Models' `SystemLanguageModel`), which takes images as of the 27 releases. It is `OCREngineKind.appleIntelligence`, offered in every build, and what a device uses by default where Apple Intelligence can run.
//
//  ## It reads the page from the picture
//  The model is given the page and the transcription prompt, and writes the page as markdown — its own reading of the characters, and the structure with it (headings, paragraphs, lists, tables). Vision's transcript is not shown to it.
//
//  Vision still decides two things:
//  - **A page Vision found no text on is not sent** (`skipsPagesWithoutVisionText`). Shown a blank page, the model answers `[Illustration]` (macOS 27.3), and the blank back of every single-sided sheet would come in as a page of text instead of "No Text".
//  - **Whether the answer can be the page**: one that is a fraction of the length of Vision's reading is dropped (`isPlausiblyComplete`), and on a page with little text, one that has next to nothing in common with it (`isAboutShortPage`).
//
//  ## The picture: two ways, one of them on trial
//  The documented way is one `Attachment` of the scan: "the framework performs the necessary scaling". Measured on macOS 27.3 with AFM 3 Core Advanced, that reads badly — a page of ordinary print came back a quarter wrong, a denser one looped — because of how the framework scales a large image, not because of the model: the same pages prepared by MultiScan came back with 4 words wrong of 270, 6 of 575, 2 of 575 in two columns. (This is the "Mac misreads, iPhone doesn't" these notes used to record with no explanation.)
//
//  **So the preparation is in, behind a Debug switch that is on — and it is a workaround, kept apart to be deleted** (`AppleIntelligencePageOptions.plansPictures`; everything it needs is in `PageImagePlanner.swift`, which says what to remove). It second-guesses the framework with numbers measured from outside, on one model. The day one `Attachment` of the scan reads as well — a later OS, or the same measurement on other devices showing the problem is narrower than it looked — the switch goes off, and then the code. With the switch off this file does only what the API documents.
//
//  ## What keeps a bad answer out of a page
//  Each of these ends in a thrown error, and `OCRService.recognize` then keeps Vision's text and records why in `Page.ocrEngine`:
//  - **Loops**: the answer is streamed; `ModelTranscriber.endsInRepetitionLoop` watches its tail and stops a model that is repeating itself where it stands, instead of at the context window minutes later.
//  - **Runaways**: an answer longer than any page holds (`maximumAnswerBytes`) is stopped too.
//  - **A cut-off answer** (the Debug answer limit, or the context window) is never stored.
//  - **Guardrails and refusals**: the session uses `.permissiveContentTransformations` — this is a transformation of the user's own content, which is what that setting is for. In that mode a page the model won't take doesn't throw; the refusal *is* the answer ("Sorry, I can't help with that."). So does a model that stops after a paragraph. Both are far shorter than an ordinary page: `incompleteTranscript`. A title page or a caption is no longer than a refusal, so there the answer has to share letters with Vision's reading, or it is `declined`. With the default guardrails (a Debug option) a refusal throws and is `declined` too.
//  - **A language the model doesn't support**: `unsupportedLanguage`.
//  - **A cancelled reading**: the framework ends a cancelled stream as if the answer were finished, so `read` asks after the stream whether it was cancelled. Without that, stopping Recognize Text Again could store half an answer, and a page that ran into its deadline didn't count as a failure.
//  There is **no other check of the words** in this mode: nothing says what the page should have said. (The hybrid below had one.)
//
//  ## The hybrid, kept as a fallback — consider removing
//  The first version gave the model Vision's transcript along with the picture: Vision supplied the words, the model the layout, and `isFaithful` threw away an answer that strayed from Vision's text. It was built because of the misreadings above, before their cause was known, and it inherits every one of Vision's own. It is no longer what runs: `AppleIntelligencePageOptions.usesVisionText` (a Debug option, off) turns it on. Everything that exists only for it is in the extension at the bottom of this file, marked. **To remove: that extension, the option, and the `if let visionText` branches in `read`.**
//
//  ## Sessions
//  A fresh `LanguageModelSession` per page: pages have nothing to say to each other, and each gets the whole context window. The instructions are the same from page to page (the picture planner adds one sentence at their end), so whatever the system caches of a session's opening stays valid.
//
//  ## Runtime options (a Debug feature)
//  `AppleIntelligenceOptions` (how the request is run) and `AppleIntelligencePageOptions` (the two switches for the code on trial: the picture planner, on; the hybrid, off) — `AppleIntelligenceOptions.swift`. Release builds always read with the standard ones.
//

import Foundation
import CoreGraphics
import ImageIO
import os
import FoundationModels

nonisolated struct AppleIntelligenceTranscriber: PageTranscribing {
    /// How the request is run.
    var options = AppleIntelligenceOptions.standard
    /// What the request is made of.
    var page = AppleIntelligencePageOptions.standard

    /// `Page.ocrEngine` doesn't use it (`OCREngineKind.appleIntelligenceProvenance` has no model name: there is one system model).
    var modelName: String { "system" }

    /// Always: the model answers `[Illustration]` for a blank page, so a page Vision found nothing on stays Vision's blank page.
    var skipsPagesWithoutVisionText: Bool { true }

    /// Whether Apple Intelligence can read pages here, now: the device supports it, it is turned on, its model is on the device, and that model takes images.
    static var isAvailable: Bool { AppleIntelligence.readsImages }

    /// The longest answer that can still be a page — more than any page holds. Beyond it the model is writing something else, and is stopped.
    static let maximumAnswerBytes = 48_000

    /// One page as the model read it, with what it took — for the log, the tests and the playgrounds.
    struct Reading: Sendable {
        var text: String
        /// PICTURE PLANNER (consider removing): the pictures the page was sent as, in pixels, in order. Empty: the scan as it is.
        var pictureSizes: [CGSize] = []
        var inputTokens = 0
        /// Of `inputTokens`, how many the system had ready from an earlier request.
        var cachedInputTokens = 0
        var outputTokens = 0
        var seconds = 0.0
    }

    // MARK: Transcribing

    func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
        try await read(image, prompt: prompt, layout: layout).text
    }

    /// Reads one page. `layout` is what Vision made of the same bitmap; without it the page goes as one picture and nothing is checked against Vision's reading.
    func read(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> Reading {
        let visionTranscript = (layout?.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // HYBRID FALLBACK (consider removing): `nil` is the way it works now — the picture alone. With the Debug option on, Vision's text goes along and the answer is held to it.
        let visionText: String? = page.usesVisionText ? visionTranscript : nil
        if let visionText, visionText.isEmpty { throw ModelTranscriptionError.emptyTranscript }

        // Putting a scan's text into another form is a transformation of the user's own content; the default guardrails are for prompts a person types.
        let model = options.makeModel()
        guard case .available = model.availability else { throw ModelTranscriptionError.appleIntelligenceUnavailable }

        var instructions = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var limit = Self.maximumAnswerBytes
        if let visionText {
            // HYBRID FALLBACK (consider removing).
            instructions = Self.hybridInstructions(for: prompt)
            limit = Self.hybridMaximumAnswerBytes(for: visionText)
            try await Self.checkHybridLength(of: visionText, instructions: instructions, model: model)
        }

        // PICTURE PLANNER (consider removing): with the Debug switch on, the page goes as pictures MultiScan prepares from Vision's layout. `nil` — the switch is off, or the model's tiles couldn't be measured — is the plain way: the scan as it is.
        let pictures = page.plansPictures
            ? await plannedPictures(of: image, layout: layout, model: model, instructions: instructions, visionTranscript: visionTranscript)
            : nil
        if let pictures, pictures.count > 1 {
            // Last, so the instructions open the same way for every page.
            instructions += "\n" + Self.partsGuidance(count: pictures.count)
        }

        // A fresh session per page: no conversation to carry, and the whole context window for this page.
        let session = LanguageModelSession(model: model, instructions: instructions)
        let started = ContinuousClock.now
        var answer = ""
        var checkedLength = 0
        var usage: LanguageModelSession.Usage?

        do {
            // Streamed, so an answer that has gone wrong can be stopped where it stands: leaving the loop ends the stream, and with it the generation.
            let stream = session.streamResponse(options: options.generationOptions, contextOptions: options.contextOptions(for: model)) {
                if let pictures {
                    // PICTURE PLANNER (consider removing).
                    for picture in pictures { Attachment(picture) }
                } else {
                    // The scan as it is: Foundation Models scales it before the model sees the pixels.
                    Attachment(image)
                }
                if let visionText {
                    // HYBRID FALLBACK (consider removing).
                    Self.hybridRequest(for: visionText)
                }
            }
            for try await snapshot in stream {
                try Task.checkCancellation()
                answer = snapshot.content
                usage = snapshot.usage
                let length = answer.utf8.count
                guard length <= limit else {
                    // Stopped by us, not finished by the model: cut off. (In the hybrid, an answer longer than the text it was copying has left the page.)
                    throw visionText == nil ? ModelTranscriptionError.outputLimitReached(whileReasoning: false) : ModelTranscriptionError.unfaithfulTranscript
                }
                // A loop only ever gets longer; look at the tail each time a few lines' worth has arrived.
                if length - checkedLength >= 256 {
                    checkedLength = length
                    if ModelTranscriber.endsInRepetitionLoop(answer) { throw ModelTranscriptionError.repeatingOutput }
                }
            }
            // A cancelled stream ends here like a finished one, without throwing: `answer` is then whatever had been written.
            try Task.checkCancellation()
        } catch let error as LanguageModelError {
            switch error {
            case .contextSizeExceeded:
                throw ModelTranscriptionError.pageTooLong
            case .guardrailViolation, .refusal:
                throw ModelTranscriptionError.declined
            case .unsupportedLanguageOrLocale:
                throw ModelTranscriptionError.unsupportedLanguage
            default:
                throw error
            }
        }

        var reading = Reading(text: "")
        // PICTURE PLANNER (consider removing).
        reading.pictureSizes = (pictures ?? []).map { CGSize(width: $0.width, height: $0.height) }
        reading.seconds = (ContinuousClock.now - started) / .seconds(1)
        reading.inputTokens = usage?.input.totalTokenCount ?? 0
        reading.cachedInputTokens = usage?.input.cachedTokenCount ?? 0
        reading.outputTokens = usage?.output.totalTokenCount ?? 0
        ModelTranscriber.logger.info("Apple Intelligence (\(model.variant.displayName, privacy: .public)): page answered in \(reading.seconds, format: .fixed(precision: 1)) s — \(pictures?.count ?? 0) prepared pictures, prompt \(reading.inputTokens) tokens (\(reading.cachedInputTokens) cached), answer \(reading.outputTokens)")

        // An answer that used up its allowance was cut off there. Half a page that looks whole is never stored.
        if let maximum = options.maximumResponseTokens, let written = usage?.output.totalTokenCount, written >= maximum {
            throw ModelTranscriptionError.outputLimitReached(whileReasoning: false)
        }

        let text = ModelTranscriber.cleanedTranscript(answer)
        guard !text.isEmpty else { throw ModelTranscriptionError.emptyTranscript }
        if let visionText, !Self.isFaithful(text, to: visionText) {
            // HYBRID FALLBACK (consider removing).
            ModelTranscriber.logger.notice("Apple Intelligence: the answer strayed from the page's text and was dropped")
            throw ModelTranscriptionError.unfaithfulTranscript
        }
        // A refusal that came as text, or a page abandoned after its first paragraph.
        guard Self.isPlausiblyComplete(text, comparedTo: visionTranscript) else {
            ModelTranscriber.logger.notice("Apple Intelligence: the answer is far shorter than the page and was dropped")
            throw ModelTranscriptionError.incompleteTranscript
        }
        // The same refusal, on a page too short for its length to give it away.
        guard Self.isAboutShortPage(text, visionTranscript: visionTranscript) else {
            ModelTranscriber.logger.notice("Apple Intelligence: the answer has nothing to do with the page and was dropped")
            throw ModelTranscriptionError.declined
        }
        reading.text = text
        return reading
    }

    /// Whether `answer` is long enough to be the page Vision read: at least `minimumShare` of its letters and digits. Says nothing about a page with little on it (under `minimumLength` characters) — a title page's answer may honestly be three words.
    ///
    /// Not a check of the words. It catches the two answers that are plainly not the page: a refusal written out as text (permissive guardrails don't throw one), and a page abandoned after a few lines.
    static func isPlausiblyComplete(_ answer: String, comparedTo visionTranscript: String, minimumShare: Double = 0.4, minimumLength: Int = shortPageLength) -> Bool {
        let expected = lengthOfWords(in: visionTranscript)
        guard expected >= minimumLength else { return true }
        return Double(lengthOfWords(in: answer)) >= Double(expected) * minimumShare
    }

    /// Below this many letters and digits a page says too little for the length of an answer to mean anything.
    static let shortPageLength = 200

    /// Whether `answer` can be the *short* page Vision read as `visionTranscript` (under `shortPageLength`; any longer page passes, `isPlausiblyComplete` is about those). It is for the refusal that comes as the answer: "Sorry, I can't help with that." is as long as many a title page.
    ///
    /// Compared by runs of letters, with spaces and punctuation left out ("H E A R T" is "heart") and accents ignored. The answer passes when one of these holds:
    /// - The two are largely the same by adjacent letters, both ways: the same few words, some letters misread by Vision in display type.
    /// - It has most of what Vision read, by runs of four: Vision may have missed the rest.
    /// - Nearly all of it is something Vision read, by runs of four: Vision may have taken specks in a picture for letters.
    ///
    /// Pairs in one direction say nothing. A letter of a few lines has "th", "he", "an", "it" and "wi" in it, and with those half of any refusal; it doesn't have half of its runs of four. What still gets through is a refusal on a page whose only word is in it ("Help").
    ///
    /// `[Illustration]`, what the prompt asks for on a picture, has nothing of the page in it by design.
    static func isAboutShortPage(_ answer: String, visionTranscript: String) -> Bool {
        guard lengthOfWords(in: visionTranscript) < shortPageLength, !answer.hasPrefix("[Illustration") else { return true }
        let expected = lettersOnly(visionTranscript)
        let written = lettersOnly(answer)
        guard !expected.isEmpty else { return true }

        let pairs = sharedRuns(of: 2, expected, written)
        if min(pairs.ofFirst, pairs.ofSecond) >= 0.5 { return true }
        let runs = sharedRuns(of: 4, expected, written)
        return runs.ofFirst >= 0.6 || runs.ofSecond >= 0.75
    }

    /// The letters and digits of `text`, without case, accents or anything between them.
    private static func lettersOnly(_ text: String) -> [Character] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    /// How much of each text's runs of `length` characters the other has too, as a share of its own. A text shorter than that is compared whole.
    private static func sharedRuns(of length: Int, _ first: [Character], _ second: [Character]) -> (ofFirst: Double, ofSecond: Double) {
        let length = min(length, first.count, second.count)
        guard length > 0 else { return (0, 0) }
        func runs(in text: [Character]) -> [ArraySlice<Character>: Int] {
            (0...(text.count - length)).reduce(into: [:]) { $0[text[$1..<($1 + length)], default: 0] += 1 }
        }
        let inSecond = runs(in: second)
        let shared = Double(runs(in: first).reduce(0) { $0 + min($1.value, inSecond[$1.key] ?? 0) })
        return (shared / Double(first.count - length + 1), shared / Double(second.count - length + 1))
    }

    private static func lengthOfWords(in text: String) -> Int {
        text.count(where: { $0.isLetter || $0.isNumber })
    }
}

// MARK: - Hybrid fallback — CONSIDER REMOVING
//
// Everything in this extension exists only for the hybrid (`AppleIntelligencePageOptions.usesVisionText`, a Debug option that is off): the model given Vision's transcript beside the picture, and its answer checked against that transcript. It is not what runs by default any more — see the file comment for why it was built and why it was set aside. Kept for now so the two ways of reading can still be compared on a device where the picture alone falls short.
//
// To remove: this extension; `usesVisionText`; the branches marked "HYBRID FALLBACK" in `read` and `pictures`; `ModelTranscriptionError.unfaithfulTranscript` (`.pageTooLong` stays — the context window running out still maps to it); the hybrid's toggle in `EngineRuntimeOptions.swift`; and the hybrid's tests in `AppleIntelligenceTests`.

nonisolated extension AppleIntelligenceTranscriber {

    // MARK: Prompt (hybrid — consider removing)

    /// What the hybrid adds to the transcription prompt: where the words come from. *Consider removing with the hybrid.*
    static let hybridGuidance = """
    The page's characters have already been read by OCR. You are given the picture of the page and that OCR text, one printed line per line. Use the picture for the page's structure: which lines are headings, where paragraphs begin and end, lists, tables, emphasis, and the reading order. Take every word, number, and punctuation mark from the OCR text, exactly as it is spelled there. Put a blank line between paragraphs. Do not add, leave out, summarize, or reword anything, and do not repeat text.
    """

    /// The hybrid's instructions: the transcription prompt and `hybridGuidance`. *Consider removing with the hybrid.*
    static func hybridInstructions(for prompt: String) -> String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + hybridGuidance
    }

    /// Vision's transcript as the hybrid hands it to the model. *Consider removing with the hybrid.*
    static func hybridRequest(for visionTranscript: String) -> String {
        "OCR text of this page:\n" + visionTranscript
    }

    // MARK: Fidelity (hybrid — consider removing)

    /// Whether `answer` (the model's markdown) says what `visionTranscript` says. *Only the hybrid can ask this — reading from the picture alone, there is no second text to hold the answer to. Consider removing with the hybrid.*
    ///
    /// Both are reduced to their letters and digits and compared as bags of adjacent-character pairs within each word: what is in Vision's text and not in the answer, plus what is in the answer and not in Vision's, may come to `tolerance` of Vision's pairs (and always to `allowance`, so a title page isn't failed over one word). Markdown's own characters are punctuation and count for nothing; joining a paragraph's lines, undoing a hyphenation, and reordering columns change next to nothing; a dropped paragraph or a reworded sentence changes a lot. Pairs rather than words so that it works for text written without spaces between words.
    static func isFaithful(_ answer: String, to visionTranscript: String, tolerance: Double = 0.15, allowance: Int = 24) -> Bool {
        let expected = characterPairs(of: visionTranscript)
        let written = characterPairs(of: answer)
        var total = 0
        var difference = 0
        for (pair, count) in expected {
            total += count
            difference += max(0, count - (written[pair] ?? 0))
        }
        for (pair, count) in written {
            difference += max(0, count - (expected[pair] ?? 0))
        }
        return difference <= max(allowance, Int(Double(total) * tolerance))
    }

    /// The adjacent pairs of letters and digits in each word of `text`, lowercased, with how often each occurs. A word of one character counts as itself. *Consider removing with the hybrid.*
    static func characterPairs(of text: String) -> [String: Int] {
        var pairs: [String: Int] = [:]
        var previous: Character?
        var lengthOfWord = 0

        func endWord() {
            if lengthOfWord == 1, let previous { pairs[String(previous), default: 0] += 1 }
            previous = nil
            lengthOfWord = 0
        }

        for character in text.lowercased() {
            guard character.isLetter || character.isNumber else {
                endWord()
                continue
            }
            if let previous { pairs[String([previous, character]), default: 0] += 1 }
            previous = character
            lengthOfWord += 1
        }
        endWord()
        return pairs
    }

    // MARK: Length (hybrid — consider removing)

    /// The longest answer that can still be the page in the hybrid: its text again, with room for markdown. *Consider removing with the hybrid (`maximumAnswerBytes` is the stop that stays).*
    static func hybridMaximumAnswerBytes(for visionTranscript: String) -> Int {
        visionTranscript.utf8.count * 2 + 2000
    }

    /// What the page's pictures cost the system model, as this early check assumes it: generously for one picture (195 tokens at most on AFM 3 Core Advanced). A page sent in several (the picture planner) costs more; that code counts them for real and gives way to the window. *Consider removing with the hybrid.*
    static let imageTokenAllowance = 320

    /// The context a page needs in the hybrid: the instructions, the image, the page's text as input, and the same text again — with room for markdown — as the answer. *Consider removing with the hybrid.*
    static func requiredContext(transcriptTokens: Int, instructionTokens: Int) -> Int {
        instructionTokens + imageTokenAllowance + transcriptTokens + transcriptTokens * 23 / 20 + 64
    }

    /// Refuses a page whose text can't fit the context window twice over, before anything is generated. If the tokens can't be counted the page is sent, and the window is the judge. *Consider removing with the hybrid: read from the picture alone, the page's text isn't part of the request.*
    fileprivate static func checkHybridLength(of visionText: String, instructions: String, model: SystemLanguageModel) async throws {
        guard let transcriptTokens = try? await model.tokenCount(for: hybridRequest(for: visionText)),
              let instructionTokens = try? await model.tokenCount(for: Instructions(instructions)) else { return }
        guard requiredContext(transcriptTokens: transcriptTokens, instructionTokens: instructionTokens) <= model.contextSize else {
            throw ModelTranscriptionError.pageTooLong
        }
    }
}

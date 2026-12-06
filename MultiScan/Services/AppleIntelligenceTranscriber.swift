//
//  AppleIntelligenceTranscriber.swift
//  MultiScan
//
//  The **Quality** OCR engine: the system's on-device language model (Foundation Models' `SystemLanguageModel`), which takes images as of the 27 releases. It is `OCREngineKind.appleIntelligence`, offered in every build, and what a device uses by default where Apple Intelligence can run.
//
//  ## It reads the page from the picture
//  The model is given the page image and the transcription prompt, and writes the page as markdown — its own reading of the characters, and the structure with it (headings, paragraphs, lists, tables). Vision's transcript is not shown to it.
//
//  Vision still decides one thing: **a page Vision found no text on is not sent** (`skipsPagesWithoutVisionText`). Shown a blank page, the model answers `[Illustration]` (macOS 27.3), and the blank back of every single-sided sheet would come in as a page of text instead of "No Text".
//
//  ## How well it reads — two observations that disagree
//  - **On the developer's iPhone, reading from the picture alone is good.** That is why it is the default.
//  - **On a Mac (macOS 27.3) it misread.** An image costs the model about 170 tokens whatever its size or format (a synthetic bitmap and the same page decoded from a JPEG gave identical answers), i.e. it sees the page small. A 110-word page at 40 pt came back with 7 words wrong, names above all ("Tobias Crane" → "Tracene Crome", "Port Ellery" → "Port Lilyby"); a 250-word page with 69 wrong; an ordinary 300-word page sent it into a loop that ran 170 s until the context window was full. Nothing in MultiScan's handling of the image explained the difference from the phone; the two may simply not run the same model. Worth measuring again on the Mac before the Mac build ships Quality as its default.
//
//  ## What keeps a bad answer out of a page
//  Each of these ends in a thrown error, and `OCRService.recognize` then keeps Vision's text and records why in `Page.ocrEngine`:
//  - **Loops**: the answer is streamed; `ModelTranscriber.endsInRepetitionLoop` watches its tail and stops a model that is repeating itself where it stands, instead of at the context window minutes later.
//  - **Runaways**: an answer longer than any page holds (`maximumAnswerBytes`) is stopped too.
//  - **A cut-off answer** (the Debug answer limit, or the context window) is never stored.
//  - **Guardrails**: the session uses `.permissiveContentTransformations` — this is a transformation of the user's own content, which is what that setting is for — and a page the model still won't take is `declined`.
//  There is **no check of the words** in this mode: nothing says what the page should have said. (The hybrid below had one.)
//
//  ## The hybrid, kept as a fallback — consider removing
//  The first version gave the model Vision's transcript along with the picture: Vision supplied the words, the model the layout, and `isFaithful` threw away an answer that strayed from Vision's text. It was built because of the Mac measurements above, and on that Mac it works (0 of 308 words different, 7 s a page) — at the price of inheriting every one of Vision's misreadings. It is no longer what runs: `AppleIntelligenceOptions.usesVisionText` (a Debug option, off) turns it on. Everything that exists only for it is in the extension at the bottom of this file, marked. **If picture-only reading holds up on the Mac as well, delete that extension, the option, and the two `if let visionText` branches in `transcribe`.**
//
//  ## Runtime options (a Debug feature)
//  `AppleIntelligenceOptions` is what the system lets an app say about a request — sampling, temperature, a limit on the answer, guardrails, and how hard to think where the model can — plus the hybrid's switch. Release builds always read with `.standard`.
//
//  `#if canImport(FoundationModels)` guards the model code, like `ProjectTitleSuggester`.
//

import Foundation
import CoreGraphics
import ImageIO
import os
#if canImport(FoundationModels)
import FoundationModels
#endif

/// How the system model is run for a page. **A Debug feature**: `OCREngineSettings.appleIntelligenceDebugOptions` edits it, and only a Debug build's imports get anything but `standard`.
nonisolated struct AppleIntelligenceOptions: Equatable, Sendable, Codable {
    /// How the next token is chosen.
    enum Sampling: String, CaseIterable, Sendable, Codable {
        /// Always the likeliest token: the same answer every time. What a transcription wants.
        case greedy
        /// Whatever the system does when nothing is said.
        case systemDefault
        /// At random among the `topK` likeliest tokens.
        case topK
        /// At random among the likeliest tokens that together reach `probabilityThreshold`.
        case probabilityThreshold

        var label: LocalizedStringResource {
            switch self {
            case .greedy: "Greedy"
            case .systemDefault: "System default"
            case .topK: "Random, top K"
            case .probabilityThreshold: "Random, probability threshold"
            }
        }
    }

    enum Guardrails: String, CaseIterable, Sendable, Codable {
        /// `.permissiveContentTransformations`: for putting the user's own content into another form.
        case permissiveTransformations
        /// The system's default guardrails.
        case systemDefault

        var label: LocalizedStringResource {
            switch self {
            case .permissiveTransformations: "Permissive"
            case .systemDefault: "System default"
            }
        }
    }

    /// How hard the model thinks before it answers. Only a model with the reasoning capability can be asked to (`AppleIntelligenceTranscriber.supportsReasoning`).
    enum Reasoning: String, CaseIterable, Sendable, Codable {
        case off, light, moderate, deep

        var label: LocalizedStringResource {
            switch self {
            case .off: "Off"
            case .light: "Light"
            case .moderate: "Moderate"
            case .deep: "Deep"
            }
        }
    }

    var sampling = Sampling.greedy
    var topK = 40
    var probabilityThreshold = 0.9
    /// `nil` = the system's.
    var temperature: Double?
    /// The most tokens an answer may run to; `nil` = no limit but the context window. An answer that reaches it is dropped, not stored cut off.
    var maximumResponseTokens: Int?
    var guardrails = Guardrails.permissiveTransformations
    var reasoning = Reasoning.off
    /// **The hybrid fallback — consider removing** (see the file comment). Off: the model reads the page from the picture alone. On: it is also given Vision's transcript, takes the words from it, and its answer is checked against it.
    var usesVisionText = false

    /// What every Release build reads with, and what a Debug build starts from.
    static let standard = AppleIntelligenceOptions()

    init() {}

    /// Lenient: a stored value from a build with other options (one more, one fewer, one renamed) keeps what it has in common with this one instead of being thrown away whole.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let standard = AppleIntelligenceOptions()
        sampling = (try? container.decodeIfPresent(Sampling.self, forKey: .sampling)) ?? standard.sampling
        topK = (try? container.decodeIfPresent(Int.self, forKey: .topK)) ?? standard.topK
        probabilityThreshold = (try? container.decodeIfPresent(Double.self, forKey: .probabilityThreshold)) ?? standard.probabilityThreshold
        temperature = (try? container.decodeIfPresent(Double.self, forKey: .temperature)) ?? nil
        maximumResponseTokens = (try? container.decodeIfPresent(Int.self, forKey: .maximumResponseTokens)) ?? nil
        guardrails = (try? container.decodeIfPresent(Guardrails.self, forKey: .guardrails)) ?? standard.guardrails
        reasoning = (try? container.decodeIfPresent(Reasoning.self, forKey: .reasoning)) ?? standard.reasoning
        usesVisionText = (try? container.decodeIfPresent(Bool.self, forKey: .usesVisionText)) ?? standard.usesVisionText
    }
}

nonisolated struct AppleIntelligenceTranscriber: PageTranscribing {
    var options = AppleIntelligenceOptions.standard

    /// `Page.ocrEngine` doesn't use it (`OCREngineKind.appleIntelligenceProvenance` has no model name: there is one system model).
    var modelName: String { "system" }

    /// Always: the model answers `[Illustration]` for a blank page, so a page Vision found nothing on stays Vision's blank page.
    var skipsPagesWithoutVisionText: Bool { true }

    /// The system model's context window in tokens, for showing; `nil` where there is no system model.
    static var contextSize: Int? {
        #if canImport(FoundationModels)
        isAvailable ? SystemLanguageModel.default.contextSize : nil
        #else
        nil
        #endif
    }

    /// Whether the system model can be asked to think before answering.
    static var supportsReasoning: Bool {
        #if canImport(FoundationModels)
        isAvailable && SystemLanguageModel.default.capabilities.contains(.reasoning)
        #else
        false
        #endif
    }

    /// Whether Apple Intelligence can read pages here, now: the device supports it, it is turned on, its model is on the device (`ProjectTitleSuggester.isModelAvailable`, the check the automatic titles have always used), and that model takes images.
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        ProjectTitleSuggester.isModelAvailable && SystemLanguageModel.default.capabilities.contains(.vision)
        #else
        false
        #endif
    }

    /// The longest answer that can still be a page — more than any page holds. Beyond it the model is writing something else, and is stopped.
    static let maximumAnswerBytes = 48_000

    // MARK: Transcribing

    func transcribe(_ image: CGImage, orientation: CGImagePropertyOrientation, prompt: String) async throws -> String {
        try await transcribe(image, orientation: orientation, prompt: prompt, visionTranscript: "")
    }

    func transcribe(_ image: CGImage, orientation: CGImagePropertyOrientation, prompt: String, visionTranscript: String) async throws -> String {
        // HYBRID FALLBACK (consider removing): `nil` is the way it works now — the picture alone. With the Debug option on, Vision's text goes along and the answer is held to it.
        let visionText: String? = options.usesVisionText ? visionTranscript.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if let visionText, visionText.isEmpty { throw ModelTranscriptionError.emptyTranscript }

        #if canImport(FoundationModels)
        // Putting a scan's text into another form is a transformation of the user's own content; the default guardrails are for prompts a person types.
        let model = SystemLanguageModel(guardrails: options.guardrails == .permissiveTransformations ? .permissiveContentTransformations : .default)
        guard case .available = model.availability else { throw ModelTranscriptionError.appleIntelligenceUnavailable }

        var instructions = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var limit = Self.maximumAnswerBytes
        if let visionText {
            // HYBRID FALLBACK (consider removing).
            instructions = Self.hybridInstructions(for: prompt)
            limit = Self.hybridMaximumAnswerBytes(for: visionText)
            try await Self.checkHybridLength(of: visionText, instructions: instructions, model: model)
        }

        // A fresh session per page: no conversation to carry, and the whole context window for this page.
        let session = LanguageModelSession(model: model, instructions: instructions)
        let started = ContinuousClock.now
        var answer = ""
        var checkedLength = 0
        var usage: LanguageModelSession.Usage?

        do {
            // Streamed, so an answer that has gone wrong can be stopped where it stands: leaving the loop ends the stream, and with it the generation.
            let stream = session.streamResponse(options: generationOptions, contextOptions: contextOptions(for: model)) {
                // Foundation Models applies the orientation before the model sees the pixels.
                Attachment(image, orientation: orientation)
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
        } catch let error as LanguageModelError {
            switch error {
            case .contextSizeExceeded:
                throw ModelTranscriptionError.pageTooLong
            case .guardrailViolation, .refusal:
                throw ModelTranscriptionError.declined
            default:
                throw error
            }
        }

        let seconds = (ContinuousClock.now - started) / .seconds(1)
        ModelTranscriber.logger.info("Apple Intelligence: page answered in \(seconds, format: .fixed(precision: 1)) s — prompt \(usage?.input.totalTokenCount ?? -1) tokens, answer \(usage?.output.totalTokenCount ?? -1)")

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
        return text
        #else
        throw ModelTranscriptionError.appleIntelligenceUnavailable
        #endif
    }

    #if canImport(FoundationModels)
    /// The request's options, from `options`.
    private var generationOptions: GenerationOptions {
        let sampling: GenerationOptions.SamplingMode? = switch options.sampling {
        case .greedy: .greedy
        case .systemDefault: nil
        case .topK: .random(top: max(1, options.topK))
        case .probabilityThreshold: .random(probabilityThreshold: min(max(options.probabilityThreshold, 0), 1))
        }
        return GenerationOptions(
            samplingMode: sampling,
            temperature: options.temperature.map { max(0, $0) },
            maximumResponseTokens: options.maximumResponseTokens.map { max(1, $0) }
        )
    }

    /// How hard to think — said only to a model that can; one that can't refuses the request.
    private func contextOptions(for model: SystemLanguageModel) -> ContextOptions {
        guard model.capabilities.contains(.reasoning) else { return ContextOptions() }
        let level: ContextOptions.ReasoningLevel? = switch options.reasoning {
        case .off: nil
        case .light: .light
        case .moderate: .moderate
        case .deep: .deep
        }
        return ContextOptions(reasoningLevel: level)
    }
    #endif
}

// MARK: - Hybrid fallback — CONSIDER REMOVING
//
// Everything in this extension exists only for the hybrid (`AppleIntelligenceOptions.usesVisionText`, a Debug option that is off): the model given Vision's transcript beside the picture, and its answer checked against that transcript. It is not what runs by default any more — see the file comment for why it was built and why it was set aside. Kept for now so the two ways of reading can still be compared on a device where the picture alone falls short.
//
// To remove: this extension; `usesVisionText`; the branches marked "HYBRID FALLBACK" in `transcribe`; `ModelTranscriptionError.unfaithfulTranscript` (`.pageTooLong` stays — the context window running out still maps to it); the hybrid's toggle in `EngineRuntimeOptions.swift`; and the hybrid's tests in `AppleIntelligenceTests`.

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

    /// The adjacent pairs of letters and digits in each word of `text`, lowercased, with how often each occurs. A word of one character counts as itself. *`isFaithful`'s helper; consider removing with the hybrid.*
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

    #if canImport(FoundationModels)
    /// What an image costs the system model, generously (about 170 tokens were measured, whatever the image's size). *Consider removing with the hybrid.*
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
    #endif
}

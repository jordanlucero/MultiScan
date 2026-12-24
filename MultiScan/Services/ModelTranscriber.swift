//
//  ModelTranscriber.swift
//  MultiScan
//
//  Transformer-based page transcription — the alternative to Vision as the *primary* OCR engine.
//
//  Three concrete transcribers, one protocol:
//  - `AppleIntelligenceTranscriber` (its own file) — the system's on-device model, the **Quality** engine every build offers. It reads the page from the picture, and is not called for a page Vision found no text on (`skipsPagesWithoutVisionText`).
//  - `CoreAITranscriber` — an on-device model exported with Apple's `coreai-models` tooling (`.aimodel` + tokenizer in a resource folder), loaded through `CoreAILanguageModel(resourcesAt:)` and driven with the Foundation Models `LanguageModelSession` API. Compiled only when the `CoreAILanguageModels` module is present (`canImport`), i.e. once the `https://github.com/apple/coreai-models` package is added to the app target; until then the factory returns the explanatory `CoreAIUnavailableTranscriber`.
//  - `ModelServerTranscriber` — macOS: talks to a model server over the OpenAI-compatible HTTP API (`POST {base}/v1/chat/completions`), sending the page as a base64 JPEG `image_url` part. LM Studio and Ollama are presets in Settings; llama.cpp's server, mlx-lm, Jan, or a machine elsewhere on the network work the same way.
//
//  Both return **markdown**; `MarkdownTranscriptConverter` turns it into stored attributed text. `OCRService` runs Vision first regardless and falls back to Vision's transcript if a transcriber throws or times out.
//
//  ## What the app needs for the server engine to work at all
//  - **App Sandbox ▸ Outgoing Connections (Client)** on macOS — `ENABLE_OUTGOING_NETWORK_CONNECTIONS` in the target's build settings. Without it the sandbox refuses the connection before it leaves the process (this was missing; every request failed).
//  - **`NSAllowsLocalNetworking`** in `Info.plist` — App Transport Security otherwise blocks plain `http://` to a local server. It covers loopback, `.local` names, and local IP addresses only; ATS stays on for everything else.
//  - **`NSLocalNetworkUsageDescription`** — in `Info.plist` too: the system asks before the app may reach another device on the local network (not needed for a server on the same Mac).
//
//  All three are there in every configuration. The Mac app is going to ship with this engine; what is missing is an interface for it that isn't the Debug one, and until then a Release build doesn't offer it (`OCREngine.swift`, "What ships"). iOS shares the Info.plist and has no use for these two keys, which do nothing by themselves.
//
//  ## How the client behaves
//  - **It finds the model before the first page, and loads it itself when it has to** (`ModelServerCatalog.swift`). Against LM Studio, a model that is already loaded is used with the context window it was loaded with; one that isn't is loaded with the context length from Settings. Left to itself, LM Studio loads a requested model with *its* default window (8,192 tokens) — which is where "MultiScan keeps using a small context" came from. MultiScan never sent a context size at all.
//  - **Reasoning is off unless asked for** (`reasoning_effort: "none"`). A reasoning model otherwise transcribes the page in its head first, several times over, and can spend its whole output limit there: measured against LM Studio with Gemma 4, 2,498 of 2,500 tokens went on thinking and the answer was empty; with reasoning off the page took 31 s instead of minutes. `reasoning_content` deltas are counted, never kept.
//  - **Streaming.** The request asks for a server-sent-event stream and assembles the answer from the deltas. A vision model can take a minute on a dense page; with a single buffered response the connection sits silent that whole time and trips `URLSession`'s idle timeout long before the per-page deadline. A server that ignores `stream` and answers with one JSON body is handled too.
//  - **One deadline.** `withTimeout` (the user's "timeout per page") bounds the whole exchange — a model load on the first page included — and cancels the request; the request's own idle timeout is set just above it so the two never race.
//  - **Bounded output, and a cut-off answer is never stored.** `max_tokens` (Settings ▸ Output limit) caps a model that runs on. An answer that ends with `finish_reason: "length"` — cut off by that limit or by the context window — is thrown away and the page keeps Vision's complete text, saying why: half a page that looks whole is the worse outcome.
//    A stream that simply ends, with neither a `finish_reason` nor `[DONE]`, is a server that went away while it was writing (`URLSession` reports no error for it), and is thrown away too.
//  - **Loops are stopped when they start.** `endsInRepetitionLoop` watches the tail of the stream; a model stuck repeating one line is dropped (closing the connection stops it) instead of being left to write to its limit.
//  - **Fields beyond the basic dialect are optional.** `reasoning_effort` and `stream_options` (token counts, logged) go out first; a server that answers 400 or 422 gets the request again without them, and the rest of the import uses that form.
//  - **Tidy transcripts.** `cleanedTranscript` drops a reasoning model's `<think>…</think>` preamble and the code fence some models wrap their whole answer in; `droppingUnopenedReasoning` drops a preamble whose opening tag stayed behind in the prompt.
//  - **Errors a person can act on.** "Couldn't reach the model server at … — is it running?" rather than a URL error code; the server's own error message when it sends one.
//  - **Circuit breaker.** `GuardedTranscriber` stops calling a transcriber after three consecutive failures, so an import of 300 pages against a server that went away costs three failures, not 300 timeouts. The remaining pages keep Vision's text and say why in `Page.ocrEngine`.
//
//  ## Why not a `LanguageModel` conformance for the server?
//  Foundation Models (27) has a public `LanguageModel` / `LanguageModelExecutor` protocol pair, so a server adapter *could* plug into `LanguageModelSession` exactly like `CoreAILanguageModel` does — one session API for all three engines, with guided generation and tool calling for free. That is a reasonable end state, deliberately not taken yet: a direct HTTP client is small, testable, and has no user-visible downside today. The adapter is sketched in the notes at the bottom of this file.
//
//  Shipping downloadable models (Background Assets) is out of scope here; `OCREngineConfiguration.coreAIModelURL` just points at a folder, wherever it came from.
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Security
import os

// MARK: - Protocol

/// A page-image → markdown transcriber. `Sendable` so `OCRService`'s `@concurrent` stage can hold one.
nonisolated protocol PageTranscribing: Sendable {
    /// Human-readable model identifier recorded in `Page.ocrEngine`.
    var modelName: String { get }

    /// Transcribes one page to GitHub-flavored markdown.
    /// - Parameters:
    ///   - image: the page's bitmap, upright.
    ///   - prompt: the user-editable instruction (`OCREngineConfiguration.transcriptionPrompt`).
    ///   - layout: what Vision made of the same bitmap (its transcript, and where every line is), for a transcriber that wants it: Apple Intelligence plans the pictures it sends from it, and holds the answer against the transcript. The others ignore it.
    func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String

    /// Whether a page Vision found no text on should be left alone: the transcriber isn't called, and the page stays Vision's (blank). For a model that makes something of an empty page, or that works from Vision's text.
    var skipsPagesWithoutVisionText: Bool { get }

    /// The caller's deadline for one page ran out (`ModelTranscriber.withTimeout`). The call itself can't tell: the deadline *cancels* it, and a cancellation is also what a deleted project looks like. `GuardedTranscriber` counts it as a failure; nothing else needs to care.
    func deadlineExpired(after seconds: TimeInterval)
}

nonisolated extension PageTranscribing {
    var skipsPagesWithoutVisionText: Bool { false }

    func deadlineExpired(after seconds: TimeInterval) {}
}

nonisolated enum ModelTranscriptionError: LocalizedError, Sendable {
    case coreAIUnavailable(reason: String)
    case serverUnreachable(address: String)
    case server(status: Int, message: String)
    case malformedResponse
    case emptyTranscript
    case imageEncodingFailed
    case timedOut(TimeInterval)
    /// The answer was cut off by the output limit or the context window. `whileReasoning`: the model was still thinking and hadn't written a word of the page.
    case outputLimitReached(whileReasoning: Bool)
    /// The answer turned into a loop and was stopped.
    case repeatingOutput
    /// The circuit breaker opened: earlier pages failed, so this one wasn't attempted.
    case suspended(after: String)
    /// Apple Intelligence can't run right now (switched off, or its model isn't on the device yet).
    case appleIntelligenceUnavailable
    /// The system model wouldn't work on this page's content (its guardrails, or a refusal).
    case declined
    /// The page's text and an answer of the same length don't fit the system model's context window.
    case pageTooLong
    /// The model's text isn't the page's: measured against Vision's reading, too much is missing or new (`AppleIntelligenceTranscriber.isFaithful`). Only the hybrid fallback throws it.
    case unfaithfulTranscript
    /// The answer is a fraction of the length of the page Vision read: the model stopped early, or — with permissive guardrails, where a refusal doesn't throw — answered that it can't help (`AppleIntelligenceTranscriber.isPlausiblyComplete`).
    case incompleteTranscript
    /// The page is in a language the system model doesn't support.
    case unsupportedLanguage

    /// Whether the failure is about *this page* rather than about the model: it answered, or could have, and the next page may be fine. `GuardedTranscriber` doesn't count these toward giving up on the model.
    var isAboutThePage: Bool {
        switch self {
        case .emptyTranscript, .declined, .pageTooLong, .unfaithfulTranscript, .incompleteTranscript, .unsupportedLanguage, .repeatingOutput: true
        // Cut off while writing is a long page. Cut off while still thinking is a setting that spoils every page.
        case .outputLimitReached(let whileReasoning): !whileReasoning
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .coreAIUnavailable(let reason):
            return String(localized: "The on-device model can’t run: \(reason)")
        case .serverUnreachable(let address):
            return String(localized: "Couldn’t reach the model server at \(address). Is it running?")
        case .server(let status, let message):
            return String(localized: "The model server returned \(status): \(message)")
        case .malformedResponse:
            return String(localized: "The model server’s response could not be read.")
        case .emptyTranscript:
            return String(localized: "The model returned no text for this page.")
        case .imageEncodingFailed:
            return String(localized: "The page image could not be encoded for the model.")
        case .timedOut(let seconds):
            return String(localized: "The model didn’t answer within \(Int(seconds)) seconds.")
        case .outputLimitReached(let whileReasoning):
            return whileReasoning
                ? String(localized: "The model spent its whole output limit thinking and wrote no text. Turn its thinking off, or raise the limit.")
                : String(localized: "The model’s answer was cut off at its output limit.")
        case .repeatingOutput:
            return String(localized: "The model started repeating itself and was stopped.")
        case .suspended(let reason):
            return String(localized: "The model was skipped after repeated failures (\(reason)).")
        case .appleIntelligenceUnavailable:
            return String(localized: "Apple Intelligence isn’t available right now.")
        case .declined:
            return String(localized: "Apple Intelligence declined to read this page.")
        case .pageTooLong:
            return String(localized: "The page has more text than Apple Intelligence can read at once.")
        case .unfaithfulTranscript:
            return String(localized: "Apple Intelligence’s text didn’t match the page.")
        case .incompleteTranscript:
            return String(localized: "Apple Intelligence left out most of the page.")
        case .unsupportedLanguage:
            return String(localized: "Apple Intelligence doesn’t support this page’s language.")
        }
    }
}

// MARK: - Factory

nonisolated enum ModelTranscriber {
    static let logger = Logger(subsystem: "co.jservices.MultiScan", category: "ModelTranscriber")

    /// The transcriber for `configuration`, or `nil` when the configuration says Vision only. Each call returns a fresh circuit breaker, so make one per import (or per one-off page operation) and reuse it for that work.
    static func make(for configuration: OCREngineConfiguration) -> (any PageTranscribing)? {
        switch configuration.kind {
        case .vision:
            return nil
        case .appleIntelligence:
            return GuardedTranscriber(AppleIntelligenceTranscriber(options: configuration.appleIntelligence, page: configuration.appleIntelligencePage))
        case .coreAI:
            guard let url = configuration.coreAIModelURL else { return nil }
            #if canImport(CoreAILanguageModels)
            return GuardedTranscriber(CoreAITranscriber(resourcesURL: url))
            #else
            return GuardedTranscriber(CoreAIUnavailableTranscriber(resourcesURL: url))
            #endif
        case .modelServer:
            return GuardedTranscriber(ModelServerTranscriber(
                baseURL: configuration.serverBaseURL,
                modelID: configuration.serverModelID,
                apiKey: configuration.serverAPIKey,
                idleTimeout: configuration.transformerTimeout + 15,
                contextLength: configuration.serverContextLength,
                maxOutputTokens: configuration.serverMaxOutputTokens,
                allowsReasoning: configuration.serverAllowsReasoning,
                imageMaxPixelSize: configuration.serverImageMaxPixelSize
            ))
        }
    }

    /// Runs `operation` with a deadline. Transformers can hang on a pathological page; the pipeline must keep moving. Time the app wasn't running doesn't count (`runningTime`).
    static func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ operation: @Sendable @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await runningTime(.seconds(seconds))
                throw ModelTranscriptionError.timedOut(seconds)
            }
            // First to finish wins; cancel the other.
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw ModelTranscriptionError.timedOut(seconds) }
            return result
        }
    }

    /// Waits until the app has been running for `duration`. A Mac that sleeps in the middle of a page, or an iPhone app that is suspended there, is not a model that takes too long.
    ///
    /// Slept in one piece, the deadline had passed by the time the app ran again, and the page was given up on. No clock leaves out both: `SuspendingClock` stops while the system is asleep, but not while an app is suspended on a device that is awake. In short pieces, an interruption costs the piece it falls into and no more.
    /// - Parameter sleep: tests pass their own.
    static func runningTime(_ duration: Duration, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws {
        var remaining = duration
        while remaining > .zero {
            let piece = min(remaining, .seconds(5))
            try await sleep(piece)
            remaining -= piece
        }
    }

    /// Downscaled JPEG of an upright `image` for sending to a model. Vision-language models work on ~1–2 MP inputs; sending a 12 MP scan wastes bandwidth and context.
    static func jpegForModel(_ image: CGImage, maxPixelSize: Int = 2048, quality: CGFloat = 0.85) -> Data? {
        PlatformImage.thumbnailData(of: image, maxPixelSize: maxPixelSize, as: .jpeg, quality: quality)
    }

    /// Whether `text` ends in a loop: its last `window` bytes are one unit of at most `maximumPeriod` bytes, over and over. A model that falls into this never comes out; it writes until its output limit, minutes later.
    ///
    /// Deliberately hard to trigger — at least five whole repetitions filling 2,000 bytes with nothing else between them. Dot leaders, ruled table rows, and a refrain are all shorter than that or interrupted by other text.
    static func endsInRepetitionLoop(_ text: String, window: Int = 2000, maximumPeriod: Int = 400) -> Bool {
        let tail = Array(text.utf8.suffix(window))
        guard tail.count == window, maximumPeriod < window else { return false }
        for period in 1...maximumPeriod {
            var repeats = true
            for index in period..<window where tail[index] != tail[index - period] {
                repeats = false
                break
            }
            if repeats { return true }
        }
        return false
    }

    /// A model's answer with the wrapping some models add removed: a reasoning model's `<think>…</think>` block, and a code fence around the *whole* answer (```` ```markdown … ``` ````). Fences inside the transcript are left alone — they may be the page's content.
    static func cleanedTranscript(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Reasoning preamble: a block that *opens* the answer. An unterminated one (the model ran out of tokens while thinking) leaves nothing usable. A tag further in is the page's own text — a manual about language models, a listing of XML — and stripping from it to the end cut such a page short without a sign.
        while let open = text.range(of: "<think>", options: [.caseInsensitive, .anchored]) {
            if let close = text.range(of: "</think>", options: .caseInsensitive, range: open.upperBound..<text.endIndex) {
                text.removeSubrange(open.lowerBound..<close.upperBound)
            } else {
                text = ""
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return strippingOuterCodeFence(text)
    }

    /// `text` without a code fence around the *whole* of it — and only one that labels the answer as markdown or text (or carries no label) and isn't the first of several. A page that is one listing (```` ```python ````) is content, and so are separate listings at the top and bottom of a page; unwrapping those turned code into markdown (`__init__` became a bold "init") or prose into code. The one rule, for the transcriber and the markdown converter alike.
    static func strippingOuterCodeFence(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```"), text.count > 6 {
            var lines = text.components(separatedBy: "\n")
            if lines.count >= 2, lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
                let opener = lines.removeFirst().dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                lines.removeLast()
                let inner = lines.joined(separator: "\n")
                // Only unwrap a fence that labels the answer as markdown/text (or is unlabeled) and isn't the first of several.
                if ["", "markdown", "md", "text"].contains(opener), !inner.contains("```") {
                    text = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return text
    }
}

// MARK: - Circuit breaker

/// Wraps a transcriber and stops calling it after `failureLimit` consecutive failures; later calls throw `.suspended` immediately. A success resets the count. One per import, so each import starts with a clean slate.
nonisolated final class GuardedTranscriber: PageTranscribing {
    static let failureLimit = 3

    private let base: any PageTranscribing
    private let state = OSAllocatedUnfairLock(initialState: (failures: 0, lastError: ""))

    init(_ base: any PageTranscribing) {
        self.base = base
    }

    var modelName: String { base.modelName }

    /// `true` once the breaker has opened.
    var isSuspended: Bool {
        state.withLock { $0.failures >= Self.failureLimit }
    }

    var skipsPagesWithoutVisionText: Bool { base.skipsPagesWithoutVisionText }

    func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
        let (failures, lastError) = state.withLock { ($0.failures, $0.lastError) }
        if failures >= Self.failureLimit {
            throw ModelTranscriptionError.suspended(after: lastError)
        }
        do {
            let result = try await base.transcribe(image, prompt: prompt, layout: layout)
            // Not every transcriber throws when it is cancelled: a system model's stream just ends. What came back is then neither an answer nor a sign that the model works — the deadline may be what cancelled it.
            try Task.checkCancellation()
            state.withLock { $0.failures = 0 }
            return result
        } catch where error is CancellationError || Task.isCancelled {
            throw CancellationError()
        } catch let error as ModelTranscriptionError where error.isAboutThePage {
            // The model answered (or would have); a blank page, or one it can't take, isn't the model being broken.
            state.withLock { $0.failures = 0 }
            throw error
        } catch {
            state.withLock {
                $0.failures += 1
                $0.lastError = String(error.localizedDescription.prefix(60))
            }
            throw error
        }
    }

    /// A page that ran into the deadline is a failure like any other. It has to be reported from outside (`OCRService.recognize`): in `transcribe` above, a timed-out call ends in a `CancellationError`, which is deliberately not counted — so a server that accepted connections and then said nothing cost the full timeout on *every* page, and the breaker never opened.
    func deadlineExpired(after seconds: TimeInterval) {
        state.withLock {
            $0.failures += 1
            $0.lastError = String((ModelTranscriptionError.timedOut(seconds).errorDescription ?? "").prefix(60))
        }
    }
}

// MARK: - Model server (OpenAI-compatible HTTP)

/// Chat-completions client for a server speaking the OpenAI dialect (LM Studio, Ollama, llama.cpp, mlx-lm, …). One request per page, streamed. One instance per import: it finds (or loads) the model once and keeps what it learned.
nonisolated final class ModelServerTranscriber: PageTranscribing {
    let baseURL: URL
    let modelID: String
    let apiKey: String?
    /// Seconds the connection may sit silent (a model loading, or thinking before its first token). Kept above the per-page deadline so that deadline is the one that fires.
    let idleTimeout: TimeInterval
    /// The context window to load the model with when MultiScan is the one loading it (`nil` = the server's default). A model that is already loaded keeps the window it has.
    let contextLength: Int?
    /// Upper bound on one page's answer, in tokens (`nil` = none; the context window is then the only bound).
    let maxOutputTokens: Int?
    /// Let a reasoning model think before it answers. Off by default: see `defaultMaxOutputTokens`.
    let allowsReasoning: Bool
    /// Longest side of the image sent to the model, in pixels.
    let imageMaxPixelSize: Int

    /// A full, dense page is on the order of 1,500 tokens; this leaves room for tables while stopping a model that runs on.
    ///
    /// It is only enough because reasoning is off by default. Measured against LM Studio (Gemma 4, one book page): with the model's default reasoning the whole allowance went on thinking — 2,498 of 2,500 tokens, no transcript — and the 8,192 of a real import took six minutes a page; with reasoning off the same page took 31 seconds and 589 tokens.
    static let defaultMaxOutputTokens = 8192
    static let defaultImageMaxPixelSize = 2048
    /// Room for the page image, the prompt, and a full answer. Asked for when MultiScan loads the model itself.
    static let defaultContextLength = 16_384

    private let preparation = Preparation()
    private let state = OSAllocatedUnfairLock(initialState: (modelName: String?.none, sendsPlainRequests: false))

    init(
        baseURL: URL,
        modelID: String,
        apiKey: String? = nil,
        idleTimeout: TimeInterval = 135,
        contextLength: Int? = nil,
        maxOutputTokens: Int? = ModelServerTranscriber.defaultMaxOutputTokens,
        allowsReasoning: Bool = false,
        imageMaxPixelSize: Int = ModelServerTranscriber.defaultImageMaxPixelSize
    ) {
        self.baseURL = baseURL
        self.modelID = modelID
        self.apiKey = apiKey
        self.idleTimeout = idleTimeout
        self.contextLength = contextLength
        self.maxOutputTokens = maxOutputTokens
        self.allowsReasoning = allowsReasoning
        self.imageMaxPixelSize = imageMaxPixelSize
    }

    /// The model's identifier — the one the server resolved once a page has been sent, the configured one before that.
    var modelName: String {
        state.withLock { $0.modelName } ?? (modelID.isEmpty ? "default" : modelID)
    }

    /// No caching, no cookies, and fail straight away when the server isn't there instead of waiting for connectivity.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    /// `{base}/v1/<path>`, tolerating a base the user typed with a trailing slash or with `/v1` already on it.
    static func endpoint(_ path: String, base: URL) -> URL {
        var root = base
        if root.lastPathComponent == "v1" { root = root.deletingLastPathComponent() }
        return root.appending(path: "v1").appending(path: path)
    }

    // MARK: Finding the model

    /// Runs the lookup once and shares the answer with every page of the import. A failed lookup isn't kept, so the next page tries again.
    private actor Preparation {
        private var task: Task<ModelServerTarget, Error>?

        func target(_ resolve: @Sendable @escaping () async throws -> ModelServerTarget) async throws -> ModelServerTarget {
            let task = self.task ?? Task { try await resolve() }
            self.task = task
            do {
                // The page's deadline (or a cancelled import) must be able to stop a model load that is taking minutes.
                return try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
            } catch {
                if self.task == task { self.task = nil }
                throw error
            }
        }

        func invalidate() {
            task = nil
        }
    }

    /// Where requests go: the model as the server has it loaded, loading it first when it isn't (see `ModelServerCatalog.swift` for the rules).
    private func resolveTarget() async throws -> ModelServerTarget {
        let passthrough = ModelServerTarget(requestModel: modelID.isEmpty ? nil : modelID, modelName: modelID.isEmpty ? nil : modelID)
        let catalog: ModelServerCatalog
        do {
            catalog = try await ModelServerAPI.catalog(baseURL: baseURL, apiKey: apiKey)
        } catch ModelTranscriptionError.malformedResponse {
            // A server with no model list at all: nothing to learn, just send the page.
            return passthrough
        } catch ModelTranscriptionError.server(404, _) {
            return passthrough
        }

        switch catalog.plan(for: modelID) {
        case .use(let target):
            ModelTranscriber.logger.info("Model server: using \(target.requestModel ?? "the server's default", privacy: .public), context \(target.contextLength.map(String.init) ?? "unknown", privacy: .public)")
            return target
        case .load(let model):
            let requested = contextLength.map { min($0, model.maxContextLength ?? $0) }
            ModelTranscriber.logger.info("Model server: loading \(model.id, privacy: .public) with context \(requested.map(String.init) ?? "default", privacy: .public)")
            let instance = try await ModelServerAPI.load(model: model.id, contextLength: requested, baseURL: baseURL, apiKey: apiKey)
            return ModelServerTarget(
                requestModel: instance.id,
                modelName: model.id,
                contextLength: instance.contextLength,
                canTurnReasoningOff: model.canTurnReasoningOff
            )
        }
    }

    // MARK: Transcribing

    func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
        guard let jpeg = ModelTranscriber.jpegForModel(image, maxPixelSize: imageMaxPixelSize) else {
            throw ModelTranscriptionError.imageEncodingFailed
        }
        let target = try await preparation.target { [self] in try await resolveTarget() }
        if let name = target.modelName {
            state.withLock { $0.modelName = name }
        }

        let started = ContinuousClock.now
        let completion: Completion
        do {
            completion = try await complete(prompt: prompt, imageURL: "data:image/jpeg;base64," + jpeg.base64EncodedString(), target: target)
        } catch let error as ModelTranscriptionError {
            // The server refused: the model may have been unloaded since it was looked up. Look again for the next page.
            if case .server = error { await preparation.invalidate() }
            throw error
        }

        let seconds = (ContinuousClock.now - started) / .seconds(1)
        let usage = completion.usage
        ModelTranscriber.logger.info("Model server: page answered in \(seconds, format: .fixed(precision: 1)) s — finish \(completion.finishReason ?? "?", privacy: .public), prompt \(usage?.promptTokens ?? -1) tokens, answer \(usage?.completionTokens ?? -1), of which reasoning \(usage?.reasoningTokens ?? -1)")

        let text = Self.droppingUnopenedReasoning(completion.text).trimmingCharacters(in: .whitespacesAndNewlines)
        if completion.stoppedForRepetition {
            throw ModelTranscriptionError.repeatingOutput
        }
        if completion.finishReason == "length" {
            // Cut off by the output limit or by the context window. A partial page that looks whole is worse than Vision's complete one.
            throw ModelTranscriptionError.outputLimitReached(whileReasoning: text.isEmpty && completion.reasoningCharacters > 0)
        }
        guard !text.isEmpty else { throw ModelTranscriptionError.emptyTranscript }
        return text
    }

    /// `text` without the reasoning in front of a `</think>` that nothing opened. The chat template of some models writes the `<think>` itself, at the end of the prompt, so on a server that doesn't separate reasoning the answer starts in the middle of a thought. Only a tag that ends its line counts: one printed on the page stands inside a sentence. Not in `cleanedTranscript`, which every engine's text goes through.
    static func droppingUnopenedReasoning(_ text: String) -> String {
        guard let close = text.range(of: "</think>", options: .caseInsensitive),
              text.range(of: "<think>", options: .caseInsensitive, range: text.startIndex..<close.lowerBound) == nil,
              text[close.upperBound...].prefix(while: { !$0.isNewline }).allSatisfy(\.isWhitespace) else { return text }
        return String(text[close.upperBound...])
    }

    /// One page's request. Sent first with the two fields beyond the basic dialect (`reasoning_effort`, `stream_options`); a server that rejects the request gets it again without them, and from then on only that form.
    private func complete(prompt: String, imageURL: String, target: ModelServerTarget) async throws -> Completion {
        func request(extended: Bool) -> ChatRequest {
            ChatRequest(
                model: target.requestModel,
                messages: [.init(role: "user", content: [.text(prompt), .imageURL(imageURL)])],
                temperature: 0,
                maxTokens: maxOutputTokens,
                stream: true,
                streamOptions: extended ? .init(includeUsage: true) : nil,
                // "none" is what turns thinking off (checked against LM Studio; `reasoning: "off"` and friends are ignored there). Not sent to a model LM Studio says can't switch it off.
                reasoningEffort: extended && !allowsReasoning && target.canTurnReasoningOff != false ? "none" : nil
            )
        }

        if !state.withLock({ $0.sendsPlainRequests }) {
            do {
                return try await send(request(extended: true))
            } catch ModelTranscriptionError.server(let status, let message) where Self.refusesOptionalFields(status: status) {
                ModelTranscriber.logger.notice("Model server refused the request (\(message, privacy: .public)); retrying without reasoning_effort/stream_options")
                let completion = try await send(request(extended: false))
                state.withLock { $0.sendsPlainRequests = true }
                return completion
            }
        }
        return try await send(request(extended: false))
    }

    /// Whether a status is how a server says "I don't take that field". 400 is the OpenAI dialect's answer (LM Studio, llama.cpp, Ollama); servers built on a validating framework (FastAPI: vLLM, LiteLLM and others) answer 422. Those got no second request, and every page fell back to Vision.
    static func refusesOptionalFields(status: Int) -> Bool {
        status == 400 || status == 422
    }

    private func send(_ body: ChatRequest) async throws -> Completion {
        var request = URLRequest(url: Self.endpoint("chat/completions", base: baseURL))
        request.httpMethod = "POST"
        request.timeoutInterval = idleTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(body)
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (bytes, response) = try await Self.session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw ModelTranscriptionError.malformedResponse }
            guard (200..<300).contains(http.statusCode) else {
                var data = Data()
                for try await byte in bytes.prefix(16_384) { data.append(byte) }
                throw ModelTranscriptionError.server(status: http.statusCode, message: Self.errorMessage(from: data))
            }
            return try await Self.collect(bytes)
        } catch let error as URLError {
            throw Self.transcriptionError(for: error, address: ModelServerCredentialStore.displayAddress(of: baseURL))
        }
    }

    /// What one request produced.
    struct Completion: Sendable, Equatable {
        /// The answer, without any reasoning the server reported separately.
        var text = ""
        /// How much the model thought (characters of `reasoning_content`), to tell "thought and wrote nothing" from "wrote nothing".
        var reasoningCharacters = 0
        /// The server's `finish_reason`: "stop", or "length" when the answer was cut off.
        var finishReason: String?
        var usage: Usage?
        /// The stream was abandoned because the answer had turned into a loop.
        var stoppedForRepetition = false
    }

    /// Assembles the answer from a server-sent-event stream — or, when the server ignored `stream` and sent one JSON document, from that. Stops reading (which stops the model) once the answer is plainly repeating itself.
    /// - Parameter maximumBufferedBytes: the most that is held of a response that isn't (yet) an event stream, and of any one line of one that is.
    static func collect<Bytes: AsyncSequence & Sendable>(
        _ bytes: Bytes,
        maximumBufferedBytes: Int = ModelServerTranscriber.maximumBufferedBytes,
        maximumAnswerBytes: Int = ModelServerTranscriber.maximumAnswerBytes
    ) async throws -> Completion where Bytes.Element == UInt8 {
        var completion = Completion()
        // Only needed for the "one JSON document" case, so only kept until the first event shows this is a stream.
        var raw = Data()
        var sawEvent = false
        var line = Data()
        var checkedLength = 0

        func consume(_ lineData: Data) throws -> Bool {
            guard let text = String(data: lineData, encoding: .utf8) else { return false }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { return false }
            sawEvent = true
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { return true }
            guard let data = payload.data(using: .utf8), let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data) else { return false }
            if let failure = chunk.error {
                throw ModelTranscriptionError.server(status: 200, message: failure.message)
            }
            if let choice = chunk.choices?.first {
                completion.text += choice.delta?.content ?? ""
                completion.reasoningCharacters += (choice.delta?.reasoningContent ?? choice.delta?.reasoning ?? "").count
                if let reason = choice.finishReason { completion.finishReason = reason }
            }
            if let usage = chunk.usage { completion.usage = usage }
            // No page is this long. A server that ignores the output limit and never repeats itself would otherwise be collected until the page's deadline.
            guard completion.text.utf8.count <= maximumAnswerBytes else { throw ModelTranscriptionError.malformedResponse }

            // A loop only ever gets longer; look at the tail each time a few lines' worth has arrived.
            if completion.text.utf8.count - checkedLength >= 256 {
                checkedLength = completion.text.utf8.count
                if ModelTranscriber.endsInRepetitionLoop(completion.text) {
                    completion.stoppedForRepetition = true
                    return true
                }
            }
            return false
        }

        for try await byte in bytes {
            try Task.checkCancellation()
            if !sawEvent {
                // A server that sends neither events nor an end: stop reading rather than buffer whatever it sends until the page's deadline.
                guard raw.count < maximumBufferedBytes else { throw ModelTranscriptionError.malformedResponse }
                raw.append(byte)
            }
            if byte == UInt8(ascii: "\n") {
                if try consume(line) { return completion }
                line.removeAll(keepingCapacity: true)
                if sawEvent, !raw.isEmpty { raw = Data() }
            } else if byte != UInt8(ascii: "\r") {
                guard line.count < maximumBufferedBytes else { throw ModelTranscriptionError.malformedResponse }
                line.append(byte)
            }
        }
        if !line.isEmpty, try consume(line) { return completion }
        if sawEvent {
            // The bytes ran out without `[DONE]` (which returns above). Without a finish reason either, the connection closed in the middle of the answer.
            guard completion.finishReason != nil else { throw ModelTranscriptionError.malformedResponse }
            return completion
        }

        // Not an event stream: a single chat-completion document.
        if let response = try? JSONDecoder().decode(ChatResponse.self, from: raw) {
            if let failure = response.error {
                throw ModelTranscriptionError.server(status: 200, message: failure.message)
            }
            if let choice = response.choices?.first {
                completion.text = choice.message.content ?? ""
                completion.reasoningCharacters = (choice.message.reasoningContent ?? choice.message.reasoning ?? "").count
                completion.finishReason = choice.finishReason
                completion.usage = response.usage
                return completion
            }
        }
        throw ModelTranscriptionError.malformedResponse
    }

    /// `collect`'s default bound on what it buffers. A page's answer is a few kilobytes; this only limits a server that misbehaves.
    static let maximumBufferedBytes = 16 * 1024 * 1024

    /// `collect`'s default bound on the answer it assembles from a stream (separate from the bound above, which is about one line and about a response that isn't a stream).
    static let maximumAnswerBytes = 8 * 1024 * 1024

    /// The whole body of a small response (a model list, the answer to a load request), up to `limit` bytes. `URLSession.data(for:)` has no ceiling, and its timeout only counts silence: a server that keeps sending is buffered for as long as it likes.
    static func boundedData(for request: URLRequest, limit: Int = 4 * 1024 * 1024) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw ModelTranscriptionError.malformedResponse }
            data.append(byte)
        }
        return (data, response)
    }

    /// `GET {base}/v1/models` → model identifiers. `ModelServerAPI.catalog` is what the app asks; this is its answer for a server without LM Studio's API.
    static func listModels(baseURL: URL, apiKey: String? = nil, timeout: TimeInterval = 10) async throws -> [String] {
        var request = URLRequest(url: endpoint("models", base: baseURL))
        request.timeoutInterval = timeout
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, response) = try await boundedData(for: request)
            guard let http = response as? HTTPURLResponse else { throw ModelTranscriptionError.malformedResponse }
            guard (200..<300).contains(http.statusCode) else {
                throw ModelTranscriptionError.server(status: http.statusCode, message: errorMessage(from: data))
            }
            guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else { throw ModelTranscriptionError.malformedResponse }
            return list.data.map(\.id)
        } catch let error as URLError {
            throw transcriptionError(for: error, address: ModelServerCredentialStore.displayAddress(of: baseURL))
        }
    }

    /// The server's own explanation when it sends the OpenAI error shape; otherwise the start of whatever it sent.
    static func errorMessage(from data: Data) -> String {
        if let failure = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) { return failure.error.message }
        return String(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }

    static func transcriptionError(for error: URLError, address: String) -> Error {
        switch error.code {
        case .cancelled:
            return CancellationError()
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .notConnectedToInternet, .secureConnectionFailed, .appTransportSecurityRequiresSecureConnection:
            return ModelTranscriptionError.serverUnreachable(address: address)
        case .timedOut:
            return ModelTranscriptionError.serverUnreachable(address: address)
        default:
            return error
        }
    }

    // MARK: Wire types (OpenAI chat-completions dialect)

    struct ChatRequest: Encodable {
        struct Message: Encodable {
            enum Part: Encodable {
                case text(String)
                case imageURL(String)

                func encode(to encoder: Encoder) throws {
                    var container = encoder.container(keyedBy: CodingKeys.self)
                    switch self {
                    case .text(let text):
                        try container.encode("text", forKey: .type)
                        try container.encode(text, forKey: .text)
                    case .imageURL(let url):
                        try container.encode("image_url", forKey: .type)
                        try container.encode(["url": url], forKey: .imageURL)
                    }
                }

                enum CodingKeys: String, CodingKey {
                    case type, text
                    case imageURL = "image_url"
                }
            }
            let role: String
            let content: [Part]
        }
        struct StreamOptions: Encodable {
            let includeUsage: Bool
            enum CodingKeys: String, CodingKey { case includeUsage = "include_usage" }
        }
        let model: String?
        let messages: [Message]
        let temperature: Double
        /// Left out of the request when `nil`.
        let maxTokens: Int?
        let stream: Bool
        /// Asks for token counts in the stream's last event.
        let streamOptions: StreamOptions?
        let reasoningEffort: String?

        enum CodingKeys: String, CodingKey {
            case model, messages, temperature, stream
            case maxTokens = "max_tokens"
            case streamOptions = "stream_options"
            case reasoningEffort = "reasoning_effort"
        }
    }

    /// Token counts, as the server reports them at the end of an answer.
    struct Usage: Decodable, Sendable, Equatable {
        var promptTokens: Int?
        var completionTokens: Int?
        var reasoningTokens: Int?

        init(promptTokens: Int? = nil, completionTokens: Int? = nil, reasoningTokens: Int? = nil) {
            self.promptTokens = promptTokens
            self.completionTokens = completionTokens
            self.reasoningTokens = reasoningTokens
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            promptTokens = try container.decodeIfPresent(Int.self, forKey: .promptTokens)
            completionTokens = try container.decodeIfPresent(Int.self, forKey: .completionTokens)
            reasoningTokens = try? container.nestedContainer(keyedBy: DetailKeys.self, forKey: .details).decodeIfPresent(Int.self, forKey: .reasoningTokens)
        }

        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
            case details = "completion_tokens_details"
        }
        enum DetailKeys: String, CodingKey { case reasoningTokens = "reasoning_tokens" }
    }

    /// A server's error: the OpenAI shape (`"error": {"message": "…"}`) or a bare string (`"error": "model not found"` — Ollama, and others in a stream). The string form used not to decode at all: the event carrying it was skipped, and the page was reported as "the model returned no text" instead of with the server's reason.
    struct Failure: Decodable {
        let message: String

        init(from decoder: Decoder) throws {
            if let text = try? decoder.singleValueContainer().decode(String.self) {
                message = text
            } else {
                message = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .message)
            }
        }

        private enum CodingKeys: String, CodingKey { case message }
    }

    /// The parts of an answer both response shapes share: a streamed `delta` and a whole `message`. Reasoning arrives as `reasoning_content` (LM Studio, llama.cpp) or `reasoning` (Ollama).
    struct AnswerPart: Decodable {
        let content: String?
        let reasoningContent: String?
        let reasoning: String?

        enum CodingKeys: String, CodingKey {
            case content, reasoning
            case reasoningContent = "reasoning_content"
        }
    }

    struct ChatResponse: Decodable {
        struct Choice: Decodable {
            let message: AnswerPart
            let finishReason: String?
            enum CodingKeys: String, CodingKey {
                case message
                case finishReason = "finish_reason"
            }
        }
        let choices: [Choice]?
        let usage: Usage?
        let error: Failure?
    }

    /// One `data:` event of a streamed completion. The last one may carry only `usage`.
    struct StreamChunk: Decodable {
        struct Choice: Decodable {
            let delta: AnswerPart?
            let finishReason: String?
            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }
        }
        let choices: [Choice]?
        let usage: Usage?
        let error: Failure?
    }

    struct ErrorEnvelope: Decodable {
        let error: Failure
    }

    struct ModelList: Decodable {
        struct Model: Decodable { let id: String }
        let data: [Model]
    }
}

// MARK: - API key storage

/// The model server's optional API key, in the keychain (a generic password owned by the app). Local servers rarely need one; when they do it is still a credential and doesn't belong in UserDefaults.
nonisolated enum ModelServerCredentialStore {
    private static let service = "co.jservices.MultiScan.model-server"
    /// The account of the single item kept before keys were stored per server.
    private static let legacyAccount = "api-key"

    /// **A key belongs to the server it was entered for.** One item for "the server" meant that changing the address — or pausing while typing one — sent the previous server's key to the new host with the very next request, and an import resumed for one server was given whatever key was current. Each server (scheme, host, port) has its own item; a server nobody entered a key for gets none.
    static func origin(of url: URL) -> String {
        let scheme = (url.scheme ?? "http").lowercased()
        let host = (url.host() ?? "").lowercased()
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    /// The server's address as it may appear in messages, logs and `Page.ocrEngine`: without the credentials a URL can carry (`http://user:password@host`).
    static func displayAddress(of url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return origin(of: url) }
        components.user = nil
        components.password = nil
        return components.string ?? origin(of: url)
    }

    /// Whether `url` carries a user name or password.
    static func hasCredentials(_ url: URL) -> Bool {
        url.user() != nil || url.password() != nil
    }

    private static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func read(account: String) -> String? {
        var query = query(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The key stored for the server at `url`. The key from before keys were per server is taken to belong to the server asked about first — the one that was configured — and moves to it.
    static func load(for url: URL) -> String? {
        if let key = read(account: origin(of: url)) { return key }
        guard let legacy = read(account: legacyAccount) else { return nil }
        save(legacy, for: url)
        SecItemDelete(query(account: legacyAccount) as CFDictionary)
        return legacy
    }

    /// Stores `key` for the server at `url`; an empty key removes the item. Updated in place: deleting first and then adding lost the key whenever the add failed.
    static func save(_ key: String, for url: URL) {
        let query = query(account: origin(of: url))
        guard !key.isEmpty, let data = key.data(using: .utf8) else {
            SecItemDelete(query as CFDictionary)
            return
        }
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        if status != errSecSuccess {
            ModelTranscriber.logger.error("Couldn't store the model server's API key (keychain status \(status))")
        }
    }
}

// MARK: - Core AI (on device, through Foundation Models)

#if canImport(CoreAILanguageModels)
import FoundationModels
import CoreAILanguageModels

/// Keeps the (slow to load) Core AI model alive across pages of an import.
actor CoreAIModelCache {
    static let shared = CoreAIModelCache()
    private var loaded: (url: URL, model: CoreAILanguageModel)?

    func model(at url: URL) async throws -> CoreAILanguageModel {
        if let loaded, loaded.url == url { return loaded.model }
        // Specialization + tokenizer load; can take a while the first time (ahead-of-time compiled models are much faster).
        let model = try await CoreAILanguageModel(resourcesAt: url)
        loaded = (url, model)
        return model
    }
}

nonisolated struct CoreAITranscriber: PageTranscribing {
    let resourcesURL: URL

    var modelName: String { resourcesURL.lastPathComponent }

    func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
        let model = try await CoreAIModelCache.shared.model(at: resourcesURL)
        // A fresh session per page: no conversation to carry, and the context window stays empty for the image.
        let session = LanguageModelSession(model: model)
        let response = try await session.respond(options: GenerationOptions(samplingMode: .greedy)) {
            prompt
            Attachment(image)
        }
        let content = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { throw ModelTranscriptionError.emptyTranscript }
        return content
    }
}
#else
/// Stands in for `CoreAITranscriber` until the `coreai-models` package is linked. Throws immediately, so `OCRService` falls back to Vision and the page records why.
nonisolated struct CoreAIUnavailableTranscriber: PageTranscribing {
    let resourcesURL: URL
    var modelName: String { resourcesURL.lastPathComponent }

    func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
        throw ModelTranscriptionError.coreAIUnavailable(
            reason: "the CoreAILanguageModels module isn't linked. Add the coreai-models Swift package (File ▸ Add Package Dependencies ▸ https://github.com/apple/coreai-models, product CoreAILM) to the MultiScan target."
        )
    }
}
#endif

/*
 ## Notes: a model-server `LanguageModel` adapter (follow-up)

 The Foundation Models framework in 27 lets any backend be a `LanguageModel`:

     struct LMStudioLanguageModel: LanguageModel {
         typealias Executor = LMStudioExecutor
         var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.guidedGeneration]) }   // tool calling later
         var executorConfiguration: LMStudioExecutor.Configuration                                        // base URL + model id
     }

     struct LMStudioExecutor: LanguageModelExecutor {
         struct Configuration: Hashable, Sendable { var baseURL: URL; var modelID: String }
         typealias Model = LMStudioLanguageModel
         init(configuration: Configuration) throws
         func prewarm(model: Model, transcript: Transcript) { /* GET /v1/models to warm the connection */ }
         func respond(to request: LanguageModelExecutorGenerationRequest, model: Model, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
             // 1. Map request.transcript entries → OpenAI messages:
             //      .instructions → system, .prompt → user (text segments → text parts, attachment segments with image content → image_url parts),
             //      .response → assistant, .toolCalls/.toolOutput → tool messages.
             // 2. request.schema != nil → ask for JSON (response_format / grammar) so guided generation decodes.
             // 3. Stream SSE deltas; for each delta send a response event appending a TextFragment through `channel`:
             //      await channel.send(.response(entryID: id, action: <append-text-fragment action>))
             //    and report usage at the end.
         }
     }

 Then `LanguageModelSession(model: LMStudioLanguageModel(...))` replaces `ModelServerTranscriber`, and `ProjectTitleSuggester`
 could use the same local server when Apple Intelligence is unavailable. Blocked on confirming the exact `Response.Action`
 case for appending text and how `Transcript.AttachmentSegment` exposes image bytes; both are a header lookup away in Xcode.
 */

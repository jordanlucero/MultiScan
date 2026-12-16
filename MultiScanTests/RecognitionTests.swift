//
//  RecognitionTests.swift
//  MultiScanTests
//
//  The parts of recognition that can go quietly wrong: merging Vision's detail bands into the whole-page read, and the model-server client's handling of what servers actually send.
//

import Foundation
import Testing
import CoreGraphics
import CoreText
import ImageIO
@testable import MultiScan

@Suite("Recognition")
struct RecognitionTests {

    // MARK: Vision detail bands

    private func line(_ text: String, y: Double, height: Double = 0.02, x: Double = 0.1, width: Double = 0.8) -> VisionDocumentLayout.Line {
        VisionDocumentLayout.Line(text: text, box: NormalizedBox(x: x, y: y, width: width, height: height))
    }

    private func layout(_ lines: [VisionDocumentLayout.Line], transcript: String? = nil, title: String? = nil) -> VisionDocumentLayout {
        let paragraphs = lines.isEmpty ? [] : [VisionDocumentLayout.Paragraph(
            text: lines.map(\.text).joined(separator: "\n"),
            box: NormalizedBox.union(of: lines.map(\.box))!,
            lines: lines
        )]
        return VisionDocumentLayout(
            imageWidth: 1000, imageHeight: 1400,
            transcript: transcript ?? lines.map(\.text).joined(separator: "\n"),
            title: title, paragraphs: paragraphs, tables: [], lists: [], languages: ["en"]
        )
    }

    @Test func bandsAreOverlappingAndCoverTheImage() {
        let portrait = VisionDocumentRecognizer.detailBands(forImageWidth: 2550, height: 3300)
        #expect(portrait.count == 3)
        #expect(portrait.first?.minY == 0 && abs((portrait.last?.maxY ?? 0) - 1) < 0.0001)
        for (upper, lower) in zip(portrait, portrait.dropFirst()) {
            #expect(lower.minY < upper.maxY) // overlap, so a line cut by one band is whole in the next
        }
        #expect(VisionDocumentRecognizer.detailBands(forImageWidth: 3300, height: 2550).count == 2)
        #expect(VisionDocumentRecognizer.detailBands(forImageWidth: 400, height: 500).isEmpty)
    }

    @Test func aPageTheWholePassReadCompletelyComesBackUnchanged() {
        let whole = layout([line("Body one", y: 0.10), line("Body two", y: 0.14)])
        // The top band (0…0.4) sees the same two lines, in its own coordinates.
        let band = layout([line("Body one", y: 0.25, height: 0.05), line("Body two", y: 0.35, height: 0.05)])
        let merged = VisionDocumentRecognizer.merging(whole: whole, bands: [(NormalizedBox(x: 0, y: 0, width: 1, height: 0.4), band)])
        #expect(merged == whole)
    }

    @Test func linesOnlyABandFoundAreAddedInReadingPosition() {
        // The whole pass read the body but not the small footnotes at the bottom.
        let whole = layout([line("Body one", y: 0.10), line("Body two", y: 0.14)], transcript: "Body one\nBody two", title: "Body one")
        // Bottom band (0.6…1): footnotes at 0.90 and 0.93 of the page → (0.90 − 0.6) / 0.4 = 0.75, 0.825 in the band.
        let band = layout([line("1. A footnote", y: 0.75, height: 0.03), line("2. Another", y: 0.825, height: 0.03)])
        let merged = VisionDocumentRecognizer.merging(whole: whole, bands: [(NormalizedBox(x: 0, y: 0.6, width: 1, height: 0.4), band)])

        #expect(merged.paragraphs.count == 2)
        #expect(merged.allLines.map(\.text) == ["Body one", "Body two", "1. A footnote", "2. Another"])
        #expect(merged.transcript == "Body one\nBody two\n1. A footnote\n2. Another")
        #expect(merged.title == "Body one")
        // Recovered boxes are in whole-page coordinates.
        let footnote = merged.allLines[2].box
        #expect(abs(footnote.y - 0.90) < 0.0001 && abs(footnote.height - 0.012) < 0.0001)
    }

    @Test func aPageTheWholePassCouldNotReadIsRecoveredFromTheBands() {
        let empty = layout([])
        let top = layout([line("Small print A", y: 0.5, height: 0.04)])
        let bottom = layout([line("Small print B", y: 0.5, height: 0.04)])
        let merged = VisionDocumentRecognizer.merging(whole: empty, bands: [
            (NormalizedBox(x: 0, y: 0, width: 1, height: 0.4), top),
            (NormalizedBox(x: 0, y: 0.6, width: 1, height: 0.4), bottom)
        ])
        #expect(merged.allLines.map(\.text) == ["Small print A", "Small print B"])
        #expect(merged.transcript == "Small print A\nSmall print B")
    }

    @Test func overlapDuplicatesAndSlicedLinesAreNotAddedTwice() {
        let whole = layout([])
        // Two bands that overlap between 0.3 and 0.4 of the page; the same line (at 0.34) is seen by both.
        let first = layout([line("Shared line", y: 0.85, height: 0.05)])                       // 0.85 × 0.4 = 0.34
        let second = layout([
            line("Shared line", y: 0.10, height: 0.05),                                        // 0.3 + 0.10 × 0.4 = 0.34
            line("Sliced at the top edge", y: 0.0, height: 0.05)                               // touches the band's cut edge
        ])
        let merged = VisionDocumentRecognizer.merging(whole: whole, bands: [
            (NormalizedBox(x: 0, y: 0, width: 1, height: 0.4), first),
            (NormalizedBox(x: 0, y: 0.3, width: 1, height: 0.4), second)
        ])
        #expect(merged.allLines.map(\.text) == ["Shared line"])
    }

    @Test func recognitionLanguagesPutTheUsersLanguagesFirst() {
        let supported = ["en", "fr", "es", "de"].map { Locale.Language(identifier: $0) }
        let preferred = VisionDocumentRecognizer.preferredRecognitionLanguages(supported: supported, preferredIdentifiers: ["es-419", "ja-JP", "en-US"])
        #expect(preferred.map { $0.languageCode?.identifier } == ["es", "en"])
        // English is always in the list.
        #expect(VisionDocumentRecognizer.preferredRecognitionLanguages(supported: supported, preferredIdentifiers: ["fr-FR"]).map { $0.languageCode?.identifier } == ["fr", "en"])
    }

    @Test(.timeLimit(.minutes(10)))
    func smallPrintUnderBodyTextIsRead() async throws {
        // Body text at a comfortable size, then "footnotes" small enough that the whole-page pass alone drops them (measured on macOS 27: 260 of 420 words).
        let width = 2550, height = 3300
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let words = "the quick brown fox jumps over the lazy dog while the patient reader turns another page of this rather ordinary printed book".split(separator: " ").map(String.init)
        func draw(count: Int, seed: Int, size: CGFloat, rect: CGRect) {
            var text = ""
            for index in 0..<count { text += words[(index * 7 + seed) % words.count] + " " }
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Times New Roman" as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ])
            CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil), context)
        }
        let w = CGFloat(width), h = CGFloat(height)
        draw(count: 260, seed: 0, size: h / 65, rect: CGRect(x: 0.1 * w, y: 0.34 * h, width: 0.8 * w, height: 0.58 * h))
        draw(count: 160, seed: 3, size: h / 150, rect: CGRect(x: 0.1 * w, y: 0.08 * h, width: 0.8 * w, height: 0.2 * h))
        let image = context.makeImage()!

        func wordCount(_ layout: VisionDocumentLayout) -> Int {
            layout.transcript.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
        }
        let single = try await VisionDocumentRecognizer.recognizeSinglePass(image, orientation: .up)
        let thorough = try await VisionDocumentRecognizer.recognize(image, orientation: .up)
        // The detail pass never loses what the whole pass had, and here it recovers the small print.
        #expect(wordCount(thorough) >= wordCount(single))
        #expect(wordCount(thorough) >= 400, "expected nearly all 420 words, got \(wordCount(thorough)) (whole-page pass alone: \(wordCount(single)))")
    }

    // MARK: Model server client

    private func stream(_ text: String) -> AsyncStream<UInt8> {
        AsyncStream { continuation in
            for byte in Array(text.utf8) { continuation.yield(byte) }
            continuation.finish()
        }
    }

    @Test func streamedAnswersAreAssembledFromDeltas() async throws {
        let events = """
        data: {"choices":[{"delta":{"role":"assistant"}}]}

        data: {"choices":[{"delta":{"content":"# Title"}}]}\r
        data: {"choices":[{"delta":{"content":"\\nBody"}}]}

        : keep-alive comment
        data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        data: {"choices":[{"delta":{"content":" ignored after DONE"}}]}
        """
        let completion = try await ModelServerTranscriber.collect(stream(events), contentType: "text/event-stream")
        #expect(completion.text == "# Title\nBody")
        #expect(completion.finishReason == "stop")
        #expect(!completion.stoppedForRepetition)
    }

    /// The shape LM Studio streams for a reasoning model: thinking arrives as `reasoning_content`, the last event carries only the token counts.
    @Test func reasoningIsCountedButNeverPartOfTheAnswer() async throws {
        let events = """
        data: {"choices":[{"delta":{"role":"assistant","reasoning_content":"The header reads"}}]}

        data: {"choices":[{"delta":{"reasoning_content":" KEEPER"}}]}

        data: {"choices":[{"delta":{"content":"# Keeper"}}]}

        data: {"choices":[{"delta":{},"finish_reason":"length"}]}

        data: {"choices":[],"usage":{"prompt_tokens":44,"completion_tokens":2500,"total_tokens":2544,"completion_tokens_details":{"reasoning_tokens":2498}}}

        data: [DONE]
        """
        let completion = try await ModelServerTranscriber.collect(stream(events), contentType: "text/event-stream")
        #expect(completion.text == "# Keeper")
        #expect(completion.reasoningCharacters == "The header reads KEEPER".count)
        #expect(completion.finishReason == "length")
        #expect(completion.usage == ModelServerTranscriber.Usage(promptTokens: 44, completionTokens: 2500, reasoningTokens: 2498))

        // Ollama calls the field `reasoning`; a buffered answer carries the same parts on `message`.
        let buffered = #"{"choices":[{"message":{"role":"assistant","content":"","reasoning":"thinking"},"finish_reason":"length"}],"usage":{"prompt_tokens":10,"completion_tokens":20}}"#
        let whole = try await ModelServerTranscriber.collect(stream(buffered), contentType: "application/json")
        #expect(whole.text.isEmpty)
        #expect(whole.reasoningCharacters == 8)
        #expect(whole.finishReason == "length")
        #expect(whole.usage?.completionTokens == 20)
    }

    @Test func anErrorInsideTheStreamIsTheServersError() async {
        let events = """
        data: {"choices":[{"delta":{"content":"Partial"}}]}

        data: {"error":{"message":"Context length exceeded","type":"invalid_request_error"}}
        """
        await #expect(throws: ModelTranscriptionError.self) {
            _ = try await ModelServerTranscriber.collect(stream(events), contentType: "text/event-stream")
        }
    }

    @Test func aLoopingAnswerIsStoppedEarly() async throws {
        // Ordinary prose, a ruled table, and a short run of dot leaders are not loops.
        let prose = (1...400).map { "Line \($0) of the page says something different each time." }.joined(separator: "\n")
        #expect(!ModelTranscriber.endsInRepetitionLoop(prose))
        let table = "| Year | Total |\n| --- | --- |\n" + (1...150).map { "| \(1800 + $0) | \($0 * 37) |" }.joined(separator: "\n")
        #expect(!ModelTranscriber.endsInRepetitionLoop(table))
        #expect(!ModelTranscriber.endsInRepetitionLoop("Contents\nChapter One " + String(repeating: ".", count: 300) + " 12"))
        // A paragraph that honestly appears five times on a page (longer than the longest unit looked for).
        let paragraph = String((1...12).map { "Sentence number \($0) of a long paragraph that a page repeats. " }.joined())
        #expect(paragraph.utf8.count > 400)
        #expect(!ModelTranscriber.endsInRepetitionLoop(String(repeating: paragraph, count: 6)))

        // One line over and over is.
        let stuck = prose + "\n" + String(repeating: "The lamp had burned for eleven nights.\n", count: 80)
        #expect(ModelTranscriber.endsInRepetitionLoop(stuck))
        #expect(ModelTranscriber.endsInRepetitionLoop("Total" + String(repeating: " ", count: 2500)))
        // …but not before there is enough of it to be sure.
        #expect(!ModelTranscriber.endsInRepetitionLoop(prose + String(repeating: "The lamp had burned for eleven nights.\n", count: 20)))

        // The stream is abandoned at that point: what follows is never read.
        var events = ""
        for _ in 0..<200 {
            events += #"data: {"choices":[{"delta":{"content":"again and again, "}}]}"# + "\n\n"
        }
        events += #"data: {"choices":[{"delta":{"content":"THE END"}}]}"# + "\n\ndata: [DONE]\n"
        let completion = try await ModelServerTranscriber.collect(stream(events), contentType: "text/event-stream")
        #expect(completion.stoppedForRepetition)
        #expect(!completion.text.contains("THE END"))
    }

    @Test func aServerThatIgnoresStreamingStillWorks() async throws {
        let body = #"{"choices":[{"message":{"role":"assistant","content":"Plain answer"}}]}"#
        #expect(try await ModelServerTranscriber.collect(stream(body), contentType: "application/json").text == "Plain answer")
    }

    @Test func serverErrorsAreReportedInTheServersWords() async {
        let body = #"{"error":{"message":"Model does not support images","type":"invalid_request_error"}}"#
        await #expect(throws: ModelTranscriptionError.self) {
            _ = try await ModelServerTranscriber.collect(stream(body), contentType: "application/json")
        }
        #expect(ModelServerTranscriber.errorMessage(from: Data(body.utf8)) == "Model does not support images")
        #expect(ModelServerTranscriber.errorMessage(from: Data("  plain failure  ".utf8)) == "plain failure")

        await #expect(throws: ModelTranscriptionError.self) {
            _ = try await ModelServerTranscriber.collect(stream("<html>not json</html>"), contentType: "text/html")
        }
    }

    @Test func endpointsTolerateHowPeopleTypeTheAddress() {
        let expected = "http://localhost:1234/v1/chat/completions"
        for base in ["http://localhost:1234", "http://localhost:1234/", "http://localhost:1234/v1", "http://localhost:1234/v1/"] {
            #expect(ModelServerTranscriber.endpoint("chat/completions", base: URL(string: base)!).absoluteString == expected)
        }
        #expect(ModelServerPreset.ollama.baseURL.absoluteString == "http://localhost:11434")
    }

    // MARK: What the server has loaded

    /// LM Studio's `GET /api/v1/models`, as its server answers (trimmed): one vision model loaded twice, one not loaded, one embedding model.
    private static let lmStudioModels = #"""
    {"models":[
      {"type":"llm","publisher":"google","key":"google/gemma-4-26b-a4b-qat","display_name":"Gemma 4 26B","architecture":"gemma4",
       "loaded_instances":[
         {"id":"google/gemma-4-26b-a4b-qat","engine":"mlx-llm","config":{"context_length":8192,"parallel":4},"remaining_ttl_seconds":3539},
         {"id":"google/gemma-4-26b-a4b-qat:2","engine":"mlx-llm","config":{"context_length":32768,"parallel":4}}],
       "max_context_length":262144,"format":"mlx",
       "capabilities":{"vision":true,"trained_for_tool_use":true,"reasoning":{"allowed_options":["off","on"],"default":"on"}}},
      {"type":"llm","key":"qwen/qwen3-vl-8b","loaded_instances":[],"max_context_length":32768,
       "capabilities":{"vision":true,"trained_for_tool_use":false}},
      {"type":"llm","key":"text-only/model","loaded_instances":[],"max_context_length":4096,
       "capabilities":{"vision":false,"trained_for_tool_use":false,"reasoning":{"allowed_options":["on"],"default":"on"}}},
      {"type":"embedding","key":"text-embedding-nomic-embed-text-v1.5","loaded_instances":[],"max_context_length":2048,"format":"gguf"}
    ]}
    """#

    @Test func lmStudiosModelListSaysWhatIsLoadedAndHow() throws {
        let catalog = try #require(ModelServerAPI.decodeCatalog(Data(Self.lmStudioModels.utf8)))
        #expect(catalog.managesModels)
        #expect(catalog.models.count == 4)

        let gemma = try #require(catalog.model(for: "google/gemma-4-26b-a4b-qat"))
        #expect(gemma.supportsVision == true)
        #expect(gemma.maxContextLength == 262_144)
        #expect(gemma.loadedInstances.map(\.contextLength) == [8192, 32_768])
        #expect(gemma.canTurnReasoningOff == true)
        #expect(gemma.reasonsByDefault)
        // The copy carrying the model's own name is the one requests go to.
        #expect(gemma.preferredInstance?.id == "google/gemma-4-26b-a4b-qat")

        // A model with no reasoning switch isn't sent one; one that can only think can't be told not to.
        #expect(catalog.model(for: "qwen/qwen3-vl-8b")?.canTurnReasoningOff == false)
        #expect(catalog.model(for: "qwen/qwen3-vl-8b")?.reasonsByDefault == false)
        #expect(catalog.model(for: "text-only/model")?.canTurnReasoningOff == false)

        // What an import can be read with: no embedding model, no text-only model, loaded first.
        #expect(catalog.transcriptionModels.map(\.id) == ["google/gemma-4-26b-a4b-qat", "qwen/qwen3-vl-8b"])

        // Anything else isn't a catalog (the OpenAI list, an error page).
        #expect(ModelServerAPI.decodeCatalog(Data(#"{"data":[{"id":"m"}],"object":"list"}"#.utf8)) == nil)
        #expect(ModelServerAPI.nativeEndpoint("models/load", base: URL(string: "http://localhost:1234/v1/")!).absoluteString == "http://localhost:1234/api/v1/models/load")
    }

    @Test func aLoadedModelIsUsedAsItIsAndAnUnloadedOneIsLoadedFirst() throws {
        let catalog = try #require(ModelServerAPI.decodeCatalog(Data(Self.lmStudioModels.utf8)))

        // Loaded: its instance, with the context it was loaded with — never a second load.
        #expect(catalog.plan(for: "google/gemma-4-26b-a4b-qat") == .use(ModelServerTarget(
            requestModel: "google/gemma-4-26b-a4b-qat", modelName: "google/gemma-4-26b-a4b-qat", contextLength: 8192, canTurnReasoningOff: true
        )))
        // Naming one copy reaches that copy.
        #expect(catalog.plan(for: "google/gemma-4-26b-a4b-qat:2") == .use(ModelServerTarget(
            requestModel: "google/gemma-4-26b-a4b-qat:2", modelName: "google/gemma-4-26b-a4b-qat", contextLength: 32_768, canTurnReasoningOff: true
        )))
        // No model named: the one that is loaded.
        #expect(catalog.plan(for: "") == catalog.plan(for: "google/gemma-4-26b-a4b-qat"))

        // Not loaded: MultiScan loads it (with its own context length) instead of leaving it to the server.
        guard case .load(let model) = catalog.plan(for: "qwen/qwen3-vl-8b") else {
            Issue.record("An unloaded model should be loaded before the first page")
            return
        }
        #expect(model.id == "qwen/qwen3-vl-8b")
        #expect(model.maxContextLength == 32_768)

        // A name the server doesn't list is sent as typed; the server answers for itself.
        #expect(catalog.plan(for: "someone/else") == .use(ModelServerTarget(requestModel: "someone/else", modelName: "someone/else")))

        // Nothing loaded, nothing named: one vision model is unambiguous, two are not.
        var unloaded = catalog
        unloaded.models[0].loadedInstances = []
        #expect(unloaded.plan(for: "") == .use(ModelServerTarget(requestModel: nil, modelName: nil)))
        unloaded.models.remove(at: 1)
        guard case .load(let only) = unloaded.plan(for: "") else {
            Issue.record("The only vision model should be loaded")
            return
        }
        #expect(only.id == "google/gemma-4-26b-a4b-qat")

        // A server without LM Studio's API: names only, nothing to load.
        let plain = ModelServerCatalog(models: [ServerModel(id: "llava")], managesModels: false)
        #expect(plain.plan(for: "llava") == .use(ModelServerTarget(requestModel: "llava", modelName: "llava")))
        #expect(plain.plan(for: "") == .use(ModelServerTarget(requestModel: nil, modelName: nil)))
        #expect(plain.transcriptionModels.map(\.id) == ["llava"])
    }

    @Test func theServerOptionsAreStoredAndReachTheConfiguration() {
        let defaults = Fixtures.defaults("engine-options-\(UUID().uuidString)")
        let settings = OCREngineSettings(defaults: defaults)
        // Out of the box: room for a page, a bounded answer, no thinking.
        #expect(settings.configuration.serverContextLength == ModelServerTranscriber.defaultContextLength)
        #expect(settings.configuration.serverMaxOutputTokens == ModelServerTranscriber.defaultMaxOutputTokens)
        #expect(!settings.configuration.serverAllowsReasoning)
        #expect(settings.configuration.serverImageMaxPixelSize == 2048)

        settings.serverContextLength = 65_536
        settings.serverMaxOutputTokens = 0
        settings.serverAllowsReasoning = true
        settings.serverImageMaxPixelSize = 3072
        let reloaded = OCREngineSettings(defaults: defaults)
        #expect(reloaded.configuration.serverContextLength == 65_536)
        // 0 is a choice ("no limit" / "the server's default"), not "never set".
        #expect(reloaded.serverMaxOutputTokens == 0)
        #expect(reloaded.configuration.serverMaxOutputTokens == nil)
        #expect(reloaded.configuration.serverAllowsReasoning)
        #expect(reloaded.configuration.serverImageMaxPixelSize == 3072)

        reloaded.serverContextLength = 0
        #expect(OCREngineSettings(defaults: defaults).configuration.serverContextLength == nil)
    }

    @Test func transcriptsLoseReasoningAndWholeAnswerFences() {
        #expect(ModelTranscriber.cleanedTranscript("<think>Let me look at the page…</think>\n# Heading\nText") == "# Heading\nText")
        #expect(ModelTranscriber.cleanedTranscript("```markdown\n# Heading\nText\n```") == "# Heading\nText")
        #expect(ModelTranscriber.cleanedTranscript("```\nJust text\n```") == "Just text")
        // A fence that is part of the page, or one of several, is content.
        let withCode = "Intro\n```swift\nlet x = 1\n```\nOutro"
        #expect(ModelTranscriber.cleanedTranscript(withCode) == withCode)
        let twoFences = "```\na\n```\ntext\n```\nb\n```"
        #expect(ModelTranscriber.cleanedTranscript(twoFences) == twoFences)
        // Thinking that never finished leaves nothing to use.
        #expect(ModelTranscriber.cleanedTranscript("<think>still going") == "")
    }

    @Test func storedEngineChoicesSurviveTheRename() {
        #expect(OCREngineKind(storedValue: "lmStudio") == .modelServer)
        #expect(OCREngineKind(storedValue: "modelServer") == .modelServer)
        #expect(OCREngineKind(storedValue: "vision") == .vision)
        #expect(OCREngineKind(storedValue: "nonsense") == nil)

        let defaults = Fixtures.defaults("engine-\(UUID().uuidString)")
        defaults.set("lmStudio", forKey: "ocrEngineKind")
        defaults.set("http://localhost:11434", forKey: "ocrLMStudioBaseURL")
        let settings = OCREngineSettings(defaults: defaults)
        #expect(settings.kind == .modelServer)
        #expect(settings.serverPreset == .ollama)
        settings.serverPreset = .lmStudio
        #expect(settings.serverBaseURL.absoluteString == "http://localhost:1234")
        settings.serverBaseURL = URL(string: "http://studio.local:8080")!
        #expect(settings.serverPreset == .custom)
        // A test instance never touches the keychain.
        settings.serverAPIKey = "secret"
        #expect(OCREngineSettings(defaults: defaults).serverAPIKey == "")
    }

    // MARK: Circuit breaker

    private struct FailingTranscriber: PageTranscribing {
        let counter: Counter
        var modelName: String { "broken" }
        func transcribe(_ image: CGImage, orientation: CGImagePropertyOrientation, prompt: String) async throws -> String {
            await counter.increment()
            throw ModelTranscriptionError.serverUnreachable(address: "http://localhost:1")
        }
    }

    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    @Test func repeatedFailuresStopFurtherAttempts() async {
        let counter = Counter()
        let guarded = GuardedTranscriber(FailingTranscriber(counter: counter))
        let image = Fixtures.scanImage(width: 64, height: 64, columns: [])
        for _ in 0..<6 {
            _ = try? await guarded.transcribe(image, orientation: .up, prompt: "")
        }
        // Three real attempts, then the breaker answers for the server.
        #expect(await counter.value == GuardedTranscriber.failureLimit)
        #expect(guarded.isSuspended)
        await #expect(throws: ModelTranscriptionError.self) {
            _ = try await guarded.transcribe(image, orientation: .up, prompt: "")
        }
    }

    @Test(.timeLimit(.minutes(10)))
    func aFailingModelFallsBackToVisionAndSaysSo() async throws {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .modelServer
        configuration.transformerTimeout = 5
        let image = Fixtures.scanImage(width: 1300, height: 1650, columns: [(0.1, 0.8, "FALLBACK HEADING")])
        let transcriber = GuardedTranscriber(FailingTranscriber(counter: Counter()))
        let recognized = try await OCRService.recognize(image, fileName: "page.jpg", configuration: configuration, transcriber: transcriber)
        #expect(recognized.text.contains("FALLBACK"))
        #expect(recognized.ocrEngine.hasPrefix("vision(fallback:"))
        #expect(recognized.visionLayoutData != nil)
    }

    // MARK: Deadlines and the circuit breaker

    /// Accepts the page and never answers — a server that takes the connection and then says nothing.
    private struct SilentTranscriber: PageTranscribing {
        let counter: Counter
        var modelName: String { "silent" }
        func transcribe(_ image: CGImage, orientation: CGImagePropertyOrientation, prompt: String) async throws -> String {
            await counter.increment()
            try await Task.sleep(for: .seconds(120))
            return "never"
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func pagesThatRunIntoTheDeadlineOpenTheBreaker() async throws {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .modelServer
        configuration.transformerTimeout = 0.2
        let counter = Counter()
        let guarded = GuardedTranscriber(SilentTranscriber(counter: counter))
        let image = Fixtures.scanImage(width: 64, height: 64, columns: [])
        // A layout Vision "already produced", so only the model is being timed.
        let layout = VisionDocumentLayout(imageWidth: 64, imageHeight: 64, transcript: "vision text", title: nil, paragraphs: [], tables: [], lists: [], languages: [])

        for _ in 0..<5 {
            let recognized = try await OCRService.recognize(image, layout: layout, fileName: "page.jpg", configuration: configuration, transcriber: guarded)
            #expect(recognized.text == "vision text")
            #expect(recognized.ocrEngine.hasPrefix("vision(fallback:"))
        }
        // Three pages waited out the deadline; the other two never reached the server.
        #expect(await counter.value == GuardedTranscriber.failureLimit)
        #expect(guarded.isSuspended)
    }

    @Test func aResponseThatIsNeitherAStreamNorADocumentIsNotBufferedWithoutLimit() async throws {
        // No events, no JSON, no end in sight: given up on at the limit, not held until the page's deadline.
        let noise = String(repeating: "x", count: 5000)
        await #expect(throws: ModelTranscriptionError.self) {
            _ = try await ModelServerTranscriber.collect(stream(noise), contentType: "text/plain", maximumBufferedBytes: 1024)
        }
        // One endless line inside a stream is bounded the same way.
        let runaway = #"data: {"choices":[{"delta":{"content":"ok"}}]}"# + "\n\n" + noise
        await #expect(throws: ModelTranscriptionError.self) {
            _ = try await ModelServerTranscriber.collect(stream(runaway), contentType: "text/event-stream", maximumBufferedBytes: 1024)
        }
        // An ordinary stream longer than the limit is fine: nothing of it is kept once it is known to be one.
        var events = ""
        for index in 0..<200 {
            events += #"data: {"choices":[{"delta":{"content":"word\#(index) "}}]}"# + "\n\n"
        }
        events += "data: [DONE]\n"
        let completion = try await ModelServerTranscriber.collect(stream(events), contentType: "text/event-stream", maximumBufferedBytes: 1024)
        #expect(completion.text.hasPrefix("word0 word1 "))
        #expect(completion.text.contains("word199"))
    }
}

//
//  OCREngine.swift
//  MultiScan
//
//  Which engine turns a page image into text, and the user's configuration for it.
//
//  ## The model
//  - **Vision always runs.** Every import produces a `VisionDocumentLayout` (paragraphs, lines, tables, regions) and Vision's transcript, stored on the page whatever the primary engine is. Smart Separate, inline tables, and the layout-aware features depend on that geometry, and keeping Vision's text around means a transformer's hallucination is always one tap from the conventional read.
//  - **The primary engine decides what goes into `richTextData`.** With `.vision` that is Vision's transcript on the storage font. With a transformer engine the model is asked for *markdown* (headings, emphasis, lists, tables — the structure OCR traditionally loses), which `MarkdownTranscriptConverter` turns into the TextKit attributed string MultiScan already stores.
//
//  ## Engines
//  | Kind        | Runs where                           | How                                                                |
//  |-------------|--------------------------------------|--------------------------------------------------------------------|
//  | `vision`    | on device, every platform            | `VisionDocumentRecognizer` (RecognizeDocumentsRequest)             |
//  | `coreAI`    | on device, every platform            | a `.aimodel` resource folder loaded through `CoreAILanguageModel` into a Foundation Models `LanguageModelSession`, prompted with the page image (requires the `coreai-models` package — see `ModelTranscriber.swift`) |
//  | `modelServer` | macOS, talking to a model server   | OpenAI-compatible `POST /v1/chat/completions` (streamed) with the page image as a base64 `image_url`. LM Studio and Ollama are presets; any server speaking that dialect works (llama.cpp's server, mlx-lm, Jan, a machine elsewhere on the network) |
//
//  ## Configuration storage
//  `OCREngineSettings` is the usual `@Observable` + UserDefaults write-through object (see `Preferences.swift` for the pattern). It is read once per import by `ProjectImportPipeline`, so flipping the engine mid-import doesn't change engines halfway through a project.
//
//  2.0 ships the picker in **DEBUG builds only** (Settings ▸ OCR Engine). Release builds always use Vision until a downloadable model exists. The macOS sandbox's outgoing-network entitlement that the model server needs is likewise granted to Debug builds only (`ENABLE_OUTGOING_NETWORK_CONNECTIONS[config=Debug]`); when the engine ships, drop the condition.
//

import Foundation
import Observation

/// The primary OCR engine.
nonisolated enum OCREngineKind: String, CaseIterable, Codable, Sendable {
    case vision
    case coreAI
    /// A model server speaking the OpenAI chat-completions dialect over HTTP (LM Studio, Ollama, …).
    case modelServer

    /// Reads a stored engine choice, accepting the name this case had while LM Studio was the only server ("lmStudio").
    init?(storedValue: String) {
        self.init(rawValue: storedValue == "lmStudio" ? OCREngineKind.modelServer.rawValue : storedValue)
    }

    var label: LocalizedStringResource {
        switch self {
        case .vision: LocalizedStringResource("Apple Vision", comment: "OCR engine name")
        case .coreAI: LocalizedStringResource("On-device model (Core AI)", comment: "OCR engine name")
        case .modelServer: LocalizedStringResource("Local model server", comment: "OCR engine name")
        }
    }

    /// Engines that can run on the current platform at all.
    static var availableOnThisPlatform: [OCREngineKind] {
        #if os(macOS)
        return allCases
        #else
        // A phone can't host a model server; the setting would be a trap.
        return [.vision, .coreAI]
        #endif
    }

    /// The string recorded in `Page.ocrEngine` so a page remembers what produced its text.
    func provenanceIdentifier(modelName: String?) -> String {
        switch self {
        case .vision: return "vision"
        case .coreAI: return "coreai:" + (modelName ?? "unknown")
        // (Pages read while this engine was called "LM Studio" carry "lmstudio:<model>"; both just mean "not Vision" to the app.)
        case .modelServer: return "server:" + (modelName ?? "unknown")
        }
    }
}

/// Model servers MultiScan knows the default address of. They all speak the same OpenAI-compatible API; a preset only fills in the URL.
nonisolated enum ModelServerPreset: String, CaseIterable, Sendable {
    case lmStudio
    case ollama
    case custom

    var label: LocalizedStringResource {
        switch self {
        case .lmStudio: LocalizedStringResource("LM Studio", comment: "Model server preset")
        case .ollama: LocalizedStringResource("Ollama", comment: "Model server preset")
        case .custom: LocalizedStringResource("Other", comment: "Model server preset: a custom address")
        }
    }

    /// The address the server listens on out of the box (`custom` has none of its own and reports LM Studio's).
    var baseURL: URL {
        switch self {
        case .lmStudio, .custom: URL(string: "http://localhost:1234")!
        case .ollama: URL(string: "http://localhost:11434")!
        }
    }
}

/// Everything a transcriber needs, as a value that can travel to the `@concurrent` OCR stage.
nonisolated struct OCREngineConfiguration: Equatable, Sendable {
    var kind: OCREngineKind

    /// Smart Separate: split a scan that shows two physical pages into two project pages, using Vision's layout.
    var smartSeparateEnabled: Bool

    /// Core AI: the exported model resource folder (the `.aimodel` plus tokenizer), chosen in the debug settings. `nil` → Vision fallback.
    var coreAIModelURL: URL?

    /// Model server: its root URL (the client appends `/v1/…`), the model's identifier (empty = let the server use whatever it has loaded), and an optional API key sent as a bearer token (local servers usually need none).
    var serverBaseURL: URL
    var serverModelID: String
    var serverAPIKey: String?

    /// Model server: the context window to load the model with **when MultiScan loads it** (LM Studio only; `nil` = the server's default). A model the server already has loaded keeps its window — see `ModelServerCatalog.swift`.
    var serverContextLength: Int? = ModelServerTranscriber.defaultContextLength
    /// Model server: the most tokens one page's answer may run to (`nil` = no limit of MultiScan's).
    var serverMaxOutputTokens: Int? = ModelServerTranscriber.defaultMaxOutputTokens
    /// Model server: let a reasoning model think before answering. Off by default — thinking costs minutes a page and can use up the whole answer.
    var serverAllowsReasoning = false
    /// Model server: the longest side of the page image sent to the model, in pixels.
    var serverImageMaxPixelSize = ModelServerTranscriber.defaultImageMaxPixelSize

    /// The instruction sent to transformer engines. Users can tune it in the debug pane; the default asks for faithful markdown.
    var transcriptionPrompt: String

    /// Seconds to wait for a transformer response per page before falling back to Vision's text.
    var transformerTimeout: TimeInterval

    static let defaultPrompt = """
    You are transcribing one scanned page from a printed document. Output the page's text as GitHub-flavored Markdown and nothing else: no preamble, no commentary, no code fences around the whole answer.
    Rules: preserve the reading order; mark headings with #/##/###; use **bold** and *italic* only where the print does; reproduce bulleted and numbered lists; reproduce tables as Markdown tables; keep printed page numbers and running headers exactly as printed; do not correct spelling; if a region is an illustration or photo with no text, write a single line `[Illustration]`; if the page is blank, output nothing.
    """

    static let `default` = OCREngineConfiguration(
        kind: .vision,
        smartSeparateEnabled: false,
        coreAIModelURL: nil,
        serverBaseURL: ModelServerPreset.lmStudio.baseURL,
        serverModelID: "",
        serverAPIKey: nil,
        transcriptionPrompt: defaultPrompt,
        transformerTimeout: 1000
    )

    /// Whether a transformer engine is selected *and* configured well enough to try.
    var usesTransformer: Bool {
        switch kind {
        case .vision: return false
        case .coreAI: return coreAIModelURL != nil
        case .modelServer: return true
        }
    }
}

/// The user's OCR engine preferences. One shared instance (like `NavigationSettings`): the import pipeline and the settings UI must agree.
@Observable
final class OCREngineSettings {
    static let shared = OCREngineSettings(defaults: .standard)

    private static let kindKey = "ocrEngineKind"
    private static let smartSeparateKey = "ocrSmartSeparateEnabled"
    private static let coreAIModelURLKey = "ocrCoreAIModelURL"
    // The two keys keep their original strings, so a server configured while this was the "LM Studio" engine carries over.
    private static let serverBaseURLKey = "ocrLMStudioBaseURL"
    private static let serverModelIDKey = "ocrLMStudioModelID"
    private static let promptKey = "ocrTranscriptionPrompt"
    private static let timeoutKey = "ocrTransformerTimeout"
    private static let asksEachImportKey = "ocrAsksEachImport"
    private static let serverContextLengthKey = "ocrServerContextLength"
    private static let serverMaxOutputTokensKey = "ocrServerMaxOutputTokens"
    private static let serverAllowsReasoningKey = "ocrServerAllowsReasoning"
    private static let serverImageMaxPixelSizeKey = "ocrServerImageMaxPixelSize"

    /// The image sizes offered in Settings (longest side, pixels).
    static let imageSizeChoices = [1024, 1536, 2048, 3072]

    private let defaults: UserDefaults

    var kind: OCREngineKind {
        didSet { defaults.set(kind.rawValue, forKey: Self.kindKey) }
    }

    var smartSeparateEnabled: Bool {
        didSet { defaults.set(smartSeparateEnabled, forKey: Self.smartSeparateKey) }
    }

    /// Ask which model should read the pages each time something is imported, instead of using `kind`. Only has an effect where there is more than one engine to choose from (`engineOptions()`).
    var asksEachImport: Bool {
        didSet { defaults.set(asksEachImport, forKey: Self.asksEachImportKey) }
    }

    /// Stored as a bookmark-free path string; the folder lives in the app's own container (Application Support/Models) so no security scope is needed.
    var coreAIModelURL: URL? {
        didSet { defaults.set(coreAIModelURL?.path, forKey: Self.coreAIModelURLKey) }
    }

    var serverBaseURL: URL {
        didSet { defaults.set(serverBaseURL.absoluteString, forKey: Self.serverBaseURLKey) }
    }

    var serverModelID: String {
        didSet { defaults.set(serverModelID, forKey: Self.serverModelIDKey) }
    }

    /// Optional bearer token for the model server. Kept in the keychain, not in UserDefaults; the shared instance loads it once and writes changes through.
    var serverAPIKey: String {
        didSet {
            guard persistsAPIKey, serverAPIKey != oldValue else { return }
            ModelServerCredentialStore.save(serverAPIKey)
        }
    }

    /// The context window MultiScan asks for when it loads the server's model, in tokens. **0 = the server's default.** Has no effect on a model that is already loaded.
    var serverContextLength: Int {
        didSet { defaults.set(max(0, serverContextLength), forKey: Self.serverContextLengthKey) }
    }

    /// The most tokens one page's answer may run to. **0 = no limit.**
    var serverMaxOutputTokens: Int {
        didSet { defaults.set(max(0, serverMaxOutputTokens), forKey: Self.serverMaxOutputTokensKey) }
    }

    var serverAllowsReasoning: Bool {
        didSet { defaults.set(serverAllowsReasoning, forKey: Self.serverAllowsReasoningKey) }
    }

    var serverImageMaxPixelSize: Int {
        didSet { defaults.set(serverImageMaxPixelSize, forKey: Self.serverImageMaxPixelSizeKey) }
    }

    /// Only the instance backed by `UserDefaults.standard` touches the keychain; test instances keep the key in memory.
    private let persistsAPIKey: Bool

    /// The preset whose address is configured, or `.custom`.
    var serverPreset: ModelServerPreset {
        get { ModelServerPreset.allCases.first { $0 != .custom && $0.baseURL == serverBaseURL } ?? .custom }
        set { if newValue != .custom { serverBaseURL = newValue.baseURL } }
    }

    var transcriptionPrompt: String {
        didSet { defaults.set(transcriptionPrompt, forKey: Self.promptKey) }
    }

    var transformerTimeout: TimeInterval {
        didSet { defaults.set(transformerTimeout, forKey: Self.timeoutKey) }
    }

    /// The configuration the pipeline snapshots at the start of an import.
    /// Release builds ignore the stored kind and always transcribe with Vision — the model picker is a debug feature in 2.0.
    var configuration: OCREngineConfiguration {
        #if DEBUG
        let effectiveKind = OCREngineKind.availableOnThisPlatform.contains(kind) ? kind : .vision
        #else
        let effectiveKind = OCREngineKind.vision
        #endif
        return OCREngineConfiguration(
            kind: effectiveKind,
            smartSeparateEnabled: smartSeparateEnabled,
            coreAIModelURL: coreAIModelURL,
            serverBaseURL: serverBaseURL,
            serverModelID: serverModelID,
            serverAPIKey: serverAPIKey.isEmpty ? nil : serverAPIKey,
            serverContextLength: serverContextLength > 0 ? serverContextLength : nil,
            serverMaxOutputTokens: serverMaxOutputTokens > 0 ? serverMaxOutputTokens : nil,
            serverAllowsReasoning: serverAllowsReasoning,
            serverImageMaxPixelSize: serverImageMaxPixelSize,
            transcriptionPrompt: transcriptionPrompt,
            transformerTimeout: transformerTimeout
        )
    }

    /// Only `shared` should back the app; tests pass their own suite.
    init(defaults: UserDefaults) {
        self.defaults = defaults
        let fallback = OCREngineConfiguration.default
        kind = defaults.string(forKey: Self.kindKey).flatMap(OCREngineKind.init(storedValue:)) ?? fallback.kind
        smartSeparateEnabled = defaults.object(forKey: Self.smartSeparateKey) == nil ? fallback.smartSeparateEnabled : defaults.bool(forKey: Self.smartSeparateKey)
        asksEachImport = defaults.bool(forKey: Self.asksEachImportKey)
        coreAIModelURL = defaults.string(forKey: Self.coreAIModelURLKey).map { URL(fileURLWithPath: $0) }
        serverBaseURL = defaults.string(forKey: Self.serverBaseURLKey).flatMap(URL.init(string:)) ?? fallback.serverBaseURL
        serverModelID = defaults.string(forKey: Self.serverModelIDKey) ?? fallback.serverModelID
        persistsAPIKey = defaults === UserDefaults.standard
        serverAPIKey = persistsAPIKey ? (ModelServerCredentialStore.load() ?? "") : ""
        // Absent = never set → the default; a stored 0 is the user's "server default" / "no limit".
        serverContextLength = (defaults.object(forKey: Self.serverContextLengthKey) as? Int) ?? ModelServerTranscriber.defaultContextLength
        serverMaxOutputTokens = (defaults.object(forKey: Self.serverMaxOutputTokensKey) as? Int) ?? ModelServerTranscriber.defaultMaxOutputTokens
        serverAllowsReasoning = defaults.bool(forKey: Self.serverAllowsReasoningKey)
        let storedImageSize = defaults.integer(forKey: Self.serverImageMaxPixelSizeKey)
        serverImageMaxPixelSize = storedImageSize > 0 ? storedImageSize : ModelServerTranscriber.defaultImageMaxPixelSize
        transcriptionPrompt = defaults.string(forKey: Self.promptKey) ?? fallback.transcriptionPrompt
        let storedTimeout = defaults.double(forKey: Self.timeoutKey)
        transformerTimeout = storedTimeout > 0 ? storedTimeout : fallback.transformerTimeout
    }

    func resetPrompt() {
        transcriptionPrompt = OCREngineConfiguration.defaultPrompt
    }

    // MARK: Choosing an engine per import

    /// Whether imports should stop to ask which model to use. Release builds have Apple Vision only, so there is nothing to ask.
    var shouldAskEachImport: Bool {
        #if DEBUG
        asksEachImport
        #else
        false
        #endif
    }

    /// The engines an import could use right now, Apple Vision first: the on-device model when one is installed, and the models the configured server reports (asked with a short timeout — a server that isn't running simply contributes nothing; embedding models and models the server says can't read images are left out).
    ///
    /// TODO: Revisit the cap on server models. An alert has room for a handful of buttons, so only the first `maximumServerModels` are offered (the configured model always among them); a server with a long list needs a real picker.
    func engineOptions() async -> [OCREngineOption] {
        var base = configuration
        base.kind = .vision
        var options = [OCREngineOption(title: String(localized: OCREngineKind.vision.label), configuration: base)]

        #if DEBUG
        if OCREngineKind.availableOnThisPlatform.contains(.coreAI), let modelURL = coreAIModelURL {
            var onDevice = base
            onDevice.kind = .coreAI
            options.append(OCREngineOption(title: modelURL.lastPathComponent, configuration: onDevice))
        }

        if OCREngineKind.availableOnThisPlatform.contains(.modelServer) {
            let catalog = try? await ModelServerAPI.catalog(baseURL: serverBaseURL, apiKey: serverAPIKey, timeout: 3)
            // Models that can read a page (no embedding models), loaded ones first; the model chosen in Settings leads when the server still has it.
            let listed = catalog?.transcriptionModels.map(\.id) ?? []
            var models = listed.filter { $0 == serverModelID } + listed.filter { $0 != serverModelID }
            models = Array(models.prefix(Self.maximumServerModels))
            for model in models {
                var server = base
                server.kind = .modelServer
                server.serverModelID = model
                options.append(OCREngineOption(title: model, configuration: server))
            }
        }
        #endif
        return options
    }

    static let maximumServerModels = 3
}

/// One engine an import can be read with, as offered when MultiScan asks ("Apple Vision", an on-device model, a model on the server).
nonisolated struct OCREngineOption: Identifiable, Sendable, Equatable {
    let id: UUID
    /// What the button says: the engine's name, or the model's.
    let title: String
    let configuration: OCREngineConfiguration

    init(id: UUID = UUID(), title: String, configuration: OCREngineConfiguration) {
        self.id = id
        self.title = title
        self.configuration = configuration
    }
}

extension OCREngineConfiguration {
    /// What to call the engine while it is working ("Using Apple Vision", "Using qwen3-vl").
    var engineDisplayName: String {
        switch kind {
        case .vision: String(localized: OCREngineKind.vision.label)
        case .coreAI: coreAIModelURL?.lastPathComponent ?? String(localized: OCREngineKind.coreAI.label)
        case .modelServer: serverModelID.isEmpty ? String(localized: OCREngineKind.modelServer.label) : serverModelID
        }
    }
}

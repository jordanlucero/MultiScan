//
//  OCREngine.swift
//  MultiScan
//
//  Which engine turns a page image into text, and the user's configuration for it.
//
//  ## The model
//  - **Vision always runs.** Every import produces a `VisionDocumentLayout` (paragraphs, lines, tables, regions) and Vision's transcript, stored on the page whatever the primary engine is. Smart Separate, chapter detection, and the other layout-aware features depend on that geometry, and keeping Vision's text around means a transformer's hallucination is always one tap from the conventional read.
//  - **The primary engine decides what goes into `richTextData`.** With `.vision` that is Vision's transcript on the storage font. With a transformer engine the model is asked for *markdown* (headings, emphasis, lists, tables — the structure OCR traditionally loses), which `MarkdownTranscriptConverter` turns into the TextKit attributed string MultiScan already stores.
//
//  ## Engines
//  | Kind        | Runs where                           | How                                                                |
//  |-------------|--------------------------------------|--------------------------------------------------------------------|
//  | `vision`    | on device, every platform            | `VisionDocumentRecognizer` (RecognizeDocumentsRequest) — **Fast** in Settings |
//  | `appleIntelligence` | on device, wherever Apple Intelligence is available | the system language model (Foundation Models), given the page image — **Quality** in Settings, and the default where it can run (see `AppleIntelligenceTranscriber.swift`) |
//  | `coreAI`    | on device, every platform            | a `.aimodel` resource folder loaded through `CoreAILanguageModel` into a Foundation Models `LanguageModelSession`, prompted with the page image (requires the `coreai-models` package — see `ModelTranscriber.swift`) |
//  | `modelServer` | macOS, talking to a model server   | OpenAI-compatible `POST /v1/chat/completions` (streamed) with the page image as a base64 `image_url`. LM Studio and Ollama are presets; any server speaking that dialect works (llama.cpp's server, mlx-lm, Jan, a machine elsewhere on the network) |
//
//  ## Configuration storage
//  `OCREngineSettings` is the usual `@Observable` + UserDefaults write-through object (see `Preferences.swift` for the pattern). It is read once per import by `ProjectImportPipeline`, so flipping the engine mid-import doesn't change engines halfway through a project.
//
//  ## What ships
//  Settings ▸ OCR Engine is in every build with the two engines everyone has: **Fast** (Apple Vision) and **Quality** (Apple Intelligence). Quality is what a device uses until someone chooses otherwise — *when Apple Intelligence can run there*; anywhere else, and whenever it is switched off or still downloading, imports use Vision and the picker is dimmed (`OCREngineSettings.configuration` resolves this each time it is read, so the stored preference is never rewritten).
//  Below the picker, also in every build: **Always ask which model to use** (`asksEachImport`). The question is a sheet (`EngineChoiceSheet`) listing every model there is to choose from — in a Debug build with the chosen engine's runtime options under the list — and at its top a checkbox, **Remember until MultiScan quits**: the answer then stands for every question until the app is quit (`rememberedEngineChoice`, kept in memory only). Holding Option while starting an import asks anyway — with a choice remembered, and with "Always ask" off.
//  `coreAI` and `modelServer` are in **DEBUG builds only, so far** (the sections below that): Release builds never use them, whatever is stored. Local models are to ship in the Mac app, with an interface of their own in place of the Debug one. The runtime options are a Debug feature too — Apple Intelligence's included (`AppleIntelligenceOptions` and `AppleIntelligencePageOptions`, in `AppleIntelligenceOptions.swift`; a Release build always reads with the standard ones). What the model server needs from the system is granted to every build already (`ModelTranscriber.swift`).
//

import Foundation
import Observation

/// The primary OCR engine.
nonisolated enum OCREngineKind: String, CaseIterable, Codable, Sendable {
    case vision
    /// The system's on-device language model (Foundation Models), reading the page image.
    case appleIntelligence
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
        case .appleIntelligence: LocalizedStringResource("Apple Intelligence", comment: "OCR engine name: the system's on-device language model")
        case .coreAI: LocalizedStringResource("On-device model (Core AI)", comment: "OCR engine name")
        case .modelServer: LocalizedStringResource("Local model server", comment: "OCR engine name")
        }
    }

    /// The two engines every build offers: Fast and Quality.
    static let standard: [OCREngineKind] = [.vision, .appleIntelligence]

    /// Engines this build may use on this platform. Whether Apple Intelligence can run *right now* is a separate question (`OCREngineSettings.isAppleIntelligenceAvailable`).
    static var availableOnThisPlatform: [OCREngineKind] {
        #if !DEBUG
        // Core AI models and model servers are a Debug feature for now.
        return standard
        #elseif os(macOS)
        return allCases
        #else
        // A phone can't host a model server; the setting would be a trap.
        return standard + [.coreAI]
        #endif
    }

    /// The string recorded in `Page.ocrEngine` so a page remembers what produced its text.
    func provenanceIdentifier(modelName: String?) -> String {
        switch self {
        case .vision: return "vision"
        case .appleIntelligence: return Self.appleIntelligenceProvenance
        case .coreAI: return "coreai:" + (modelName ?? "unknown")
        // (Pages read while this engine was called "LM Studio" carry "lmstudio:<model>"; both just mean "not Vision" to the app.)
        case .modelServer: return "server:" + (modelName ?? "unknown")
        }
    }

    /// What `Page.ocrEngine` says on a page Apple Intelligence wrote.
    static let appleIntelligenceProvenance = "appleintelligence"

    /// What `Page.ocrEngine` says on a page that was imported without text (`OCREngineConfiguration.skipsText`). Not "vision…", so Restore Apple Vision Text is offered for it: Vision's transcript is on the page all the same.
    static let noTextProvenance = "none"

    /// A stored `Page.ocrEngine` as a person should see it ("Recognized by …"): the engine's name where the identifier is one of ours, Apple Vision with the reason where a model's text wasn't used, and the identifier itself for a model that has only that.
    static func displayName(forProvenance provenance: String) -> String {
        if provenance == appleIntelligenceProvenance { return String(localized: OCREngineKind.appleIntelligence.label) }
        if provenance == "vision" { return String(localized: OCREngineKind.vision.label) }
        for prefix in ["vision(fallback: ", "vision(failed: "] where provenance.hasPrefix(prefix) {
            var reason = String(provenance.dropFirst(prefix.count))
            if reason.hasSuffix(")") { reason.removeLast() }
            return String(localized: "\(String(localized: OCREngineKind.vision.label)) (\(RecognitionProblem.text(forStored: reason)))", comment: "Scan submenu: the page kept Apple Vision's text, and why the model's wasn't used")
        }
        return provenance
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

    /// **An import's "Don’t Recognize Text"**: the pages get no text. Apple Vision still reads every page — its layout and transcript are stored and Smart Separate applies, so the app knows about such a page what it knows about any other — but nothing is written as the page's text, and the page ends `empty` ("No Text") with `OCREngineKind.noTextProvenance` in `Page.ocrEngine`. `kind` is `.vision` in such a configuration.
    ///
    /// Only ever the answer to the question an import asks when it was started with Option held (`OCREngineSettings.withoutTextOption`): it isn't an engine, isn't in Settings, is never remembered, and is not offered for Recognize Text Again.
    var skipsText = false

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

    /// Apple Intelligence: how the system model is run. The standard options unless a Debug build's settings say otherwise.
    var appleIntelligence = AppleIntelligenceOptions.standard
    /// Apple Intelligence: what a page's request is made of — the pictures, and the hybrid's switch. Standard unless a Debug build's settings say otherwise.
    var appleIntelligencePage = AppleIntelligencePageOptions.standard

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
        case .appleIntelligence: return true
        case .coreAI: return coreAIModelURL != nil
        case .modelServer: return true
        }
    }
}

/// The user's OCR engine preferences. One shared instance (like `NavigationSettings`): the import pipeline and the settings UI must agree.
@Observable
final class OCREngineSettings {
    static let shared = OCREngineSettings(defaults: AppModelContainer.isRunningTests ? testDefaults : .standard)

    /// Unit tests run inside the app, where `.standard` is the preferences of whoever runs them. Some tests change a setting, and one that crashed or was stopped left it changed for the next real import.
    private static var testDefaults: UserDefaults {
        let suite = "co.jservices.MultiScan.UnitTestSettings"
        guard let defaults = UserDefaults(suiteName: suite) else { return .standard }
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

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
    private static let appleIntelligenceDebugOptionsKey = "ocrAppleIntelligenceDebugOptions"
    private static let appleIntelligencePageDebugOptionsKey = "ocrAppleIntelligencePageDebugOptions"

    /// The image sizes offered in Settings (longest side, pixels).
    static let imageSizeChoices = [1024, 1536, 2048, 3072]

    private let defaults: UserDefaults

    /// The engine the user wants. **Not necessarily the one an import uses** — `configuration.kind` is: Quality needs Apple Intelligence to be available at that moment, and a Release build has only the two standard engines. Nothing stored means Quality (`defaultKind`).
    var kind: OCREngineKind {
        didSet {
            defaults.set(kind.rawValue, forKey: Self.kindKey)
            // Saying in Settings which engine to use is a later word than a choice remembered from the question.
            forgetEngineChoice()
        }
    }

    /// What a device uses until someone chooses: Quality, which `effectiveKind` turns into Fast wherever Apple Intelligence can't run.
    static let defaultKind = OCREngineKind.appleIntelligence

    /// Whether Apple Intelligence can read pages right now. Asked each time, never cached: the answer changes when the user turns Apple Intelligence on or off, and when the model finishes downloading.
    private let appleIntelligenceAvailability: () -> Bool

    var isAppleIntelligenceAvailable: Bool { appleIntelligenceAvailability() }

    /// The engine an import started now would use.
    var effectiveKind: OCREngineKind {
        guard OCREngineKind.availableOnThisPlatform.contains(kind) else { return .vision }
        if kind == .appleIntelligence, !isAppleIntelligenceAvailable { return .vision }
        return kind
    }

    var smartSeparateEnabled: Bool {
        didSet { defaults.set(smartSeparateEnabled, forKey: Self.smartSeparateKey) }
    }

    /// Ask which model should read the pages each time something is imported, instead of using `kind`. Only has an effect where there is more than one engine to choose from (`engineOptions()`).
    var asksEachImport: Bool {
        didSet {
            defaults.set(asksEachImport, forKey: Self.asksEachImportKey)
            // Turning the question on or off in Settings starts over: nothing remembered from an earlier question decides the next import.
            forgetEngineChoice()
        }
    }

    /// The model chosen in the "which model?" sheet with **Remember until MultiScan quits** checked. Until the app is quit it is used wherever a model is needed — imports, pages added to a project, shared items, Recognize Text Again — without asking, whether or not `asksEachImport` is on (the question can also be asked for by holding Option).
    ///
    /// **In memory only, on purpose**: quitting MultiScan is how it is forgotten, which is the one way that works on an iPhone (no Option key to hold). Nothing in the interface shows that a choice is being remembered, by request. Also forgotten when the sheet is answered with the box unchecked, and when the engine or `asksEachImport` is changed in Settings.
    private(set) var rememberedEngineChoice: OCREngineConfiguration? = nil

    /// Stored as a bookmark-free path string; the folder lives in the app's own container (Application Support/Models) so no security scope is needed.
    var coreAIModelURL: URL? {
        didSet { defaults.set(coreAIModelURL?.path, forKey: Self.coreAIModelURLKey) }
    }

    /// Without a user name or password: those are credentials, and this is written to UserDefaults, here and in the import journal. Settings refuses such an address and names the API key field.
    var serverBaseURL: URL {
        didSet {
            defaults.set(ModelServerCredentialStore.displayAddress(of: serverBaseURL), forKey: Self.serverBaseURLKey)
            // A different server: its own key, or none. The key in memory was entered for the previous one and must not go out with the next request (see `ModelServerCredentialStore`).
            guard persistsAPIKey, ModelServerCredentialStore.origin(of: serverBaseURL) != ModelServerCredentialStore.origin(of: oldValue) else { return }
            isSwitchingServer = true
            serverAPIKey = ModelServerCredentialStore.load(for: serverBaseURL) ?? ""
            isSwitchingServer = false
        }
    }

    /// Set while `serverAPIKey` is being replaced with another server's stored key, so that isn't written back as an edit.
    @ObservationIgnored private var isSwitchingServer = false

    /// The API key to send to the server at `url`: the configured key when that is the configured server, otherwise the one stored for that server (an import being resumed may have been started with another).
    func apiKey(forServerAt url: URL) -> String? {
        if ModelServerCredentialStore.origin(of: url) == ModelServerCredentialStore.origin(of: serverBaseURL) {
            return serverAPIKey.isEmpty ? nil : serverAPIKey
        }
        guard persistsAPIKey else { return nil }
        return ModelServerCredentialStore.load(for: url)
    }

    var serverModelID: String {
        didSet { defaults.set(serverModelID, forKey: Self.serverModelIDKey) }
    }

    /// Optional bearer token for the model server. Kept in the keychain, not in UserDefaults; the shared instance loads it once and writes changes through.
    var serverAPIKey: String {
        didSet {
            guard persistsAPIKey, !isSwitchingServer, serverAPIKey != oldValue else { return }
            ModelServerCredentialStore.save(serverAPIKey, for: serverBaseURL)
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

    /// **Debug feature.** How Apple Intelligence is run when it reads a page, as far as the system lets an app say (sampling, temperature, an answer limit, guardrails, thinking). Edited in the Debug sections of Settings and in the model sheet; `configuration` hands it to imports in Debug builds only.
    var appleIntelligenceDebugOptions: AppleIntelligenceOptions {
        didSet {
            guard appleIntelligenceDebugOptions != oldValue else { return }
            defaults.set(try? JSONEncoder().encode(appleIntelligenceDebugOptions), forKey: Self.appleIntelligenceDebugOptionsKey)
        }
    }

    /// **Debug feature.** The two switches for the page-reading code that is on trial: MultiScan preparing the page's pictures (`PageImagePlanner`, on) and Vision's text going along (the hybrid fallback, off). Same places, same rule.
    var appleIntelligencePageDebugOptions: AppleIntelligencePageOptions {
        didSet {
            guard appleIntelligencePageDebugOptions != oldValue else { return }
            defaults.set(try? JSONEncoder().encode(appleIntelligencePageDebugOptions), forKey: Self.appleIntelligencePageDebugOptionsKey)
        }
    }

    /// Whether this build reads with the Debug runtime options (`appleIntelligenceDebugOptions`).
    static var usesDebugRuntimeOptions: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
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

    /// The configuration the pipeline snapshots at the start of an import: the wanted engine where it can run (`effectiveKind`), Apple Vision otherwise.
    var configuration: OCREngineConfiguration {
        // Like Apple Intelligence's options, these can only be seen and changed in a Debug build (EngineRuntimeOptions.swift).
        let prompt = Self.usesDebugRuntimeOptions ? transcriptionPrompt : OCREngineConfiguration.defaultPrompt
        let timeout = Self.usesDebugRuntimeOptions ? transformerTimeout : OCREngineConfiguration.default.transformerTimeout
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
            appleIntelligence: Self.usesDebugRuntimeOptions ? appleIntelligenceDebugOptions : .standard,
            appleIntelligencePage: Self.usesDebugRuntimeOptions ? appleIntelligencePageDebugOptions : .standard,
            transcriptionPrompt: prompt,
            // Within reason, whatever the field says: 0 made every page time out at once (and the circuit breaker gave up on the model after three), and a figure too large for `Duration` trapped on the first page.
            transformerTimeout: min(max(timeout, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound)
        )
    }

    /// The per-page deadline an import will actually use, in seconds.
    static let timeoutRange: ClosedRange<TimeInterval> = 5...3600

    /// Only `shared` should back the app; tests pass their own suite — and say whether Apple Intelligence is there, so they don't depend on the machine they run on.
    init(defaults: UserDefaults, appleIntelligenceAvailability: @escaping () -> Bool = { AppleIntelligenceTranscriber.isAvailable }) {
        self.defaults = defaults
        self.appleIntelligenceAvailability = appleIntelligenceAvailability
        let fallback = OCREngineConfiguration.default
        kind = defaults.string(forKey: Self.kindKey).flatMap(OCREngineKind.init(storedValue:)) ?? Self.defaultKind
        smartSeparateEnabled = defaults.object(forKey: Self.smartSeparateKey) == nil ? fallback.smartSeparateEnabled : defaults.bool(forKey: Self.smartSeparateKey)
        asksEachImport = defaults.bool(forKey: Self.asksEachImportKey)
        coreAIModelURL = defaults.string(forKey: Self.coreAIModelURLKey).map { URL(fileURLWithPath: $0) }
        var storedServerURL = defaults.string(forKey: Self.serverBaseURLKey).flatMap(URL.init(string:)) ?? fallback.serverBaseURL
        if ModelServerCredentialStore.hasCredentials(storedServerURL) {
            // Stored by a build that took any address: the password must not stay in the preferences file.
            let address = ModelServerCredentialStore.displayAddress(of: storedServerURL)
            defaults.set(address, forKey: Self.serverBaseURLKey)
            storedServerURL = URL(string: address) ?? fallback.serverBaseURL
        }
        serverBaseURL = storedServerURL
        serverModelID = defaults.string(forKey: Self.serverModelIDKey) ?? fallback.serverModelID
        persistsAPIKey = defaults === UserDefaults.standard
        serverAPIKey = persistsAPIKey ? (ModelServerCredentialStore.load(for: storedServerURL) ?? "") : ""
        // Absent = never set → the default; a stored 0 is the user's "server default" / "no limit".
        serverContextLength = (defaults.object(forKey: Self.serverContextLengthKey) as? Int) ?? ModelServerTranscriber.defaultContextLength
        serverMaxOutputTokens = (defaults.object(forKey: Self.serverMaxOutputTokensKey) as? Int) ?? ModelServerTranscriber.defaultMaxOutputTokens
        serverAllowsReasoning = defaults.bool(forKey: Self.serverAllowsReasoningKey)
        let storedImageSize = defaults.integer(forKey: Self.serverImageMaxPixelSizeKey)
        serverImageMaxPixelSize = storedImageSize > 0 ? storedImageSize : ModelServerTranscriber.defaultImageMaxPixelSize
        appleIntelligenceDebugOptions = defaults.data(forKey: Self.appleIntelligenceDebugOptionsKey)
            .flatMap { try? JSONDecoder().decode(AppleIntelligenceOptions.self, from: $0) } ?? .standard
        appleIntelligencePageDebugOptions = defaults.data(forKey: Self.appleIntelligencePageDebugOptionsKey)
            .flatMap { try? JSONDecoder().decode(AppleIntelligencePageOptions.self, from: $0) } ?? .standard
        transcriptionPrompt = defaults.string(forKey: Self.promptKey) ?? fallback.transcriptionPrompt
        let storedTimeout = defaults.double(forKey: Self.timeoutKey)
        transformerTimeout = storedTimeout > 0 ? storedTimeout : fallback.transformerTimeout
    }

    func resetPrompt() {
        transcriptionPrompt = OCREngineConfiguration.defaultPrompt
    }

    // MARK: Choosing an engine per import

    /// Whether imports should stop to ask which model to use (Settings ▸ OCR Engine ▸ Always ask which model to use). Nothing is asked when Apple Vision turns out to be all there is.
    var shouldAskEachImport: Bool { asksEachImport }

    /// Whether there could be anything to ask: Apple Intelligence is available, or this build has other engines. The toggle is dimmed otherwise.
    var canAskEachImport: Bool {
        isAppleIntelligenceAvailable || OCREngineKind.availableOnThisPlatform.count > OCREngineKind.standard.count
    }

    // MARK: Remembering the answer

    /// Keeps `configuration` — the model just chosen in the sheet, with its box checked — as the answer until MultiScan quits. A later answer replaces it.
    func rememberEngineChoice(_ configuration: OCREngineConfiguration) {
        rememberedEngineChoice = configuration
    }

    /// Drops the remembered answer.
    func forgetEngineChoice() {
        guard rememberedEngineChoice != nil else { return }
        rememberedEngineChoice = nil
    }

    /// The remembered answer as a configuration to read with — **as the settings stand now**, like any answer (`configuration(choosing:)`) — when its model is among `options`, what there is to choose from at this moment. `nil` when nothing is remembered or the model isn't there any more (Apple Intelligence was switched off, the server no longer has it): the question is asked.
    func rememberedConfiguration(among options: [OCREngineOption]) -> OCREngineConfiguration? {
        guard let remembered = rememberedEngineChoice,
              let option = options.first(where: { $0.configuration.isSameModel(as: remembered) }) else { return nil }
        return configuration(choosing: option)
    }

    /// Whether choosing something that needs a model (an import, Recognize Text Again) would put the question up right now, as far as can be said without asking a server what it has: asking is on, there could be more than Apple Vision, and no answer is being remembered. For menu titles — a command that leads to a question ends in an ellipsis. (Holding Option asks whatever this says.)
    var asksForModelNow: Bool {
        asksEachImport && canAskEachImport && rememberedEngineChoice == nil
    }

    /// The engines an import could use right now, Apple Vision first: Apple Intelligence when it is available, the Core AI model when one is installed, and **every** model the configured server reports that can read a page (asked with a short timeout — a server that isn't running simply contributes nothing; embedding models and models the server says can't read images are left out).
    func engineOptions() async -> [OCREngineOption] {
        await engineChoices().options
    }

    /// `engineOptions()`, with what the server said about its models (for the sheet's runtime options).
    func engineChoices() async -> (options: [OCREngineOption], catalog: ModelServerCatalog?) {
        var catalog: ModelServerCatalog?
        var base = configuration
        base.kind = .vision
        var options = [OCREngineOption(title: String(localized: OCREngineKind.vision.label), configuration: base)]

        if isAppleIntelligenceAvailable {
            var system = base
            system.kind = .appleIntelligence
            options.append(OCREngineOption(title: Self.appleIntelligenceOptionTitle, configuration: system))
        }

        #if DEBUG
        if OCREngineKind.availableOnThisPlatform.contains(.coreAI), let modelURL = coreAIModelURL {
            var onDevice = base
            onDevice.kind = .coreAI
            options.append(OCREngineOption(title: modelURL.lastPathComponent, configuration: onDevice))
        }

        if OCREngineKind.availableOnThisPlatform.contains(.modelServer) {
            catalog = try? await ModelServerAPI.catalog(baseURL: serverBaseURL, apiKey: serverAPIKey, timeout: 3)
            // Models that can read a page (no embedding models), loaded ones first; the model chosen in Settings leads when the server still has it.
            let listed = catalog?.transcriptionModels.map(\.id) ?? []
            let models = listed.filter { $0 == serverModelID } + listed.filter { $0 != serverModelID }
            for model in models {
                var server = base
                server.kind = .modelServer
                server.serverModelID = model
                options.append(OCREngineOption(title: model, configuration: server))
            }
        }
        #endif
        return (options, catalog)
    }

    /// What the question calls Apple Intelligence: its name — and, in a Debug build, the model behind it ("Apple Intelligence (AFM 3 Core Advanced)"), since which of the two system models a device has decides a good deal of what it reads.
    static var appleIntelligenceOptionTitle: String {
        let name = String(localized: OCREngineKind.appleIntelligence.label)
        #if DEBUG
        if let model = AppleIntelligence.modelName {
            return String(localized: "\(name) (\(model))", comment: "Debug builds: the Apple Intelligence engine with the name of the system model in brackets")
        }
        #endif
        return name
    }

    /// The configuration for reading with `option` **as the settings stand now**. The model sheet edits runtime options while it is up, so the configuration an option was listed with may be out of date by the time it is chosen.
    func configuration(choosing option: OCREngineOption) -> OCREngineConfiguration {
        var chosen = configuration
        chosen.kind = option.configuration.kind
        chosen.serverModelID = option.configuration.serverModelID
        chosen.skipsText = option.configuration.skipsText
        return chosen
    }

    /// "Don’t Recognize Text": the entry at the end of the model list when an import asks its question because Option was held (`ProjectImportPipeline.EngineRequest.withoutText`) — see `OCREngineConfiguration.skipsText`. Not one of `engineOptions()`: nothing else offers it.
    func withoutTextOption() -> OCREngineOption {
        var base = configuration
        base.kind = .vision
        base.skipsText = true
        return OCREngineOption(title: String(localized: "Don’t Recognize Text", comment: "Model picker, last entry, when an import was started with Option held: import the pages without any text"), configuration: base)
    }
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
    /// Whether the two name the same model: the same engine and, for a model server, the same model at the same address. Runtime options don't count.
    func isSameModel(as other: OCREngineConfiguration) -> Bool {
        guard kind == other.kind, skipsText == other.skipsText else { return false }
        switch kind {
        case .modelServer:
            return serverModelID == other.serverModelID
                && ModelServerCredentialStore.origin(of: serverBaseURL) == ModelServerCredentialStore.origin(of: other.serverBaseURL)
        case .coreAI:
            return coreAIModelURL == other.coreAIModelURL
        case .vision, .appleIntelligence:
            return true
        }
    }

    /// The model as `Page.ocrEngine` names it. Without the server's address or the model's folder, so that another device can find its own copy of the model by it (`Document.rereadingModel`).
    var modelIdentifier: String {
        kind.provenanceIdentifier(modelName: kind == .coreAI ? coreAIModelURL?.lastPathComponent : serverModelID)
    }

    /// What to call the engine while it is working ("Using Apple Vision", "Using qwen3-vl").
    var engineDisplayName: String {
        // Reading layouts is all Apple Vision does for an import without text.
        if skipsText {
            return String(localized: "\(String(localized: OCREngineKind.vision.label)) (layout only)", comment: "Import status: the pages are imported without text; placeholder is Apple Vision")
        }
        return switch kind {
        case .vision, .appleIntelligence: String(localized: kind.label)
        case .coreAI: coreAIModelURL?.lastPathComponent ?? String(localized: OCREngineKind.coreAI.label)
        case .modelServer: serverModelID.isEmpty ? String(localized: OCREngineKind.modelServer.label) : serverModelID
        }
    }
}

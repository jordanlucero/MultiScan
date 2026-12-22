//
//  AppleIntelligenceOptions.swift
//  MultiScan
//
//  What MultiScan knows about the system's on-device language model (Foundation Models' `SystemLanguageModel`), and how a request to it is run. Shared by everything that asks the model:
//
//  | Feature | Where | Its Debug settings |
//  |---------|-------|--------------------|
//  | Reading a page (the **Quality** OCR engine) | `AppleIntelligenceTranscriber.swift` | Settings ▸ OCR Engine |
//  | The automatic title of a new import | `ProjectTitleSuggester.suggestTitle` | Settings ▸ Import and Storage, under "Automatically title projects" |
//  | Name suggestions while renaming | `ProjectTitleSuggester.titleSuggestions` | the section after that one |
//
//  ## Which model
//  A device has exactly one system model and an app can't choose it: **AFM 3 Core Advanced** (about 20 billion parameters, 8K context) on Macs with M3 or later, iPads with M4 or later, iPhone Air, iPhone 17 Pro, iPhone 18 Pro and iPhone Duo; **AFM 3 Core** (3 billion, 4–8K) on the rest. `AppleIntelligence.modelName` is its name; the Debug sections show it, and in Debug builds the "which model?" question names it. The same prompt can read well on one and badly on the other, so every measurement recorded in this project says which model it was made with.
//
//  ## Runtime options (a Debug feature)
//  `AppleIntelligenceOptions` is what the system lets an app say about a request: how the next token is chosen, temperature, a limit on the answer, guardrails, and how hard to think where the model can. Each feature has its own copy, edited in its Debug section; **a Release build always runs with the feature's standard options** whatever is stored.
//
//  Two things about guardrails that the picker can't say for itself (both from Apple's documentation):
//  - `permissiveContentTransformations` applies to **text answers only**. A request for a `@Generable` type — both title features — runs the default guardrails whichever is chosen.
//  - With permissive guardrails a page the model won't take doesn't throw: the refusal arrives *as the answer* ("Sorry, I can't help with that."). `AppleIntelligenceTranscriber` therefore checks that an answer is about as long as the page.
//
//  `#if canImport(FoundationModels)` guards the model code so the file compiles on any SDK.
//

import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The system's on-device language model, as far as an app can ask about it.
nonisolated enum AppleIntelligence {
    /// Whether the model can run here right now: the device supports Apple Intelligence, it is turned on, and its model is on the device. Asked each time, never cached — it changes when the user switches Apple Intelligence on or off and when the model finishes downloading.
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
        #else
        return false
        #endif
    }

    /// The model's name as Apple gives it ("AFM 3 Core Advanced"), or `nil` where there is none to ask.
    static var modelName: String? {
        #if canImport(FoundationModels)
        isAvailable ? SystemLanguageModel.default.variant.displayName : nil
        #else
        nil
        #endif
    }

    /// The model's context window in tokens — instructions, prompt, images and answer together. It differs between models and can differ between devices with the same one.
    static var contextSize: Int? {
        #if canImport(FoundationModels)
        isAvailable ? SystemLanguageModel.default.contextSize : nil
        #else
        nil
        #endif
    }

    /// Whether the model takes images.
    static var readsImages: Bool {
        #if canImport(FoundationModels)
        isAvailable && SystemLanguageModel.default.capabilities.contains(.vision)
        #else
        false
        #endif
    }

    /// Whether the model can be asked to think before answering.
    static var supportsReasoning: Bool {
        #if canImport(FoundationModels)
        isAvailable && SystemLanguageModel.default.capabilities.contains(.reasoning)
        #else
        false
        #endif
    }
}

/// How the system model is run for one request. **A Debug feature**: each feature's Debug section edits its own copy, and only a Debug build runs with anything but that feature's standard.
nonisolated struct AppleIntelligenceOptions: Equatable, Sendable, Codable {
    /// How the next token is chosen.
    enum Sampling: String, CaseIterable, Sendable, Codable {
        /// Always the likeliest token: the same answer every time. What a transcription wants, and what Apple recommends for picking among options.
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
        /// `.permissiveContentTransformations`: for putting the user's own content into another form. Text answers only.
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

    /// How hard the model thinks before it answers. Only a model with the reasoning capability can be asked to (`AppleIntelligence.supportsReasoning`).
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
    /// The most tokens an answer may run to; `nil` = no limit but the context window. Apple's advice is to set one only against runaway answers: a strict limit cuts answers off mid-word (and, for a `@Generable` answer, mid-structure).
    var maximumResponseTokens: Int?
    var guardrails = Guardrails.permissiveTransformations
    var reasoning = Reasoning.off

    /// For a text answer made from the user's own content — reading a page. What every Release build reads with.
    static let standard = AppleIntelligenceOptions()

    /// For a `@Generable` answer — the title features. The system runs its default guardrails on those whatever is asked, so the standard says so.
    static let guidedStandard: AppleIntelligenceOptions = {
        var options = AppleIntelligenceOptions()
        options.guardrails = .systemDefault
        return options
    }()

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
    }
}

#if canImport(FoundationModels)
nonisolated extension AppleIntelligenceOptions {
    /// The system model with these guardrails.
    func makeModel() -> SystemLanguageModel {
        SystemLanguageModel(guardrails: guardrails == .permissiveTransformations ? .permissiveContentTransformations : .default)
    }

    /// The request's sampling, temperature and answer limit. A `nil` field leaves the choice to the model.
    var generationOptions: GenerationOptions {
        let mode: GenerationOptions.SamplingMode? = switch sampling {
        case .greedy: .greedy
        case .systemDefault: nil
        case .topK: .random(top: max(1, topK))
        case .probabilityThreshold: .random(probabilityThreshold: min(max(probabilityThreshold, 0), 1))
        }
        return GenerationOptions(
            samplingMode: mode,
            temperature: temperature.map { max(0, $0) },
            maximumResponseTokens: maximumResponseTokens.map { max(1, $0) }
        )
    }

    /// How hard to think — said only to a model that can; one that can't refuses the request — and, for a `@Generable` answer, whether the type's schema goes into the prompt (`nil` = not a guided request).
    func contextOptions(for model: SystemLanguageModel, includesSchemaInPrompt: Bool? = nil) -> ContextOptions {
        var level: ContextOptions.ReasoningLevel?
        if model.capabilities.contains(.reasoning) {
            level = switch reasoning {
            case .off: nil
            case .light: .light
            case .moderate: .moderate
            case .deep: .deep
            }
        }
        return ContextOptions(includeSchemaInPrompt: includesSchemaInPrompt, reasoningLevel: level)
    }
}
#endif

/// What a page's request to the system model is made of. **A Debug feature**, like `AppleIntelligenceOptions`: a Release build always reads with `standard`.
///
/// Both switches belong to code that is kept on trial and marked for removal; when both are gone, so is this type (and `OCREngineConfiguration.appleIntelligencePage`, `OCREngineSettings.appleIntelligencePageDebugOptions`).
nonisolated struct AppleIntelligencePageOptions: Equatable, Sendable, Codable {
    /// **The picture planner — consider removing** (see `PageImagePlanner.swift`). On: the page is sent as pictures MultiScan prepares — whole when its print is large enough, otherwise in parts that follow the reading order, each sized to what the model takes in. Off: the scan as it is, one `Attachment`, left to the framework to scale — the API as it is documented.
    var plansPictures = true
    /// **The hybrid fallback — consider removing** (see `AppleIntelligenceTranscriber.swift`). Off: the model reads the page from the picture alone. On: it is also given Vision's transcript, takes the words from it, and its answer is checked against it.
    var usesVisionText = false

    static let standard = AppleIntelligencePageOptions()

    init() {}

    /// Lenient, like `AppleIntelligenceOptions`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let standard = AppleIntelligencePageOptions()
        plansPictures = (try? container.decodeIfPresent(Bool.self, forKey: .plansPictures)) ?? standard.plansPictures
        usesVisionText = (try? container.decodeIfPresent(Bool.self, forKey: .usesVisionText)) ?? standard.usesVisionText
    }
}

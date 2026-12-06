//
//  EngineRuntimeOptions.swift
//  MultiScan
//
//  The runtime options of the OCR engines, as form sections — **declared once, here**, and shown in two places:
//  - Settings ▸ OCR Engine, in the Debug sections below the Fast / Quality picker (`SettingsView.swift`);
//  - the model sheet an import puts up when it asks which model to use and there is more to choose from than the two standard engines (`EngineChoiceSheet.swift`), for the engine picked there.
//  Redesign a section here and both change.
//
//  **A Debug feature, all of it** (`#if DEBUG`), Apple Intelligence's options included: a Release build reads with the standard options whatever is stored (`OCREngineSettings.usesDebugRuntimeOptions`). Every control writes straight to `OCREngineSettings.shared`, so what is set in the sheet is what Settings shows afterwards, and the other way round.
//
//  What is *not* here: which engine and which model (the Fast / Quality picker, the Debug engine dropdown, the server's address and model list, the Core AI model folder). Those say what reads the pages; these say how.
//

#if DEBUG
import SwiftUI

/// The option sections for a set of engines: Apple Intelligence's, the model server's (macOS), and the prompt and deadline every model shares. Sections of a `Form`.
struct EngineRuntimeOptions: View {
    /// The engines whose options to show. Apple Vision has none.
    let engines: Set<OCREngineKind>
    /// The server model the server's options are about: the one chosen in Settings, or the one picked in the sheet ("" = whatever the server has loaded).
    var serverModelID = ""
    /// What the model server has, as last asked. The server's section refreshes it after loading or unloading a model.
    @Binding var catalog: ModelServerCatalog?
    /// The transcription prompt and per-page deadline, when any of `engines` is a model. Settings shows that section once, on its own.
    var showsPrompt = true

    var body: some View {
        Group {
            if engines.contains(.appleIntelligence) {
                AppleIntelligenceOptionsSection()
            }
            #if os(macOS)
            if engines.contains(.modelServer) {
                ModelServerOptionsSection(modelID: serverModelID, catalog: $catalog)
            }
            #endif
            if showsPrompt, engines.contains(where: { $0 != .vision }) {
                TranscriptionPromptSection()
            }
        }
    }
}

// MARK: - Apple Intelligence

/// How the system model is run (`AppleIntelligenceOptions`), as far as the system lets an app say — its context window, for one, is the system's to set and is only shown. Also where the hybrid fallback (Vision's text given to the model) is switched on.
struct AppleIntelligenceOptionsSection: View {
    private let settings = OCREngineSettings.shared

    var body: some View {
        @Bindable var settings = settings
        let options = settings.appleIntelligenceDebugOptions

        Section {
            // The hybrid fallback (consider removing — see AppleIntelligenceTranscriber.swift). Off is how Quality reads: from the picture alone.
            Toggle("Also give it Apple Vision's text", isOn: $settings.appleIntelligenceDebugOptions.usesVisionText)

            Picker("Sampling", selection: $settings.appleIntelligenceDebugOptions.sampling) {
                ForEach(AppleIntelligenceOptions.Sampling.allCases, id: \.self) { sampling in
                    Text(sampling.label).tag(sampling)
                }
            }
            if options.sampling == .topK {
                LabeledContent("Top K") {
                    TextField("", value: $settings.appleIntelligenceDebugOptions.topK, format: .number)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                    Text("tokens")
                }
            }
            if options.sampling == .probabilityThreshold {
                LabeledContent("Probability threshold") {
                    TextField("", value: $settings.appleIntelligenceDebugOptions.probabilityThreshold, format: .number)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
            }
            LabeledContent("Temperature") {
                TextField("", value: $settings.appleIntelligenceDebugOptions.temperature, format: .number, prompt: Text("Default"))
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("Output limit") {
                TextField("", value: $settings.appleIntelligenceDebugOptions.maximumResponseTokens, format: .number, prompt: Text("None"))
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
                Text("tokens")
            }
            Picker("Guardrails", selection: $settings.appleIntelligenceDebugOptions.guardrails) {
                ForEach(AppleIntelligenceOptions.Guardrails.allCases, id: \.self) { guardrails in
                    Text(guardrails.label).tag(guardrails)
                }
            }
            // Only a model that can think may be asked to; the request is refused otherwise.
            if AppleIntelligenceTranscriber.supportsReasoning {
                Picker("Thinking", selection: $settings.appleIntelligenceDebugOptions.reasoning) {
                    ForEach(AppleIntelligenceOptions.Reasoning.allCases, id: \.self) { reasoning in
                        Text(reasoning.label).tag(reasoning)
                    }
                }
            }
            LabeledContent("Context window (system-defined)") {
                if let contextSize = AppleIntelligenceTranscriber.contextSize {
                    Text("\(contextSize) tokens", comment: "The system model's context window")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unavailable")
                        .foregroundStyle(.secondary)
                }
            }
            Button("Reset to Defaults") { settings.appleIntelligenceDebugOptions = .standard }
                .disabled(options == .standard)
        } header: {
            Text("Apple Intelligence options (Debug)")
        }
    }
}

// MARK: - Model server

#if os(macOS)
/// How a model on the server is loaded and asked: its status and context length (LM Studio, which loads models on request), the answer limit, the page image's size, thinking.
struct ModelServerOptionsSection: View {
    /// The model the options are about ("" = whatever the server has loaded).
    let modelID: String
    @Binding var catalog: ModelServerCatalog?

    private let settings = OCREngineSettings.shared

    /// "Loading…" / "Unloading…" while this section is changing what the server has in memory.
    @State private var modelOperation: String?
    /// Why the last load or unload didn't work.
    @State private var operationError: String?

    /// The model, as the server describes it.
    private var selectedModel: ServerModel? {
        catalog?.model(for: modelID)
    }

    var body: some View {
        @Bindable var settings = settings
        let managesModels = catalog?.managesModels == true

        Section {
            if managesModels {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        if modelOperation != nil { ProgressView().controlSize(.small) }
                        Text(modelOperation ?? modelStatus)
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Context length") {
                    TextField("", value: Binding(
                        get: { settings.serverContextLength > 0 ? settings.serverContextLength : nil },
                        set: { settings.serverContextLength = max(0, $0 ?? 0) }
                    ), format: .number, prompt: Text("Default"))
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
                    Text("tokens")
                }
                HStack {
                    if selectedModel?.isLoaded == true {
                        Button("Reload with This Context Length") { loadSelectedModel() }
                        Button("Unload") { unloadSelectedModel() }
                    } else {
                        Button("Load Model Now") { loadSelectedModel() }
                    }
                }
                .disabled(selectedModel == nil || modelOperation != nil)
            }

            LabeledContent("Output limit") {
                TextField("", value: Binding(
                    get: { settings.serverMaxOutputTokens > 0 ? settings.serverMaxOutputTokens : nil },
                    set: { settings.serverMaxOutputTokens = max(0, $0 ?? 0) }
                ), format: .number, prompt: Text("None"))
                .frame(width: 90)
                .multilineTextAlignment(.trailing)
                Text("tokens")
            }
            Picker("Page image size", selection: $settings.serverImageMaxPixelSize) {
                ForEach(imageSizeChoices, id: \.self) { size in
                    Text("\(size) px", comment: "Longest side of the page image sent to the model").tag(size)
                }
            }
            Toggle("Let the model think before answering", isOn: $settings.serverAllowsReasoning)
        } header: {
            Text("Model options")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if managesModels {
                    Text("Leave this empty for the server's default.")
                } else if catalog != nil {
                    Text("This server sets the context length itself.")
                }
                ForEach(modelWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if let operationError {
                    Text(operationError)
                        .lineLimit(3)
                }
            }
        }
    }

    /// The offered image sizes, plus the stored one if it isn't among them.
    private var imageSizeChoices: [Int] {
        let choices = OCREngineSettings.imageSizeChoices
        return choices.contains(settings.serverImageMaxPixelSize) ? choices : (choices + [settings.serverImageMaxPixelSize]).sorted()
    }

    /// What the server says about the model: loaded (and with which context) or not.
    private var modelStatus: String {
        guard let model = selectedModel else {
            return modelID.isEmpty
                ? String(localized: "No model is loaded")
                : String(localized: "The server doesn't list this model")
        }
        guard let instance = model.preferredInstance else { return String(localized: "Not loaded") }
        guard let context = instance.contextLength else { return String(localized: "Loaded") }
        return String(localized: "Loaded with a context of \(context) tokens")
    }

    private var modelWarnings: [String] {
        guard let model = selectedModel else { return [] }
        var warnings: [String] = []
        if model.supportsVision == false {
            warnings.append(String(localized: "This model can't read images."))
        }
        if let loaded = model.preferredInstance?.contextLength, settings.serverContextLength > loaded {
            warnings.append(String(localized: "The model is loaded with a smaller context than the one set here. MultiScan uses it as it is; reload it to change that."))
        }
        if let maximum = model.maxContextLength, settings.serverContextLength > maximum {
            warnings.append(String(localized: "This model's context can be at most \(maximum) tokens."))
        }
        if model.reasonsByDefault, model.canTurnReasoningOff == false, !settings.serverAllowsReasoning {
            warnings.append(String(localized: "This model's thinking can't be turned off."))
        }
        return warnings
    }

    /// Asks the server what it has now (after a load or unload).
    private func refreshCatalog() async {
        let base = settings.serverBaseURL
        guard let fetched = try? await ModelServerAPI.catalog(baseURL: base, apiKey: settings.serverAPIKey, timeout: 3),
              base == settings.serverBaseURL else { return }
        catalog = fetched
    }

    /// Loads the model with the context length set here — after unloading the copies already in memory, so "reload" never leaves two.
    private func loadSelectedModel() {
        guard let model = selectedModel else { return }
        let base = settings.serverBaseURL
        let apiKey = settings.serverAPIKey
        let requested = settings.serverContextLength > 0 ? min(settings.serverContextLength, model.maxContextLength ?? settings.serverContextLength) : nil
        modelOperation = String(localized: "Loading…")
        operationError = nil
        Task {
            do {
                for instance in model.loadedInstances {
                    try await ModelServerAPI.unload(instanceID: instance.id, baseURL: base, apiKey: apiKey)
                }
                _ = try await ModelServerAPI.load(model: model.id, contextLength: requested, baseURL: base, apiKey: apiKey)
            } catch {
                operationError = error.localizedDescription
            }
            modelOperation = nil
            await refreshCatalog()
        }
    }

    private func unloadSelectedModel() {
        guard let model = selectedModel else { return }
        let base = settings.serverBaseURL
        let apiKey = settings.serverAPIKey
        modelOperation = String(localized: "Unloading…")
        operationError = nil
        Task {
            do {
                for instance in model.loadedInstances {
                    try await ModelServerAPI.unload(instanceID: instance.id, baseURL: base, apiKey: apiKey)
                }
            } catch {
                operationError = error.localizedDescription
            }
            modelOperation = nil
            await refreshCatalog()
        }
    }
}
#endif

// MARK: - Prompt and deadline

/// What every model is told to do with a page, and how long it may take over one.
struct TranscriptionPromptSection: View {
    private let settings = OCREngineSettings.shared

    var body: some View {
        @Bindable var settings = settings

        Section("Prompt") {
            TextEditor(text: $settings.transcriptionPrompt)
                .font(.caption.monospaced())
                .frame(minHeight: 120)
            HStack {
                Button("Reset to Default") { settings.resetPrompt() }
                Spacer()
                LabeledContent("Timeout per page") {
                    TextField("", value: $settings.transformerTimeout, format: .number)
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                    Text("s")
                }
            }
        }
    }
}
#endif

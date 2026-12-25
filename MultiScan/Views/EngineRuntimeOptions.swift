//
//  EngineRuntimeOptions.swift
//  MultiScan
//
//  The runtime options of the OCR engines, as form sections — **declared once, here**, and shown in two places:
//  - Settings ▸ OCR Engine, in the Debug sections below the Fast / Quality picker (`SettingsView.swift`);
//  - the model sheet an import puts up when it asks which model to use (`EngineChoiceSheet.swift`), for the engine picked there.
//  Redesign a section here and both change.
//
//  **A Debug feature, all of it** (`#if DEBUG`), Apple Intelligence's options included: a Release build reads with the standard options whatever is stored (`OCREngineSettings.usesDebugRuntimeOptions`). Every control writes straight to `OCREngineSettings.shared`, so what is set in the sheet is what Settings shows afterwards, and the other way round.
//
//  Two pieces here are shared with the *other* Apple Intelligence features (the title sections in `IntelligenceDebugSections.swift`): `AppleIntelligenceModelRows` (which model this device has, and its context window) and `AppleIntelligenceRequestControls` (sampling, temperature, an answer limit, guardrails, thinking).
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

/// How the system model reads a page: how the request is run (`AppleIntelligenceOptions`) and the two switches for the code that is on trial (`AppleIntelligencePageOptions`: the picture planner, the hybrid). The model's name and context window are shown, not set: those are the system's.
struct AppleIntelligenceOptionsSection: View {
    private let settings = OCREngineSettings.shared

    var body: some View {
        @Bindable var settings = settings
        let isStandard = settings.appleIntelligenceDebugOptions == .standard && settings.appleIntelligencePageDebugOptions == .standard

        Section {
            AppleIntelligenceModelRows()

            // PICTURE PLANNER (consider removing — see PageImagePlanner.swift). Off is the API as documented: the scan as it is, one attachment, scaled by the framework.
            Toggle("Prepare page pictures", isOn: $settings.appleIntelligencePageDebugOptions.plansPictures)
            if settings.appleIntelligencePageDebugOptions.plansPictures {
                PagePictureTilesRow()
            }
            // The hybrid fallback (consider removing — see AppleIntelligenceTranscriber.swift). Off is how Quality reads: from the picture alone.
            Toggle("Also provide Apple Vision text", isOn: $settings.appleIntelligencePageDebugOptions.usesVisionText)

            AppleIntelligenceRequestControls(options: $settings.appleIntelligenceDebugOptions)

            Button("Reset to Defaults") {
                settings.appleIntelligenceDebugOptions = .standard
                settings.appleIntelligencePageDebugOptions = .standard
            }
            .disabled(isStandard)
        } header: {
            Text("Apple Intelligence options (Debug)")
        } footer: {
            Text("With “Prepare page pictures” off, the scan is given to the model as it is and the system scales it. On, MultiScan sends the page whole when its print is large enough, and otherwise in parts that follow the reading order.")
        }
    }
}

/// PICTURE PLANNER (consider removing): how the system model takes a picture in, as the planner measured it (`ModelImageGeometryStore`).
private struct PagePictureTilesRow: View {
    @State private var geometry: ModelImageGeometry?
    @State private var hasMeasured = false

    var body: some View {
        LabeledContent("Picture tiles") {
            Text(description)
                .foregroundStyle(.secondary)
        }
        .task {
            geometry = await AppleIntelligence.imageGeometry()
            hasMeasured = true
        }
    }

    private var description: String {
        guard let geometry else {
            return hasMeasured ? String(localized: "Couldn't be measured") : String(localized: "Measuring…")
        }
        return String(localized: "\(geometry.tileSize) px, up to \(geometry.maximumTiles) a picture, \(geometry.tokensPerTile) tokens each", comment: "Debug: how the system model takes a picture in")
    }
}

/// The system model's name and context window, as two rows of a Debug section. Read in `body`: the model is observable, so the rows follow Apple Intelligence being switched on or off while they are showing.
struct AppleIntelligenceModelRows: View {
    var body: some View {
        LabeledContent("Model") {
            Text(AppleIntelligence.modelName ?? String(localized: "Unavailable"))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        LabeledContent("Context window (system-defined)") {
            if let contextSize = AppleIntelligence.contextSize {
                Text("\(contextSize) tokens", comment: "The system model's context window")
                    .foregroundStyle(.secondary)
            } else {
                Text("Unavailable")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The controls for how a request to the system model is run (`AppleIntelligenceOptions`), as rows of a Debug section. Every Apple Intelligence feature has its own options and shows them with these.
struct AppleIntelligenceRequestControls: View {
    @Binding var options: AppleIntelligenceOptions

    var body: some View {
        Picker("Sampling", selection: $options.sampling) {
            ForEach(AppleIntelligenceOptions.Sampling.allCases, id: \.self) { sampling in
                Text(sampling.label).tag(sampling)
            }
        }
        if options.sampling == .topK {
            LabeledContent("Top K") {
                TextField("", value: $options.topK, format: .number)
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel("Top K")
                Text("tokens")
            }
        }
        if options.sampling == .probabilityThreshold {
            LabeledContent("Probability threshold") {
                TextField("", value: $options.probabilityThreshold, format: .number)
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel("Probability threshold")
            }
        }
        LabeledContent("Temperature") {
            TextField("", value: $options.temperature, format: .number, prompt: Text("Default"))
                .frame(width: 90)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel("Temperature")
        }
        LabeledContent("Output limit") {
            TextField("", value: $options.maximumResponseTokens, format: .number, prompt: Text("None"))
                .frame(width: 90)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel("Output limit")
            Text("tokens")
        }
        Picker("Guardrails", selection: $options.guardrails) {
            ForEach(AppleIntelligenceOptions.Guardrails.allCases, id: \.self) { guardrails in
                Text(guardrails.label).tag(guardrails)
            }
        }
        // Only a model that can think may be asked to; the request is refused otherwise.
        if AppleIntelligence.supportsReasoning {
            Picker("Thinking", selection: $options.reasoning) {
                ForEach(AppleIntelligenceOptions.Reasoning.allCases, id: \.self) { reasoning in
                    Text(reasoning.label).tag(reasoning)
                }
            }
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
                    .accessibilityLabel("Context length")
                    Text("tokens")
                }
                HStack {
                    if selectedModel?.isLoaded == true {
                        Button("Reload with This Context Length") { loadSelectedModel(reloads: true) }
                        Button("Unload") { unloadSelectedModel() }
                    } else {
                        Button("Load Model Now") { loadSelectedModel(reloads: false) }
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
                .accessibilityLabel("Output limit")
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

    /// Asks the server what it has now (after a load or unload). Returns whether it answered.
    private func refreshCatalog() async -> Bool {
        let base = settings.serverBaseURL
        guard let fetched = try? await ModelServerAPI.catalog(baseURL: base, apiKey: settings.serverAPIKey, timeout: 3),
              base == settings.serverBaseURL else { return false }
        catalog = fetched
        return true
    }

    /// A load or unload on the server at `base` is over, one way or the other. VoiceOver says how it ended, which the section shows away from the button; not before the server has been asked, because `modelStatus` goes by the catalog, and not about another server chosen meanwhile.
    private func finishOperation(on base: URL) async {
        modelOperation = nil
        let isCatalogCurrent = await refreshCatalog()
        guard base == settings.serverBaseURL, let outcome = operationError ?? (isCatalogCurrent ? modelStatus : nil) else { return }
        AccessibilityNotification.Announcement(outcome).post()
    }

    /// Loads the model with the context length set here. `reloads`: it is in memory already, and those copies are unloaded first, so there are never two.
    ///
    /// The server is asked again before anything happens: `catalog` is as old as the pane, and an import or the server's own window may have loaded the model since. Loading it then would put a second copy in memory.
    private func loadSelectedModel(reloads: Bool) {
        guard let listed = selectedModel else { return }
        let base = settings.serverBaseURL
        let apiKey = settings.serverAPIKey
        let contextLength = settings.serverContextLength
        modelOperation = String(localized: "Loading…")
        operationError = nil
        Task {
            do {
                let current = try await ModelServerAPI.catalog(baseURL: base, apiKey: apiKey)
                let model = current.model(for: listed.id) ?? listed
                // Loaded in the meantime: that is what was asked for, and it may be reading pages right now.
                if reloads || !model.isLoaded {
                    for instance in model.loadedInstances {
                        try await ModelServerAPI.unload(instanceID: instance.id, baseURL: base, apiKey: apiKey)
                    }
                    let requested = contextLength > 0 ? min(contextLength, model.maxContextLength ?? contextLength) : nil
                    _ = try await ModelServerAPI.load(model: model.id, contextLength: requested, baseURL: base, apiKey: apiKey)
                }
            } catch {
                operationError = error.localizedDescription
            }
            await finishOperation(on: base)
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
            await finishOperation(on: base)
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
                .accessibilityLabel("Prompt")
            HStack {
                Button("Reset to Default") { settings.resetPrompt() }
                Spacer()
                LabeledContent("Timeout per page") {
                    TextField("", value: $settings.transformerTimeout, format: .number)
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("Timeout per page")
                    Text("s")
                }
            }
        }
    }
}
#Preview("Apple Intelligence options") {
    Form {
        AppleIntelligenceOptionsSection()
        TranscriptionPromptSection()
    }
    .formStyle(.grouped)
    #if os(macOS)
    .frame(width: 520, height: 900)
    #endif
}
#endif

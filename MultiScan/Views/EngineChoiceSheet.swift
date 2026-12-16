//
//  EngineChoiceSheet.swift
//  MultiScan
//
//  "Which model should read these pages?" — the one form the question takes, whatever there is to choose from: Apple Vision and Apple Intelligence (all a Release build has), and in a Debug build a Core AI model on the device and the models of a model server. `engineChoicePrompt()` in `ImportStatusView.swift` presents it.
//
//  At the top, a checkbox: **Remember until MultiScan quits**. Checked, the model chosen stands for every later question — imports, added pages, shared items, Recognize Text Again — until the app is quit (`OCREngineSettings.rememberedEngineChoice`); nothing is asked meanwhile, except of someone who holds Option while starting an import (`ModelQuestionKey`), which is also how the sheet comes up with the box already checked and the remembered model selected. Answering with the box unchecked forgets what was remembered. (The box is here, with the choice it is about, and not in Settings. A system alert can't hold one — which is why the two standard engines are no longer asked about in an alert.)
//
//  Under that, **every** model on offer and — a Debug feature — the runtime options of the engine that is picked: the same sections Settings shows (`EngineRuntimeOptions.swift`, the one place they are declared), writing to the same settings.
//
//  Closing the sheet — its close button, a swipe, Escape — is not an answer: an import goes on with what it would have used unasked (`ProjectImportPipeline.askForEngine`), and Recognize Text Again (`EngineRequest.allowsCancel`) doesn't happen. Only **Use Model** chooses.
//
//  It is also how an import asks again when the model it was going to use isn't responding at all (`ProjectImportPipeline.respondingEngine`): the list is the other models, and last the one that didn't answer, "(try again)".
//

import SwiftUI

struct EngineChoiceSheet: View {
    let request: ProjectImportPipeline.EngineRequest
    /// Whether the picked engine's runtime options are listed under the models — the Debug feature. Without them (every Release build) the sheet is only as large as its list.
    let showsRuntimeOptions: Bool

    @State private var selection: OCREngineOption.ID
    /// "Remember until MultiScan quits". Opens checked when an answer is being remembered — the sheet is then up because the user asked for it (Option), and unchecking is how to stop remembering.
    @State private var remembers: Bool
    /// What the server has: as the request found it, then as the options section leaves it after loading or unloading a model.
    @State private var catalog: ModelServerCatalog?

    private let settings = OCREngineSettings.shared
    private let pipeline = ProjectImportPipeline.shared

    init(request: ProjectImportPipeline.EngineRequest, showsRuntimeOptions: Bool = OCREngineSettings.usesDebugRuntimeOptions) {
        self.request = request
        self.showsRuntimeOptions = showsRuntimeOptions
        let settings = OCREngineSettings.shared
        // Opens on the remembered model when there is one, otherwise on what Settings would use.
        let remembered = settings.rememberedEngineChoice.flatMap { remembered in
            request.options.first { $0.configuration.isSameModel(as: remembered) }
        }
        let preferred = remembered ?? request.preferredOption(kind: settings.effectiveKind, serverModelID: settings.serverModelID)
        _selection = State(initialValue: (preferred ?? request.options[0]).id)
        _remembers = State(initialValue: settings.rememberedEngineChoice != nil)
        _catalog = State(initialValue: request.catalog)
    }

    /// The options, and last the model that didn't answer when the question is about one.
    private var listedOptions: [OCREngineOption] {
        request.options + (request.unresponsive.map { [$0] } ?? [])
    }

    private var selectedOption: OCREngineOption {
        listedOptions.first { $0.id == selection } ?? request.options[0]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Remember until MultiScan quits", isOn: $remembers)
                        #if os(macOS)
                        .toggleStyle(.checkbox)
                        #endif
                } footer: {
                    #if os(macOS)
                    // The one place that says how to be asked again without quitting.
                    Text("MultiScan then uses this model without asking. To be asked again, hold Option while you start an import.")
                    #endif
                }

                Section {
                    Picker("Model", selection: $selection) {
                        ForEach(listedOptions) { option in
                            Text(title(of: option)).tag(option.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    if let unresponsive = request.unresponsive {
                        Text(request.unresponsiveMessage(for: unresponsive))
                            .textCase(nil)
                    } else {
                        Text("Model")
                    }
                } footer: {
                    // A share-sheet import says which projects the model is for.
                    if let subject = request.subject {
                        Text(subject)
                    }
                }

                #if DEBUG
                // The picked engine's runtime options — a Debug feature, declared once in EngineRuntimeOptions.swift.
                if showsRuntimeOptions {
                    EngineRuntimeOptions(
                        engines: [selectedOption.configuration.kind],
                        serverModelID: selectedOption.configuration.serverModelID,
                        catalog: $catalog
                    )
                }
                #endif
            }
            .formStyle(.grouped)
            .navigationTitle("Choose a Model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Not an answer: an import goes on as if nothing had been asked; Recognize Text Again is called off.
                    Button(role: .close) { pipeline.dismissEngineRequest() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Model") {
                        // The model that didn't answer, tried again: that very model, at the address it was asked at. Any other: as the settings stand now — the options above may have been changed since the list was made.
                        let configuration = selectedOption.id == request.unresponsive?.id
                            ? selectedOption.configuration
                            : settings.configuration(choosing: selectedOption)
                        pipeline.answerEngineRequest(with: configuration, remembering: remembers)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: isCompact ? 0 : 440, idealHeight: isCompact ? compactHeight : 580, maxHeight: isCompact ? compactHeight : nil)
        #else
        // A short list needs half the screen; the full sheet is for a server's models and their options.
        .presentationDetents(isCompact ? [.medium, .large] : [.large])
        #endif
    }

    /// Nothing under the list (no runtime options) and a list short enough to see whole: the sheet is sized to it.
    private var isCompact: Bool {
        !showsRuntimeOptions && listedOptions.count <= 6
    }

    #if os(macOS)
    /// The compact sheet's height: the checkbox and its note, the list, and the bar of buttons.
    private var compactHeight: CGFloat {
        270 + CGFloat(listedOptions.count) * 37
    }
    #endif

    /// The option's name; a server's model that is in memory says so (it starts at once, the others have to load first).
    private func title(of option: OCREngineOption) -> String {
        if option.id == request.unresponsive?.id {
            return String(localized: "\(option.title) (try again)", comment: "Model picker: the model that isn't responding, offered once more")
        }
        guard option.configuration.kind == .modelServer,
              catalog?.model(for: option.configuration.serverModelID)?.isLoaded == true else { return option.title }
        return String(localized: "\(option.title) (loaded)", comment: "Model picker: a model the server has in memory")
    }
}

extension ProjectImportPipeline.EngineRequest {
    /// What the question says when it is asked because `unresponsive` didn't answer (the sheet's heading).
    func unresponsiveMessage(for unresponsive: OCREngineOption) -> String {
        String(localized: "\(unresponsive.title) isn't responding. Choose a model for this import:", comment: "Asked when the model chosen for an import doesn't answer at all (its server isn't running)")
    }

    /// The option the sheet opens on: the engine Settings would use — for the model server, the model chosen there, or the first of the server's when it no longer has that one. `nil` when that engine isn't among the options.
    func preferredOption(kind: OCREngineKind, serverModelID: String) -> OCREngineOption? {
        let ofKind = options.filter { $0.configuration.kind == kind }
        guard kind == .modelServer else { return ofKind.first }
        return ofKind.first { $0.configuration.serverModelID == serverModelID } ?? ofKind.first
    }
}

#Preview("Model sheet") {
    var base = OCREngineConfiguration.default
    var options = [OCREngineOption(title: "Apple Vision", configuration: base)]
    base.kind = .appleIntelligence
    options.append(OCREngineOption(title: "Apple Intelligence", configuration: base))
    base.kind = .modelServer
    var models: [ServerModel] = []
    for (index, name) in ["google/gemma-4-26b", "qwen/qwen3-vl-8b", "mistralai/pixtral-12b", "llava-v1.6-34b", "minicpm-v-4.5"].enumerated() {
        base.serverModelID = name
        options.append(OCREngineOption(title: name, configuration: base))
        models.append(ServerModel(id: name, supportsVision: true, maxContextLength: 32_768, loadedInstances: index == 0 ? [.init(id: name, contextLength: 16_384)] : []))
    }
    return EngineChoiceSheet(request: .init(options: options, catalog: ModelServerCatalog(models: models, managesModels: true)))
}

#Preview("Model sheet — not responding") {
    var base = OCREngineConfiguration.default
    let vision = OCREngineOption(title: "Apple Vision", configuration: base)
    base.kind = .coreAI
    let onDevice = OCREngineOption(title: "qwen3-vl-4b.aimodel", configuration: base)
    base.kind = .modelServer
    base.serverModelID = "google/gemma-4-26b"
    return EngineChoiceSheet(request: ProjectImportPipeline.replacementRequest(for: base, among: [vision, onDevice], catalog: nil))
}

#Preview("Model sheet — two engines, no options (as in a Release build)") {
    var base = OCREngineConfiguration.default
    let vision = OCREngineOption(title: "Apple Vision", configuration: base)
    base.kind = .appleIntelligence
    let intelligence = OCREngineOption(title: "Apple Intelligence", configuration: base)
    return EngineChoiceSheet(request: .init(options: [vision, intelligence]), showsRuntimeOptions: false)
}

//
//  EngineChoiceSheet.swift
//  MultiScan
//
//  "Which model should read these pages?" as a sheet — what an import puts up, with **Always ask which model to use** on, when there is more to choose from than Apple Vision and Apple Intelligence: a Core AI model on the device, or the models of a model server (those engines are Debug-only for now, so in practice this is a Debug sheet; with just the two standard engines the question is a system alert — `engineChoicePrompt()` in `ImportStatusView.swift` decides).
//
//  It lists **every** model on offer — the alert it replaces had room for three of a server's — and, under the list, the runtime options of the engine that is picked: the same sections Settings shows (`EngineRuntimeOptions.swift`, the one place they are declared), writing to the same settings. That part is a Debug feature.
//
//  Closing the sheet — its close button, a swipe, Escape — is not an answer, and the pages keep Apple Vision's text. Only **Use Model** chooses.
//

import SwiftUI

struct EngineChoiceSheet: View {
    let request: ProjectImportPipeline.EngineRequest

    @State private var selection: OCREngineOption.ID
    /// What the server has: as the request found it, then as the options section leaves it after loading or unloading a model.
    @State private var catalog: ModelServerCatalog?

    private let settings = OCREngineSettings.shared
    private let pipeline = ProjectImportPipeline.shared

    init(request: ProjectImportPipeline.EngineRequest) {
        self.request = request
        let settings = OCREngineSettings.shared
        let preferred = request.preferredOption(kind: settings.effectiveKind, serverModelID: settings.serverModelID)
        _selection = State(initialValue: (preferred ?? request.options[0]).id)
        _catalog = State(initialValue: request.catalog)
    }

    private var selectedOption: OCREngineOption {
        request.options.first { $0.id == selection } ?? request.options[0]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Model", selection: $selection) {
                        ForEach(request.options) { option in
                            Text(title(of: option)).tag(option.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Model")
                } footer: {
                    // A share-sheet import says which projects the model is for.
                    if let subject = request.subject {
                        Text(subject)
                    }
                }

                #if DEBUG
                // The picked engine's runtime options — a Debug feature, declared once in EngineRuntimeOptions.swift.
                EngineRuntimeOptions(
                    engines: [selectedOption.configuration.kind],
                    serverModelID: selectedOption.configuration.serverModelID,
                    catalog: $catalog
                )
                #endif
            }
            .formStyle(.grouped)
            .navigationTitle("Choose a Model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Not an answer: the pages keep Apple Vision's text.
                    Button(role: .close) { pipeline.answerEngineRequest(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use Model") {
                        // As the settings stand now: the options above may have been changed since the list was made.
                        pipeline.answerEngineRequest(with: settings.configuration(choosing: selectedOption))
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 440, idealHeight: 580)
        #endif
    }

    /// The option's name; a server's model that is in memory says so (it starts at once, the others have to load first).
    private func title(of option: OCREngineOption) -> String {
        guard option.configuration.kind == .modelServer,
              catalog?.model(for: option.configuration.serverModelID)?.isLoaded == true else { return option.title }
        return String(localized: "\(option.title) (loaded)", comment: "Model picker: a model the server has in memory")
    }
}

extension ProjectImportPipeline.EngineRequest {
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

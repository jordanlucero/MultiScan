//
//  RecognitionModelEntity.swift
//  MultiScan
//
//  A model that can read pages, as the "Start New Project" action offers it in Shortcuts: its Model parameter opens on the engines this device has *right now* — Apple Vision, Apple Intelligence when it is available, and in Debug builds the Core AI model and every model the configured model server reports that can read a page. It is the list the app's own "which model?" question offers (`OCREngineSettings.engineChoices()`), asked for when the menu is opened.
//
//  **`id` is a storage format** — a saved shortcut keeps it: `vision`, `appleIntelligence`, `coreAI`, `modelServer:<model id>` (`OCREngineKind.rawValue`, plus the model for a server). Don't change how it is spelled.
//
//  An identifier resolves to an entity whether or not the model can be used at the moment (`entities(for:)` only parses it): a shortcut whose server is switched off still shows which model it was set to, instead of an empty parameter that would quietly mean "whatever Settings says". Whether it can be *used* is decided when the action runs (`option(among:)`), and a model that isn't on offer then fails the action with a message naming it, rather than reading the project with something else.
//
//  Isolation: no property wrappers here, so both types are simply `nonisolated` (like `MultiScanShortcuts`); the one method that reads the settings is `@MainActor`.
//

import AppIntents
import Foundation

nonisolated struct RecognitionModelEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Model", comment: "App Intents type name for a model that reads pages")
    )

    static let defaultQuery = RecognitionModelQuery()

    let kind: OCREngineKind
    /// The model's identifier on the model server; empty for every other engine.
    let serverModelID: String
    /// What the menu calls it: the engine's name, or the model's.
    let name: String

    var id: String {
        kind == .modelServer ? "\(kind.rawValue):\(serverModelID)" : kind.rawValue
    }

    /// The entity a stored identifier stands for, or `nil` when it isn't one of ours.
    init?(id: String) {
        let parts = id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let kind = OCREngineKind(storedValue: String(first)) else { return nil }
        let model = parts.count > 1 ? String(parts[1]) : ""
        // A server's model is nothing without its name; the other engines have none.
        guard (kind == .modelServer) == !model.isEmpty else { return nil }
        self.kind = kind
        self.serverModelID = model
        self.name = model.isEmpty ? String(localized: kind.label) : model
    }

    /// The entity for an engine the app offers.
    init(option: OCREngineOption) {
        kind = option.configuration.kind
        serverModelID = kind == .modelServer ? option.configuration.serverModelID : ""
        name = option.title
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: subtitle)
    }

    /// What kind of model it is, under its name — the words Settings uses for the two standard engines.
    private var subtitle: LocalizedStringResource? {
        switch kind {
        case .vision: LocalizedStringResource("Fast", comment: "OCR engine choice: Apple Vision")
        case .appleIntelligence: LocalizedStringResource("Quality", comment: "OCR engine choice: Apple Intelligence")
        // Not under a name that already says it (a Core AI model resolved from its identifier alone).
        case .coreAI, .modelServer: name == String(localized: kind.label) ? nil : kind.label
        }
    }

    /// The engine on offer that this entity stands for, or `nil` when it isn't among them — Apple Intelligence switched off, a server that isn't running or no longer has the model, an engine this build or device doesn't have.
    func option(among options: [OCREngineOption]) -> OCREngineOption? {
        options.first { option in
            option.configuration.kind == kind
                && (kind != .modelServer || option.configuration.serverModelID == serverModelID)
        }
    }
}

nonisolated struct RecognitionModelQuery: EntityQuery {
    init() {}

    /// From the identifier alone — see the file comment.
    func entities(for identifiers: [String]) async throws -> [RecognitionModelEntity] {
        identifiers.compactMap(RecognitionModelEntity.init(id:))
    }

    /// What the parameter's menu lists: the engines an import could use right now.
    @MainActor
    func suggestedEntities() async throws -> [RecognitionModelEntity] {
        await OCREngineSettings.shared.engineOptions().map(RecognitionModelEntity.init(option:))
    }
}

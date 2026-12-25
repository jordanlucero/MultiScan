//
//  IntelligenceDebugSections.swift
//  MultiScan
//
//  The Debug sections of the Apple Intelligence features that aren't OCR: **the automatic title of a new import**, **the name suggestions while renaming** a project, and **the name suggestions for a chapter** being titled in the page list. A feature's Debug settings sit beside the feature: the first two are sections of Settings ▸ Import and Storage, directly under the "Automatically title projects" toggle that governs both; the third is in Settings ▸ Editor, under "Suggest chapter titles". (Reading a page has its own, in Settings ▸ OCR Engine: `EngineRuntimeOptions.swift`.)
//
//  A section edits one `ProjectTitleSuggester.Request`: what the session is told, what closes the prompt after the evidence, and how the request is run. It is stored the moment it changes (`Request.store`) and is what the next request of that kind is asked with (`Request.current`) — no relaunch, and nothing to apply. **A Debug feature, all of it** (`#if DEBUG`): a Release build asks with the standard request whatever is stored.
//
//  The evidence itself — which lines of which pages the model is shown — is not editable here; it is `ProjectTitleSuggester.prompt(for:instruction:)` (for a chapter, `ChapterTitleSuggester.prompt(for:instruction:)`). To try a request against a dossier without importing anything, use the playgrounds in `AppleIntelligencePlaygrounds.swift`.
//

#if DEBUG
import SwiftUI

/// The Debug section for one of the title requests.
struct TitleRequestDebugSection: View {
    let feature: ProjectTitleSuggester.Feature
    private let defaults: UserDefaults

    /// The request as it is being edited. The section owns it; `ProjectTitleSuggester` reads what is stored.
    @State private var request: ProjectTitleSuggester.Request

    init(feature: ProjectTitleSuggester.Feature, defaults: UserDefaults = .standard) {
        self.feature = feature
        self.defaults = defaults
        _request = State(initialValue: ProjectTitleSuggester.Request.stored(for: feature, defaults: defaults))
    }

    var body: some View {
        let standard = ProjectTitleSuggester.Request.standard(for: feature)

        Section {
            AppleIntelligenceModelRows()

            VStack(alignment: .leading, spacing: 4) {
                Text("Instructions")
                TextEditor(text: $request.instructions)
                    .font(.caption.monospaced())
                    .frame(minHeight: feature == .automaticTitle ? 64 : 120)
                    .accessibilityLabel("Instructions")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Request (after the evidence)")
                TextEditor(text: $request.closingInstruction)
                    .font(.caption.monospaced())
                    .frame(minHeight: 64)
                    .accessibilityLabel("Request (after the evidence)")
            }

            AppleIntelligenceRequestControls(options: $request.options)
            Toggle("Include the answer's schema in the prompt", isOn: $request.includesSchemaInPrompt)

            if feature == .automaticTitle {
                LabeledContent("Minimum confidence") {
                    TextField("", value: $request.minimumConfidence, format: .number)
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("Minimum confidence")
                    Text("of 100")
                }
            }

            Button("Reset to Defaults") { request = standard }
                .disabled(request == standard)
        } header: {
            switch feature {
            case .automaticTitle: Text("Automatic title (Debug)")
            case .renameSuggestions: Text("Name suggestions while renaming (Debug)")
            case .chapterSuggestions: Text("Name suggestions for a chapter (Debug)")
            }
        } footer: {
            Text("The answer is a structured type, and the system applies its default guardrails to those whichever is chosen here.")
        }
        .onChange(of: request) { _, edited in
            ProjectTitleSuggester.Request.store(edited, for: feature, defaults: defaults)
        }
    }
}

#Preview("Title debug sections") {
    Form {
        TitleRequestDebugSection(feature: .automaticTitle, defaults: UserDefaults(suiteName: "preview-title-debug") ?? .standard)
        TitleRequestDebugSection(feature: .renameSuggestions, defaults: UserDefaults(suiteName: "preview-title-debug") ?? .standard)
        TitleRequestDebugSection(feature: .chapterSuggestions, defaults: UserDefaults(suiteName: "preview-title-debug") ?? .standard)
    }
    .formStyle(.grouped)
    #if os(macOS)
    .frame(width: 520, height: 900)
    #endif
}
#endif

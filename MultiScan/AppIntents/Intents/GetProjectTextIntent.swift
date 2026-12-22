//
//  GetProjectTextIntent.swift
//  MultiScan
//
//  Returns a project's recognized text as plain text for Shortcuts and Siri workflows. RTF output comes from `ProjectEntity`'s Transferable conformance.
//

import AppIntents

struct GetProjectTextIntent: AppIntent {
    nonisolated static let title: LocalizedStringResource = "Get Project Text"
    nonisolated static let description = IntentDescription(
        "Returns the recognized text of a project, optionally separated by page.",
        categoryName: "Projects"
    )

    // No `allowedExecutionTargets`, unlike the other intents, on purpose: those need the app's own process (its windows, the main context, the import pipeline), while this one only reads through `ProjectStore`.

    /// The whole recognized text of a scanned document is not for a locked device (the default policy allows an intent to run there).
    nonisolated static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }

    nonisolated init() {}

    @Parameter(title: "Project", requestValueDialog: "Which project?")
    var project: ProjectEntity

    @Parameter(title: "Separate Pages", description: "Insert a “Page X of Y” line between pages.", default: true)
    var separatePages: Bool

    nonisolated static var parameterSummary: some ParameterSummary {
        Summary("Get text of \(\.$project)") {
            \.$separatePages
        }
    }

    @Dependency var store: ProjectStore

    func perform() async throws -> some ReturnsValue<String> {
        let export = try await store.projectText(uuid: project.id, options: .simple(separatePages: separatePages))
        return .result(value: export.plainText)
    }
}

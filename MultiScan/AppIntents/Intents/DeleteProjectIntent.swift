//
//  DeleteProjectIntent.swift
//  MultiScan
//
//  Deletes projects after an explicit confirmation. The Spotlight index catches up through the save notification (see `SpotlightIndexer`).
//

import AppIntents

struct DeleteProjectIntent: DeleteIntent {
    nonisolated static let title: LocalizedStringResource = "Delete Project"
    nonisolated static let description = IntentDescription(
        "Permanently deletes projects and all of their pages.",
        categoryName: "Projects"
    )
    nonisolated static var allowedExecutionTargets: IntentExecutionTargets { .main }

    /// Deleting projects takes an unlocked device: without this the intent runs — confirmation dialog and all — from the Lock Screen, for whoever is holding the phone.
    nonisolated static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }

    nonisolated init() {}

    @Parameter(title: "Projects", requestValueDialog: "Which projects should be deleted?")
    var entities: [ProjectEntity]

    nonisolated static var parameterSummary: some ParameterSummary {
        Summary("Delete \(\.$entities)")
    }

    // Witnesses of App Intents' nonisolated requirements are inferred nonisolated; this one writes the main context, so it must say @MainActor.
    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard AppModelContainer.isStoreUsable else { throw CreateProjectIntent.CreateProjectError.libraryUnavailable }
        guard !entities.isEmpty else {
            return .result(dialog: IntentDialog("No projects were selected."))
        }
        let names = entities.map(\.displayTitle).joined(separator: ", ")
        try await requestConfirmation(
            actionName: .do,
            dialog: IntentDialog("Delete \(entities.count) projects (\(names))? This cannot be undone.")
        )
        let deleted = try await ProjectMaintenance.deleteProjects(
            uuids: entities.map(\.id),
            context: AppModelContainer.shared.mainContext
        )
        MultiScanShortcuts.updateAppShortcutParameters()
        return .result(dialog: IntentDialog("Deleted \(deleted) projects."))
    }
}

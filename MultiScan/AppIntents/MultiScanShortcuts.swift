//
//  MultiScanShortcuts.swift
//  MultiScan
//
//  The phrases Siri and Spotlight offer without any setup (localized in `AppShortcuts.xcstrings`).
//
//  Phrases that name a project are filled from the projects there are, and the system only looks again when it is told: whatever creates, renames or deletes a project calls `updateAppShortcutParameters()`.
//

import AppIntents

nonisolated struct MultiScanShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SearchProjectsIntent(),
            // Note that near-duplicate wordings degrade Siri's match accuracy rather than widening coverage.
            phrases: [
                "Search \(.applicationName)",
                "Search my \(.applicationName) projects"
            ],
            shortTitle: "Search Projects",
            systemImageName: "magnifyingglass"
        )

        AppShortcut(
            intent: OpenProjectIntent(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)",
                "Open a project in \(.applicationName)"
            ],
            shortTitle: "Open Project",
            systemImageName: "folder"
        )

        AppShortcut(
            intent: CreateProjectIntent(),
            phrases: [
                "Start a new project in \(.applicationName)",
                "Start a new \(.applicationName) project"
            ],
            shortTitle: "Start New Project",
            systemImageName: "document.viewfinder"
        )
    }

    static let shortcutTileColor: ShortcutTileColor = .teal
}

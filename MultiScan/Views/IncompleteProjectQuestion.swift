//
//  IncompleteProjectQuestion.swift
//  MultiScan
//
//  "Some pages haven't arrived yet": the question asked before the pages of a project that is still coming down from iCloud, or was when sync was turned off, are moved, deleted, separated, rejoined or added to. `NavigationState.mayChangePages` says why it is asked, and when.
//

import SwiftUI

extension View {
    /// Shows the question when there is one.
    /// - Parameter isActive: `false` while a sheet of this view's is in front that shows the question itself.
    func incompleteProjectQuestion(for navigationState: NavigationState, isActive: Bool = true) -> some View {
        modifier(IncompleteProjectQuestionAlert(navigationState: navigationState, isActive: isActive))
    }
}

private struct IncompleteProjectQuestionAlert: ViewModifier {
    let navigationState: NavigationState
    let isActive: Bool

    func body(content: Content) -> some View {
        let question = navigationState.incompleteProjectQuestion

        content.alert(
            "Some Pages Haven’t Arrived Yet",
            isPresented: Binding(
                get: { isActive && navigationState.incompleteProjectQuestion != nil },
                set: { if !$0, isActive { navigationState.dismissIncompleteProjectQuestion() } }
            )
        ) {
            Button("Change Anyway", role: .destructive) {
                if let question { navigationState.changePagesAnyway(question) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            IncompleteProjectMessage(isSyncing: navigationState.isSyncing)
        }
    }
}

/// What the question says. Project Options asks it, too, and has no `NavigationState`.
struct IncompleteProjectMessage: View {
    let isSyncing: Bool

    var body: some View {
        if isSyncing {
            Text("Pages of this project are still missing from this device. If you change its pages before iCloud has delivered them all, the order of the pages will be mixed up on all your devices.", comment: "Alert before pages are moved, deleted, separated, joined or added in a project that is still downloading from iCloud")
        } else {
            // Nothing is on its way.
            Text(ProjectCombiner.Obstacle.incomplete.message)
        }
    }
}

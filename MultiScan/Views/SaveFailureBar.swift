//
//  SaveFailureBar.swift
//  MultiScan
//
//  "Changes aren't being saved": on screen for as long as `StoreSaveStatus` says so. Everything goes on working when a save fails, with the changes in memory, so that nothing else would show that they will be gone after the app quits.
//
//  A bar and not an alert. The next save is a keystroke away, and an alert would come up again and again; on iPhone, where the text sheet holds the review view's one presentation slot, it wouldn't come up at all. The review view has it in its status bar, and `ContentView` puts it over Home.
//

import SwiftUI
import SwiftData

struct SaveFailureBar: View {
    @Environment(\.modelContext) private var modelContext
    private let status = StoreSaveStatus.shared

    var body: some View {
        // Always there, so that the change is seen from it, whether the bar is showing or not.
        ZStack {
            if let failure = status.failure {
                ReviewStatusBar(status: ReviewStatus(
                    title: Self.title,
                    detail: failure,
                    action: ReviewStatus.Action(title: String(localized: "Try Again"))
                )) {
                    modelContext.saveOrReport()
                }
                .transition(.opacity)
            }
        }
        .animation(.default, value: status.failure)
        .onChange(of: status.failure == nil, initial: true) { _, isSaved in
            if !isSaved { AccessibilityNotification.Announcement(Self.title).post() }
        }
    }

    private static var title: String {
        String(localized: "Your changes aren’t being saved", comment: "Status bar shown while the app can't write to its library, for example because the disk is full; the system's reason is on the line below")
    }
}

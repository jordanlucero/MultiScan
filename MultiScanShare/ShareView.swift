//
//  ShareView.swift
//  MultiScanShare
//
//  The share sheet UI, shared by iOS, iPadOS, and macOS. Normally only seen for a moment: it shows progress while the files are copied, then the app takes over.
//

import SwiftUI

struct ShareView: View {
    let model: ShareModel

    var body: some View {
        VStack(spacing: 16) {
            switch model.phase {
            case .sending(let completed):
                progress(completed: completed)
                // A file that has to come from iCloud first can keep the sheet up for a long time.
                Button("Cancel", role: .cancel) { model.cancel() }
                    .keyboardShortcut(.cancelAction)
            case .opening:
                progress(completed: model.itemCount)
            case .finished:
                Label("Sent to MultiScan", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                Text("Open MultiScan to start scanning.")
                    .foregroundStyle(.secondary)
                // The items were staged: this completes the request. (`cancel()` here told the host app the share had been cancelled.)
                Button("Done", systemImage: "checkmark") { model.finish() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            case .failed(let reason):
                Label(
                    model.itemCount == 0
                        ? "There are no images or PDFs to scan."
                        : "These items couldn’t be added to MultiScan.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                if let reason {
                    Text(reason)
                        .foregroundStyle(.secondary)
                }
                Button("Close", systemImage: "xmark") { model.cancel() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        #if os(macOS)
        .frame(width: 320)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
        .task { await model.send() }
        .onChange(of: model.phase) { _, phase in announce(phase) }
    }

    /// Tells VoiceOver how the sending ended. It happens some time after the sheet was read out, and replaces what was on it, the Cancel button VoiceOver may have been on included; the high priority keeps VoiceOver's move to something else from cutting it off. (A share with nothing to send says so from the start, and is read out with the sheet.)
    private func announce(_ phase: ShareModel.Phase) {
        let sentences: [String]
        switch phase {
        case .sending, .opening: return
        case .finished: sentences = [String(localized: "Sent to MultiScan") + ".", String(localized: "Open MultiScan to start scanning.")]
        case .failed(let reason): sentences = [String(localized: "These items couldn’t be added to MultiScan."), reason].compactMap { $0 }
        }
        var announcement = AttributedString(sentences.joined(separator: " "))
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
    }

    private func progress(completed: Int) -> some View {
        ProgressView(value: Double(completed), total: Double(max(model.itemCount, 1))) {
            Text("Sending to MultiScan…")
        }
    }
}

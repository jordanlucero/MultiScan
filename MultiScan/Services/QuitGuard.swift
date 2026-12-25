//
//  QuitGuard.swift
//  MultiScan
//
//  Mac: the last chance to say that changes can't be saved. The app saves as it quits, and when that fails everything since the last save that worked goes with it. `NSApplication.willTerminateNotification` is too late: the app can't be kept from quitting any more. So this is an app delegate, the only place that can.
//
//  There is no such moment on iOS, where `SaveFailureBar` has to do.
//

#if os(macOS)
import AppKit
import SwiftData

final class QuitGuard: NSObject, NSApplicationDelegate {
    /// Has every open editor write what it holds to its page, and save (`ReviewView`).
    static let saveEverything = Notification.Name("co.jservices.MultiScan.saveEverything")

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Nothing may be saved then, and the screen says why (`SchemaRecoveryView`).
        guard AppModelContainer.isStoreUsable, !AppModelContainer.isHostingTestsOrCanvas else { return .terminateNow }
        NotificationCenter.default.post(name: Self.saveEverything, object: nil)
        guard !AppModelContainer.shared.mainContext.saveOrReport() else {
            ImportJournal.forgetPagesBeingRead()
            return .terminateNow
        }

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "Your latest changes couldn’t be saved. Quit anyway?", comment: "Alert title when the app is quit while it can't write to its library")
        alert.informativeText = String(localized: "If you quit now, they are lost. \(StoreSaveStatus.shared.failure ?? "")", comment: "Alert message; “they” are the latest changes, and the placeholder is the system's reason why saving failed, a full sentence")
        alert.addButton(withTitle: String(localized: "Don’t Quit"))
        // A full disk must not keep anyone from quitting.
        alert.addButton(withTitle: String(localized: "Quit Anyway")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}
#endif

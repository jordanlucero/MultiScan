//
//  TextEditingFocus.swift
//  MultiScan
//
//  Whether the user is typing somewhere, for the menu commands whose shortcut means something else in a text (Mac).
//
//  A menu item's shortcut is looked at before the text view gets the key, so Delete Page… took ⌘⌫ away from the editor, where it deletes to the beginning of the line. Such a command gives up its shortcut while a text is being edited and stays in the menu.
//
//  Asked of AppKit and not published by the views as a focused value: every text field and the page editor end up as an editable text view that is the window's first responder, so this covers them all, and those still to come. On iPad a text gets its editing keys before the menu does.
//
//  Choosing pages or projects has to end the editing (`endEditing(in:)`). A click on a thumbnail by itself leaves the insertion point where it was, in the text beside the list, and ⌘⌫ then deleted a line of that text and not the pages that had just been selected. After a click the page list takes the keyboard as well (`PageListKeys`), but not when VoiceOver chose the page, nor from Select All Pages.
//
//  The page list having the keyboard is no editing: what has it then isn't a text view, and Delete Page… keeps its shortcut.
//

#if os(macOS)
import AppKit
import Observation

@Observable
final class TextEditingFocus {
    static let shared = TextEditingFocus()

    /// An editable text has the insertion point in the window that gets the keys.
    private(set) var isEditingText = false

    @ObservationIgnored private var firstResponder: NSKeyValueObservation?

    init() {
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification, object: nil)
        if let window = NSApp?.keyWindow { watch(window) }
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow { watch(window) }
    }

    /// Takes the keyboard away from the text that is being edited, if one is. Whatever else has it keeps it.
    static func endEditing(in window: NSWindow? = NSApp.keyWindow) {
        guard let window, isEditable(window.firstResponder) else { return }
        window.makeFirstResponder(nil)
    }

    private static func isEditable(_ responder: NSResponder?) -> Bool {
        (responder as? NSText)?.isEditable == true
    }

    func watch(_ window: NSWindow) {
        firstResponder = window.observe(\.firstResponder, options: .initial) { [weak self] window, _ in
            MainActor.assumeIsolated {
                let isEditing = Self.isEditable(window.firstResponder)
                if let self, self.isEditingText != isEditing { self.isEditingText = isEditing }
            }
        }
    }
}
#endif

//
//  TextEditingFocusTests.swift
//  MultiScanTests
//
//  When ⌘⌫ belongs to a text and when to the pages or projects that are selected (Mac). In windows that are never shown.
//

#if os(macOS)
import AppKit
import Testing
@testable import MultiScan

@Suite("Text editing focus")
struct TextEditingFocusTests {
    private func window(with view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        return window
    }

    @Test func endingTheEditingGivesTheShortcutBack() {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let window = window(with: text)
        let focus = TextEditingFocus()
        focus.watch(window)
        #expect(!focus.isEditingText)

        window.makeFirstResponder(text)
        #expect(focus.isEditingText)

        TextEditingFocus.endEditing(in: window)
        #expect(window.firstResponder !== text)
        #expect(!focus.isEditingText)
    }

    @Test func aTextFieldCountsAsTextToo() {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        let window = window(with: field)
        let focus = TextEditingFocus()
        focus.watch(window)

        window.makeFirstResponder(field)
        #expect(focus.isEditingText)
        TextEditingFocus.endEditing(in: window)
        #expect(!focus.isEditingText)
    }

    /// A project's card on Home has the keyboard after a click, and keeps it.
    @Test func whateverIsNotTextKeepsTheKeyboard() {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        text.isEditable = false
        let window = window(with: text)
        window.makeFirstResponder(text)

        TextEditingFocus.endEditing(in: window)
        #expect(window.firstResponder === text)
    }
}
#endif

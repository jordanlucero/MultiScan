//
//  PageTextEditor.swift
//  MultiScan
//
//  SwiftUI wrapper for the TextKit 2 page editor.
//
//  Follows the standard pattern for hosting framework text views in a SwiftUI app:
//  an NSViewRepresentable on macOS and a UIViewRepresentable on iOS, each wrapping
//  the shared PageTextView. The platform view instance is reused across page
//  switches — only the controller changes, which reloads the content storage.
//
//  ## Undo (macOS)
//  `NSTextView` asks its delegate for an undo manager (`undoManager(for:)`); without one it
//  uses the window's, which the review screen shares with page reordering. The coordinator
//  hands back the controller's own `UndoManager`, so typing undo is scoped to the editor and
//  ⌘Z goes to whichever responder has focus — the text view when editing, the window (page
//  reorder) otherwise. On iOS `UITextView` already owns its undo manager.
//
//  ## VoiceOver
//  The label, the hint and the actions are set on the text view, not with SwiftUI modifiers on this
//  view. Those ended up on the Mac's scroll view, around the text area that VoiceOver lands on.
//
//  ## Larger text (macOS)
//  macOS has no Dynamic Type, so the editor is enlarged as a whole: `PageTextZoom.scale` is the
//  magnification of the scroll view. The text view is as wide as the part of it that shows, so the
//  lines wrap to the panel at every scale, tables and illustrations included. The text itself isn't
//  touched. ⚠️ A larger display font would be the other way, and a dangerous one: the size on screen
//  is what the stored sizes are worked out from (`RichTextArchiver.normalizedForStorage`), and one
//  place that takes the wrong one stores a page at the wrong size for good.
//

import SwiftUI

#if os(macOS)
import AppKit

/// How much larger than usual the page's text is shown in the editor (Format ▸ Make Text Larger). The same in every window, and kept for the next time. It is about the screen only; see the file comment.
@Observable
final class PageTextZoom {
    static let shared = PageTextZoom()

    /// Up to where a panel of the usual width still has a few words in a line.
    static let scales: [CGFloat] = [1, 1.15, 1.3, 1.5, 1.75, 2, 2.5]
    private static let defaultsKey = "pageTextScale"

    private let defaults: UserDefaults

    private(set) var scale: CGFloat {
        didSet { defaults.set(Double(scale), forKey: Self.defaultsKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Zero when nothing is stored, which is nearest to the usual size.
        let stored = CGFloat(defaults.double(forKey: Self.defaultsKey))
        scale = Self.scales.min { abs($0 - stored) < abs($1 - stored) } ?? 1
    }

    var canEnlarge: Bool { Self.scales.contains { $0 > scale } }
    var canReduce: Bool { Self.scales.contains { $0 < scale } }

    func enlarge() {
        if let larger = Self.scales.first(where: { $0 > scale }) { scale = larger }
    }

    func reduce() {
        if let smaller = Self.scales.last(where: { $0 < scale }) { scale = smaller }
    }
}

struct PageTextEditor: NSViewRepresentable {
    let controller: PageTextController
    var actions: PageTextEditorActions?
    /// `PageTextZoom.scale`, read by the view around this one so that a change comes through here.
    var textScale: CGFloat = 1

    func makeNSView(context: Context) -> NSScrollView {
        let (scrollView, textView) = PageTextView.makeScrollable(editable: true)
        scrollView.magnification = textScale
        textView.editorActions = actions
        textView.setAccessibilityLabel(String(localized: "Page text editor"))
        textView.setAccessibilityHelp(String(localized: "Use Actions menu to exit editor"))
        textView.delegate = context.coordinator
        context.coordinator.controller = controller
        controller.attach(textView)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? PageTextView else { return }
        textView.editorActions = actions
        if abs(nsView.magnification - textScale) > 0.001 {
            nsView.magnification = textScale
            (nsView as? PageTextScrollView)?.fitTextToPanel()
            // Every line wraps somewhere else now.
            textView.scrollRangeToVisible(textView.selectedRange())
        }
        if context.coordinator.controller !== controller {
            context.coordinator.controller = controller
            controller.attach(textView)
        }
    }

    /// The panel showing the editor is going away (hidden inspector, a layout change) while the page stays: the controller keeps the text for the next view.
    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        guard let textView = nsView.documentView as? PageTextView else { return }
        textView.editorActions = nil
        coordinator.controller?.editorViewWillGoAway(textView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var controller: PageTextController?

        func textDidChange(_ notification: Notification) {
            controller?.textDidChange()
        }

        /// The insertion point or the selection moved: what follows the place being edited (the Line Guide) is told.
        func textViewDidChangeSelection(_ notification: Notification) {
            controller?.selectionDidChange()
        }

        /// Per-editor undo manager — see the file comment.
        func undoManager(for view: NSTextView) -> UndoManager? {
            controller?.editorUndoManager
        }

        /// Keep attachment placeholders atomic: a selection that ends up half inside an attachment character is never meaningful, and TextKit treats the single U+FFFC as one glyph anyway. Nothing to adjust here today; the hook is kept so a future attachment-aware selection policy has a home.
    }
}

#else
import UIKit

struct PageTextEditor: UIViewRepresentable {
    let controller: PageTextController
    var actions: PageTextEditorActions?

    func makeUIView(context: Context) -> PageTextView {
        let textView = PageTextView.make(editable: true)
        textView.editorActions = actions
        textView.accessibilityLabel = String(localized: "Page text editor")
        textView.accessibilityHint = String(localized: "Use Actions menu to exit editor")
        textView.delegate = context.coordinator
        context.coordinator.controller = controller
        controller.attach(textView)
        return textView
    }

    func updateUIView(_ uiView: PageTextView, context: Context) {
        uiView.editorActions = actions
        if context.coordinator.controller !== controller {
            context.coordinator.controller = controller
            controller.attach(uiView)
        }
    }

    /// The iPhone's text sheet steps aside for every other sheet and dialog, and comes back with a new text view for the same page: the controller keeps the text for it.
    static func dismantleUIView(_ uiView: PageTextView, coordinator: Coordinator) {
        uiView.editorActions = nil
        coordinator.controller?.editorViewWillGoAway(uiView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var controller: PageTextController?

        func textViewDidChange(_ textView: UITextView) {
            controller?.textDidChange()
        }

        /// The insertion point or the selection moved: what follows the place being edited (the Line Guide) is told.
        func textViewDidChangeSelection(_ textView: UITextView) {
            controller?.selectionDidChange()
        }
    }
}
#endif

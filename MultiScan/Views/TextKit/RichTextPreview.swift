//
//  RichTextPreview.swift
//  MultiScan
//
//  Read-only TextKit 2 view for displaying large attributed strings.
//
//  Used by the export panel preview. Because TextKit 2 only lays out the layout
//  fragments intersecting the viewport, the full combined document can be shown
//  without truncation — replacing the old SwiftUI Text preview that froze on big
//  documents and had to cap at 50,000 characters.
//
//  On the Mac an export has native tables. The preview shows them the way the editor
//  does: one of them in a text view would switch it to the old text engine, which lays
//  out the whole document (see `TextTableRendering`).
//
//  On iOS the preview follows the system's text size: the sizes are the export's, all enlarged
//  alike, and the font stays the export's. What is exported has its own sizes.
//

import SwiftUI

#if os(macOS)
import AppKit

struct RichTextPreview: NSViewRepresentable {
    let text: NSAttributedString

    private var displayText: NSAttributedString {
        RichTextArchiver.applyingDisplayColor(TextTableRendering.collapsingTables(in: text))
    }

    func makeNSView(context: Context) -> NSScrollView {
        let (scrollView, textView) = PageTextView.makeScrollable(editable: false)
        // On the text itself, where VoiceOver lands. A SwiftUI label goes to the scroll view around it.
        textView.setAccessibilityLabel(String(localized: "Preview"))
        textView.textBodySize = PageTextStyle.storageFontSize
        textView.contentStorage.setAttributedString(displayText)
        context.coordinator.lastText = text
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? PageTextView else { return }
        if context.coordinator.lastText !== text {
            context.coordinator.lastText = text
            textView.contentStorage.setAttributedString(displayText)
            textView.scrollToBeginningOfDocument(nil)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var lastText: NSAttributedString?
    }
}

#else
import UIKit

struct RichTextPreview: UIViewRepresentable {
    let text: NSAttributedString

    /// Puts `text` into the view at the system's text size.
    private static func show(_ text: NSAttributedString, in textView: PageTextView) {
        let size = UIFontMetrics(forTextStyle: .body).scaledValue(for: PageTextStyle.storageFontSize, compatibleWith: textView.traitCollection)
        // Not at the default size: it goes over the whole text, which can be a book.
        let scaled = size == PageTextStyle.storageFontSize ? text : RichTextArchiver.normalizing(text, to: PageTextStyle.storageFont.withSize(size), baseSizeOfExisting: PageTextStyle.storageFontSize)
        textView.textBodySize = size
        textView.contentStorage.setAttributedString(RichTextArchiver.applyingDisplayColor(scaled))
    }

    func makeUIView(context: Context) -> PageTextView {
        let textView = PageTextView.make(editable: false)
        textView.accessibilityLabel = String(localized: "Preview")
        Self.show(text, in: textView)
        let coordinator = context.coordinator
        coordinator.lastText = text
        // The fonts in the text don't change with the setting by themselves. (The place in it is left alone: it is the same text.)
        textView.contentSizeCategoryDidChange = { [weak textView, weak coordinator] in
            guard let textView, let text = coordinator?.lastText else { return }
            Self.show(text, in: textView)
        }
        return textView
    }

    func updateUIView(_ uiView: PageTextView, context: Context) {
        if context.coordinator.lastText !== text {
            context.coordinator.lastText = text
            Self.show(text, in: uiView)
            uiView.contentOffset = .zero
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var lastText: NSAttributedString?
    }
}
#endif

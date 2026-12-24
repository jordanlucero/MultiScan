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

    private var displayText: NSAttributedString {
        RichTextArchiver.applyingDisplayColor(text)
    }

    func makeUIView(context: Context) -> PageTextView {
        let textView = PageTextView.make(editable: false)
        textView.textBodySize = PageTextStyle.storageFontSize
        textView.contentStorage.setAttributedString(displayText)
        context.coordinator.lastText = text
        return textView
    }

    func updateUIView(_ uiView: PageTextView, context: Context) {
        if context.coordinator.lastText !== text {
            context.coordinator.lastText = text
            uiView.contentStorage.setAttributedString(displayText)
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

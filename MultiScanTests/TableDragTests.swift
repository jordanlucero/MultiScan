//
//  TableDragTests.swift
//  MultiScanTests
//
//  What a selection with a table hands out when it is dragged out of the text on iPhone and iPad (`PageTextView.writeOutTables(of:in:)`). The clipboard is in PageEditorTests.
//

#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import MultiScan

@Suite("Dragging a table")
struct TableDragTests {
    private func rows(of text: NSAttributedString) -> [[[String]]] {
        var found: [[[String]]] = []
        InlineAttachments.enumerateAttachments(in: text) { attachment, _ in
            if case .table(let table) = InlineAttachments.kind(of: attachment) { found.append(table.rows) }
        }
        return found
    }

    private func data(_ type: String, from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in continuation.resume(returning: data) }
        }
    }

    @Test func aTableIsDraggedAsTextAndStaysATableForThisApp() async throws {
        let table = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["Name", "Qty"], ["Bolts", "12"]])))
        let dragged = NSMutableAttributedString(string: "Before\n")
        dragged.append(NSAttributedString(attachment: table))
        dragged.append(NSAttributedString(string: "\nAfter"))
        dragged.addAttribute(.font, value: PageTextStyle.displayFont, range: NSRange(location: 0, length: dragged.length))

        // As `UITextView` makes it.
        let provider = NSItemProvider(object: dragged)
        let forms = provider.registeredTypeIdentifiers
        PageTextView.writeOutTables(of: dragged, in: provider)
        #expect(provider.registeredTypeIdentifiers == forms + [PastedText.referencesType])

        let plain = try #require(await data("public.utf8-plain-text", from: provider))
        #expect(String(decoding: plain, as: UTF8.self).contains("Name\tQty\nBolts\t12"))
        let rich: String? = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: NSAttributedString.self) { text, _ in continuation.resume(returning: (text as? NSAttributedString)?.string) }
        }
        #expect(rich?.contains("Name\tQty\nBolts\t12") == true)
        let references = try #require(await data(PastedText.referencesType, from: provider))
        #expect(rows(of: try #require(RichTextArchiver.decodeRTFD(references))) == [[["Name", "Qty"], ["Bolts", "12"]]])
    }

    @Test func textWithoutATableIsLeftToTheSystem() {
        let text = NSAttributedString(string: "No table")
        let provider = NSItemProvider(object: text)
        let forms = provider.registeredTypeIdentifiers
        PageTextView.writeOutTables(of: text, in: provider)
        #expect(provider.registeredTypeIdentifiers == forms)

        let view = PageTextView.make(editable: true)
        #expect(view.textDragDelegate === view)
    }
}
#endif

//
//  PageTextAccessibilityTests.swift
//  MultiScanTests
//
//  What the page text has for VoiceOver and for larger text: headings to jump between, the editor's actions, what stands for a table or an illustration, an illustration's menu without the mouse. And what other apps get of an illustration that is copied.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Suite("Page text accessibility")
struct PageTextAccessibilityTests {
    private let container = Fixtures.container()
    private let body = PlatformFont.systemFont(ofSize: 13)

    init() {
        InlineAttachmentViewProviders.registerAll()
    }

    private func text(_ pieces: (String, PlatformFont)...) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for (string, font) in pieces { text.append(NSAttributedString(string: string, attributes: [.font: font])) }
        return text
    }

    private func heading(_ level: Int) -> PlatformFont { PageTextStyle.headingFont(level: level, base: body) }

    private func makeView(editable: Bool = true) -> PageTextView {
        #if os(macOS)
        PageTextView.makeScrollable(editable: editable).textView
        #else
        PageTextView.make(editable: editable)
        #endif
    }

    /// A page with an illustration at its end, that has a real picture.
    private func pageWithIllustration() throws -> (page: Page, id: UUID) {
        let document = Fixtures.makeProject(texts: ["Before"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let picture = Fixtures.jpegData(Fixtures.scanImage(width: 60, height: 40, columns: []))
        let capture = PageCapture(page: page, imageData: picture, thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1), pixelSize: CGSize(width: 60, height: 40), isDraft: true)
        container.mainContext.insert(capture)
        page.captures?.append(capture)
        let id = try #require(capture.uuid)
        let text = NSMutableAttributedString(attributedString: page.attributedText)
        InlineAttachments.appendReference(to: id, in: text)
        page.attributedText = text
        try container.mainContext.save()
        return (page, id)
    }

    // MARK: Headings

    @Test func headingsAreTheLargerBoldLines() {
        let text = text(
            ("The Siege\n", heading(1)), ("Body text with a ", body), ("bold", body.applyingTraits(bold: true, italic: false)), (" word.\n", body),
            ("Of ", heading(3)), ("Lisbon", heading(3).applyingTraits(bold: true, italic: true)), ("\nMore.\n", body),
            // Larger, but not bold.
            ("Large\n", .systemFont(ofSize: 24)),
            // Two in a row, set as one, with an empty line between them.
            ("One\n\nTwo\n", heading(2))
        )
        let found = PageTextView.headingRanges(in: text, bodySize: 13).map { (text.string as NSString).substring(with: $0) }
        #expect(found == ["The Siege", "Of Lisbon", "One", "Two"])
        #expect(PageTextView.headingRanges(in: NSAttributedString(), bodySize: 13).isEmpty)
    }

    @Test func theRotorGoesFromOneToTheNext() {
        let ranges = [2, 10, 30].map { NSRange(location: $0, length: 3) }
        func location(from: Int?, _ isForwards: Bool) -> Int? { PageTextView.range(in: ranges, from: from, isForwards: isForwards)?.location }
        #expect(location(from: nil, true) == 2)
        #expect(location(from: nil, false) == 30)
        #expect(location(from: 2, true) == 10)
        #expect(location(from: 10, false) == 2)
        #expect(location(from: 30, true) == nil)
        #expect(location(from: 2, false) == nil)
        #expect(PageTextView.range(in: [], from: nil, isForwards: true) == nil)
    }

    // MARK: The editor's actions

    @Test func theTextViewItselfHasTheActions() throws {
        let view = makeView()
        func names() -> [String] {
            #if os(macOS)
            (view.accessibilityCustomActions() ?? []).map(\.name)
            #else
            (view.accessibilityCustomActions ?? []).map(\.name)
            #endif
        }
        // The Digest and the export preview have what the system gives them.
        let systems = names()
        view.editorActions = PageTextEditorActions(exit: {}, nextPage: {}, previousPage: {})
        #expect(names().count == systems.count + 3)
    }

    // MARK: Illustrations

    @Test func theIllustrationBesideTheInsertionPointIsFound() {
        let first = UUID(), second = UUID()
        let view = makeView()
        let text = NSMutableAttributedString(string: "ab")
        text.append(NSAttributedString(attachment: InlineAttachments.makeCaptureAttachment(captureID: first)))
        text.append(NSAttributedString(string: "cd"))
        text.append(NSAttributedString(attachment: InlineAttachments.makeCaptureAttachment(captureID: second)))
        view.contentStorage.setAttributedString(text)
        func id(_ location: Int, _ length: Int = 0) -> UUID? { view.captureID(at: NSRange(location: location, length: length)) }
        #expect(id(1) == nil)
        #expect(id(2) == first)
        #expect(id(3) == first)
        #expect(id(4) == nil)
        #expect(id(6) == second)
        #expect(id(2, 1) == first)
        #expect(id(0, 4) == first)
        // Which of the two would be marked as a draft?
        #expect(id(0, 6) == nil)
        #expect(id(NSNotFound) == nil)
    }

    #if os(macOS)
    @Test func theMenuOfAnIllustrationIsOnlyInTheEditor() throws {
        let (page, id) = try pageWithIllustration()
        let view = makeView()
        #expect(view.illustrationMenuItems(for: id).isEmpty)
        let controller = PageTextController(page: page)
        controller.attach(view)
        let items = view.illustrationMenuItems(for: id)
        #expect(items.count == 4)

        // Mark as Draft is first; this one is a draft already.
        let draft = items[0]
        _ = view.perform(draft.action, with: draft)
        #expect(page.unwrappedCaptures.first?.isDraft == false)
        controller.detach()
        // Chosen after the page was left: nothing happens.
        _ = view.perform(draft.action, with: draft)
        #expect(page.unwrappedCaptures.first?.isDraft == false)
    }

    /// Other apps get the picture; the reference is a file they can't open.
    @Test func anIllustrationIsCopiedAsItsPicture() throws {
        let (page, id) = try pageWithIllustration()
        let view = makeView()
        let controller = PageTextController(page: page)
        controller.attach(view)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        // "Before", a line break and the illustration.
        view.setSelectedRange(NSRange(location: 0, length: 8))
        #expect(view.writeSelection(to: pasteboard, types: view.writablePasteboardTypes))
        let copied = try #require(pasteboard.data(forType: .rtfd).flatMap { NSAttributedString(rtfd: $0, documentAttributes: nil) })
        #expect(copied.string == "Before\n\u{FFFC}")
        #expect(InlineAttachments.captureIDs(in: copied).isEmpty)
        #expect(pasteboard.string(forType: .string) == "Before\n" + RichText.illustrationNote)
        // For this app it stays what it is, or the next save would delete it.
        let references = try #require(pasteboard.data(forType: .init(PastedText.referencesType)))
        #expect(InlineAttachments.captureIDs(in: try #require(RichTextArchiver.decodeRTFD(references))) == [id])

        // The Digest doesn't know which page it is on.
        let digest = makeView(editable: false)
        digest.contentStorage.setAttributedString(view.contentStorage)
        digest.setSelectedRange(NSRange(location: 0, length: 8))
        #expect(digest.writeSelection(to: pasteboard, types: digest.writablePasteboardTypes))
        let withoutPicture = try #require(pasteboard.data(forType: .rtfd).flatMap { NSAttributedString(rtfd: $0, documentAttributes: nil) })
        #expect(withoutPicture.string == "Before")
    }

    // MARK: Larger text

    @Test func theTextSizeGoesInStepsAndIsKept() {
        let defaults = Fixtures.defaults("pageTextZoom")
        let zoom = PageTextZoom(defaults: defaults)
        #expect(zoom.scale == 1)
        #expect(!zoom.canReduce)
        zoom.reduce()
        #expect(zoom.scale == 1)
        zoom.enlarge()
        #expect(zoom.scale == PageTextZoom.scales[1])
        #expect(PageTextZoom(defaults: defaults).scale == zoom.scale)
        for _ in PageTextZoom.scales { zoom.enlarge() }
        #expect(zoom.scale == PageTextZoom.scales.last)
        #expect(!zoom.canEnlarge)
        zoom.reduce()
        #expect(zoom.scale == PageTextZoom.scales.dropLast().last)
    }

    /// It is the view that is enlarged. What is stored has the size it always has, and the lines wrap to the panel.
    @Test func enlargedTextIsStoredAtItsSize() throws {
        let document = Fixtures.makeProject(texts: [String(repeating: "Some words in a line. ", count: 40)], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let (scrollView, view) = PageTextView.makeScrollable(editable: true)
        scrollView.magnification = 2
        scrollView.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
        let controller = PageTextController(page: page), coordinator = PageTextEditor.Coordinator()
        coordinator.controller = controller
        view.delegate = coordinator
        controller.attach(view)
        // (A scroll bar that is always there takes some of the width.)
        func fillsThePanel() -> Bool { view.frame.width > 0 && abs(view.frame.width * 2 - scrollView.contentView.frame.width) < 1 }
        #expect(fillsThePanel())
        scrollView.setFrameSize(NSSize(width: 400, height: 500))
        #expect(fillsThePanel())
        // Another size, and with either kind of scroll bar.
        for style in [NSScroller.Style.overlay, .legacy] {
            scrollView.scrollerStyle = style
            for scale in PageTextZoom.scales {
                scrollView.magnification = scale
                scrollView.fitTextToPanel()
                #expect(abs(view.frame.width - scrollView.contentView.bounds.width) < 1, "\(scale)")
            }
        }

        view.insertText("Typed. ", replacementRange: NSRange(location: 0, length: 0))
        controller.saveNow()
        #expect(page.plainText.hasPrefix("Typed. "))
        page.attributedText.enumerateAttribute(.font, in: NSRange(location: 0, length: page.attributedText.length)) { value, _, _ in
            #expect((value as? NSFont)?.pointSize == PageTextStyle.storageFontSize)
        }
        #expect(view.textLayoutManager != nil)
    }
    #else
    /// The text view is a single element on iOS: what VoiceOver can say about a table or an illustration is what the attachment says.
    @Test func attachmentsSayWhatTheyAre() throws {
        let view = makeView(editable: false)
        let table = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["Name", "Qty"], ["Bolts", "12"]])))
        view.contentStorage.setAttributedString(NSAttributedString(attachment: table))
        #expect(table.accessibilityLabel?.hasSuffix("Name, Qty\nBolts, 12") == true)
        // One that comes in later.
        let capture = InlineAttachments.makeCaptureAttachment(captureID: UUID())
        view.contentStorage.append(NSAttributedString(attachment: capture))
        #expect(capture.accessibilityLabel?.isEmpty == false)
        #expect(view.accessibilityCustomRotors?.count == 3)
    }

    @Test func anIllustrationHasItsMenuAmongTheActions() throws {
        let (page, _) = try pageWithIllustration()
        let view = makeView()
        let controller = PageTextController(page: page)
        controller.attach(view)
        view.selectedRange = NSRange(location: 0, length: 0)
        let elsewhere = view.accessibilityCustomActions?.count ?? 0
        view.selectedRange = NSRange(location: 8, length: 0)
        #expect(view.accessibilityCustomActions?.count == elsewhere + 3)
        controller.detach()
    }

    /// Other apps get the picture; the reference is a file they can't open.
    @Test func anIllustrationIsCopiedAsItsPicture() throws {
        let (page, id) = try pageWithIllustration()
        let selected = page.attributedText
        let item = try #require(PageTextView.clipboardItem(for: selected, captures: TextExporter.captures(of: page)))
        #expect(item["public.plain-text"] as? String == "Before\n" + RichText.illustrationNote)
        let copied = try #require((item["com.apple.flat-rtfd"] as? Data).flatMap(RichTextArchiver.decodeRTFD))
        #expect(copied.string == "Before\n\u{FFFC}")
        #expect(InlineAttachments.captureIDs(in: copied).isEmpty)
        let references = try #require(item[PastedText.referencesType] as? Data)
        #expect(InlineAttachments.captureIDs(in: try #require(RichTextArchiver.decodeRTFD(references))) == [id])
        // Without its picture (the Digest) it is left out.
        #expect(PageTextView.clipboardItem(for: selected)?["com.apple.flat-rtfd"] == nil)
        #expect(PageTextView.clipboardItem(for: selected)?["public.plain-text"] as? String == "Before")
    }
    #endif

    // MARK: Saying what was done

    @Test func anEditSaysWhetherItChangedAnything() {
        let original = "42\nBody"
        let document = Fixtures.makeProject(texts: [original], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let controller = PageTextController(page: page)
        let number = Fixtures.furniture("42", onLine: 0, of: original)
        #expect(controller.removeFurniture([number], actionName: ""))
        #expect(!controller.removeFurniture([number], actionName: ""))
        #expect(!controller.performEdit(actionName: "") { _ in })
    }

    /// The cache gets the very data the page has, and is current.
    @Test func aSavedPageAndItsCacheEntryAreTheSame() throws {
        let document = Fixtures.makeProject(texts: ["One", "Two"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[1]
        let controller = PageTextController(page: page)
        controller.performEdit(actionName: "") { $0.append(NSAttributedString(string: " more", attributes: PageTextStyle.displayAttributes)) }
        controller.saveNow()
        let entry = try #require(TextExportCacheService.loadFreshCache(from: document)?.pages.first { $0.pageNumber == 2 })
        #expect(entry.rtfData == page.richTextData)
        #expect(entry.plainText == "Two more")
    }

    /// Typed text is never bold by itself, whatever Bold Text in Settings makes of the body font.
    @Test func typedTextIsNotBold() throws {
        #expect(try #require(PageTextStyle.displayAttributes[.font] as? PlatformFont).isBold == false)
        #expect(try #require(PageTextStyle.displayAttributes[.font] as? PlatformFont).pointSize == PageTextStyle.displayFont.pointSize)
    }
}

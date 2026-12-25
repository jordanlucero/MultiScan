//
//  OpenProjectChangesTests.swift
//  MultiScanTests
//
//  A project that is open here while another device changes it: what tells that a download has brought something for it, what can still be copied or shared of a page, and which page Delete deletes. A second context on the same store stands in for the other device.
//

import CoreGraphics
import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan
#if os(macOS)
import AppKit
#endif

// SwiftUI has a `Document` too.
private typealias Document = MultiScan.Document

@Suite("An open project that changes elsewhere")
struct OpenProjectChangesTests {
    /// Changes the project called `name` without telling the context of the objects at hand.
    private func elsewhere(_ container: ModelContainer, _ name: String = "Open", _ change: (ModelContext, Document) throws -> Void) throws {
        let context = ModelContext(container)
        try change(context, try #require(try context.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.name == name })).first))
        try context.save()
    }

    // MARK: Following a download

    @Test func onlyWhatADownloadBringsForTheProjectIsNoticed() async throws {
        let container = Fixtures.container()
        let document = Fixtures.makeProject(named: "Open", texts: ["one", "two", "three"], in: container.mainContext)
        Fixtures.makeProject(named: "Other", texts: ["four"], in: container.mainContext)
        let (id, uuid) = (document.persistentModelID, document.uuid)
        func stored() async -> Set<PageRow>? { await PageRow.loadRows(ofProject: id, uuid: uuid, in: container).map(Set.init) }
        var known = try #require(await stored())
        #expect(known.map(\.pageNumber).sorted() == [1, 2, 3])

        try elsewhere(container, "Other") { context, other in
            let page = Page(pageNumber: 2, text: "five", imageData: nil)
            context.insert(page)
            page.document = other
            other.sortedPages.first?.isDone = true
        }
        #expect(await stored() == known)

        let changes: [(ModelContext, Document) throws -> Void] = [
            { context, document in
                let page = Page(pageNumber: 4, text: "arrived", imageData: nil)
                context.insert(page)
                page.document = document
            },
            // Two pages change places. Nothing else says so.
            { _, document in
                let pages = document.sortedPages
                (pages[0].pageNumber, pages[1].pageNumber) = (2, 1)
            },
            { _, document in document.sortedPages.first?.isDone = true },
            { _, document in document.sortedPages.first?.sectionTitle = "The Harbour" },
            { _, document in document.sortedPages.first?.attributedText = NSAttributedString(string: "corrected") },
            { context, document in context.delete(try #require(document.sortedPages.last)) }
        ]
        for (index, change) in changes.enumerated() {
            try elsewhere(container) { try change($0, $1) }
            let now = try #require(await stored())
            #expect(now != known, "change \(index)")
            known = now
        }
    }

    // MARK: Copying and sharing a page

    /// A picture of noise in JPEG, `width` × 512: too large to be stored anywhere but in a file of its own.
    private func picture(width: Int) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        var pixels = (0..<width * 512).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let image = try #require(CGContext(data: &pixels, width: width, height: 512, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage())
        return try #require(PlatformImage.encode(image, as: .jpeg, quality: 1))
    }

    /// How often the text has "[Illustration]" where a picture should be, and the shapes (width by height) of the pictures it has.
    private func illustrations(in text: NSAttributedString) -> (missing: Int, shapes: [Double]) {
        var shapes: [Double] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            shapes.append((attachment.bounds.width / attachment.bounds.height * 10).rounded() / 10)
        }
        return (text.string.components(separatedBy: "[Illustration]").count - 1, shapes)
    }

    /// With a store on disk, where reading a picture whose file is gone ends the app. `isUnsaved`: with a change to the page and the project that autosave hasn't got to, which keeps both as they are when they are looked up again.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true]) func aCopiedPageHasTheIllustrationsThatAreStillThere(isUnsaved: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "OpenProjectChangesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try ModelContainer(for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self, configurations: ModelConfiguration(url: folder.appending(path: "test.store"), cloudKitDatabase: .none))
        var ids: [UUID?] = []
        do {
            let context = ModelContext(container)
            let document = Fixtures.makeProject(named: "Open", texts: ["one", "two"], in: context)
            let page = document.sortedPages[0]
            for width in [512, 768] {
                let capture = PageCapture(page: page, imageData: try picture(width: width), thumbnailData: nil, normalizedRect: .zero, pixelSize: .zero)
                context.insert(capture)
                ids.append(capture.uuid)
                CaptureService.appendAttachmentToStoredText(for: capture, on: page)
            }
            try context.save()
        }
        let document = try #require(try container.mainContext.fetch(FetchDescriptor<Document>()).first)
        let page = document.sortedPages[0]
        let inEditor = page.attributedText
        var options = ExportOptions.simple(separatePages: false)
        options.includeCaptures = true
        // As the page objects are after the page has been on screen.
        try #require(page.unwrappedCaptures.map(\.isDraft) == [false, false])
        if isUnsaved {
            page.isDone.toggle()
            document.lastModified = Date()
        }

        // One is captured again, the other deleted.
        try elsewhere(container) { context, document in
            let captures = document.sortedPages[0].unwrappedCaptures
            try #require(captures.first { $0.uuid == ids[0] }).imageData = try picture(width: 1024)
            context.delete(try #require(captures.first { $0.uuid == ids[1] }))
        }
        var copied = illustrations(in: TextExporter.exportableText(for: page, liveText: inEditor, options: options))
        #expect(copied.missing == 1)
        #expect(copied.shapes == [2])
        // The whole project's export and the Digest's Share read them the same way.
        #expect(TextExporter.snapshots(for: document, options: options).map { $0.captures.map(\.id) } == [[ids[0]], []])

        // The page itself is deleted. What is in the editor can still be copied.
        try elsewhere(container) { context, document in context.delete(document.sortedPages[0]) }
        let text = TextExporter.exportableText(for: page, liveText: inEditor, options: options)
        copied = illustrations(in: text)
        #expect(copied.missing == 2 && copied.shapes.isEmpty)
        #expect(text.string.hasPrefix("one"))
        #expect(TextExporter.exportableText(for: page, options: options).length == 0)
        #expect(document.pagesInStore().map(\.pageNumber) == [2])
        #expect(TextExporter.snapshots(for: document, options: options).map(\.pageNumber) == [2])
    }

    /// A long text is a file of its own too, and one that nobody has read yet is looked for when it is asked for.
    @Test(.timeLimit(.minutes(2))) func aLongTextIsReadFromWhereItIsNow() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "OpenProjectChangesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try ModelContainer(for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self, configurations: ModelConfiguration(url: folder.appending(path: "test.store"), cloudKitDatabase: .none))
        do {
            let context = ModelContext(container)
            let document = Fixtures.makeProject(named: "Open", texts: ["one", "two"], in: context)
            document.sortedPages[0].richTextData = Data(repeating: 1, count: 600_000)
            try context.save()
        }
        let document = try #require(try container.mainContext.fetch(FetchDescriptor<Document>()).first)
        // Marked as reviewed here, not saved yet, and corrected elsewhere.
        document.sortedPages[0].isDone = true
        try elsewhere(container) { _, document in document.sortedPages[0].richTextData = Data(repeating: 2, count: 700_000) }
        #expect(document.pagesInStore().inPageOrder().first?.richTextData?.count == 700_000)
        #expect(document.sortedPages[0].isDone)
    }

    // MARK: Deleting

    #if os(macOS)
    /// The dialog and what it changes, without the rest of the review view.
    struct Asking: View {
        @Observable final class Request { var isPresented = false }
        @Bindable var request: Request
        let navigationState: NavigationState

        var body: some View {
            // Drawn again whenever navigation moves, as the review view is.
            Text(verbatim: "\(navigationState.currentPageNumber ?? 0)")
                .frame(width: 300, height: 200)
                .modifier(DeleteActionPagesDialog(isPresented: $request.isPresented, navigationState: navigationState))
        }
    }

    private func descendants<View: NSView>(of view: NSView, _ type: View.Type = View.self) -> [View] {
        ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { descendants(of: $0, type) }
    }

    /// "Delete Page 3?" is up when page 3 is deleted on another device, and the former page 4 is on screen in its place.
    @Test func thePageAskedAboutIsTheOneThatIsDeleted() async throws {
        let container = Fixtures.container()
        let document = Fixtures.makeProject(named: "Open", texts: ["one", "two", "three", "four", "five"], in: container.mainContext)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("open-project-changes")))
        state.setupNavigation(for: document)
        state.goToPage(pageNumber: 3)
        let request = Asking.Request()

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Asking(request: request, navigationState: state).modelContainer(container))
        // A dialog needs a window that is on screen: far from any, and never made key.
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        // Drawn once before the command is chosen, as in the app.
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))

        /// The dialog's buttons, once it is up.
        func dialog() async throws -> [NSButton] {
            for _ in 0..<150 {
                if let content = window.attachedSheet?.contentView {
                    let buttons = descendants(of: content, NSButton.self)
                    if buttons.count > 1 { return buttons }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return []
        }
        func answer(_ buttons: [NSButton], destructively: Bool) async throws {
            try #require(buttons.first { $0.hasDestructiveAction == destructively }).performClick(nil)
            for _ in 0..<150 where window.attachedSheet != nil || request.isPresented { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(200))
        }

        request.isPresented = true
        var buttons = try await dialog()
        try elsewhere(container) { context, document in
            let pages = document.sortedPages
            context.delete(pages[2])
            for page in pages[3...] { page.pageNumber -= 1 }
            document.totalPages = 4
        }
        document.refetchWithPages()
        state.pagesDidChange()
        try await Task.sleep(for: .milliseconds(200))
        try #require(state.currentPage?.plainText == "four")
        try await answer(buttons, destructively: true)
        #expect(document.sortedPages.map(\.plainText) == ["one", "two", "four", "five"])

        // Asked again, it is about the page on screen now.
        request.isPresented = true
        buttons = try await dialog()
        try await answer(buttons, destructively: true)
        #expect(document.sortedPages.map(\.plainText) == ["one", "two", "five"])
    }
    #endif
}

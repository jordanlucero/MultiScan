//
//  OriginalScanView.swift
//  MultiScan
//
//  The whole scan behind a page, in a sheet, for one of two purposes:
//
//  - **To look at it**: Scan ▸ Smart Separate ▸ View Original Scan… (and the same item in the page context menu and the iOS overflow menu). A separated page shows one region of a `SharedScan`; this shows all of it, turned the way the page is displayed, with the page's region marked — everything else dimmed, both pages' regions outlined — so it is clear where Smart Separate cut and what, if anything, fell outside either page. "Show Page Regions" turns the marking off to see the bare scan. Nothing here changes the project.
//  - **To separate it by hand** (`onSeparate`): Separate into Two Pages… in the same menus, for a page that is still a whole scan. A line lies on the scan that is dragged to where the two pages meet, and tilted when the fold isn't straight (`ScanCutOverlay`, ScanCut.swift). It starts in the gutter if there is one to be found, and in the middle otherwise. This only finds out where to cut; the review view does the rest, when the sheet has gone.
//
//  The picture is shown in the same zoomable viewer as the main image (pinch, scroll-zoom, double-click), with an `ImageZoomController` of its own, which the View menu's zoom commands act on while the sheet is up (`ImageViewer.zoomCommandTarget`); the marking is drawn into the bitmap (`PlatformImage.markingRegions`) rather than layered on top, so it zooms and pans with the image for free.
//

import SwiftUI
import SwiftData

struct OriginalScanView: View {
    let page: Page
    /// The host's, so that it can point the menu bar's zoom commands at this picture.
    var zoomController = ImageZoomController()
    /// Called with the line when Separate is pressed, right before the sheet closes. `nil`: the scan is only looked at.
    var onSeparate: ((ScanCut) -> Void)?
    @Environment(\.dismiss) private var dismiss

    @State private var image: ProcessedPageImage?
    @State private var didFail = false
    @State private var showsRegions = true
    /// The line to separate along, and whether someone has moved it.
    @State private var cut = ScanCut.middle
    @State private var isCutChosen = false
    /// Where the picture is on screen, for the line.
    @State private var viewport = ViewerViewport()
    /// Counts the times a missing scan is looked for again, when a download has ended.
    @State private var retryCount = 0
    #if os(macOS)
    /// The scan without its regions marked, so that Show Page Regions doesn't read and decode it again, which takes up to a second for a large one. On a Mac only: a scan can take a large part of an iPhone's memory once, and this is a second one.
    @State private var unmarkedScan: UnmarkedScan?
    #endif
    private let syncMonitor = CloudSyncMonitor.shared
    @AppStorage(DefaultsKey.viewerShowsHDR) private var viewerShowsHDR = true

    /// What the picture depends on; reloading is keyed on it.
    private struct Request: Equatable {
        var pageID: PersistentIdentifier
        var rotation: Int
        var showsRegions: Bool
        var retry: Int
    }

    private var request: Request {
        Request(pageID: page.persistentModelID, rotation: page.rotation, showsRegions: showsRegions && onSeparate == nil, retry: retryCount)
    }

    #if os(macOS)
    private struct UnmarkedScan {
        let image: CGImage
        /// What was asked for when it was decoded. Good for every request that differs in `showsRegions` only.
        let request: Request

        func answers(_ other: Request) -> Bool {
            var other = other
            other.showsRegions = request.showsRegions
            return other == request
        }
    }
    #endif

    /// The pages cut from this scan, first page first.
    private var pagesOfScan: [Page] {
        (page.sharedScan?.unwrappedPages ?? [page]).sorted {
            $0.splitPosition != $1.splitPosition ? $0.splitPosition < $1.splitPosition : $0.pageNumber < $1.pageNumber
        }
    }

    private var caption: String {
        let labels = page.document?.pageLabels()
        let name = (labels?[page.pageNumber] ?? page.displayLabel).short
        let numbers = pagesOfScan.map(\.pageNumber)
        if let labels, numbers.count == 2 {
            return String(localized: "Pages \(labels.rangeDescription(ofPages: numbers)) share this scan. \(name) shows the highlighted region.", comment: "Under the original scan of a separated page. The placeholders are the numbers of its two pages, e.g. “11–12”, and what the page on screen is called, e.g. “Page 12”")
        }
        return String(localized: "\(name) shows the highlighted region of this scan.", comment: "Under the original scan of a separated page; the placeholder is what the page is called, e.g. “Page 12”")
    }

    var body: some View {
        Group {
            // The page can be deleted while this is open, in another window or on another device. The review view then takes the sheet down, and until it is gone nothing may be read from the page.
            if page.isLive {
                scanSheet
            } else {
                Color.clear
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 960, minHeight: 480, idealHeight: 720)
        #endif
    }

    private var scanSheet: some View {
        NavigationStack {
            ZStack {
                if let image {
                    GeometryReader { geometry in
                        ZoomableImageView(
                            image: image,
                            controller: zoomController,
                            displaysHDR: viewerShowsHDR,
                            safeAreaInsets: insets(geometry.safeAreaInsets),
                            viewport: onSeparate == nil ? nil : viewport
                        )
                        // (The caption is an element of its own, for as long as it is shown.)
                        .modifier(ZoomAccessibility(controller: zoomController, label: String(localized: "Original scan")))
                        // In the scroll view's own coordinates, as in `ImageViewer`.
                        .overlay {
                            if onSeparate != nil {
                                ScanCutOverlay(cut: Binding { cut } set: { newCut in
                                    cut = newCut
                                    isCutChosen = true
                                }, viewport: viewport)
                            }
                        }
                        .ignoresSafeArea()
                    }
                } else if didFail {
                    ContentUnavailableView(
                        "Scan Unavailable",
                        systemImage: "photo",
                        description: Text(syncMonitor.isDownloading
                            ? "The original scan hasn’t finished downloading yet."
                            : "The original scan isn’t available.")
                    )
                } else {
                    ProgressView("Loading scan…")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if image != nil {
                    Group {
                        if onSeparate != nil {
                            separationNote
                        } else if showsRegions {
                            Text(caption)
                        }
                    }
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .padding(10)
                }
            }
            .navigationTitle(onSeparate == nil ? page.sharedScan?.originalFileName ?? String(localized: "Original Scan") : String(localized: "Separate Pages"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if let onSeparate {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                            .keyboardShortcut(.cancelAction)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Separate") {
                            onSeparate(cut)
                            dismiss()
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(image == nil)
                    }
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        Toggle(isOn: $showsRegions) {
                            Label("Show Page Regions", systemImage: "rectangle.split.2x1")
                        }
                        .help("Mark the part of the scan each page shows")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .task(id: request) { await load() }
        .task { await findGutter() }
        // Turned meanwhile, it is another picture.
        .onChange(of: page.rotation) {
            cut = .middle
            isCutChosen = false
        }
        // The scan can arrive while this is open.
        .onChange(of: syncMonitor.isDownloading) { _, downloading in
            if !downloading, didFail { retryCount += 1 }
        }
        .focusedSceneValue(\.imageZoomController, zoomController)
    }

    /// With room for the ends of the line, which lie on the edges of the picture and are taken hold of there.
    private func insets(_ insets: EdgeInsets) -> EdgeInsets {
        guard onSeparate != nil else { return insets }
        return EdgeInsets(top: insets.top + 16, leading: insets.leading, bottom: insets.bottom + 12, trailing: insets.trailing)
    }

    /// What to do, and what it does to the page.
    private var separationNote: some View {
        VStack(spacing: 6) {
            VStack(spacing: 4) {
                Text("Drag the line to where the two pages meet. Drag one of its ends to tilt it.")
                if page.hasBeenEditedOrReviewed {
                    Label {
                        Text("This page has been edited or reviewed. Its current text will be replaced.")
                    } icon: {
                        WarningSymbol()
                    }
                } else {
                    Text("The text of both pages will be read again.")
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            // Here and not in the toolbar: a Mac's sheet shows only the buttons that end it. And always, not just for a tilted line: the scan is fitted above this, and would jump in the middle of a drag.
            Button("Make Upright") {
                withAnimation(.smooth(duration: 0.2)) { cut = cut.straightened }
            }
            .buttonStyle(.bordered)
            #if os(macOS)
            .controlSize(.small)
            #endif
            .disabled(!cut.isSlanted)
            .help("Set a tilted line straight again")
        }
    }

    /// Puts the line where Smart Separate would cut, if it finds a place, and unless someone has moved it by then.
    private func findGutter() async {
        guard onSeparate != nil, page.isLive, let found = try? await PageSeparationService.candidate(for: page),
              !Task.isCancelled, !isCutChosen, page.isLive, page.rotation == found.rotation else { return }
        let x = min(found.first.maxX, found.second.maxX)
        withAnimation(.smooth(duration: 0.3)) { cut = ScanCut(top: x, bottom: x) }
    }

    private func load() async {
        guard page.isLive else { return }
        let request = request
        let rotation = request.rotation
        var known: CGImage?
        #if os(macOS)
        if let unmarkedScan, unmarkedScan.answers(request) { known = unmarkedScan.image }
        #endif
        if known == nil {
            let data = await page.loadWholeScan()
            guard !Task.isCancelled else { return }
            // Deleted while its image was read: the sheet is on its way out with it.
            guard page.isLive else { return }
            guard let data else {
                didFail = true
                return
            }
            known = await PageImageDecoder.shared.picture {
                PlatformImage.processedCGImage(from: data, userRotation: rotation)
            }
            guard !Task.isCancelled, page.isLive else { return }
        }
        guard let whole = known else {
            didFail = true
            return
        }
        #if os(macOS)
        unmarkedScan = UnmarkedScan(image: whole, request: request)
        #endif
        // Regions are stored on the upright scan; the picture is shown turned the way this page is.
        let cutLine = page.sharedScan?.cutLine?.rotated(clockwise: rotation)
        func outline(_ crop: CGRect) -> [CGPoint] {
            let region = NormalizedGeometry.rotated(crop, clockwise: rotation)
            // The rectangles around two halves with a slanted side overlap.
            if let cutLine { return cutLine.outline(containing: CGPoint(x: region.midX, y: region.midY)) }
            return [CGPoint(x: region.minX, y: region.minY), CGPoint(x: region.maxX, y: region.minY), CGPoint(x: region.maxX, y: region.maxY), CGPoint(x: region.minX, y: region.maxY)]
        }
        let regions = request.showsRegions ? pagesOfScan.compactMap(\.imageCrop).map(outline) : []
        let highlighted = request.showsRegions ? page.imageCrop.map(outline) : nil
        let accent = Self.accentColor

        var rendered = whole
        if !regions.isEmpty {
            let marked = await PageImageDecoder.shared.picture {
                PlatformImage.markingRegions(regions, highlighted: highlighted, accent: accent, on: whole)
            }
            guard !Task.isCancelled else { return }
            rendered = marked ?? whole
        }
        // The same content identity across the regions toggle: the picture swaps in place and keeps its zoom.
        image = ProcessedPageImage(cgImage: rendered, contentID: .init(pageID: request.pageID, rotation: rotation, crop: nil))
        didFail = false
    }

    private static var accentColor: CGColor {
        #if os(macOS)
        NSColor.controlAccentColor.cgColor
        #else
        UIColor.tintColor.cgColor
        #endif
    }
}

#Preview("Separated page") {
    let container = previewContainer()

    // A stand-in for an open book: two "pages" of grey lines on paper.
    let width = 1200, height = 800
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.96, green: 0.95, blue: 0.91, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(gray: 0.25, alpha: 1))
    for column in [80, 660] {
        for line in 0..<26 {
            context.fill(CGRect(x: column, y: 90 + line * 24, width: line == 25 ? 180 : 460, height: 8))
        }
    }
    let data = PlatformImage.encode(context.makeImage()!, as: .jpeg, quality: 0.9)

    let document = Document(name: "Sample", totalPages: 2)
    container.mainContext.insert(document)
    let scan = SharedScan(imageData: data, originalFileName: "spread-014.jpg", document: document)
    container.mainContext.insert(scan)
    let left = Page(pageNumber: 3, text: "Left", imageData: nil)
    let right = Page(pageNumber: 4, text: "Right", imageData: nil)
    for (index, page) in [left, right].enumerated() {
        page.document = document
        document.pages?.append(page)
        page.sharedScan = scan
        page.splitPosition = index + 1
        page.imageCrop = index == 0 ? CGRect(x: 0.03, y: 0.06, width: 0.46, height: 0.88) : CGRect(x: 0.51, y: 0.06, width: 0.46, height: 0.88)
    }

    return OriginalScanView(page: right)
        .modelContainer(container)
}

#Preview("Separate by hand") {
    let container = previewContainer()
    let context = CGContext(
        data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.96, green: 0.95, blue: 0.91, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
    // A book that lies a little askew.
    context.translateBy(x: 600, y: 400)
    context.rotate(by: 0.05)
    context.translateBy(x: -600, y: -400)
    context.setFillColor(CGColor(gray: 0.25, alpha: 1))
    for column in [80, 660] {
        for line in 0..<26 { context.fill(CGRect(x: column, y: 90 + line * 24, width: line == 25 ? 180 : 460, height: 8)) }
    }
    let page = Page(pageNumber: 3, text: "Both pages", imageData: PlatformImage.encode(context.makeImage()!, as: .jpeg, quality: 0.9))
    let document = Document(name: "Sample", totalPages: 1)
    container.mainContext.insert(document)
    page.document = document
    document.pages?.append(page)

    return OriginalScanView(page: page, onSeparate: { _ in })
        .modelContainer(container)
}

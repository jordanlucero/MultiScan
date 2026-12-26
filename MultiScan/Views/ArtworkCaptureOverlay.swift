//
//  ArtworkCaptureOverlay.swift
//  MultiScan
//
//  Capturing artwork, on the page itself: the review view dims slightly, the pictures Vision finds on the page are left bright with a line around each, and the one under the pointer is tinted lightly and offers to be added. A rectangle can be made by hand instead, and the picture can be turned in space first — straightened, its perspective shifted — so that an illustration photographed at an angle is cut out square. There is no sheet — this is a `ReviewOverlay` (see `ReviewOverlay.swift` for what that is and what it shares).
//
//  ## Flow
//  1. Something starts a session — Scan ▸ Capture Artwork… or the review toolbar's tool (nothing selected), right-click / long-press on the viewer (a rectangle around that spot), or an illustration's "Recapture…" (its rectangle).
//  2. `ArtworkDetector` looks for pictures on the page as it is displayed. Until it has, the status bar says so; then it says to hover over artwork (tap, on a touch screen).
//  3. The pointer over a found area highlights it and puts the button in its middle. A click on a highlighted area — or anywhere else on the page — makes a selection there instead: a rectangle with handles, for when what was found isn't quite the picture. On the Mac a drag draws one.
//  4. The button crops that area out of the picture on screen (`CaptureService.crop`, off the main actor), stores it as a `PageCapture` (or updates the one being recaptured), and tells the review view, which puts the reference into the page's text and takes the overlay down. Cancel or Escape while that is under way calls it off (`cancel()`): nothing is stored, and an illustration being recaptured keeps the picture it had. Turning to another page or closing the project does not — the area was asked for, and is stored all the same.
//
//  ## Without a pointer
//  - **Keyboard** (with the system's Keyboard Navigation on): Tab goes to the button of every found area, which shows itself and highlights its area while it has the keyboard, to the handles of the selection, which answer the arrow keys, and to the selection's button.
//  - **VoiceOver, Switch Control**: every found area is an element that adds it, or takes it up as the selection (Adjust); so are the selection and its handles. The status is announced (`ReviewStatus.announcement`), with the number of pictures found.
//  - **"Select Area"** in the status bar is what a click on bare page is: a rectangle, in the middle of what is in view. It is there when nothing was found, and otherwise only for someone who got here in one of these two ways.
//
//  Everything is in **normalized, upper-left-origin coordinates of the page as displayed** — the space `PageCapture.normalizedRect` is stored in, so a recapture starts exactly where the old one was.
//
//  ## Perspective
//  The rulers at the viewer's edges (`PerspectiveControls`) set `pictureWarp`, and the viewer shows the picture turned that way (`PictureWarp`). The picture's frame stays where it was: it is what can be captured, and whatever the turning has pushed out of it is dimmed further. While the picture is turned,
//  - the areas found before go with it (each as the upright rectangle around where it went), and once the rulers have rested the page is looked at again as it is shown now — turned, a picture has another outline;
//  - a selection stays where it is on screen, as a crop frame does in Photos: it is the picture that moves under it;
//  - a capture is cut from the picture as shown (`CaptureService.crop(_:normalizedRect:warp:)`), and remembered by where it came from on the page as it is (`PageCapture.normalizedRect` is a place on the page, not on a turned one).
//  The perspective lasts as long as the session. When it ends — with a capture, or without — the viewer turns the picture back.
//
//  There is no draft checkbox here: an illustration is marked as a draft from its own menu in the editor.
//
//  ⚠️ Not yet tried by a person: the button, handles and rulers with a Mac's pointer (and Escape), an iPad with a pointer, and all of it with VoiceOver and with the keyboard. (`ViewerOverlayTests` covers the pointer's path; iPhone and iPad were tried in the simulator.)
//

import SwiftUI
import SwiftData
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

// MARK: - Session

/// One go at capturing artwork from a page: what was found on it, what the pointer is over, and the rectangle made by hand. The model behind `ArtworkCaptureOverlay`, and what the viewer's pointer reports to.
@Observable
final class ArtworkCaptureSession: ReviewOverlay, ViewerPointerResponder {
    /// An area of the page a picture was found in.
    struct Region: Identifiable, Equatable {
        let id: Int
        var rect: CGRect
    }

    /// The rectangle made by hand — or a found area taken up to be adjusted.
    struct Selection: Equatable {
        var rect: CGRect
        var source: Source
        /// Moved or resized since it appeared.
        var isAdjusted = false

        enum Source: Equatable {
            /// Opened around a spot on the page. If a picture turns out to be there, it takes that picture's shape.
            case seed(CGPoint)
            /// A found area, taken up.
            case region(Region.ID)
            /// Drawn with a drag.
            case drawn
            /// The illustration being recaptured.
            case existing
        }
    }

    let page: Page
    /// Non-nil when re-cropping an illustration: it is updated in place instead of a new one being made.
    let existingCapture: PageCapture?

    /// The pictures found on the page, in reading order.
    private(set) var regions: [Region] = []
    /// Still looking for them.
    private(set) var isLooking = true
    /// The found area under the pointer (on a touch screen: the one tapped last).
    private(set) var highlightedRegionID: Region.ID?
    private(set) var selection: Selection?
    /// An area is being cut out and stored.
    private(set) var isCapturing = false

    /// How the picture is turned for this capture: what the rulers are set to. (`pictureWarp` is what the viewer is given.)
    private var warp = PictureWarp.identity
    /// The page's rotation when the rulers were last set. Turned to another side, the page is another picture and starts straight.
    private var warpRotation: Int
    /// How the picture was shown when `regions` were found on it. Until the page has been looked at again, they are carried across from there.
    private var regionsWarp = PictureWarp.identity
    /// The edges of the viewer the pointer is near, where the rulers show themselves on a Mac.
    private(set) var pointerEdges: Edge.Set = []
    /// The pointer is on the rulers: what is under them on the page is not what it points at.
    private(set) var isPointerOnControls = false
    /// Someone is here with the keyboard, VoiceOver or Switch Control: "Select Area" is offered beside what was found, too. A pointer needs no button for that.
    private(set) var isUsedWithoutPointer = false
    /// Counts the times a selection was made otherwise than with the pointer: the view moves VoiceOver, or the keyboard, to it.
    private(set) var selectionRequest = 0

    /// Called with the stored capture — new, or the updated one — once it exists.
    @ObservationIgnored var onCapture: ((PageCapture, _ isNew: Bool) -> Void)?
    @ObservationIgnored var onFailure: ((String) -> Void)?

    /// The picture on screen: what is looked at, and what a capture is cut from.
    @ObservationIgnored private var picture: CGImage?
    @ObservationIgnored private var pictureID: ProcessedPageImage.ContentID?
    /// Where the picture is on screen, for a rectangle opened in the middle of what is in view. Set by the view.
    @ObservationIgnored weak var viewport: ViewerViewport?
    /// How far down the status bar reaches, which is a good part of an iPhone's page at the largest text sizes. A new selection opens below it.
    @ObservationIgnored var statusBarHeight: CGFloat = 0
    /// Where the pointer was last, for when what is under it changes without it moving.
    @ObservationIgnored private var lastPointer: CGPoint?
    @ObservationIgnored private var drag: Drag?
    /// Looking at the page again, once the rulers have rested.
    @ObservationIgnored private var pendingLook: Task<Void, Never>?
    /// Cutting an area out and storing it. Kept so that Cancel can stop it.
    @ObservationIgnored private var captureTask: Task<Void, Never>?

    private enum Drag {
        case moving(from: CGPoint, rect: CGRect)
        case drawing(from: CGPoint)
    }

    /// The size of a rectangle opened around a spot, as a fraction of the picture.
    static let seedSize = CGSize(width: 0.3, height: 0.2)

    init(page: Page, seedPoint: CGPoint? = nil, existingCapture: PageCapture? = nil) {
        self.page = page
        self.existingCapture = existingCapture
        warpRotation = page.rotation
        if let existingCapture {
            selection = Selection(rect: existingCapture.normalizedRect, source: .existing)
        } else if let seedPoint {
            selection = Selection(rect: Self.seedRect(around: seedPoint), source: .seed(seedPoint))
        }
    }

    static func seedRect(around point: CGPoint) -> CGRect {
        CGRect(
            x: min(max(point.x - seedSize.width / 2, 0), 1 - seedSize.width),
            y: min(max(point.y - seedSize.height / 2, 0), 1 - seedSize.height),
            width: seedSize.width,
            height: seedSize.height
        )
    }

    // MARK: What is offered

    /// The found areas where they are on the picture as it is shown now. Found on a picture that was shown otherwise, each is the upright rectangle around where it has gone — and none at all once it has left the frame.
    private var placedRegions: [Region] {
        let shown = pictureWarp
        guard shown != regionsWarp, let picture else { return regions }
        let size = CGSize(width: picture.width, height: picture.height)
        return regions.compactMap { region in
            regionsWarp.rect(region.rect, asSeenThrough: shown, pictureSize: size).map { Region(id: region.id, rect: $0) }
        }
    }

    /// The found areas that are shown: all of them, but for the one the selection has taken the place of.
    var offeredRegions: [Region] {
        let regions = placedRegions
        guard let selection else { return regions }
        return regions.filter { region in
            if case .region(let id) = selection.source, id == region.id { return false }
            return Self.overlap(region.rect, selection.rect) < 0.85
        }
    }

    var highlightedRegion: Region? {
        offeredRegions.first { $0.id == highlightedRegionID }
    }

    /// The offered area at a spot — the smallest, where they overlap. None under the selection, which is in front.
    func region(at point: CGPoint) -> Region? {
        if let selection, selection.rect.contains(point) { return nil }
        return offeredRegions
            .filter { $0.rect.contains(point) }
            .min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
    }

    /// How much of two rectangles is the same area: 1 for identical, 0 for apart.
    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let shared = a.intersection(b)
        guard !shared.isNull, shared.width > 0, shared.height > 0 else { return 0 }
        let sharedArea = shared.width * shared.height
        return sharedArea / (a.width * a.height + b.width * b.height - sharedArea)
    }

    /// What the button in an area says. "Add…" by request; an illustration that is being recaptured is replaced, not added.
    var actionTitle: String {
        existingCapture == nil
            ? String(localized: "Add…", comment: "Button in the middle of an area of the page while capturing artwork: adds that area to the page's text as an illustration")
            : String(localized: "Recapture", comment: "Button in the middle of an area of the page while recapturing an illustration: replaces the illustration with that area")
    }

    // MARK: ReviewOverlay

    /// The titles say what the pointer does; what is announced instead says what there is.
    var status: ReviewStatus? {
        if selection != nil {
            return ReviewStatus(
                title: String(localized: "Drag the handles to adjust", comment: "Status while capturing artwork, with a selection rectangle on the page"),
                action: ReviewStatus.cancel,
                // Made without the pointer, VoiceOver is moved to it and says what it is.
                announcement: selectionRequest > 0 ? "" : String(localized: "Area selected", comment: "VoiceOver announcement while capturing artwork: a selection rectangle has appeared on the page")
            )
        }
        if isLooking {
            return ReviewStatus(title: String(localized: "Looking for artwork…", comment: "Status while the page is searched for pictures"), showsActivity: true, action: ReviewStatus.cancel)
        }
        if regions.isEmpty {
            #if os(macOS)
            let detail = String(localized: "Click the page to select an area.")
            #else
            let detail = String(localized: "Tap the page to select an area.")
            #endif
            return ReviewStatus(
                title: String(localized: "No artwork found", comment: "Status while capturing artwork: nothing on the page was recognized as a picture"),
                detail: detail,
                action: ReviewStatus.cancel,
                secondaryAction: selectAreaAction,
                announcement: String(localized: "No artwork found. You can select an area instead.", comment: "VoiceOver announcement while capturing artwork: nothing on the page was recognized as a picture. “Select Area” is the button for it")
            )
        }
        #if os(macOS)
        let title = String(localized: "Hover over artwork", comment: "Status while capturing artwork on a Mac: the pictures found on the page react to the pointer")
        #else
        let title = String(localized: "Tap artwork", comment: "Status while capturing artwork on a touch screen: the pictures found on the page react to a tap")
        #endif
        return ReviewStatus(
            title: title,
            action: ReviewStatus.cancel,
            secondaryAction: isUsedWithoutPointer ? selectAreaAction : nil,
            announcement: String(localized: "\(regions.count) pictures found", comment: "VoiceOver announcement while capturing artwork: how many pictures were found on the page")
        )
    }

    private var selectAreaAction: ReviewStatus.Action {
        ReviewStatus.Action(
            title: String(localized: "Select Area", comment: "Button in the status bar while capturing artwork: puts a selection rectangle on the page, to be adjusted"),
            perform: { [weak self] in self?.selectArea() }
        )
    }

    func content(over picture: ProcessedPageImage, in viewport: ViewerViewport) -> AnyView {
        AnyView(ArtworkCaptureOverlay(session: self, picture: picture, viewport: viewport))
    }

    func controls(in viewport: ViewerViewport) -> AnyView? {
        AnyView(ArtworkCaptureControls(session: self))
    }

    var bottomControlsHeight: CGFloat { PerspectiveControls.bottomReserve }

    func cancel() {
        pendingLook?.cancel()
        captureTask?.cancel()
    }

    // MARK: Perspective

    /// How the viewer is to show the picture. Not turned at all once the page has been rotated: that is another picture, and the rulers start over (`look(at:)`).
    var pictureWarp: PictureWarp {
        page.rotation == warpRotation ? warp : .identity
    }

    /// The rulers were moved. The areas found before follow the picture at once; the page is looked at again when the rulers have rested.
    func setPictureWarp(_ changed: PictureWarp) {
        guard !isCapturing, changed != pictureWarp else { return }
        warp = changed
        warpRotation = page.rotation
        pendingLook?.cancel()
        pendingLook = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self?.find()
        }
    }

    /// The pointer went onto the rulers, or left them.
    func pointerIsOnControls(_ isOnControls: Bool) {
        isPointerOnControls = isOnControls
        if isOnControls { highlight(nil) }
    }

    // MARK: Looking at the page

    /// Looks for pictures on what the viewer shows. Run again when that becomes another picture — the page was turned, or separated, under the overlay — in which case nothing found before is where it was.
    func look(at picture: ProcessedPageImage) async {
        let isAnotherPicture = pictureID != nil && pictureID != picture.contentID
        self.picture = picture.cgImage
        pictureID = picture.contentID
        if isAnotherPicture {
            regions = []
            highlightedRegionID = nil
            // Another picture is shown as it is: the rulers start over.
            warp = .identity
            warpRotation = page.rotation
            regionsWarp = .identity
            // A recapture starts over from where the illustration is now (its rectangle turns with the page).
            selection = liveExistingCapture.map { Selection(rect: $0.normalizedRect, source: .existing) }
        }
        isLooking = true
        await find()
    }

    /// Looks for pictures on the picture as it is shown now — turned, if the rulers say so.
    private func find() async {
        // The page may have been deleted since it came on screen, also by another device; its layout is read here.
        guard let picture, page.existsInStore else { return }
        let id = pictureID
        let shown = pictureWarp
        let found = await ArtworkDetector.regions(in: picture, textBoxes: Self.textBoxes(on: page), warp: shown)
        // The page may have gone meanwhile. Or the rulers were moved, or another picture came on screen: whoever did that is looking again.
        guard !Task.isCancelled, page.isLive, shown == pictureWarp, id == pictureID else { return }
        show(found, under: shown)
    }

    /// The same page with other pixels (contrast, black point): captures are cut from what is on screen. The page isn't looked at again, and a search under way is as good as it was: the pictures are where they were.
    func use(_ picture: ProcessedPageImage) {
        guard picture.contentID == pictureID else { return }
        self.picture = picture.cgImage
    }

    /// What was found, on the picture shown as `shown`. A rectangle opened around a spot and not touched since takes the shape of the picture at that spot.
    func show(_ found: [CGRect], under shown: PictureWarp = .identity) {
        withAnimation(.smooth(duration: 0.45)) {
            // Areas found anew are other areas: a selection that was one of the old ones is from now on just a rectangle.
            if !regions.isEmpty, let selection, case .region = selection.source {
                self.selection?.source = .drawn
            }
            regions = found.enumerated().map { Region(id: $0.offset, rect: $0.element) }
            regionsWarp = shown
            isLooking = false
            if let selection, !selection.isAdjusted, case .seed(let point) = selection.source,
               let region = regions.filter({ $0.rect.contains(point) }).min(by: { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }) {
                self.selection = Selection(rect: region.rect, source: .region(region.id))
            }
            highlightedRegionID = isPointerOnControls ? nil : lastPointer.flatMap { region(at: $0)?.id }
        }
    }

    /// Where the text is on the page as displayed, from the layout Vision stored when it read the page — lines, tables and lists. `nil` when the page has none (a page from before 2.0, or one that hasn't been read yet): the detector then has Vision look.
    static func textBoxes(on page: Page) -> [CGRect]? {
        guard let layout = page.visionLayout else { return nil }
        // The layout is in the space of the picture Vision was shown: upright, or already turned the way the page was displayed then.
        let turn = page.rotation - (layout.recognizedAtRotation ?? 0)
        let boxes = layout.allLines.map(\.box) + layout.tables.map(\.box) + layout.lists.map(\.box)
        return boxes.map { NormalizedGeometry.rotated($0.cgRect, clockwise: turn) }
    }

    /// The illustration being recaptured, if it is still there: it can be deleted under the overlay, from the text or by another device.
    private var liveExistingCapture: PageCapture? {
        existingCapture.flatMap { $0.existsInStore ? $0 : nil }
    }

    // MARK: ViewerPointerResponder

    func pointerMoved(to location: ViewerPointerLocation?) {
        lastPointer = location?.point
        let edges = PerspectiveControls.edges(near: location)
        if edges != pointerEdges { pointerEdges = edges }
        // The rulers are only ever near an edge: away from every edge the pointer is not on them, whatever was last heard (a capsule that goes while the pointer is on it may never say that the pointer left).
        if edges.isEmpty, location?.viewPoint != nil, isPointerOnControls { isPointerOnControls = false }
        guard !isCapturing, drag == nil else { return }
        highlight(isPointerOnControls ? nil : location.flatMap { region(at: $0.point)?.id })
    }

    /// A tap on a highlighted area takes it up as the selection; on one that isn't (a touch screen has no pointer to have highlighted it), highlights it. Anywhere else on the page it opens a rectangle around that spot.
    func pointerTapped(at location: ViewerPointerLocation) {
        guard !isCapturing else { return }
        lastPointer = location.point
        if let selection, selection.rect.contains(location.point) { return }
        if let region = region(at: location.point) {
            if highlightedRegionID == region.id {
                select(region)
            } else {
                highlight(region.id)
            }
        } else if location.isOnPicture {
            openSelection(around: location.point)
        }
    }

    private func openSelection(around point: CGPoint) {
        withAnimation(.smooth(duration: 0.3)) {
            highlightedRegionID = nil
            selection = Selection(rect: Self.seedRect(around: point), source: .seed(point))
        }
    }

    /// On a touch screen a drag scrolls the page — except one that starts on the selection, which moves it.
    func pointerDragReplacesScrolling(at location: ViewerPointerLocation) -> Bool {
        !isCapturing && selection?.rect.contains(location.point) == true
    }

    func pointerDragBegan(at location: ViewerPointerLocation) {
        guard !isCapturing else { return }
        if let selection, selection.rect.contains(location.point) {
            drag = .moving(from: location.point, rect: selection.rect)
        } else {
            // Anywhere else: a new rectangle, from where the drag began to where it is.
            drag = .drawing(from: location.point)
            highlight(nil)
        }
    }

    func pointerDragMoved(to location: ViewerPointerLocation) {
        switch drag {
        case .moving(let start, let rect):
            selection?.rect = SelectionHandle.moved(rect, dx: location.point.x - start.x, dy: location.point.y - start.y)
            selection?.isAdjusted = true
        case .drawing(let start):
            let rect = SelectionHandle.rect(from: start, to: location.point)
            if selection?.source == .drawn {
                selection?.rect = rect
            } else {
                withAnimation(.smooth(duration: 0.2)) {
                    selection = Selection(rect: rect, source: .drawn, isAdjusted: true)
                }
            }
        case nil:
            break
        }
    }

    func pointerDragEnded() {
        drag = nil
    }

    private func highlight(_ id: Region.ID?) {
        guard id != highlightedRegionID else { return }
        withAnimation(.snappy(duration: 0.25)) { highlightedRegionID = id }
    }

    private func select(_ region: Region) {
        withAnimation(.smooth(duration: 0.3)) {
            selection = Selection(rect: region.rect, source: .region(region.id))
            highlightedRegionID = nil
        }
    }

    // MARK: Without a pointer

    /// Someone is here with the keyboard, VoiceOver or Switch Control.
    func useWithoutPointer() {
        if !isUsedWithoutPointer { isUsedWithoutPointer = true }
    }

    /// Takes a found area up as the selection, to be adjusted: a click on a highlighted one.
    func adjust(_ region: Region) {
        guard !isCapturing else { return }
        selectionRequest += 1
        select(region)
    }

    /// Opens a rectangle in the middle of what is in view: a click on bare page.
    func selectArea() {
        guard !isCapturing else { return }
        selectionRequest += 1
        openSelection(around: viewport?.visibleCenter(below: statusBarHeight) ?? CGPoint(x: 0.5, y: 0.5))
    }

    /// A handle was dragged: `change` is made to the selection as it is now, which another finger may have changed since it was last drawn (`SelectionHandles.onResize`).
    func resizeSelection(_ change: (CGRect) -> CGRect) {
        guard let rect = selection?.rect else { return }
        selection?.rect = change(rect)
        selection?.isAdjusted = true
    }

    // MARK: Capturing

    /// A found area is added as it is. It stays highlighted meanwhile: its button loses the keyboard as soon as it is busy, and would go.
    func capture(_ region: Region) {
        guard !isCapturing else { return }
        highlight(region.id)
        capture(region.rect)
    }

    /// Cuts `rect` out of the picture on screen — as it is shown, turned or not — and stores it: `CaptureService.crop`, then `store`; the review view puts it into the text.
    func capture(_ rect: CGRect) {
        guard !isCapturing, let picture else { return }
        isCapturing = true
        let shown = pictureWarp
        // Where that is on the page as it is: what the capture is remembered by. (Turned, the rectangle is no rectangle on the page; this is the upright one around it.)
        let source = shown.rect(rect, asSeenThrough: .identity, pictureSize: CGSize(width: picture.width, height: picture.height)) ?? rect
        // The way round the picture is that this place was read from — not `page.rotation`, which is ahead of it while a page just rotated is being decoded.
        let rotation = pictureID?.rotation ?? page.rotation
        captureTask = Task {
            defer {
                isCapturing = false
                captureTask = nil
            }
            let crop = await CaptureService.crop(picture, normalizedRect: rect, warp: shown)
            // Called off meanwhile (`cancel()`).
            guard !Task.isCancelled else { return }
            guard let crop else {
                onFailure?(String(localized: "The selected area is too small to capture."))
                return
            }
            // The page may have gone while the picture was being cut — and so may the illustration being recaptured, which then is simply a new one.
            guard page.existsInStore else { return }
            let existing = liveExistingCapture
            // A page rotated since turned the captures it had, and this is not one of them yet.
            let place = NormalizedGeometry.rotated(source, clockwise: page.rotation - rotation)
            let capture = CaptureService.store(crop, rect: place, isDraft: existing?.isDraft ?? false, on: page, replacing: existing)
            onCapture?(capture, existing == nil)
        }
    }
}

// MARK: - Service

/// Cropping and model creation for captures.
nonisolated enum CaptureService {
    static let thumbnailMaxPixelSize = 400

    struct CropResult: Sendable {
        let imageData: Data
        let thumbnailData: Data?
        let pixelSize: CGSize
    }

    /// Crops `rect` (normalized, upper-left origin) out of the displayed page image — turned in space first, if it is shown that way — and encodes it. Off the main actor: the page image can be tens of megapixels.
    @concurrent
    static func crop(_ image: CGImage, normalizedRect rect: CGRect, warp: PictureWarp = .identity) async -> CropResult? {
        let size = CGSize(width: image.width, height: image.height)
        let pixelRect = CGRect(
            x: rect.origin.x * size.width,
            y: rect.origin.y * size.height,
            width: rect.width * size.width,
            height: rect.height * size.height
        ).integral.intersection(CGRect(origin: .zero, size: size))
        guard pixelRect.width >= 4, pixelRect.height >= 4 else { return nil }
        let cropped: CGImage?
        if warp.isIdentity {
            cropped = image.cropping(to: pixelRect)
        } else {
            // The same whole pixels, out of the picture as it is shown.
            let unit = CGRect(x: pixelRect.minX / size.width, y: pixelRect.minY / size.height, width: pixelRect.width / size.width, height: pixelRect.height / size.height)
            cropped = warp.applied(to: image, croppedTo: unit)
        }
        guard let cropped, let data = PlatformImage.encode(cropped, as: .heic, quality: 0.9) else { return nil }
        let thumbnail = PlatformImage.thumbnailData(from: data, maxPixelSize: thumbnailMaxPixelSize, as: .heic, quality: 0.7)
        return CropResult(imageData: data, thumbnailData: thumbnail, pixelSize: CGSize(width: cropped.width, height: cropped.height))
    }

    /// Creates a new capture (or updates `existing`) on `page` from a crop result. Main actor: writes the model context.
    @MainActor
    @discardableResult
    static func store(_ crop: CropResult, rect: CGRect, isDraft: Bool, on page: Page, replacing existing: PageCapture?) -> PageCapture {
        let capture: PageCapture
        let bytesBefore = existing?.storageBytes ?? 0
        if let existing {
            capture = existing
            capture.imageData = crop.imageData
            capture.thumbnailData = crop.thumbnailData
            capture.normalizedRect = rect
            capture.pixelWidth = Int(crop.pixelSize.width)
            capture.pixelHeight = Int(crop.pixelSize.height)
            capture.isDraft = isDraft
            capture.lastModified = Date()
        } else {
            capture = PageCapture(page: page, imageData: crop.imageData, thumbnailData: crop.thumbnailData, normalizedRect: rect, pixelSize: crop.pixelSize, isDraft: isDraft)
            page.modelContext?.insert(capture)
            page.captures?.append(capture)
        }
        page.document?.lastModified = Date()
        page.document?.adjustStorageSize(by: capture.storageBytes - bytesBefore)
        page.modelContext?.saveOrReport()
        return capture
    }

    /// Appends the reference attachment to a page's *stored* text — for captures made on a page that isn't open in the editor. The editor path is `PageTextController.insertCapture`.
    @MainActor
    static func appendAttachmentToStoredText(for capture: PageCapture, on page: Page) {
        guard let id = capture.uuid else { return }
        let text = NSMutableAttributedString(attributedString: page.attributedText)
        InlineAttachments.appendReference(to: id, in: text)
        let updated = NSAttributedString(attributedString: text)
        page.attributedText = updated
        if let document = page.document {
            TextExportCacheService.updateEntry(pageNumber: page.pageNumber, attributedText: updated, encoded: page.richTextData, pageLastModified: page.lastModified, in: document)
        }
        page.modelContext?.saveOrReport()
    }
}

// MARK: - View

/// What a capture session draws over the page: the dimming, the line around every found area and around the selection, and — hit-testable, unlike the rest — the button of the area in question and the selection's handles.
struct ArtworkCaptureOverlay: View {
    let session: ArtworkCaptureSession
    let picture: ProcessedPageImage
    let viewport: ViewerViewport

    /// What has the keyboard, of the buttons on the page.
    private enum KeyboardFocus: Hashable {
        case region(ArtworkCaptureSession.Region.ID)
        case selection
    }

    @FocusState private var keyboardFocus: KeyboardFocus?
    @AccessibilityFocusState private var isSelectionFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled

    var body: some View {
        ZStack {
            if viewport.hasPicture {
                // Turned out of its frame, the picture is dimmed further where it has left it: that part can't be captured.
                PictureDimming(spotlights: spotlights, croppingTo: session.pictureWarp.isIdentity ? nil : viewport.pictureFrame)
                outlines
                accessibilityAreas
                controls
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: picture.contentID) {
            session.viewport = viewport
            await session.look(at: picture)
        }
        .onChange(of: voiceOverEnabled || switchControlEnabled, initial: true) { _, isAssisted in
            if isAssisted { session.useWithoutPointer() }
        }
        .onChange(of: keyboardFocus) { _, focus in
            guard case .region(let id) = focus else { return }
            session.useWithoutPointer()
            // The page may be zoomed in somewhere else.
            if let region = session.offeredRegions.first(where: { $0.id == id }) { viewport.reveal(region.rect, animated: !reduceMotion) }
        }
        .task(id: session.selectionRequest) {
            // Made without the pointer: what was used for it, an area or a button of the status bar, is gone.
            guard session.selectionRequest > 0 else { return }
            // The selection has only just been put there.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            if voiceOverEnabled || switchControlEnabled {
                isSelectionFocused = true
            } else {
                keyboardFocus = .selection
            }
        }
        .onChange(of: ObjectIdentifier(picture.cgImage)) {
            session.use(picture)
        }
    }

    /// The areas left bright: every found area, and the selection.
    private var spotlights: [PictureDimming.Spotlight] {
        var result = session.offeredRegions.map { region in
            PictureDimming.Spotlight(id: AnyHashable(region.id), frame: viewport.frame(of: region.rect), cornerRadius: PictureAreaOutline.cornerRadius)
        }
        if let selection = session.selection {
            result.append(PictureDimming.Spotlight(id: AnyHashable("selection"), frame: viewport.frame(of: selection.rect), cornerRadius: 0))
        }
        return result
    }

    /// The area in question: under the pointer, or with the keyboard on its button.
    private func isHighlighted(_ region: ArtworkCaptureSession.Region) -> Bool {
        session.highlightedRegionID == region.id || keyboardFocus == .region(region.id)
    }

    private var outlines: some View {
        ZStack {
            ForEach(session.offeredRegions) { region in
                PictureAreaOutline(isHighlighted: isHighlighted(region))
                    .placed(over: region.rect, in: viewport)
                    .transition(.opacity)
            }
            if let selection = session.selection {
                PictureAreaOutline(isSelection: true)
                    .placed(over: selection.rect, in: viewport)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// What VoiceOver finds on the page: every found area and the selection, each of which it can add. Views of their own, with nothing to see, so that what is drawn can change without what is found changing with it.
    private var accessibilityAreas: some View {
        let regions = session.offeredRegions
        let hint = session.existingCapture == nil ? Text("Adds this area to the page text as an illustration.") : Text("Replaces the illustration with this area.")
        return ZStack {
            ForEach(Array(regions.enumerated()), id: \.element.id) { index, region in
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel(String(localized: "Artwork \(index + 1) of \(regions.count)", comment: "VoiceOver: one of the pictures found on the page while capturing artwork"))
                    .accessibilityHint(hint)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { session.capture(region) }
                    .accessibilityAction(named: Text("Adjust")) { session.adjust(region) }
                    .placed(over: region.rect, in: viewport)
            }
            if let selection = session.selection {
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel("Selection")
                    .accessibilityValue(sizeText(of: selection.rect))
                    .accessibilityHint(hint)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { session.capture(selection.rect) }
                    .accessibilityFocused($isSelectionFocused)
                    .placed(over: selection.rect, in: viewport)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private func sizeText(of rect: CGRect) -> String {
        let percent = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        return String(localized: "\(Double(rect.width).formatted(percent)) wide, \(Double(rect.height).formatted(percent)) high", comment: "VoiceOver, on the selection rectangle while capturing artwork: its size. The placeholders are percentages of the page’s width and height")
    }

    private var controls: some View {
        ZStack {
            // Every area has its button, all the time, and only the one in question shows it: the keyboard can go to one that can't be seen, but not to one that isn't there. (Tried on macOS 27.4: neither the opacity nor `allowsHitTesting` keeps it away.)
            ForEach(session.offeredRegions) { region in
                let isShown = isHighlighted(region)
                PictureAreaButton(title: session.actionTitle, isBusy: session.isCapturing) {
                    session.capture(region)
                }
                .focused($keyboardFocus, equals: .region(region.id))
                .scaleEffect(isShown || reduceMotion ? 1 : 0.85)
                .opacity(isShown ? 1 : 0)
                .animation(.snappy(duration: 0.25), value: isShown)
                .allowsHitTesting(isShown)
                // Unseen, it would be a second element for an area that has one (`accessibilityAreas`).
                .accessibilityHidden(!isShown)
                .placedAsButton(for: viewport.frame(of: region.rect), in: viewport.visibleFrame)
                .transition(.opacity)
            }
            if let selection = session.selection {
                // Weakly: the handles take the arrow keys, and SwiftUI keeps what does after it has gone (`PageListKeys`).
                SelectionHandles(rect: selection.rect, viewport: viewport) { [weak session] in session?.resizeSelection($0) }
                    .transition(.opacity)
                PictureAreaButton(title: session.actionTitle, isBusy: session.isCapturing) {
                    session.capture(selection.rect)
                }
                .focused($keyboardFocus, equals: .selection)
                .placedAsButton(for: viewport.frame(of: selection.rect), in: viewport.visibleFrame)
                .transition(reduceMotion ? AnyTransition.opacity : .scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The rulers at the viewer's edges, for a capture session. A view of its own, so that it — and not the viewer — is what follows the pointer nearing an edge and a ruler being dragged.
private struct ArtworkCaptureControls: View {
    let session: ArtworkCaptureSession

    var body: some View {
        PerspectiveControls(warp: session.pictureWarp, nearbyEdges: session.pointerEdges) { changed in
            session.setPictureWarp(changed)
        } onHover: { isOnControls in
            session.pointerIsOnControls(isOnControls)
        }
        .disabled(session.isCapturing)
    }
}

// MARK: - Previews

#if DEBUG
/// A drawn page with pictures on it — a photograph of sorts between two paragraphs and a diagram under them — for previews and for the tests of `ArtworkDetector`, which need to know where the pictures are.
enum ArtworkCaptureSamples {
    static let size = CGSize(width: 1700, height: 2200)
    /// Where the two pictures were drawn, as unit rectangles with an upper-left origin.
    static let photograph = CGRect(x: 0.2, y: 0.3, width: 0.6, height: 0.22)
    static let diagram = CGRect(x: 0.12, y: 0.68, width: 0.42, height: 0.2)

    /// Where the page's three paragraphs are set, as unit rectangles with an upper-left origin: the first across the page above the photograph, the second across it below, the third in the narrow column beside the diagram.
    static let textFrames = [
        CGRect(x: 0.12, y: 0.08, width: 0.76, height: 0.19),
        CGRect(x: 0.12, y: 0.55, width: 0.76, height: 0.11),
        CGRect(x: 0.58, y: 0.68, width: 0.3, height: 0.2)
    ]

    /// The type the paragraphs are set in, on a sheet of a given height.
    private static func font(forSheetOfHeight height: CGFloat) -> CTFont {
        CTFontCreateWithName("Times New Roman" as CFString, height / 62, nil)
    }

    private static func attributed(_ text: String, font: CTFont) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.08, alpha: 1)
        ])
    }

    /// The page's three paragraphs — **what is to be read on it**: each is as much of a longer run of words as its frame holds on the scanned page. What the Line Guide's previews and tests give the editor, so that a place in the text is a known line of the page.
    static let paragraphs: [String] = {
        let words = "the river ran on past the willows and the old boathouse where the punts were kept through the long summer and nobody came to ask after them until the leaves had turned".split(separator: " ").map(String.init)
        func run(_ count: Int, from offset: Int) -> String {
            (0..<count).map { words[($0 * 5 + offset) % words.count] }.joined(separator: " ")
        }
        let face = Self.font(forSheetOfHeight: size.height)
        return zip([run(150, from: 0), run(95, from: 7), run(70, from: 3)], textFrames).map { text, unit in
            let frame = CGRect(x: unit.minX * size.width, y: (1 - unit.maxY) * size.height, width: unit.width * size.width, height: unit.height * size.height)
            let set = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed(text, font: face)), CFRange(location: 0, length: 0), CGPath(rect: frame, transform: nil), nil)
            let visible = CTFrameGetVisibleStringRange(set).length
            return (text as NSString).substring(to: visible).trimmingCharacters(in: .whitespaces)
        }
    }()

    /// The paragraphs as a page's text.
    static var text: String { paragraphs.joined(separator: "\n") }

    /// Where a paragraph begins in `text`, in UTF-16 units. Counted, not searched for: the words go round and round, and the second paragraph's are all in the first as well.
    static func location(ofParagraph index: Int) -> Int {
        paragraphs.prefix(index).reduce(0) { $0 + ($1 as NSString).length + 1 }
    }

    /// - Parameter surroundings: draws the page smaller, on a dark desk, lit unevenly — a photograph of the page instead of a scan.
    static func page(photographed surroundings: Bool = false) -> CGImage {
        let width = Int(size.width), height = Int(size.height)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let bounds = CGRect(origin: .zero, size: size)
        context.setFillColor(CGColor(gray: surroundings ? 0.16 : 1, alpha: 1))
        context.fill(bounds)

        // Core Graphics counts from the bottom; the rectangles above from the top.
        func flipped(_ unit: CGRect, in sheet: CGRect) -> CGRect {
            CGRect(x: sheet.minX + unit.minX * sheet.width, y: sheet.minY + (1 - unit.maxY) * sheet.height,
                   width: unit.width * sheet.width, height: unit.height * sheet.height)
        }
        let sheet = surroundings ? bounds.insetBy(dx: 150, dy: 170) : bounds
        if surroundings {
            context.setFillColor(CGColor(gray: 0.93, alpha: 1))
            context.fill(sheet)
        }

        let face = Self.font(forSheetOfHeight: sheet.height)
        for (text, unit) in zip(paragraphs, textFrames) {
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed(text, font: face)), CFRange(location: 0, length: 0), CGPath(rect: flipped(unit, in: sheet), transform: nil), nil)
            CTFrameDraw(frame, context)
        }

        // The photograph: a sky, hills, a sun.
        let photo = flipped(photograph, in: sheet)
        context.saveGState()
        context.clip(to: photo)
        let sky = CGGradient(colorsSpace: nil, colors: [CGColor(red: 0.2, green: 0.36, blue: 0.62, alpha: 1), CGColor(red: 0.85, green: 0.62, blue: 0.4, alpha: 1)] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(sky, start: CGPoint(x: photo.midX, y: photo.maxY), end: CGPoint(x: photo.midX, y: photo.minY), options: [])
        context.setFillColor(CGColor(red: 0.98, green: 0.86, blue: 0.5, alpha: 1))
        context.fillEllipse(in: CGRect(x: photo.minX + photo.width * 0.62, y: photo.minY + photo.height * 0.5, width: photo.height * 0.3, height: photo.height * 0.3))
        context.setFillColor(CGColor(red: 0.16, green: 0.3, blue: 0.2, alpha: 1))
        context.fillEllipse(in: CGRect(x: photo.minX - photo.width * 0.2, y: photo.minY - photo.height * 0.7, width: photo.width * 0.9, height: photo.height * 1.2))
        context.setFillColor(CGColor(red: 0.1, green: 0.22, blue: 0.16, alpha: 1))
        context.fillEllipse(in: CGRect(x: photo.minX + photo.width * 0.4, y: photo.minY - photo.height * 0.8, width: photo.width * 0.9, height: photo.height * 1.15))
        context.restoreGState()

        // The diagram: lines only.
        let figure = flipped(diagram, in: sheet).insetBy(dx: 6, dy: 6)
        context.setStrokeColor(CGColor(gray: 0.1, alpha: 1))
        context.setLineWidth(4)
        context.stroke(figure)
        context.strokeEllipse(in: CGRect(x: figure.minX + figure.width * 0.1, y: figure.minY + figure.height * 0.2, width: figure.height * 0.6, height: figure.height * 0.6))
        context.strokeEllipse(in: CGRect(x: figure.maxX - figure.width * 0.1 - figure.height * 0.6, y: figure.minY + figure.height * 0.2, width: figure.height * 0.6, height: figure.height * 0.6))
        context.move(to: CGPoint(x: figure.minX + figure.width * 0.1 + figure.height * 0.6, y: figure.midY))
        context.addLine(to: CGPoint(x: figure.maxX - figure.width * 0.1 - figure.height * 0.6, y: figure.midY))
        for step in 1..<6 {
            let x = figure.minX + figure.width * CGFloat(step) / 6
            context.move(to: CGPoint(x: x, y: figure.minY))
            context.addLine(to: CGPoint(x: x, y: figure.minY + figure.height * 0.12))
        }
        context.strokePath()

        if surroundings {
            // Light falling off toward one corner.
            let shade = CGGradient(colorsSpace: nil, colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.22)] as CFArray, locations: [0, 1])!
            context.drawLinearGradient(shade, start: CGPoint(x: bounds.minX, y: bounds.maxY), end: CGPoint(x: bounds.maxX, y: bounds.minY), options: [])
        }
        return context.makeImage()!
    }

    /// A project of one such page.
    static func makeProject(in container: ModelContainer) -> Document {
        let document = Document(name: "The River Bank", totalPages: 1)
        container.mainContext.insert(document)
        let data = PlatformImage.encode(page(), as: .jpeg, quality: 0.9)
        let page = Page(pageNumber: 1, text: "The river ran on past the willows.", imageData: data, originalFileName: "page1.jpg")
        page.thumbnailData = PlatformImage.thumbnailData(from: data, maxPixelSize: 400, as: .jpeg, quality: 0.7)
        page.document = document
        document.pages = [page]
        try? container.mainContext.save()
        return document
    }
}

/// The viewer with a capture session over it and the status bar on top, as the review view shows them.
private struct ArtworkCapturePreview: View {
    enum Stage {
        case found, highlighted, selected
        /// The picture turned in space, with a selection on it.
        case turned
    }

    let document: Document
    let stage: Stage

    @State private var navigationState = NavigationState()
    @State private var session: ArtworkCaptureSession?

    var body: some View {
        ImageViewer(navigationState: navigationState, overlay: session)
            .overlay(alignment: .top) {
                if let status = session?.status {
                    ReviewStatusBar(status: status).padding(.top, 12)
                }
            }
            .task {
                navigationState.setupNavigation(for: document)
                guard let page = navigationState.currentPage else { return }
                let session = ArtworkCaptureSession(page: page)
                withAnimation { self.session = session }
                guard stage != .found else { return }
                // What the pointer would do, once the pictures have been found.
                while session.isLooking { try? await Task.sleep(for: .milliseconds(100)) }
                guard let region = session.regions.first else { return }
                let location = ViewerPointerLocation(point: CGPoint(x: region.rect.midX, y: region.rect.midY), pictureSize: CGSize(width: 500, height: 650))
                session.pointerMoved(to: location)
                if stage == .selected || stage == .turned { session.pointerTapped(at: location) }
                if stage == .turned {
                    session.setPictureWarp(PictureWarp(straighten: 7, vertical: 12, horizontal: -6))
                    // The pointer in the viewer's bottom right corner, near both of the Mac's capsules.
                    let visible = CGRect(x: 0, y: 0, width: 760, height: 820)
                    session.pointerMoved(to: ViewerPointerLocation(point: CGPoint(x: 1.2, y: 1.1), pictureSize: CGSize(width: 500, height: 650), viewPoint: CGPoint(x: 750, y: 810), visibleFrame: visible))
                }
            }
    }
}

#Preview("Capturing artwork") {
    let container = previewContainer()
    ArtworkCapturePreview(document: ArtworkCaptureSamples.makeProject(in: container), stage: .found)
        .modelContainer(container)
        #if os(macOS)
        .frame(width: 760, height: 820)
        #endif
}

#Preview("Capturing artwork — under the pointer") {
    let container = previewContainer()
    ArtworkCapturePreview(document: ArtworkCaptureSamples.makeProject(in: container), stage: .highlighted)
        .modelContainer(container)
        #if os(macOS)
        .frame(width: 760, height: 820)
        #endif
}

#Preview("Capturing artwork — a selection") {
    let container = previewContainer()
    ArtworkCapturePreview(document: ArtworkCaptureSamples.makeProject(in: container), stage: .selected)
        .modelContainer(container)
        #if os(macOS)
        .frame(width: 760, height: 820)
        #endif
}

#Preview("Capturing artwork — perspective") {
    let container = previewContainer()
    ArtworkCapturePreview(document: ArtworkCaptureSamples.makeProject(in: container), stage: .turned)
        .modelContainer(container)
        #if os(macOS)
        .frame(width: 760, height: 820)
        #endif
}
#endif

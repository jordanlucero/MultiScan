//
//  ViewerOverlayTests.swift
//  MultiScanTests
//
//  What the Mac's scroll view tells whatever is drawn on top of the page (`ReviewOverlay.swift`): where the picture is (`ViewerViewport`) and what the pointer does over it (`ViewerPointerResponder`). The scroll view sits in a window far off every screen and is sent the mouse events a person's pointer would make — so this is the real tracking, click and drag code, without anyone at the pointer.
//
//  And what it does with a picture an overlay wants shown turned in space (`PictureWarp`): a held, additive animation on the picture's layer and nothing else; going back as an animation of its own; and — through the SwiftUI wrapper — a change made in a SwiftUI animation arriving as one.
//
//  And the two things added for an overlay that stays up while the page is read (the Line Guide): a responder that claims nothing of the viewer's leaves a click alone and a double click zooming, while still getting its drags; and a part of the picture asked for is scrolled into view (`ViewerScrolling`) — not moved when it already is.
//
//  And the viewer's own: a Control-click asks for the context menu and is no click; a small picture after a large scan is fitted. And the controls drawn over the picture (`SelectionHandles`, `RulerSlider`): a drag that was taken away leaves nothing behind for the next one, and a handle leaves alone the edge another finger is dragging.
//
//  The window has to be ordered in (not activated): a gesture recognizer of a window that isn't gets no events from `sendEvent` — checked with the viewer's own double-click, which zoomed only once the window was.
//
//  The iOS scroll view's side of this was checked by hand in the simulator (taps, a handle drag, a drag on the selection); there is no way to send a `UITouch` from a test.
//

#if os(macOS)
import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI
import Testing
@testable import MultiScan

/// What a SwiftUI view gives the viewer to show: the perspective, changed by the test.
@Observable
private final class WarpSource {
    var warp = PictureWarp(straighten: 8)
}

private struct WarpedViewer: View {
    let source: WarpSource
    let image: ProcessedPageImage
    let controller: ImageZoomController

    var body: some View {
        ZoomableImageView(image: image, controller: controller, warp: source.warp)
    }
}

/// A ruler along the top of a 400 × 500 window, and a selection's handles on a picture that fills the rest.
@Observable
private final class ControlsModel {
    var angle = 0.0
    var selection = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
    var isDisabled = false
    /// Done just before a handle's change is made: what another finger, on another handle, does in the same event.
    @ObservationIgnored var beforeResize: () -> Void = {}
    @ObservationIgnored let viewport = ViewerViewport()

    init() {
        viewport.report(pictureFrame: CGRect(x: 0, y: 100, width: 400, height: 400), visibleFrame: CGRect(x: 0, y: 0, width: 400, height: 500))
    }
}

private struct ControlsView: View {
    @Bindable var model: ControlsModel

    var body: some View {
        VStack(spacing: 0) {
            RulerSlider(value: $model.angle, range: -45...45, title: "Straighten", showsTitle: false)
                .frame(height: 100)
            Color.clear
        }
        .overlay {
            SelectionHandles(rect: model.selection, viewport: model.viewport) { change in
                model.beforeResize()
                model.selection = change(model.selection)
            }
        }
        .frame(width: 400, height: 500)
        .disabled(model.isDisabled)
    }
}

/// One test at a time: AppKit follows one mouse, and a test that waits with its button down upsets the clicks another sends meanwhile.
@Suite("Viewer overlay plumbing (Mac)", .serialized)
struct ViewerOverlayTests {
    /// Writes down what the scroll view reports.
    private final class Recorder: ViewerPointerResponder {
        var moves: [ViewerPointerLocation?] = []
        var taps: [ViewerPointerLocation] = []
        var dragStart: ViewerPointerLocation?
        var dragMoves: [ViewerPointerLocation] = []
        var dragEnded = false
        var menuRequests: [ViewerPointerLocation] = []

        /// Asked for when a context menu is being put together. There is nothing to put in it, so none opens (and holds up the test).
        func pointerMenuItems(at location: ViewerPointerLocation) -> [ViewerMenuItem] {
            menuRequests.append(location)
            return []
        }
        func pointerMoved(to location: ViewerPointerLocation?) { moves.append(location) }
        func pointerTapped(at location: ViewerPointerLocation) { taps.append(location) }
        func pointerDragReplacesScrolling(at location: ViewerPointerLocation) -> Bool { true }
        func pointerDragBegan(at location: ViewerPointerLocation) { dragStart = location }
        func pointerDragMoved(to location: ViewerPointerLocation) { dragMoves.append(location) }
        func pointerDragEnded() { dragEnded = true }
    }

    /// An 800 × 600 viewer showing a 400 × 200 picture: fitted, it is 800 × 400, with 100 points of the viewer above and below it.
    private struct Stage {
        let window: NSWindow
        let scrollView: MacZoomableScrollView
        let viewport = ViewerViewport()
        let recorder = Recorder()

        init() throws {
            let context = try #require(CGContext(
                data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let image = try #require(context.makeImage())

            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            scrollView = MacZoomableScrollView()
            scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            window.contentView?.addSubview(scrollView)
            scrollView.viewport = viewport
            scrollView.setImage(image, contentID: .init(pageID: nil, rotation: 0, crop: nil))
            scrollView.layoutSubtreeIfNeeded()
            // In the window list, where its gesture recognizers get events — and nowhere near a screen. Never made key or activated.
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
        }

        func close() {
            window.orderOut(nil)
        }

        /// A mouse event at a place in the window (AppKit's coordinates: from the lower-left corner).
        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1
            ))
        }
    }

    /// Lets the run loop turn: a gesture recognizer's action is sent from there, not from inside `sendEvent`.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    private func isClose(_ a: CGPoint, _ b: CGPoint, within tolerance: CGFloat = 0.002) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
    }

    @Test func thePicturesFrameIsReportedFromTheUpperLeftCorner() throws {
        let stage = try Stage()
        defer { stage.close() }
        #expect(stage.viewport.hasPicture)
        let frame = stage.viewport.pictureFrame
        #expect(abs(frame.minX) < 0.5 && abs(frame.minY - 100) < 0.5)
        #expect(abs(frame.width - 800) < 0.5 && abs(frame.height - 400) < 0.5)
        // The upper quarter of the picture's left half, as an overlay would place something on it.
        let area = stage.viewport.frame(of: CGRect(x: 0, y: 0, width: 0.5, height: 0.25))
        #expect(abs(area.minY - 100) < 0.5 && abs(area.height - 100) < 0.5 && abs(area.width - 400) < 0.5)

        // Zoomed in, the picture is larger than the viewer and the report follows.
        stage.scrollView.magnification = 4
        stage.scrollView.layoutSubtreeIfNeeded()
        #expect(abs(stage.viewport.pictureFrame.width - 1600) < 1)
    }

    @Test func hoveringIsReportedAsAPlaceOnThePicture() throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.scrollView.pointerResponder = stage.recorder
        stage.recorder.moves = []

        // A quarter of the way across, a quarter of the way down the picture: 100 points below its top edge, which is 500 points up the window.
        stage.scrollView.mouseMoved(with: try stage.event(.mouseMoved, x: 200, y: 400, clickCount: 0))
        let reported = try #require(stage.recorder.moves.last)
        let location = try #require(reported)
        #expect(isClose(location.point, CGPoint(x: 0.25, y: 0.25)))
        #expect(abs(location.pictureSize.width - 800) < 0.5 && abs(location.pictureSize.height - 400) < 0.5)
        #expect(location.isOnPicture)

        // Beside the picture (in the viewer, above it): a place off the picture, for the overlay to ignore.
        stage.scrollView.mouseMoved(with: try stage.event(.mouseMoved, x: 200, y: 560, clickCount: 0))
        let beside = try #require(stage.recorder.moves.last)
        #expect(beside?.isOnPicture == false)

        // Out of the viewer altogether.
        stage.scrollView.mouseExited(with: try stage.event(.mouseMoved, x: 900, y: 400, clickCount: 0))
        let afterLeaving = try #require(stage.recorder.moves.last)
        #expect(afterLeaving == nil)
    }

    @Test func nothingIsReportedWithoutAnOverlay() throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.scrollView.pointerResponder = stage.recorder
        stage.scrollView.pointerResponder = nil
        stage.recorder.moves = []

        stage.scrollView.mouseMoved(with: try stage.event(.mouseMoved, x: 200, y: 400, clickCount: 0))
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 200, y: 400))
        #expect(stage.recorder.moves.isEmpty && stage.recorder.taps.isEmpty)
    }

    @Test func aClickIsReportedWhereItWasMade() async throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.scrollView.pointerResponder = stage.recorder

        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 600, y: 200))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 600, y: 200))
        await settle()
        // Three quarters across, three quarters down.
        let tap = try #require(stage.recorder.taps.first)
        #expect(stage.recorder.taps.count == 1)
        #expect(isClose(tap.point, CGPoint(x: 0.75, y: 0.75)))
        #expect(stage.recorder.dragStart == nil)
    }

    @Test func aControlClickAsksForTheMenuAndIsNoClick() async throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.scrollView.pointerResponder = stage.recorder

        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 600, y: 200, modifiers: .control))
        for step in 1...8 {
            stage.window.sendEvent(try stage.event(.leftMouseDragged, x: 600 + CGFloat(step) * 10, y: 200, modifiers: .control))
        }
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 680, y: 200, modifiers: .control))
        await settle()
        let request = try #require(stage.recorder.menuRequests.first)
        #expect(isClose(request.point, CGPoint(x: 0.75, y: 0.75)))
        #expect(stage.recorder.taps.isEmpty && stage.recorder.dragStart == nil)

        // A right-click asks the same way.
        stage.recorder.menuRequests = []
        stage.window.sendEvent(try stage.event(.rightMouseDown, x: 600, y: 200))
        stage.window.sendEvent(try stage.event(.rightMouseUp, x: 600, y: 200))
        await settle()
        #expect(stage.recorder.menuRequests.count == 1)
    }

    @Test func theMenuCapturesWhereItWasOpened() throws {
        let stage = try Stage()
        defer { stage.close() }
        var captured: CGPoint?
        stage.scrollView.onCaptureArtwork = { captured = $0 }

        let menu = try #require(stage.scrollView.menu(for: try stage.event(.leftMouseDown, x: 600, y: 200, modifiers: .control)))
        #expect(menu.items.map(\.title) == [String(localized: "Capture Artwork Here…")])
        menu.performActionForItem(at: 0)
        #expect(isClose(try #require(captured), CGPoint(x: 0.75, y: 0.75)))

        // An overlay that is a mode of the page: the viewer's own item isn't offered.
        stage.scrollView.pointerResponder = stage.recorder
        #expect(stage.scrollView.menu(for: try stage.event(.leftMouseDown, x: 600, y: 200, modifiers: .control)) == nil)
    }

    @Test func aSmallPictureAfterALargeScanIsFitted() throws {
        let stage = try Stage()
        defer { stage.close() }
        func show(_ width: Int, _ height: Int, rotation: Int) throws {
            let context = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            stage.scrollView.setImage(try #require(context.makeImage()), contentID: .init(pageID: nil, rotation: rotation, crop: nil))
        }
        // Fitted, the first is a tenth of its size and the second ten times: the smallest zoom of the second is above the largest of the first, which AppKit doesn't put up with.
        try show(8000, 6000, rotation: 90)
        #expect(abs(stage.scrollView.magnification - 0.1) < 0.001)
        try show(80, 60, rotation: 180)
        #expect(abs(stage.scrollView.magnification - 10) < 0.001)
        #expect(stage.scrollView.maxMagnification > stage.scrollView.minMagnification)
        // And back.
        try show(8000, 6000, rotation: 270)
        #expect(abs(stage.scrollView.magnification - 0.1) < 0.001)
        #expect(abs(stage.scrollView.maxMagnification - 1) < 0.001)
    }

    @Test func aDragBeginsWhereTheButtonWentDown() async throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.scrollView.pointerResponder = stage.recorder

        // From the middle of the picture, right and down by 200 points each way, in steps as a hand would.
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 400, y: 300))
        for step in 1...10 {
            stage.window.sendEvent(try stage.event(.leftMouseDragged, x: 400 + CGFloat(step) * 20, y: 300 - CGFloat(step) * 20))
        }
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 600, y: 100))
        await settle()

        // The pan is recognized a few points in; what is reported as its beginning is where the button went down.
        let start = try #require(stage.recorder.dragStart)
        #expect(isClose(start.point, CGPoint(x: 0.5, y: 0.5)))
        let last = try #require(stage.recorder.dragMoves.last)
        #expect(isClose(last.point, CGPoint(x: 0.75, y: 1.0)))
        #expect(stage.recorder.dragEnded)
        // A drag is not a click.
        #expect(stage.recorder.taps.isEmpty)
    }

    @Test func theCaptureSessionFollowsTheRealEvents() async throws {
        // The same events, into the overlay that uses them: hovering over a found picture highlights it, a click takes it up, a drag on it moves it.
        let container = Fixtures.container()
        let document = Fixtures.makeProject(texts: ["one"], in: container.mainContext)
        let page = try #require(Fixtures.sortedPages(of: document).first)
        let session = ArtworkCaptureSession(page: page)
        session.show([CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)])

        let stage = try Stage()
        defer { stage.close() }
        stage.scrollView.pointerResponder = session

        // (0.25, 0.25) on the picture.
        stage.scrollView.mouseMoved(with: try stage.event(.mouseMoved, x: 200, y: 400, clickCount: 0))
        #expect(session.highlightedRegion != nil)

        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 200, y: 400))
        await settle()
        #expect(session.selection?.rect == CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3))

        // Dragged 80 points right (a tenth of the picture's width) and 40 down (a tenth of its height).
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400))
        for step in 1...8 {
            stage.window.sendEvent(try stage.event(.leftMouseDragged, x: 200 + CGFloat(step) * 10, y: 400 - CGFloat(step) * 5))
        }
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 280, y: 360))
        await settle()
        let moved = try #require(session.selection).rect
        #expect(abs(moved.minX - 0.2) < 0.005 && abs(moved.minY - 0.2) < 0.005)
        #expect(abs(moved.width - 0.3) < 0.0001 && abs(moved.height - 0.3) < 0.0001)
    }

    // MARK: The controls over the picture

    /// `ControlsView` in a window of its own.
    private func controlsWindow(for model: ControlsModel) async -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ControlsView(model: model))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        await settle()
        return window
    }

    /// A mouse event at a place in that window, counted from its upper-left corner.
    private func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, to window: NSWindow) async throws {
        window.sendEvent(try #require(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 500 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        )))
        await settle()
    }

    /// Two fingers on two handles arrive in one event, so that each handle reports before the other's change has been drawn. A Mac has one pointer: the other finger is played by the model.
    @Test func aHandleLeavesTheEdgeAnotherFingerIsDragging() async throws {
        let model = ControlsModel()
        let window = await controlsWindow(for: model)
        defer { window.orderOut(nil) }

        // The right handle goes 40 points (a tenth of the picture) to the right, while the left edge goes as far to the left.
        try await send(.leftMouseDown, 240, 260, to: window)
        for step in 1...5 {
            model.beforeResize = {
                let edge = 0.2 - 0.02 * CGFloat(step)
                model.selection = CGRect(x: edge, y: 0.2, width: model.selection.maxX - edge, height: 0.4)
            }
            try await send(.leftMouseDragged, 240 + 8 * CGFloat(step), 260, to: window)
        }
        try await send(.leftMouseUp, 280, 260, to: window)
        #expect(abs(model.selection.minX - 0.1) < 0.001, "\(model.selection)")
        #expect(abs(model.selection.maxX - 0.7) < 0.005, "\(model.selection)")
    }

    @Test func aDragTakenAwayLeavesNothingForTheNextOne() async throws {
        let model = ControlsModel()
        let window = await controlsWindow(for: model)
        defer { window.orderOut(nil) }

        /// Sideways from a place in the window, counted from its upper-left corner. `takenAway`: the controls are disabled before the button comes up, which ends the gesture without its ending being reported — as the system does on a touch screen.
        func drag(x: CGFloat, y: CGFloat, by distance: CGFloat, takenAway: Bool = false) async throws {
            try await send(.leftMouseDown, x, y, to: window)
            for step in 1...5 { try await send(.leftMouseDragged, x + distance * CGFloat(step) / 5, y, to: window) }
            if takenAway {
                model.isDisabled = true
                await settle()
            }
            try await send(.leftMouseUp, x + distance, y, to: window)
            model.isDisabled = false
            await settle()
        }

        // The ruler: put elsewhere after the drag that was taken away, and dragged a little from there.
        try await drag(x: 150, y: 50, by: 50, takenAway: true)
        try #require(model.angle != 0, "the ruler was not dragged")
        model.angle = 20
        await settle()
        try await drag(x: 150, y: 50, by: 5)
        #expect(abs(model.angle - 19) < 0.2, "\(model.angle)")

        // The handle on the selection's right side, the same way.
        try await drag(x: 240, y: 260, by: 40, takenAway: true)
        try #require(model.selection.width > 0.45, "the handle was not dragged")
        model.selection = CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.4)
        await settle()
        try await drag(x: 120, y: 260, by: 4)
        #expect(abs(model.selection.minX - 0.1) < 0.001 && abs(model.selection.width - 0.21) < 0.005, "\(model.selection)")
    }

    // MARK: Perspective

    private static let warpKey = "pictureWarp"

    @Test func thePointersPlaceInTheViewerIsReportedToo() throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.scrollView.pointerResponder = stage.recorder
        stage.recorder.moves = []

        // 200 points from the left, 400 up the window: 200 from the top of an 600-point viewer.
        stage.scrollView.mouseMoved(with: try stage.event(.mouseMoved, x: 200, y: 400, clickCount: 0))
        let reported = try #require(stage.recorder.moves.last)
        let location = try #require(reported)
        let inViewer = try #require(location.viewPoint)
        #expect(isClose(inViewer, CGPoint(x: 200, y: 200), within: 0.5))
        #expect(location.visibleFrame == CGRect(x: 0, y: 0, width: 800, height: 600))
        // Near the bottom edge: where the rulers come out.
        stage.scrollView.mouseMoved(with: try stage.event(.mouseMoved, x: 400, y: 20, clickCount: 0))
        let nearTheBottom = try #require(stage.recorder.moves.last)
        #expect(PerspectiveControls.edges(near: nearTheBottom) == .bottom)
    }

    @Test func aTurnedPictureIsALayerAnimationAndNothingElse() throws {
        let stage = try Stage()
        defer { stage.close() }
        let layer = try #require(stage.scrollView.documentView?.layer)
        let magnification = stage.scrollView.magnification
        let frame = stage.viewport.pictureFrame
        #expect(layer.animation(forKey: Self.warpKey) == nil)

        let warp = PictureWarp(straighten: 5, vertical: 10)
        stage.scrollView.showWarp(warp, animated: false)
        let held = try #require(layer.animation(forKey: Self.warpKey) as? CABasicAnimation)
        // Applied on top of whatever the layer's own transform is, and held: the layer itself is not touched.
        #expect(held.isAdditive && !held.isRemovedOnCompletion && held.fillMode == .forwards)
        let shown = try #require(held.toValue as? NSValue).caTransform3DValue
        // The picture is 400 × 200 pixels, and an AppKit layer counts up from its corner.
        #expect(CATransform3DEqualToTransform(shown, warp.layerTransform(size: CGSize(width: 400, height: 200), anchor: .zero, yRunsUp: true)))
        #expect(CATransform3DIsIdentity(layer.transform))
        // Zoom and the picture's frame are what they were: an overlay still places things by them.
        #expect(stage.scrollView.magnification == magnification)
        stage.scrollView.layoutSubtreeIfNeeded()
        #expect(stage.viewport.pictureFrame == frame)

        // Another ruler position replaces it; none takes it away.
        stage.scrollView.showWarp(PictureWarp(straighten: 6, vertical: 10), animated: false)
        #expect(layer.animation(forKey: Self.warpKey) is CABasicAnimation)
        stage.scrollView.showWarp(.identity, animated: false)
        #expect(layer.animation(forKey: Self.warpKey) == nil)
    }

    @Test func thePictureTurnsBackInOneMotion() async throws {
        let stage = try Stage()
        defer { stage.close() }
        let layer = try #require(stage.scrollView.documentView?.layer)
        let warp = PictureWarp(straighten: 9, horizontal: -12)
        stage.scrollView.showWarp(warp, animated: false)

        stage.scrollView.showWarp(.identity, animated: true)
        let back = try #require(layer.animation(forKey: Self.warpKey) as? CAKeyframeAnimation)
        #expect(back.isAdditive)
        #expect(back.duration == PictureWarpPresenter.duration)
        // From where the picture was to where it belongs, by way of the positions in between — not two shapes for Core Animation to blend.
        let steps = try #require(back.values as? [NSValue]).map(\.caTransform3DValue)
        try #require(steps.count > 20)
        #expect(CATransform3DEqualToTransform(steps[0], warp.layerTransform(size: CGSize(width: 400, height: 200), anchor: .zero, yRunsUp: true)))
        #expect(CATransform3DIsIdentity(steps[steps.count - 1]))
        let halfway = warp.interpolated(to: .identity, progress: 0.5).layerTransform(size: CGSize(width: 400, height: 200), anchor: .zero, yRunsUp: true)
        #expect(CATransform3DEqualToTransform(steps[steps.count / 2], halfway))

        // Arrived, nothing is left on the layer.
        for _ in 0..<40 where layer.animation(forKey: Self.warpKey) != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(layer.animation(forKey: Self.warpKey) == nil)
    }

    @Test func anotherBitmapKeepsThePictureTurned() throws {
        let stage = try Stage()
        defer { stage.close() }
        let warp = PictureWarp(vertical: 14)
        stage.scrollView.showWarp(warp, animated: false)

        // Twice the size, as another page's picture would be: the same turn is another transform.
        let context = try #require(CGContext(
            data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        stage.scrollView.setImage(try #require(context.makeImage()), contentID: .init(pageID: nil, rotation: 90, crop: nil))
        let layer = try #require(stage.scrollView.documentView?.layer)
        let held = try #require(layer.animation(forKey: Self.warpKey) as? CABasicAnimation)
        let shown = try #require(held.toValue as? NSValue).caTransform3DValue
        #expect(CATransform3DEqualToTransform(shown, warp.layerTransform(size: CGSize(width: 800, height: 400), anchor: .zero, yRunsUp: true)))
    }

    @Test func aChangeMadeInASwiftUIAnimationIsAnimatedHere() async throws {
        let context = try #require(CGContext(
            data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = ProcessedPageImage(cgImage: try #require(context.makeImage()), contentID: .init(pageID: nil, rotation: 0, crop: nil))
        let source = WarpSource()
        let hosting = NSHostingView(rootView: WarpedViewer(source: source, image: image, controller: ImageZoomController()))
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        hosting.layoutSubtreeIfNeeded()
        await settle()

        func scrollView(in view: NSView) -> MacZoomableScrollView? {
            if let found = view as? MacZoomableScrollView { return found }
            for subview in view.subviews {
                if let found = scrollView(in: subview) { return found }
            }
            return nil
        }
        let viewer = try #require(scrollView(in: hosting))
        let layer = try #require(viewer.documentView?.layer)
        // What the view started with is simply there.
        #expect(layer.animation(forKey: Self.warpKey) is CABasicAnimation)

        // A ruler being dragged: no animation asked for, none made.
        source.warp = PictureWarp(straighten: 9)
        await settle()
        #expect(layer.animation(forKey: Self.warpKey) is CABasicAnimation)

        // The overlay ending — the review view takes it down in an animation — turns the picture back as one.
        withAnimation(.smooth(duration: 0.3)) { source.warp = .identity }
        await settle()
        #expect(layer.animation(forKey: Self.warpKey) is CAKeyframeAnimation)
    }

    // MARK: An overlay that leaves the viewer its own (the Line Guide)

    /// A responder that wants drags on something of its own and nothing else of the viewer's.
    private final class Bystander: ViewerPointerResponder {
        var taps = 0
        var dragStart: ViewerPointerLocation?
        var moves = 0

        var pointerClaims: ViewerPointerClaims { [] }
        func pointerMoved(to location: ViewerPointerLocation?) { moves += 1 }
        func pointerTapped(at location: ViewerPointerLocation) { taps += 1 }
        func pointerDragReplacesScrolling(at location: ViewerPointerLocation) -> Bool { true }
        func pointerDragBegan(at location: ViewerPointerLocation) { dragStart = location }
        func pointerDragMoved(to location: ViewerPointerLocation) {}
        func pointerDragEnded() {}
    }

    @Test func aResponderThatClaimsNothingLeavesClicksToTheViewer() async throws {
        let stage = try Stage()
        defer { stage.close() }
        let bystander = Bystander()
        stage.scrollView.pointerResponder = bystander
        let fit = stage.scrollView.magnification

        // A click is nobody's.
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 200, y: 400))
        await settle()
        #expect(bystander.taps == 0)

        // A double click still zooms, as it does with no overlay at all.
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 200, y: 400))
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400, clickCount: 2))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 200, y: 400, clickCount: 2))
        await settle()
        #expect(stage.scrollView.magnification > fit * 2)
        #expect(bystander.taps == 0)

        // Hovering and a drag are still the responder's.
        stage.scrollView.mouseMoved(with: try stage.event(.mouseMoved, x: 300, y: 300, clickCount: 0))
        #expect(bystander.moves > 0)
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 300, y: 300))
        stage.window.sendEvent(try stage.event(.leftMouseDragged, x: 320, y: 280))
        stage.window.sendEvent(try stage.event(.leftMouseDragged, x: 360, y: 240))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 360, y: 240))
        await settle()
        #expect(bystander.dragStart != nil)

        // The one that claims everything (the default) takes the click, and the double click with it.
        stage.scrollView.pointerResponder = stage.recorder
        let zoomed = stage.scrollView.magnification
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 200, y: 400))
        stage.window.sendEvent(try stage.event(.leftMouseDown, x: 200, y: 400, clickCount: 2))
        stage.window.sendEvent(try stage.event(.leftMouseUp, x: 200, y: 400, clickCount: 2))
        await settle()
        #expect(stage.scrollView.magnification == zoomed)
        #expect(!stage.recorder.taps.isEmpty)
    }

    @Test func aPartOfThePictureIsScrolledIntoView() async throws {
        let stage = try Stage()
        defer { stage.close() }
        // Four times the fit: the picture is 3200 × 1600 in a viewer of 800 × 600, and most of it is out of view.
        stage.scrollView.magnification = stage.scrollView.magnification * 4
        stage.scrollView.layoutSubtreeIfNeeded()
        #expect(stage.viewport.scroller === stage.scrollView)

        func isInView(_ rect: CGRect) -> Bool {
            let frame = stage.viewport.frame(of: rect)
            return stage.viewport.visibleFrame.insetBy(dx: -1, dy: -1).contains(frame)
        }

        // A line halfway down the page, at its right.
        let far = CGRect(x: 0.7, y: 0.5, width: 0.2, height: 0.03)
        // Scrolled to the top left first, so that it is certainly not in view.
        stage.viewport.reveal(CGRect(x: 0, y: 0, width: 0.05, height: 0.05), animated: false)
        #expect(!isInView(far))
        stage.viewport.reveal(far, animated: false)
        #expect(isInView(far))
        // Out of view below, it comes to rest a little above the middle of the viewer — the lines after it are in view too.
        let rested = stage.viewport.frame(of: far)
        #expect(abs(rested.midY - stage.viewport.visibleFrame.height * ViewerReveal.restingHeight) < 2, "\(rested)")

        // The page's last line can't be brought that far up: the page is scrolled to its end, and no further.
        let last = CGRect(x: 0.1, y: 0.95, width: 0.2, height: 0.03)
        stage.viewport.reveal(last, animated: false)
        #expect(isInView(last))
        #expect(abs(stage.viewport.pictureFrame.maxY - stage.viewport.visibleFrame.maxY) < 1, "\(stage.viewport.pictureFrame)")
        stage.viewport.reveal(far, animated: false)

        // In view: asking again moves nothing.
        let before = stage.viewport.pictureFrame
        stage.viewport.reveal(far, animated: false)
        #expect(stage.viewport.pictureFrame == before)

        // Animated, it ends in the same kind of place — and what is drawn over the picture has been told where that is at once.
        let near = CGRect(x: 0.05, y: 0.1, width: 0.2, height: 0.03)
        stage.viewport.reveal(near, animated: true)
        #expect(isInView(near))
        await settle()
        #expect(isInView(near))

        // Longer than the viewer is wide: from its beginning.
        let long = CGRect(x: 0.3, y: 0.3, width: 0.5, height: 0.03)
        stage.viewport.reveal(long, animated: false)
        #expect(abs(stage.viewport.frame(of: long).minX - stage.viewport.visibleFrame.minX) < 1)

        // At fit there is nowhere to scroll to, and nothing is.
        stage.scrollView.zoomToFit()
        await settle()
        let fitted = stage.viewport.pictureFrame
        stage.viewport.reveal(far, animated: false)
        #expect(stage.viewport.pictureFrame == fitted)
    }

    /// The keys are given to the scroll view itself. Whether Tab gets there depends on the system's Keyboard Navigation setting.
    @Test func aZoomedPictureIsMovedWithTheKeyboard() throws {
        let stage = try Stage()
        defer { stage.close() }
        // Fitted, there is nothing to move, and nothing takes the keyboard.
        #expect(!stage.scrollView.acceptsFirstResponder)

        // 3200 × 1600 in a viewer of 800 × 600, from the page's upper left corner.
        stage.scrollView.magnification = stage.scrollView.magnification * 4
        stage.scrollView.layoutSubtreeIfNeeded()
        stage.viewport.reveal(CGRect(x: 0, y: 0, width: 0.05, height: 0.05), animated: false)
        // What a click goes by: it leaves the keyboard with the text.
        #expect(!stage.scrollView.needsPanelToBecomeKey)

        func press(_ key: NSEvent.SpecialKey) throws {
            let characters = String(key.unicodeScalar)
            stage.scrollView.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: stage.window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0
            )))
        }
        var frame: CGRect { stage.viewport.pictureFrame }

        try press(.home)
        #expect(abs(frame.minY) < 1, "\(frame)")
        try press(.downArrow)
        #expect(frame.minY < -10 && frame.minY > -200, "\(frame)")
        try press(.upArrow)
        #expect(abs(frame.minY) < 1, "\(frame)")
        // Most of what was in view, and not all of it.
        try press(.pageDown)
        #expect(frame.minY < -400 && frame.minY > -600, "\(frame)")
        try press(.end)
        #expect(abs(frame.maxY - 600) < 1, "\(frame)")

        let left = frame.minX
        try press(.rightArrow)
        #expect(frame.minX < left - 10, "\(frame)")
        // An assistive technology's page to the side.
        let before = frame.minX
        stage.scrollView.scrollByPage(toward: .trailing)
        #expect(frame.minX < before - 500 && frame.minX > before - 800, "\(frame)")
        stage.scrollView.scrollByPage(toward: .leading)
        #expect(abs(frame.minX - before) < 1, "\(frame)")
    }
}
#endif

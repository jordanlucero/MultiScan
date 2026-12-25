// Platform-native zoomable image view using NSScrollView (macOS) / UIScrollView (iOS).
//
// All fit-to-window logic lives inside the platform view's layout pass, so the image
// tracks sidebar/inspector/window resizes synchronously, frame by frame. Zoom commands
// flow through ImageZoomController (menu bar reaches it via FocusedValues) — no
// NotificationCenter, no cross-window leakage.
//
// Whatever the review view draws on top of the page (ReviewOverlay.swift) is told
// here where the picture is (ViewerViewport) and what the pointer does over it
// (ViewerPointerResponder) — the lines marked "Overlay" in the two scroll views — and
// scrolls a part of the picture into view when the overlay asks (ViewerScrolling).
// An overlay can also have the picture shown turned in space (PictureWarp); that is
// PictureWarpPresenter and the lines marked "Perspective".

import SwiftUI
import SwiftData
import QuartzCore

// MARK: - Display Model

/// A decoded, display-ready page image (rotation + adjustments baked in).
struct ProcessedPageImage {
    let cgImage: CGImage
    let contentID: ContentID

    /// Identity for zoom-reset decisions: changes on page switch, rotation, or a
    /// change of the region shown (a page separated or rejoined in place) — zoom
    /// resets to fit. Stays constant for contrast/black point tweaks (image swaps
    /// in place, zoom and scroll position preserved).
    struct ContentID: Hashable {
        var pageID: PersistentIdentifier?
        var rotation: Int
        var crop: CGRect?

        func hash(into hasher: inout Hasher) {
            hasher.combine(pageID)
            hasher.combine(rotation)
            hasher.combine(crop?.origin.x)
            hasher.combine(crop?.width)
        }

        /// The same page showing the same region of its scan: at most the rotation differs.
        func isSamePicture(as other: ContentID) -> Bool {
            pageID != nil && pageID == other.pageID && crop == other.crop
        }
    }
}

// MARK: - Zoom Controller

/// The platform scroll view registers itself here so commands can reach it.
protocol ImageZoomTarget: AnyObject {
    func zoomIn()
    func zoomOut()
    func zoomToFit()
    /// Moves on by most of what is in view, for an assistive technology that asks for it. `.leading` is left and `.trailing` right, whatever the language: the picture is the same in all of them.
    func scrollByPage(toward edge: Edge)
}

/// Command/state bridge between SwiftUI (buttons, menu commands, accessibility)
/// and the platform scroll view. One per ImageViewer; exposed to the menu bar
/// via `FocusedValues.imageZoomController`.
@Observable
final class ImageZoomController {
    /// Current zoom relative to fit-to-window (1.0 = fit). Display-only.
    private(set) var zoomLevel: CGFloat = 1.0

    @ObservationIgnored weak var target: ImageZoomTarget?

    func zoomIn() { target?.zoomIn() }
    func zoomOut() { target?.zoomOut() }
    func zoomToFit() { target?.zoomToFit() }
    func scrollByPage(toward edge: Edge) { target?.scrollByPage(toward: edge) }

    /// Called by the scroll view as it zooms. The level goes to this controller and never through a SwiftUI `Binding`: writing a binding from inside the scroll view re-entered `updateNSView` and reset the zoom.
    func reportZoomLevel(_ level: CGFloat) {
        if abs(level - zoomLevel) > 0.0001 {
            zoomLevel = level
        }
    }
}

// MARK: - SwiftUI Wrapper

struct ZoomableImageView: View {
    let image: ProcessedPageImage
    /// What the page looks like now. It runs ahead of `image` while a rotation is being decoded, and that is when the picture turns (see "Rotation Animation"). `nil`: no turning, the new bitmap simply replaces the old.
    var turningToward: ProcessedPageImage.ContentID? = nil
    let controller: ImageZoomController
    /// Whether HDR content displays with its full headroom (true) or is
    /// tone-mapped to SDR by the system (false). No effect on SDR images.
    var displaysHDR: Bool = true
    /// Safe area insets from the SwiftUI layout (toolbar, sidebar, inspector).
    /// Applied as content insets so the image centers in the visible area while
    /// still rendering behind the glass panels.
    var safeAreaInsets: EdgeInsets = EdgeInsets()

    /// Right-click (macOS) / long-press (iOS) on the image offers "Capture Artwork Here…"; the point is normalized (0…1, upper-left origin) within the displayed image, so the capture overlay can open a rectangle around it. `nil` disables the menu.
    var onCaptureArtwork: ((CGPoint) -> Void)? = nil

    /// Overlay: told where the picture is on screen, for whatever is drawn over it.
    var viewport: ViewerViewport? = nil
    /// Overlay: told what the pointer does over the picture while an overlay is up. `nil` leaves the viewer as it is without one.
    var pointerResponder: (any ViewerPointerResponder)? = nil
    /// Perspective: how the picture is turned in space while an overlay asks for it. A change made in an animation — the overlay ending, most of all — is animated here too.
    var warp: PictureWarp = .identity
    /// Overlay (iOS): how much of the viewer's bottom something that is no part of its safe area covers — the iPhone's text sheet. The picture is not fitted above it (it is fitted as always), but it can be scrolled up out from under it, and that part is not counted as free. 0 leaves the viewer as it is.
    var obscuredBottom: CGFloat = 0

    @Environment(\.layoutDirection) private var layoutDirection

    private var leftInset: CGFloat {
        layoutDirection == .rightToLeft ? safeAreaInsets.trailing : safeAreaInsets.leading
    }

    private var rightInset: CGFloat {
        layoutDirection == .rightToLeft ? safeAreaInsets.leading : safeAreaInsets.trailing
    }

    var body: some View {
        #if os(iOS)
        IOSZoomableImageView(
            image: image,
            turningToward: turningToward,
            controller: controller,
            displaysHDR: displaysHDR,
            insets: UIEdgeInsets(
                top: safeAreaInsets.top,
                left: leftInset,
                bottom: safeAreaInsets.bottom,
                right: rightInset
            ),
            onCaptureArtwork: onCaptureArtwork,
            viewport: viewport,
            pointerResponder: pointerResponder,
            warp: warp,
            obscuredBottom: obscuredBottom
        )
        #else
        MacZoomableImageView(
            image: image,
            turningToward: turningToward,
            controller: controller,
            displaysHDR: displaysHDR,
            insets: NSEdgeInsets(
                top: safeAreaInsets.top,
                left: leftInset,
                bottom: safeAreaInsets.bottom,
                right: rightInset
            ),
            onCaptureArtwork: onCaptureArtwork,
            viewport: viewport,
            pointerResponder: pointerResponder,
            warp: warp
        )
        #endif
    }
}

// MARK: - Rotation Animation

/// Turns the picture in place when the page on screen is rotated — the way it was asked to turn — instead of having the rotated bitmap replace it.
///
/// The bitmap a scroll view shows has its page's rotation baked in, and the one for a new rotation takes a moment to decode. So `ImageViewer` also says what the page looks like *now* (`turningToward`). While that is the picture on screen in another orientation, the difference is shown as an animation on the image view's layer: the bitmap turns, and grows or shrinks to where the next one will sit, and is held there. The decoded bitmap then takes its place with nothing to see — the same pixels, already where it goes.
///
/// ⚠️ This is all there is to it, on purpose. The scroll views' own state (zoom, frames, content size) is never touched: the turn exists only as a layer animation, which is removed when the bitmap is swapped. Taking the feature out is this class, the `turningToward` parameter, and the lines marked "Rotation animation" in the two scroll views. (In a SwiftUI viewer it would be a `rotationEffect` and an `animation`.)
final class PageTurnAnimator {
    typealias ContentID = ProcessedPageImage.ContentID

    /// What a scroll view knows about its image view at the moment a turn starts.
    struct Geometry {
        /// The image view's layer. Its bounds are the bitmap's size.
        var layer: CALayer
        /// The picture's zoom now, in points per pixel.
        var zoom: CGFloat
        /// The area the picture is fitted into, in points.
        var viewport: CGSize
        /// From the picture's center to the center of that area, in the units of the layer's superlayer.
        var centerOffset: CGPoint
        /// 1 where a positive angle turns a layer clockwise on screen (UIKit: y runs down), -1 where it turns it counterclockwise (AppKit: y runs up).
        var clockwise: CGFloat
    }

    /// A layer's placement, taken apart: turned by `angle` and scaled by `scale` about its own center, and the center moved by `offset`.
    struct Pose: Equatable {
        var angle: CGFloat
        var scale: CGFloat
        var offset: CGPoint

        /// The layer transform for this placement. A layer's transform acts about its anchor point, which in AppKit is a corner; `center` is the layer's center as seen from there, and building the transform around it keeps the picture turning about its middle on both platforms.
        func transform(aroundCenter center: CGPoint) -> CGAffineTransform {
            CGAffineTransform(translationX: -center.x, y: -center.y)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(rotationAngle: angle))
                .concatenating(CGAffineTransform(translationX: center.x + offset.x, y: center.y + offset.y))
        }

        func interpolated(to end: Pose, progress: CGFloat) -> Pose {
            Pose(
                angle: angle + (end.angle - angle) * progress,
                scale: scale + (end.scale - scale) * progress,
                offset: CGPoint(x: offset.x + (end.offset.x - offset.x) * progress, y: offset.y + (end.offset.y - offset.y) * progress)
            )
        }
    }

    /// A turn under way: where the picture started, where it is going, and when it set off (in the layer's time).
    private struct Flight {
        var start: Pose
        var end: Pose
        var beginTime: CFTimeInterval

        func pose(atProgress progress: CGFloat) -> Pose {
            // Ease in and out.
            let t = min(max(progress, 0), 1)
            return start.interpolated(to: end, progress: t * t * (3 - 2 * t))
        }

        func pose(at time: CFTimeInterval) -> Pose {
            pose(atProgress: CGFloat((time - beginTime) / PageTurnAnimator.duration))
        }
    }

    static let duration: CFTimeInterval = 0.3
    private static let animationKey = "pageTurn"
    /// The animation is given as this many exact placements rather than two transforms for Core Animation to blend: blended, a layer anchored at its corner swings about that corner.
    private static let keyframeCount = 30

    /// What the page looks like now, as far as the viewer has said.
    private var requested: ContentID?
    /// Degrees clockwise the picture is turned on screen beyond what its bitmap shows. Signed and not reduced, so a second quick turn the same way carries on the same way.
    private(set) var degrees = 0
    private(set) var isAnimating = false
    /// The bitmap that arrived while the picture was still turning toward it.
    private var waiting: (image: CGImage, contentID: ContentID)?
    private var flight: Flight?
    private weak var layer: CALayer?
    /// Tells the end of the current animation from the end of one it replaced.
    private var generation = 0

    // MARK: Deciding

    /// The turn a single command makes between two rotations: a quarter turn either way (270° further is a quarter turn back), or a half turn.
    static func shortestTurn(from current: Int, to target: Int) -> Int {
        let difference = (((target - current) % 360) + 360) % 360
        return difference == 270 ? -90 : difference
    }

    /// Whether a bitmap handed to the scroll view may replace the one on screen now. A bitmap of the picture that is still turning is kept until the turn ends (`takeWaiting`); one in an orientation the page has left again is passed over, since the one it asked for is being decoded.
    func admits(_ image: CGImage, contentID: ContentID, over shown: ContentID?) -> Bool {
        // Only another orientation of the picture on screen is this class's business.
        guard let shown, let requested, contentID.isSamePicture(as: shown), requested.isSamePicture(as: shown) else { return true }
        guard contentID == requested else { return false }
        guard isAnimating else { return true }
        waiting = (image, contentID)
        return false
    }

    func takeWaiting() -> (image: CGImage, contentID: ContentID)? {
        defer { waiting = nil }
        return waiting
    }

    // MARK: Turning

    /// Called with what the page looks like now, every time the scroll view is updated. Starts a turn, redirects the one under way, or — nearly always — does nothing. `whenDone` runs when the picture has arrived where this call sent it.
    func turn(toward requested: ContentID?, from shown: ContentID?, geometry: @autoclosure () -> Geometry?, whenDone: @escaping () -> Void) {
        self.requested = requested
        // Another picture, or none: nothing turns. (What is left of a turn goes when the bitmap is replaced — `reset`.)
        guard let requested, let shown, requested.isSamePicture(as: shown) else { return }
        let step = Self.shortestTurn(from: shown.rotation + degrees, to: requested.rotation)
        guard step != 0, let geometry = geometry() else { return }
        degrees += step
        animate(with: geometry, whenDone: whenDone)
    }

    /// Back to a picture that isn't turned: the bitmap on screen is being replaced.
    func reset() {
        settle()
        degrees = 0
        isAnimating = false
        waiting = nil
        generation += 1
    }

    private func settle() {
        layer?.removeAnimation(forKey: Self.animationKey)
        flight = nil
    }

    private func animate(with geometry: Geometry, whenDone: @escaping () -> Void) {
        let layer = geometry.layer
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)

        // At rest the layer carries what its view gave it: nothing on the Mac, the zoom on iOS (UIScrollView zooms through the view's transform).
        let model = layer.affineTransform()
        let rest = Pose(angle: 0, scale: hypot(model.a, model.b), offset: .zero)

        let end: Pose
        if degrees == 0 {
            // Turned back before the other orientation was shown.
            end = rest
        } else {
            // Where the bitmap for the new orientation will sit: fitted, in the middle of the visible area.
            let size = layer.bounds.size
            let isSideways = degrees % 180 != 0
            let fit = min(
                geometry.viewport.width / (isSideways ? size.height : size.width),
                geometry.viewport.height / (isSideways ? size.width : size.height)
            )
            end = Pose(
                angle: geometry.clockwise * CGFloat(degrees) * .pi / 180,
                scale: rest.scale * fit / geometry.zoom,
                offset: geometry.centerOffset
            )
        }

        // From wherever the picture is this instant, so a second turn takes over from the first without a jump.
        let flight = Flight(start: self.flight?.pose(at: now) ?? rest, end: end, beginTime: now)
        self.flight = flight
        self.layer = layer

        let center = CGPoint(
            x: (0.5 - layer.anchorPoint.x) * layer.bounds.width,
            y: (0.5 - layer.anchorPoint.y) * layer.bounds.height
        )
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = (0...Self.keyframeCount).map { index in
            let pose = flight.pose(atProgress: CGFloat(index) / CGFloat(Self.keyframeCount))
            return NSValue(caTransform3D: CATransform3DMakeAffineTransform(pose.transform(aroundCenter: center)))
        }
        animation.calculationMode = .linear
        animation.duration = Self.duration
        // Held where it ends until the bitmap is replaced: the layer itself is never changed.
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false

        generation += 1
        let generation = generation
        isAnimating = true
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.generation == generation else { return }
            self.isAnimating = false
            if self.degrees == 0 { self.settle() }
            whenDone()
        }
        layer.add(animation, forKey: Self.animationKey)
        CATransaction.commit()
    }
}

// MARK: - Perspective

/// Shows the picture turned in space (`PictureWarp`) for as long as an overlay asks for it — and turns it back, in one motion, when the overlay goes.
///
/// Like the rotation animation, this exists only as a layer animation, and the scroll views' own state is never touched: zooming and scrolling go on as always under a picture that is turned. The animation is **additive and held**. Additive, because the layer's own transform is not ours: it is nothing on the Mac and the zoom on iOS, where `UIScrollView` zooms through its view's transform — and an additive transform animation is the animation's transform applied first, in the layer's own coordinates, and the layer's own after it (measured on macOS 27.4: a translation by 10 on a layer scaled by 2 moved it by 20, and followed the scale when that changed). So the picture stays turned while it is pinched. Held, because nothing is ever written to the layer.
///
/// A change that comes with an animation is shown as the path the rulers would take (`PictureWarp.interpolated`), in exact steps: blended by Core Animation, a perspective goes through shapes that are none of the ones in between.
///
/// Taking the feature out is this class, `warp` in the wrappers, and the lines marked "Perspective" in the two scroll views.
final class PictureWarpPresenter {
    static let duration: CFTimeInterval = 0.45
    private static let animationKey = "pictureWarp"
    private static let keyframeCount = 30

    /// What the picture is shown as — or is on its way to.
    private(set) var warp = PictureWarp.identity
    /// A change under way: where it started, and when (in the layer's time).
    private var flight: (start: PictureWarp, beginTime: CFTimeInterval)?
    /// Tells the end of the current animation from the end of one it replaced.
    private var generation = 0

    /// What is on screen this instant: partway, while a change is being animated.
    func current(on layer: CALayer) -> PictureWarp {
        guard let flight else { return warp }
        let progress = (layer.convertTime(CACurrentMediaTime(), from: nil) - flight.beginTime) / Self.duration
        return progress >= 1 ? warp : flight.start.interpolated(to: warp, progress: Self.eased(progress))
    }

    func show(_ warp: PictureWarp, on layer: CALayer, yRunsUp: Bool, animated: Bool) {
        guard warp != self.warp else { return }
        // From wherever the picture is, so that one change takes over from another without a jump.
        let start = current(on: layer)
        self.warp = warp
        generation += 1
        guard animated, start != warp else {
            flight = nil
            hold(on: layer, yRunsUp: yRunsUp)
            return
        }
        flight = (start, layer.convertTime(CACurrentMediaTime(), from: nil))

        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = (0...Self.keyframeCount).map { index in
            let step = start.interpolated(to: warp, progress: Self.eased(Double(index) / Double(Self.keyframeCount)))
            return NSValue(caTransform3D: Self.transform(for: step, on: layer, yRunsUp: yRunsUp))
        }
        animation.calculationMode = .linear
        animation.duration = Self.duration
        configure(animation)

        let generation = generation
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak layer] in
            guard let self, self.generation == generation else { return }
            self.flight = nil
            // Back to a picture that isn't turned: nothing is left on the layer.
            if self.warp.isIdentity { layer?.removeAnimation(forKey: Self.animationKey) }
        }
        layer.add(animation, forKey: Self.animationKey)
        CATransaction.commit()
    }

    /// The layer's bounds changed — another bitmap is on screen: the same warp is another transform.
    func refresh(on layer: CALayer, yRunsUp: Bool) {
        flight = nil
        generation += 1
        hold(on: layer, yRunsUp: yRunsUp)
    }

    private func hold(on layer: CALayer, yRunsUp: Bool) {
        guard !warp.isIdentity else {
            layer.removeAnimation(forKey: Self.animationKey)
            return
        }
        let value = NSValue(caTransform3D: Self.transform(for: warp, on: layer, yRunsUp: yRunsUp))
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = value
        animation.toValue = value
        configure(animation)
        layer.add(animation, forKey: Self.animationKey)
    }

    private func configure(_ animation: CAAnimation) {
        (animation as? CAPropertyAnimation)?.isAdditive = true
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
    }

    private static func transform(for warp: PictureWarp, on layer: CALayer, yRunsUp: Bool) -> CATransform3D {
        let size = layer.bounds.size
        return warp.layerTransform(
            size: size,
            anchor: CGPoint(x: layer.anchorPoint.x * size.width, y: layer.anchorPoint.y * size.height),
            yRunsUp: yRunsUp
        )
    }

    /// Ease in and out.
    private static func eased(_ progress: Double) -> Double {
        let t = min(max(progress, 0), 1)
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Overlay: scrolling into view

/// The arithmetic of bringing a part of the picture into view, the same on both platforms (and tested on its own): one axis at a time.
nonisolated enum ViewerReveal {
    /// Where something that was out of view above or below is put: its middle this far down the free part of the viewer — a little above the middle, so that what comes after it on the page is in view too.
    static let restingHeight: CGFloat = 0.4

    /// How far to scroll along one axis so that `target` is inside `visible`: nothing when it is already; otherwise as far as puts its middle at `resting` (0…1) of the way along `visible` — or, when it is longer than `visible`, at its beginning.
    static func shift(of target: ClosedRange<CGFloat>, into visible: ClosedRange<CGFloat>, resting: CGFloat) -> CGFloat {
        if target.lowerBound >= visible.lowerBound, target.upperBound <= visible.upperBound { return 0 }
        let visibleLength = visible.upperBound - visible.lowerBound
        let targetLength = target.upperBound - target.lowerBound
        guard targetLength <= visibleLength else {
            // Too long to show whole: from its beginning. (The caller narrows what it asks for to the part that matters.)
            return target.lowerBound - visible.lowerBound
        }
        let middle = (target.lowerBound + target.upperBound) / 2
        var shift = middle - (visible.lowerBound + visibleLength * resting)
        // Not past the point where it is whole in view.
        shift = min(shift, target.lowerBound - visible.lowerBound)
        shift = max(shift, target.upperBound - visible.upperBound)
        return shift
    }
}

// MARK: - macOS Implementation

#if os(macOS)
import AppKit

private struct MacZoomableImageView: NSViewRepresentable {
    let image: ProcessedPageImage
    let turningToward: ProcessedPageImage.ContentID?
    let controller: ImageZoomController
    let displaysHDR: Bool
    let insets: NSEdgeInsets
    let onCaptureArtwork: ((CGPoint) -> Void)?
    let viewport: ViewerViewport?
    let pointerResponder: (any ViewerPointerResponder)?
    let warp: PictureWarp

    func makeNSView(context: Context) -> MacZoomableScrollView {
        let view = MacZoomableScrollView()
        apply(to: view, animated: false)
        return view
    }

    func updateNSView(_ view: MacZoomableScrollView, context: Context) {
        // Perspective: a change made in an animation is one here, unless motion is to be reduced.
        apply(to: view, animated: context.transaction.animation != nil && !context.environment.accessibilityReduceMotion)
    }

    private func apply(to view: MacZoomableScrollView, animated: Bool) {
        view.zoomController = controller
        controller.target = view
        view.displaysHDR = displaysHDR
        view.baseInsets = insets
        view.onCaptureArtwork = onCaptureArtwork
        // Overlay.
        view.viewport = viewport
        view.pointerResponder = pointerResponder
        // Perspective.
        view.showWarp(warp, animated: animated)
        // Rotation animation: first where the page is headed, then the bitmap — which may be the one the picture is turning toward.
        view.turnImage(toward: turningToward)
        view.setImage(image.cgImage, contentID: image.contentID)
    }
}

/// NSScrollView subclass owning all zoom/fit behavior. Fit maintenance runs
/// synchronously in `setFrameSize`/`layout`, so the image tracks animated
/// sidebar/inspector resizes without notification races.
final class MacZoomableScrollView: NSScrollView, ImageZoomTarget, ViewerScrolling, NSGestureRecognizerDelegate {
    weak var zoomController: ImageZoomController?

    /// "Capture Artwork Here…" from the context menu; receives the normalized, upper-left-origin point.
    var onCaptureArtwork: ((CGPoint) -> Void)?

    /// Overlay: where the picture is, reported as it moves (`reportViewport`) — and through which an overlay asks for a part of it to be scrolled into view.
    weak var viewport: ViewerViewport? {
        didSet {
            guard viewport !== oldValue else { return }
            if oldValue?.scroller === self { oldValue?.scroller = nil }
            viewport?.scroller = self
            reportViewport()
        }
    }
    /// Overlay: who hears about the pointer. While there is someone, a mouse drag is theirs — and, as far as they claim them (`pointerClaims`), a click, with double-click-to-zoom standing back, and the context menu.
    weak var pointerResponder: (any ViewerPointerResponder)? {
        didSet { if pointerResponder !== oldValue { pointerResponderDidChange() } }
    }
    private var pointerTrackingArea: NSTrackingArea?
    private var doubleClickRecognizer: NSClickGestureRecognizer?
    private var overlayClickRecognizer: NSClickGestureRecognizer?
    private var overlayDragRecognizer: OverlayDragRecognizer?
    /// A zoom command is animating: what is drawn over the picture is told to arrive with it.
    private var isAnimatingZoom = false

    private let imageView = NSImageView()
    private var lastCGImage: CGImage?
    private var currentContentID: ProcessedPageImage.ContentID?
    /// Rotation animation.
    private let turn = PageTurnAnimator()
    /// Perspective.
    private let warpPresenter = PictureWarpPresenter()

    /// Fit state: a reset is pending until the next valid layout pass.
    private var pendingFitReset = false
    private var lastFitScale: CGFloat = 0
    private var lastLayoutViewport: CGSize = .zero

    /// System-managed HDR display: `.high` shows HDR content with full headroom,
    /// `.standard` has the system tone-map it down to SDR. No effect on SDR images.
    var displaysHDR = false {
        didSet {
            guard displaysHDR != oldValue else { return }
            imageView.preferredImageDynamicRange = displaysHDR ? .high : .standard
        }
    }

    var baseInsets = NSEdgeInsets() {
        didSet {
            guard oldValue.top != baseInsets.top || oldValue.left != baseInsets.left
                || oldValue.bottom != baseInsets.bottom || oldValue.right != baseInsets.right else { return }
            contentInsets = baseInsets
            needsLayout = true
        }
    }

    init() {
        super.init(frame: .zero)

        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
        backgroundColor = .clear
        drawsBackground = false
        automaticallyAdjustsContentInsets = false

        // Native zoom + bouncy pan
        allowsMagnification = true
        minMagnification = 0.05
        maxMagnification = 10.0
        verticalScrollElasticity = .allowed
        horizontalScrollElasticity = .allowed
        usesPredominantAxisScrolling = false

        let clipView = CenteringClipView()
        clipView.drawsBackground = false
        contentView = clipView

        imageView.imageScaling = .scaleNone
        imageView.wantsLayer = true
        imageView.preferredImageDynamicRange = .standard // matches displaysHDR's initial value
        documentView = imageView

        // Live zoom-level reporting: magnification changes always resize the clip bounds.
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )

        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        imageView.addGestureRecognizer(doubleClick)
        doubleClickRecognizer = doubleClick

        // Overlay: a click and a mouse drag anywhere in the viewer (on the clip view, so that the scrollers keep theirs). Off until an overlay wants the pointer.
        let overlayClick = NSClickGestureRecognizer(target: self, action: #selector(handleOverlayClick(_:)))
        overlayClick.isEnabled = false
        clipView.addGestureRecognizer(overlayClick)
        overlayClickRecognizer = overlayClick
        let overlayDrag = OverlayDragRecognizer(target: self, action: #selector(handleOverlayDrag(_:)))
        overlayDrag.isEnabled = false
        clipView.addGestureRecognizer(overlayDrag)
        overlayDragRecognizer = overlayDrag

        for recognizer in [doubleClick, overlayClick, overlayDrag] { recognizer.delegate = self }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Content

    func setImage(_ cgImage: CGImage, contentID: ProcessedPageImage.ContentID) {
        guard cgImage !== lastCGImage || contentID != currentContentID else { return }

        let sameContent = (contentID == currentContentID)
        // Rotation animation: the bitmap the picture is turning toward waits until it has turned.
        if !sameContent, !turn.admits(cgImage, contentID: contentID, over: currentContentID) { return }
        lastCGImage = cgImage
        currentContentID = contentID

        let size = NSSize(width: cgImage.width, height: cgImage.height)
        let nsImage = NSImage(cgImage: cgImage, size: size)

        if sameContent {
            // Adjustment tweak (contrast/black point): swap pixels, keep zoom and scroll.
            imageView.image = nsImage
            return
        }

        turn.reset() // Rotation animation: the new bitmap is where the turned one was held.
        imageView.image = nsImage
        imageView.setFrameSize(size)
        refreshWarp() // Perspective: another size of picture.
        pendingFitReset = true
        needsLayout = true
        fitToViewportIfNeeded() // fit immediately if we already have a viewport — no flash
        reportViewport()
    }

    // MARK: Perspective (see PictureWarpPresenter)

    /// The picture's layer counts y from the bottom, as AppKit does, unless the view is flipped.
    func showWarp(_ warp: PictureWarp, animated: Bool) {
        guard let layer = imageView.layer else { return }
        warpPresenter.show(warp, on: layer, yRunsUp: !imageView.isFlipped, animated: animated)
    }

    private func refreshWarp() {
        guard let layer = imageView.layer else { return }
        warpPresenter.refresh(on: layer, yRunsUp: !imageView.isFlipped)
    }

    // MARK: Rotation animation (see PageTurnAnimator)

    func turnImage(toward requested: ProcessedPageImage.ContentID?) {
        turn.turn(toward: requested, from: currentContentID, geometry: turnGeometry) { [weak self] in
            guard let self, let waiting = self.turn.takeWaiting() else { return }
            self.setImage(waiting.image, contentID: waiting.contentID)
        }
    }

    private var turnGeometry: PageTurnAnimator.Geometry? {
        let viewport = viewportSize
        guard let layer = imageView.layer, magnification > 0, viewport.width > 1, viewport.height > 1 else { return nil }
        // Both in the clip view's coordinates, which are the layer's superlayer's.
        let center = visibleCenterInContentView()
        return PageTurnAnimator.Geometry(
            layer: layer,
            zoom: magnification,
            viewport: viewport,
            centerOffset: CGPoint(x: center.x - imageView.frame.midX, y: center.y - imageView.frame.midY),
            clockwise: -1
        )
    }

    // MARK: Fit Maintenance

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitToViewportIfNeeded()
    }

    override func layout() {
        super.layout()
        fitToViewportIfNeeded()
        reportViewport()
    }

    private var viewportSize: CGSize {
        CGSize(
            width: bounds.width - baseInsets.left - baseInsets.right,
            height: bounds.height - baseInsets.top - baseInsets.bottom
        )
    }

    /// Maintains the fit invariant whenever the viewport or content changes:
    /// at fit → stay at fit (tracks animated resizes); zoomed in → preserve the
    /// absolute zoom and re-clamp. Never touches magnification mid-gesture,
    /// because gestures don't change the viewport.
    private func fitToViewportIfNeeded() {
        guard let image = imageView.image,
              image.size.width > 0, image.size.height > 0 else { return }
        let viewport = viewportSize
        guard viewport.width > 1, viewport.height > 1 else { return }
        guard pendingFitReset || viewport != lastLayoutViewport else { return }

        let fit = min(viewport.width / image.size.width, viewport.height / image.size.height)
        let wasAtFit = lastFitScale == 0 || magnification <= lastFitScale + 0.001

        // The limits still in force are the last picture's, and AppKit raises an exception — the app is gone — for a minimum above the maximum: for a small picture after a large scan the maximum has to go up first.
        let maximum = max(fit * 10, 1.0)
        if maximum > maxMagnification { maxMagnification = maximum }
        minMagnification = fit
        maxMagnification = maximum

        if pendingFitReset || wasAtFit || magnification < fit {
            magnification = fit
        } else if magnification > maxMagnification {
            magnification = maxMagnification
        }

        pendingFitReset = false
        lastFitScale = fit
        lastLayoutViewport = viewport
        reportZoomState()
    }

    // MARK: Zoom Commands

    func zoomIn() {
        animateMagnification(to: magnification * 1.25, centeredAt: visibleCenterInContentView())
    }

    func zoomOut() {
        animateMagnification(to: magnification * 0.8, centeredAt: visibleCenterInContentView())
    }

    func zoomToFit() {
        animateMagnification(to: minMagnification, centeredAt: visibleCenterInContentView())
    }

    private func animateMagnification(to target: CGFloat, centeredAt point: NSPoint) {
        let clamped = min(max(target, minMagnification), maxMagnification)
        // With Reduce Motion the zoom is just there. `isAnimatingZoom` stays off, or what is drawn over the picture would travel to where the picture already is.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            setMagnification(clamped, centeredAt: point)
            return
        }
        // Overlay: the geometry reported from inside this group is where the picture is going, not where it is.
        isAnimatingZoom = true
        defer { isAnimatingZoom = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.zoomAnimationDuration
            context.allowsImplicitAnimation = true
            self.setMagnification(clamped, centeredAt: point)
        }
    }

    private static let zoomAnimationDuration: TimeInterval = 0.25

    /// Center of the visible area (bounds minus insets) in clip view coordinates.
    private func visibleCenterInContentView() -> NSPoint {
        let m = max(magnification, 0.0001)
        let b = contentView.bounds
        let left = baseInsets.left / m
        let right = baseInsets.right / m
        let top = baseInsets.top / m
        let bottom = baseInsets.bottom / m
        return NSPoint(
            x: b.minX + left + (b.width - left - right) / 2,
            y: b.minY + bottom + (b.height - top - bottom) / 2
        )
    }

    // MARK: The keyboard

    /// How much of what is in view an arrow key moves the picture by, and a page (Page Up, Page Down, an assistive technology). A page leaves a strip of what was in view, to go on reading from.
    private static let arrowStep: CGFloat = 0.12
    private static let pageStep: CGFloat = 0.85

    private var isZoomedIn: Bool {
        lastFitScale > 0 && magnification > lastFitScale * 1.01
    }

    /// Zoomed in, the picture can be reached with Tab, where the system has the keyboard move between all controls, and moved with the keys below: a scroll view takes the keyboard for nothing by itself.
    ///
    /// It never takes the keyboard from the text because someone clicked or dragged on the page: AppKit gives it to a view that is clicked only if the view says `needsPanelToBecomeKey`, and this one doesn't. (Tried on macOS 27.4.)
    override var acceptsFirstResponder: Bool {
        isZoomedIn && NSApp.isFullKeyboardAccessEnabled
    }

    /// ⚠️ Not `super`: a scroll view answers `false`, and the window then has the keyboard instead (macOS 27.4).
    override func becomeFirstResponder() -> Bool { true }

    /// Inside the bars and panels that float over the viewer, with room for the ring, which is drawn around it.
    override var focusRingMaskBounds: NSRect {
        let bounds = visibleBounds.insetBy(dx: 4, dy: 4)
        return bounds.width > 0 && bounds.height > 0 ? bounds : .zero
    }

    override func drawFocusRingMask() {
        focusRingMaskBounds.fill()
    }

    /// The arrows, Page Up and Page Down, Home and End. Everything else goes on as it would have, and so do these with a modifier key: that is a command.
    override func keyDown(with event: NSEvent) {
        guard isZoomedIn, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .leftArrow: scrollPicture(right: -Self.arrowStep)
        case .rightArrow: scrollPicture(right: Self.arrowStep)
        case .upArrow: scrollPicture(down: -Self.arrowStep)
        case .downArrow: scrollPicture(down: Self.arrowStep)
        case .pageUp: scrollPicture(down: -Self.pageStep)
        case .pageDown: scrollPicture(down: Self.pageStep)
        // As far as it goes.
        case .home: scrollPicture(down: -1000)
        case .end: scrollPicture(down: 1000)
        default: super.keyDown(with: event)
        }
    }

    func scrollByPage(toward edge: Edge) {
        switch edge {
        case .top: scrollPicture(down: -Self.pageStep)
        case .bottom: scrollPicture(down: Self.pageStep)
        case .leading: scrollPicture(right: -Self.pageStep)
        case .trailing: scrollPicture(right: Self.pageStep)
        }
    }

    /// Moves what is in view over the picture, by parts of its own width and height.
    private func scrollPicture(right: CGFloat = 0, down: CGFloat = 0) {
        let visible = visibleClipBounds
        var origin = contentView.bounds.origin
        origin.x += right * visible.width
        // Not flipped: down the page is toward lower values.
        origin.y -= down * visible.height
        scrollClip(to: origin, animated: false)
    }

    // MARK: Gestures

    /// ⌘ + scroll wheel zooms at the cursor (pinch is handled natively by NSScrollView,
    /// including rubber-banding past the limits).
    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else {
            super.scrollWheel(with: event)
            return
        }
        var delta = event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas {
            delta *= 10
        }
        guard delta != 0 else { return }

        let factor = exp2(delta / 200)
        let target = min(max(magnification * factor, minMagnification), maxMagnification)
        let point = contentView.convert(event.locationInWindow, from: nil)
        setMagnification(target, centeredAt: point)
    }

    // MARK: Context menu (artwork capture)

    /// A right-click on the page, or a Control-click: offer to capture artwork at that spot — and whatever the overlay that is up has for that spot (`pointerMenuItems`), above it. The image view's frame equals the bitmap's pixel size (`imageScaling = .scaleNone`), so a point in its coordinates divided by its size *is* the normalized position — only the y axis needs flipping (AppKit is bottom-up).
    ///
    /// Built here and not in `rightMouseDown(with:)`: AppKit asks this for both kinds of click, and sends the other for a real right-click only.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard imageView.image != nil, imageView.bounds.width > 0, imageView.bounds.height > 0 else { return super.menu(for: event) }
        let point = imageView.convert(event.locationInWindow, from: nil)
        // Overlay: its own items for this place, and whether the viewer's are still offered beside them (an overlay that is a mode of the page claims the menu; the page is busy).
        let overlayItems = pointerLocation(atImagePoint: point).flatMap { pointerResponder?.pointerMenuItems(at: $0) } ?? []
        let offersCapture = onCaptureArtwork != nil && pointerResponder?.pointerClaims.contains(.contextMenu) != true
        guard !overlayItems.isEmpty || offersCapture else { return super.menu(for: event) }

        let menu = NSMenu()
        for item in overlayItems {
            menu.addItem(ViewerMenuAction.menuItem(for: item))
        }
        if offersCapture {
            if !overlayItems.isEmpty { menu.addItem(.separator()) }
            let normalized = CGPoint(
                x: min(max(point.x / imageView.bounds.width, 0), 1),
                y: min(max(1 - point.y / imageView.bounds.height, 0), 1)
            )
            menu.addItem(ViewerMenuAction.menuItem(for: ViewerMenuItem(title: String(localized: "Capture Artwork Here…")) { [weak self] in
                self?.onCaptureArtwork?(normalized)
            }))
        }
        return menu
    }

    /// A Control-click is for the context menu: no click, double click or drag of the viewer's or an overlay's. (A recognizer that takes it also keeps AppKit from asking for the menu.)
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        !event.modifierFlags.contains(.control)
    }

    /// Double-click toggles between fit and 2.5× fit at the click point.
    @objc private func handleDoubleClick(_ gesture: NSClickGestureRecognizer) {
        let fit = minMagnification
        if magnification > fit * 1.01 {
            animateMagnification(to: fit, centeredAt: visibleCenterInContentView())
        } else {
            let point = gesture.location(in: contentView)
            animateMagnification(to: fit * 2.5, centeredAt: point)
        }
    }

    // MARK: Zoom Reporting

    @objc private func clipBoundsDidChange() {
        reportZoomState()
        reportViewport()
        // Overlay: the picture moved under a pointer that didn't.
        if pointerResponder != nil { reportHoverAtMouseLocation() }
    }

    private func reportZoomState() {
        guard lastFitScale > 0 else { return }
        zoomController?.reportZoomLevel(magnification / lastFitScale)
    }

    // MARK: Overlay: where the picture is

    /// The part of the view the bars and panels over it leave free, in the view's own coordinates.
    private var visibleBounds: NSRect {
        NSRect(
            x: bounds.minX + baseInsets.left,
            y: bounds.minY + (isFlipped ? baseInsets.top : baseInsets.bottom),
            width: bounds.width - baseInsets.left - baseInsets.right,
            height: bounds.height - baseInsets.top - baseInsets.bottom
        )
    }

    /// `rect`, given in this view's coordinates, counted from the upper-left corner the way SwiftUI does.
    private func upperLeftOrigin(_ rect: NSRect) -> CGRect {
        isFlipped ? rect : CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    private func reportViewport() {
        guard let viewport else { return }
        let picture = imageView.image == nil ? .zero : upperLeftOrigin(convert(imageView.bounds, from: imageView))
        viewport.report(
            pictureFrame: picture,
            visibleFrame: upperLeftOrigin(visibleBounds),
            // Core Animation's default curve, which is what the zoom commands animate with.
            animation: isAnimatingZoom ? .timingCurve(0.25, 0.1, 0.25, 1, duration: Self.zoomAnimationDuration) : nil
        )
    }

    // MARK: Overlay: the pointer

    private func pointerResponderDidChange() {
        let isActive = pointerResponder != nil
        // A click is the overlay's only where it claims clicks; where it doesn't, double-click-to-zoom stays.
        let takesClicks = pointerResponder?.pointerClaims.contains(.taps) == true
        overlayClickRecognizer?.isEnabled = takesClicks
        overlayDragRecognizer?.isEnabled = isActive
        doubleClickRecognizer?.isEnabled = !takesClicks
        updateTrackingAreas()
        // The pointer may already be resting on something.
        if isActive { reportHoverAtMouseLocation() }
    }

    // MARK: Overlay: scrolling a part of the picture into view

    func revealPictureRect(_ normalized: CGRect, animated: Bool) {
        let size = imageView.bounds.size
        guard imageView.image != nil, size.width > 0, size.height > 0, magnification > 0 else { return }
        // The rectangle in the image view's coordinates (the bitmap's pixels, bottom-up unless flipped), then in the clip view's — which are the document's.
        let inImage = NSRect(
            x: normalized.minX * size.width,
            y: (imageView.isFlipped ? normalized.minY : 1 - normalized.maxY) * size.height,
            width: normalized.width * size.width,
            height: normalized.height * size.height
        )
        let target = contentView.convert(inImage, from: imageView)
        let visible = visibleClipBounds
        guard visible.width > 0, visible.height > 0 else { return }

        var origin = contentView.bounds.origin
        origin.x += ViewerReveal.shift(of: target.minX...target.maxX, into: visible.minX...visible.maxX, resting: 0.5)
        // Not flipped: the top of the page is at the high end, so "a little above the middle" is past it.
        origin.y += ViewerReveal.shift(of: target.minY...target.maxY, into: visible.minY...visible.maxY, resting: 1 - ViewerReveal.restingHeight)
        scrollClip(to: origin, animated: animated)
    }

    /// The part of the clip view the bars and panels leave free, in its own coordinates, which are the document's: insets are points, bounds are document units.
    private var visibleClipBounds: NSRect {
        let bounds = contentView.bounds
        let scale = max(magnification, 0.0001)
        return NSRect(
            x: bounds.minX + baseInsets.left / scale,
            y: bounds.minY + baseInsets.bottom / scale,
            width: bounds.width - (baseInsets.left + baseInsets.right) / scale,
            height: bounds.height - (baseInsets.top + baseInsets.bottom) / scale
        )
    }

    /// Scrolls the clip view to `origin`, or as near to it as the picture can be moved.
    private func scrollClip(to origin: NSPoint, animated: Bool) {
        let bounds = contentView.bounds
        let constrained = contentView.constrainBoundsRect(NSRect(origin: origin, size: bounds.size)).origin
        guard abs(constrained.x - bounds.origin.x) > 0.5 || abs(constrained.y - bounds.origin.y) > 0.5 else { return }

        guard animated else {
            contentView.scroll(to: constrained)
            reflectScrolledClipView(contentView)
            return
        }
        // What is drawn over the picture is told where it is going, and goes along (as for a zoom command).
        isAnimatingZoom = true
        defer { isAnimatingZoom = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.zoomAnimationDuration
            context.allowsImplicitAnimation = true
            self.contentView.scroll(to: constrained)
            self.reflectScrolledClipView(self.contentView)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea {
            removeTrackingArea(pointerTrackingArea)
            self.pointerTrackingArea = nil
        }
        guard pointerResponder != nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard pointerResponder != nil else { return super.mouseMoved(with: event) }
        reportHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        guard pointerResponder != nil else { return super.mouseEntered(with: event) }
        reportHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        guard let pointerResponder else { return super.mouseExited(with: event) }
        pointerResponder.pointerMoved(to: nil)
    }

    private func reportHoverAtMouseLocation() {
        guard let window else { return }
        reportHover(atWindowPoint: window.mouseLocationOutsideOfEventStream)
    }

    /// The tracking area covers the whole view, and so does a sidebar or a toolbar floating over it: only the part they leave free counts.
    private func reportHover(atWindowPoint point: NSPoint) {
        guard let pointerResponder else { return }
        guard visibleBounds.contains(convert(point, from: nil)) else {
            pointerResponder.pointerMoved(to: nil)
            return
        }
        pointerResponder.pointerMoved(to: pointerLocation(atImagePoint: imageView.convert(point, from: nil)))
    }

    /// A point in the image view's coordinates — which are the bitmap's pixels (`imageScaling = .scaleNone`) — as a place on the picture.
    private func pointerLocation(atImagePoint point: NSPoint) -> ViewerPointerLocation? {
        let size = imageView.bounds.size
        guard imageView.image != nil, size.width > 0, size.height > 0 else { return nil }
        let inView = convert(point, from: imageView)
        return ViewerPointerLocation(
            point: CGPoint(x: point.x / size.width, y: imageView.isFlipped ? point.y / size.height : 1 - point.y / size.height),
            pictureSize: CGSize(width: size.width * magnification, height: size.height * magnification),
            viewPoint: CGPoint(x: inView.x, y: isFlipped ? inView.y : bounds.height - inView.y),
            visibleFrame: upperLeftOrigin(visibleBounds)
        )
    }

    @objc private func handleOverlayClick(_ gesture: NSClickGestureRecognizer) {
        guard let pointerResponder, let location = pointerLocation(atImagePoint: gesture.location(in: imageView)) else { return }
        pointerResponder.pointerTapped(at: location)
    }

    @objc private func handleOverlayDrag(_ gesture: OverlayDragRecognizer) {
        guard let pointerResponder else { return }
        let point = gesture.location(in: imageView)
        switch gesture.state {
        case .began:
            // Recognized a few points into the drag: it began where the button went down.
            let down = gesture.mouseDownLocation.map { imageView.convert($0, from: nil) } ?? point
            guard let start = pointerLocation(atImagePoint: down), let current = pointerLocation(atImagePoint: point) else { return }
            pointerResponder.pointerDragBegan(at: start)
            pointerResponder.pointerDragMoved(to: current)
        case .changed:
            if let current = pointerLocation(atImagePoint: point) { pointerResponder.pointerDragMoved(to: current) }
        case .ended, .cancelled, .failed:
            pointerResponder.pointerDragEnded()
        default:
            break
        }
    }
}

/// What an item in the viewer's context menu does when it is chosen. A menu item holds its target weakly, so the item keeps this as its represented object.
private final class ViewerMenuAction: NSObject {
    private let run: () -> Void

    init(_ run: @escaping () -> Void) {
        self.run = run
    }

    @objc func fire(_ sender: Any?) {
        run()
    }

    /// The menu item for `item`: its title, its checkmark, and this to run.
    static func menuItem(for item: ViewerMenuItem) -> NSMenuItem {
        let action = ViewerMenuAction(item.action)
        let menuItem = NSMenuItem(title: item.title, action: #selector(fire(_:)), keyEquivalent: "")
        menuItem.target = action
        menuItem.representedObject = action
        if let isOn = item.isOn { menuItem.state = isOn ? .on : .off }
        if let systemImage = item.systemImage { menuItem.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) }
        return menuItem
    }
}

/// A mouse drag that remembers where the button went down. A pan is recognized a few points into the drag, and by then `location(in:)` is there — a drag begun just inside something would seem to have begun outside it.
private final class OverlayDragRecognizer: NSPanGestureRecognizer {
    /// In the window's coordinates.
    private(set) var mouseDownLocation: NSPoint?

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = event.locationInWindow
        super.mouseDown(with: event)
    }

    override func reset() {
        super.reset()
        mouseDownLocation = nil
    }
}

/// NSClipView that centers the document when it is smaller than the visible area.
/// Clip bounds are in document space while content insets are in window points,
/// so insets are converted through the current magnification.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView, rect.width > 0, rect.height > 0 else { return rect }

        let insets = enclosingScrollView?.contentInsets ?? NSEdgeInsets()
        let magnification = frame.width > 0 ? frame.width / rect.width : 1
        guard magnification > 0 else { return rect }

        // The insets are in points on screen, while this rect is in the document's own space, which the magnification has scaled. Without the division the page sits off center at any zoom but 100 %.
        let left = insets.left / magnification
        let right = insets.right / magnification
        let top = insets.top / magnification
        let bottom = insets.bottom / magnification

        let visibleWidth = rect.width - left - right
        let visibleHeight = rect.height - top - bottom
        let docFrame = documentView.frame

        if docFrame.width < visibleWidth {
            rect.origin.x = docFrame.minX - left - (visibleWidth - docFrame.width) / 2
        }
        if docFrame.height < visibleHeight {
            // Non-flipped coordinates: bottom inset sits at minY.
            rect.origin.y = docFrame.minY - bottom - (visibleHeight - docFrame.height) / 2
        }
        return rect
    }
}

#endif

// MARK: - iOS Implementation

#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass

private struct IOSZoomableImageView: UIViewRepresentable {
    let image: ProcessedPageImage
    let turningToward: ProcessedPageImage.ContentID?
    let controller: ImageZoomController
    let displaysHDR: Bool
    let insets: UIEdgeInsets
    let onCaptureArtwork: ((CGPoint) -> Void)?
    let viewport: ViewerViewport?
    let pointerResponder: (any ViewerPointerResponder)?
    let warp: PictureWarp
    let obscuredBottom: CGFloat

    func makeUIView(context: Context) -> IOSZoomableScrollView {
        let view = IOSZoomableScrollView()
        apply(to: view, animated: false)
        return view
    }

    func updateUIView(_ view: IOSZoomableScrollView, context: Context) {
        // Perspective: a change made in an animation is one here, unless motion is to be reduced.
        apply(to: view, animated: context.transaction.animation != nil && !context.environment.accessibilityReduceMotion)
    }

    private func apply(to view: IOSZoomableScrollView, animated: Bool) {
        view.zoomController = controller
        controller.target = view
        view.displaysHDR = displaysHDR
        view.setBaseInsets(insets, animated: animated)
        view.onCaptureArtwork = onCaptureArtwork
        // Overlay.
        view.viewport = viewport
        view.pointerResponder = pointerResponder
        view.obscuredBottom = obscuredBottom
        // Perspective.
        view.showWarp(warp, animated: animated)
        // Rotation animation: first where the page is headed, then the bitmap — which may be the one the picture is turning toward.
        view.turnImage(toward: turningToward)
        view.setImage(image.cgImage, contentID: image.contentID)
    }
}

/// UIScrollView subclass owning all zoom/fit behavior. Fit maintenance runs in
/// `layoutSubviews`, so rotation, split-view resizes, and inspector changes
/// re-fit synchronously. Centering is done through contentInset, which plays
/// correctly with bouncesZoom and rubber-band panning.
final class IOSZoomableScrollView: UIScrollView, UIScrollViewDelegate, UIContextMenuInteractionDelegate, ImageZoomTarget, ViewerScrolling {
    weak var zoomController: ImageZoomController?

    /// "Capture Artwork Here" from the long-press menu; receives the normalized, upper-left-origin point.
    var onCaptureArtwork: ((CGPoint) -> Void)?

    /// Overlay: where the picture is, reported as it moves (`reportViewport`) — and through which an overlay asks for a part of it to be scrolled into view.
    weak var viewport: ViewerViewport? {
        didSet {
            guard viewport !== oldValue else { return }
            if oldValue?.scroller === self { oldValue?.scroller = nil }
            viewport?.scroller = self
            reportViewport()
        }
    }
    /// Overlay: who hears about the pointer. While there is someone, a drag is theirs where they ask for it — and, as far as they claim them (`pointerClaims`), a tap, with double-tap-to-zoom standing back, and the context menu.
    weak var pointerResponder: (any ViewerPointerResponder)? {
        didSet { if pointerResponder !== oldValue { pointerResponderDidChange() } }
    }
    private let doubleTapRecognizer = UITapGestureRecognizer()
    private let overlayTapRecognizer = UITapGestureRecognizer()
    private let overlayDragRecognizer = OverlayDragRecognizer()
    private let overlayHoverRecognizer = UIHoverGestureRecognizer()
    /// A zoom command is animating: what is drawn over the picture is told to arrive with it.
    private var isAnimatingZoom = false

    private let imageView = UIImageView()
    private var lastCGImage: CGImage?
    private var currentContentID: ProcessedPageImage.ContentID?
    /// Rotation animation.
    private let turn = PageTurnAnimator()
    /// Perspective.
    private let warpPresenter = PictureWarpPresenter()

    private var pendingFitReset = false
    private var lastFitScale: CGFloat = 0
    private var lastLayoutViewport: CGSize = .zero
    private var lastLayoutInsets: UIEdgeInsets = .zero

    /// System-managed HDR display: `.high` shows HDR content with full headroom,
    /// `.standard` has the system tone-map it down to SDR. No effect on SDR images.
    var displaysHDR = false {
        didSet {
            guard displaysHDR != oldValue else { return }
            imageView.preferredImageDynamicRange = displaysHDR ? .high : .standard
        }
    }

    private(set) var baseInsets: UIEdgeInsets = .zero {
        didSet {
            if baseInsets != oldValue {
                setNeedsLayout()
            }
        }
    }

    /// Overlay: how much of the bottom of the view something outside its safe area covers — the iPhone's text sheet (see `ZoomableImageView.obscuredBottom`). **Not part of the fit**: the picture is fitted into `baseInsets` as always. It is room to scroll: the picture can be moved up until its bottom edge clears what covers it, which is how a line under the sheet is brought into view. And it is taken off what is reported as the free part of the viewer.
    var obscuredBottom: CGFloat = 0 {
        didSet {
            guard abs(obscuredBottom - oldValue) > 0.5 else { return }
            centerContent()
            clampContentOffset()
            reportViewport()
        }
    }

    /// The insets of the part of the view that is free: `baseInsets`, with the bottom raised to clear what covers it.
    private var freeInsets: UIEdgeInsets {
        var insets = baseInsets
        insets.bottom = max(insets.bottom, obscuredBottom)
        return insets
    }

    /// Back inside what can be scrolled to, after the room at the bottom has shrunk (the sheet went down): the scroll view doesn't see to that by itself until it is next touched.
    private func clampContentOffset() {
        guard !isDragging, !isDecelerating, !isZooming else { return }
        let maxY = max(-contentInset.top, contentSize.height + contentInset.bottom - bounds.height)
        if contentOffset.y > maxY + 0.5 {
            setContentOffset(CGPoint(x: contentOffset.x, y: maxY), animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
        }
    }

    /// The insets changed. In an animation — an overlay's bar arriving at the bottom edge, or leaving — the picture moves to its new fit rather than jumping there, and what is drawn over it is told to go along.
    func setBaseInsets(_ insets: UIEdgeInsets, animated: Bool) {
        guard insets != baseInsets else { return }
        guard animated, window != nil, imageView.image != nil else {
            baseInsets = insets
            return
        }
        isAnimatingZoom = true
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.baseInsets = insets
            self.layoutIfNeeded()
        } completion: { _ in
            self.isAnimatingZoom = false
        }
    }

    init() {
        super.init(frame: .zero)

        delegate = self
        backgroundColor = .clear
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false

        // Bouncy zoom and pan
        bouncesZoom = true
        alwaysBounceVertical = true
        alwaysBounceHorizontal = true

        minimumZoomScale = 1
        maximumZoomScale = 1

        imageView.contentMode = .scaleToFill
        imageView.preferredImageDynamicRange = .standard // matches displaysHDR's initial value
        addSubview(imageView)

        doubleTapRecognizer.addTarget(self, action: #selector(handleDoubleTap(_:)))
        doubleTapRecognizer.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTapRecognizer)

        // Long-press → context menu with "Capture Artwork Here".
        imageView.isUserInteractionEnabled = true
        imageView.addInteraction(UIContextMenuInteraction(delegate: self))

        // Overlay: a tap, a pointer's hovering, and a one-finger drag where the overlay asks for it (`gestureRecognizerShouldBegin`) — scrolling waits for that one to say no. Off until an overlay wants the pointer.
        overlayTapRecognizer.addTarget(self, action: #selector(handleOverlayTap(_:)))
        overlayDragRecognizer.addTarget(self, action: #selector(handleOverlayDrag(_:)))
        overlayDragRecognizer.maximumNumberOfTouches = 1
        overlayHoverRecognizer.addTarget(self, action: #selector(handleOverlayHover(_:)))
        for recognizer in [overlayTapRecognizer, overlayDragRecognizer, overlayHoverRecognizer] {
            recognizer.isEnabled = false
            addGestureRecognizer(recognizer)
        }
        panGestureRecognizer.require(toFail: overlayDragRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: Context menu (artwork capture)

    /// The image view's bounds equal the bitmap's pixel size (zoom is applied by the scroll view's transform), so the interaction's location in the image view divided by its bounds is the normalized position; UIKit is already top-down. Whatever the overlay that is up has for that spot (`pointerMenuItems`) goes above the viewer's own item.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard imageView.image != nil, imageView.bounds.width > 0, imageView.bounds.height > 0 else { return nil }
        // Overlay: its own items for this place, and whether the viewer's are still offered beside them (an overlay that is a mode of the page claims the menu; the page is busy).
        let overlayItems = pointerLocation(atImagePoint: location).flatMap { pointerResponder?.pointerMenuItems(at: $0) } ?? []
        let capture = pointerResponder?.pointerClaims.contains(.contextMenu) == true ? nil : onCaptureArtwork
        guard !overlayItems.isEmpty || capture != nil else { return nil }
        let normalized = CGPoint(
            x: min(max(location.x / imageView.bounds.width, 0), 1),
            y: min(max(location.y / imageView.bounds.height, 0), 1)
        )
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            var sections: [UIMenuElement] = []
            if !overlayItems.isEmpty {
                let actions = overlayItems.map { item in
                    UIAction(
                        title: item.title,
                        image: item.systemImage.flatMap { UIImage(systemName: $0) },
                        state: item.isOn == true ? .on : .off
                    ) { _ in item.action() }
                }
                sections.append(UIMenu(options: .displayInline, children: actions))
            }
            if let capture {
                sections.append(UIMenu(options: .displayInline, children: [
                    UIAction(title: String(localized: "Capture Artwork Here…"), image: UIImage(systemName: "crop")) { _ in
                        capture(normalized)
                    }
                ]))
            }
            return UIMenu(children: sections)
        }
    }

    // MARK: Content

    func setImage(_ cgImage: CGImage, contentID: ProcessedPageImage.ContentID) {
        guard cgImage !== lastCGImage || contentID != currentContentID else { return }

        let sameContent = (contentID == currentContentID)
        // Rotation animation: the bitmap the picture is turning toward waits until it has turned.
        if !sameContent, !turn.admits(cgImage, contentID: contentID, over: currentContentID) { return }
        lastCGImage = cgImage
        currentContentID = contentID

        let uiImage = UIImage(cgImage: cgImage)

        if sameContent {
            // Adjustment tweak (contrast/black point): swap pixels, keep zoom and scroll.
            imageView.image = uiImage
            return
        }

        turn.reset() // Rotation animation: the new bitmap is where the turned one was held.
        // Reset the zoom transform before resizing the image view so frame math stays sane.
        minimumZoomScale = 1
        maximumZoomScale = 1
        zoomScale = 1
        imageView.image = uiImage
        imageView.frame = CGRect(origin: .zero, size: uiImage.size)
        contentSize = uiImage.size
        warpPresenter.refresh(on: imageView.layer, yRunsUp: false) // Perspective: another size of picture.

        pendingFitReset = true
        setNeedsLayout()
        fitToViewportIfNeeded() // fit immediately if we already have a viewport — no flash
        centerContent()
        reportViewport()
    }

    // MARK: Perspective (see PictureWarpPresenter)

    func showWarp(_ warp: PictureWarp, animated: Bool) {
        warpPresenter.show(warp, on: imageView.layer, yRunsUp: false, animated: animated)
    }

    // MARK: Rotation animation (see PageTurnAnimator)

    func turnImage(toward requested: ProcessedPageImage.ContentID?) {
        turn.turn(toward: requested, from: currentContentID, geometry: turnGeometry) { [weak self] in
            guard let self, let waiting = self.turn.takeWaiting() else { return }
            self.setImage(waiting.image, contentID: waiting.contentID)
        }
    }

    private var turnGeometry: PageTurnAnimator.Geometry? {
        // The visible area in content coordinates, which are the image view's superview's.
        let visible = bounds.inset(by: baseInsets)
        guard zoomScale > 0, visible.width > 1, visible.height > 1 else { return nil }
        return PageTurnAnimator.Geometry(
            layer: imageView.layer,
            zoom: zoomScale,
            viewport: visible.size,
            centerOffset: CGPoint(x: visible.midX - imageView.center.x, y: visible.midY - imageView.center.y),
            clockwise: 1
        )
    }

    // MARK: Fit Maintenance

    override func layoutSubviews() {
        super.layoutSubviews()
        fitToViewportIfNeeded()
        centerContent()
        reportViewport()
    }

    /// Same invariant as macOS: at fit → stay at fit through resizes; zoomed in →
    /// preserve the absolute zoom and re-clamp to the new limits.
    private func fitToViewportIfNeeded() {
        guard let image = imageView.image,
              image.size.width > 0, image.size.height > 0 else { return }
        let viewport = bounds.inset(by: baseInsets).size
        guard viewport.width > 1, viewport.height > 1 else { return }
        guard pendingFitReset || viewport != lastLayoutViewport || baseInsets != lastLayoutInsets else { return }

        let fit = min(viewport.width / image.size.width, viewport.height / image.size.height)
        let wasAtFit = lastFitScale == 0 || zoomScale <= lastFitScale + 0.001

        minimumZoomScale = fit
        maximumZoomScale = max(fit * 10, 1.0)

        if pendingFitReset || wasAtFit || zoomScale < fit {
            zoomScale = fit
            centerContent()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        } else if zoomScale > maximumZoomScale {
            zoomScale = maximumZoomScale
        }

        pendingFitReset = false
        lastFitScale = fit
        lastLayoutViewport = viewport
        lastLayoutInsets = baseInsets
        reportZoomState()
    }

    /// Centers content smaller than the visible area by padding contentInset.
    private func centerContent() {
        let visible = bounds.inset(by: baseInsets)
        let extraX = max(0, (visible.width - contentSize.width) / 2)
        let extraY = max(0, (visible.height - contentSize.height) / 2)
        // Overlay: room to scroll the picture's bottom edge up to the top of whatever covers the bottom of the view (`obscuredBottom`). Where the picture rests is not changed by it.
        let room = max(0, obscuredBottom - baseInsets.bottom - extraY)
        let newInset = UIEdgeInsets(
            top: baseInsets.top + extraY,
            left: baseInsets.left + extraX,
            bottom: baseInsets.bottom + extraY + room,
            right: baseInsets.right + extraX
        )
        if contentInset != newInset {
            contentInset = newInset
        }
    }

    // MARK: Zoom Commands

    func zoomIn() {
        animateZoom(to: min(zoomScale * 1.25, maximumZoomScale))
    }

    func zoomOut() {
        animateZoom(to: max(zoomScale * 0.8, minimumZoomScale))
    }

    func zoomToFit() {
        animateZoom(to: minimumZoomScale)
    }

    private func animateZoom(to scale: CGFloat) {
        guard abs(scale - zoomScale) > 0.0001 else { return }
        // With Reduce Motion the zoom is just there. `isAnimatingZoom` stays off, or what is drawn over the picture would travel to where the picture already is.
        guard !UIAccessibility.isReduceMotionEnabled else {
            setZoomScale(scale, animated: false)
            return
        }
        animatingZoom { setZoomScale(scale, animated: true) }
    }

    /// Runs `zoom`, which starts an animated zoom of the scroll view's own.
    private func animatingZoom(_ zoom: () -> Void) {
        // Overlay: the geometry reported until the zoom ends is where the picture is going. (`scrollViewDidEndZooming` clears this; the timer is for a zoom that ends without it.)
        isAnimatingZoom = true
        zoom()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.isAnimatingZoom = false
        }
    }

    // MARK: Gestures

    /// Double-tap toggles between fit and 2.5× fit at the tap point.
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let fit = minimumZoomScale
        if zoomScale > fit * 1.01 {
            animateZoom(to: fit)
        } else {
            let point = gesture.location(in: imageView)
            let targetScale = min(fit * 2.5, maximumZoomScale)
            let size = CGSize(width: bounds.width / targetScale, height: bounds.height / targetScale)
            let rect = CGRect(
                x: point.x - size.width / 2,
                y: point.y - size.height / 2,
                width: size.width,
                height: size.height
            )
            if UIAccessibility.isReduceMotionEnabled {
                zoom(to: rect, animated: false)
            } else {
                animatingZoom { zoom(to: rect, animated: true) }
            }
        }
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        reportZoomState()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        isAnimatingZoom = false
        reportZoomState()
        reportViewport()
    }

    // MARK: Zoom Reporting

    private func reportZoomState() {
        guard lastFitScale > 0 else { return }
        zoomController?.reportZoomLevel(zoomScale / lastFitScale)
    }

    // MARK: Overlay: where the picture is

    private func reportViewport() {
        guard let viewport else { return }
        // The image view's frame is in content coordinates; the scroll view's bounds begin at the content offset.
        let picture = imageView.image == nil ? .zero : imageView.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        viewport.report(
            pictureFrame: picture,
            visibleFrame: CGRect(origin: .zero, size: bounds.size).inset(by: freeInsets),
            animation: isAnimatingZoom ? .easeInOut(duration: 0.3) : nil
        )
    }

    // MARK: Overlay: scrolling a part of the picture into view

    func revealPictureRect(_ normalized: CGRect, animated: Bool) {
        let size = imageView.bounds.size
        guard imageView.image != nil, size.width > 0, size.height > 0 else { return }
        // The rectangle in the image view's own coordinates (the bitmap's pixels), then in the scroll view's — whose bounds begin at the content offset.
        let inImage = CGRect(x: normalized.minX * size.width, y: normalized.minY * size.height, width: normalized.width * size.width, height: normalized.height * size.height)
        let target = imageView.convert(inImage, to: self)
        let visible = bounds.inset(by: freeInsets)
        guard visible.width > 0, visible.height > 0 else { return }

        var offset = contentOffset
        offset.x += ViewerReveal.shift(of: target.minX...target.maxX, into: visible.minX...visible.maxX, resting: 0.5)
        offset.y += ViewerReveal.shift(of: target.minY...target.maxY, into: visible.minY...visible.maxY, resting: ViewerReveal.restingHeight)
        offset = constrained(offset)
        guard abs(offset.x - contentOffset.x) > 0.5 || abs(offset.y - contentOffset.y) > 0.5 else { return }

        guard animated, window != nil else {
            contentOffset = offset
            return
        }
        // What is drawn over the picture is told where it is going, and goes along (as for a zoom command).
        isAnimatingZoom = true
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState]) {
            self.contentOffset = offset
            self.layoutIfNeeded()
        } completion: { _ in
            self.isAnimatingZoom = false
        }
    }

    /// No further than the picture can be scrolled.
    private func constrained(_ offset: CGPoint) -> CGPoint {
        let minX = -contentInset.left, maxX = max(minX, contentSize.width + contentInset.right - bounds.width)
        let minY = -contentInset.top, maxY = max(minY, contentSize.height + contentInset.bottom - bounds.height)
        return CGPoint(x: min(max(offset.x, minX), maxX), y: min(max(offset.y, minY), maxY))
    }

    // MARK: Scrolling by a page (assistive technologies)

    func scrollByPage(toward edge: Edge) {
        let visible = bounds.inset(by: freeInsets)
        guard visible.width > 0, visible.height > 0 else { return }
        // A strip of what was in view stays there, to go on reading from.
        let step = CGSize(width: visible.width * 0.85, height: visible.height * 0.85)
        var offset = contentOffset
        switch edge {
        case .top: offset.y -= step.height
        case .bottom: offset.y += step.height
        case .leading: offset.x -= step.width
        case .trailing: offset.x += step.width
        }
        contentOffset = constrained(offset)
    }

    // MARK: Overlay: the pointer

    private func pointerResponderDidChange() {
        let isActive = pointerResponder != nil
        // A tap is the overlay's only where it claims taps; where it doesn't, double-tap-to-zoom stays.
        let takesTaps = pointerResponder?.pointerClaims.contains(.taps) == true
        overlayTapRecognizer.isEnabled = takesTaps
        overlayDragRecognizer.isEnabled = isActive
        overlayHoverRecognizer.isEnabled = isActive
        doubleTapRecognizer.isEnabled = !takesTaps
    }

    private func pointerLocation(of gesture: UIGestureRecognizer) -> ViewerPointerLocation? {
        pointerLocation(atImagePoint: gesture.location(in: imageView))
    }

    /// A point in the image view's own coordinates — which are the bitmap's pixels; the zoom is its transform — as a place on the picture.
    private func pointerLocation(atImagePoint point: CGPoint) -> ViewerPointerLocation? {
        let size = imageView.bounds.size
        guard imageView.image != nil, size.width > 0, size.height > 0 else { return nil }
        // The scroll view's bounds begin at the content offset.
        let inView = imageView.convert(point, to: self)
        return ViewerPointerLocation(
            point: CGPoint(x: point.x / size.width, y: point.y / size.height),
            pictureSize: CGSize(width: size.width * zoomScale, height: size.height * zoomScale),
            viewPoint: CGPoint(x: inView.x - bounds.minX, y: inView.y - bounds.minY),
            visibleFrame: CGRect(origin: .zero, size: bounds.size).inset(by: freeInsets)
        )
    }

    /// Where the drag's finger came down, as a place on the picture.
    private var overlayDragStart: ViewerPointerLocation? {
        overlayDragRecognizer.touchDownLocation.flatMap { pointerLocation(atImagePoint: imageView.convert($0, from: nil)) }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === overlayDragRecognizer else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        // A drag scrolls the page unless the overlay has something of its own where it began.
        guard let pointerResponder, let location = overlayDragStart ?? pointerLocation(of: gestureRecognizer) else { return false }
        return pointerResponder.pointerDragReplacesScrolling(at: location)
    }

    @objc private func handleOverlayTap(_ gesture: UITapGestureRecognizer) {
        guard let pointerResponder, let location = pointerLocation(of: gesture) else { return }
        pointerResponder.pointerTapped(at: location)
    }

    @objc private func handleOverlayDrag(_ gesture: UIPanGestureRecognizer) {
        guard let pointerResponder else { return }
        switch gesture.state {
        case .began:
            guard let current = pointerLocation(of: gesture) else { return }
            // Recognized a few points into the drag: it began where the finger came down — the place that was asked about.
            pointerResponder.pointerDragBegan(at: overlayDragStart ?? current)
            pointerResponder.pointerDragMoved(to: current)
        case .changed:
            if let current = pointerLocation(of: gesture) { pointerResponder.pointerDragMoved(to: current) }
        case .ended, .cancelled, .failed:
            pointerResponder.pointerDragEnded()
        default:
            break
        }
    }

    /// The end of hovering isn't passed on: it is what moving onto a control drawn over the picture looks like, too (see `ViewerPointerResponder`).
    @objc private func handleOverlayHover(_ gesture: UIHoverGestureRecognizer) {
        guard let pointerResponder, gesture.state == .began || gesture.state == .changed else { return }
        pointerResponder.pointerMoved(to: pointerLocation(of: gesture))
    }
}

/// A one-finger drag that remembers where the finger came down. A pan is recognized a few points into the drag, and by then `location(in:)` is there — a drag begun just inside something would seem to have begun outside it.
private final class OverlayDragRecognizer: UIPanGestureRecognizer {
    /// In the window's coordinates.
    private(set) var touchDownLocation: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touchDownLocation == nil { touchDownLocation = touches.first?.location(in: nil) }
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        super.reset()
        touchDownLocation = nil
    }
}

#endif

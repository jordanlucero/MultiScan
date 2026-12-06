// Platform-native zoomable image view using NSScrollView (macOS) / UIScrollView (iOS).
//
// All fit-to-window logic lives inside the platform view's layout pass, so the image
// tracks sidebar/inspector/window resizes synchronously, frame by frame. Zoom commands
// flow through ImageZoomController (menu bar reaches it via FocusedValues) — no
// NotificationCenter, no cross-window leakage.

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
            onCaptureArtwork: onCaptureArtwork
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
            onCaptureArtwork: onCaptureArtwork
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

    func makeNSView(context: Context) -> MacZoomableScrollView {
        let view = MacZoomableScrollView()
        apply(to: view)
        return view
    }

    func updateNSView(_ view: MacZoomableScrollView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: MacZoomableScrollView) {
        view.zoomController = controller
        controller.target = view
        view.displaysHDR = displaysHDR
        view.baseInsets = insets
        view.onCaptureArtwork = onCaptureArtwork
        // Rotation animation: first where the page is headed, then the bitmap — which may be the one the picture is turning toward.
        view.turnImage(toward: turningToward)
        view.setImage(image.cgImage, contentID: image.contentID)
    }
}

/// NSScrollView subclass owning all zoom/fit behavior. Fit maintenance runs
/// synchronously in `setFrameSize`/`layout`, so the image tracks animated
/// sidebar/inspector resizes without notification races.
final class MacZoomableScrollView: NSScrollView, ImageZoomTarget {
    weak var zoomController: ImageZoomController?

    /// "Capture Artwork Here…" from the right-click menu; receives the normalized, upper-left-origin point.
    var onCaptureArtwork: ((CGPoint) -> Void)?
    private var pendingCapturePoint: CGPoint?

    private let imageView = NSImageView()
    private var lastCGImage: CGImage?
    private var currentContentID: ProcessedPageImage.ContentID?
    /// Rotation animation.
    private let turn = PageTurnAnimator()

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
        pendingFitReset = true
        needsLayout = true
        fitToViewportIfNeeded() // fit immediately if we already have a viewport — no flash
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

        minMagnification = fit
        maxMagnification = max(fit * 10, 1.0)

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
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.allowsImplicitAnimation = true
            self.setMagnification(clamped, centeredAt: point)
        }
    }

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

    /// Right-click on the page: offer to capture artwork at that spot. The image view's frame equals the bitmap's pixel size (`imageScaling = .scaleNone`), so a point in its coordinates divided by its size *is* the normalized position — only the y axis needs flipping (AppKit is bottom-up).
    override func rightMouseDown(with event: NSEvent) {
        guard onCaptureArtwork != nil, imageView.image != nil, imageView.bounds.width > 0, imageView.bounds.height > 0 else {
            super.rightMouseDown(with: event)
            return
        }
        let point = imageView.convert(event.locationInWindow, from: nil)
        let normalized = CGPoint(
            x: min(max(point.x / imageView.bounds.width, 0), 1),
            y: min(max(1 - point.y / imageView.bounds.height, 0), 1)
        )
        // The menu action fires asynchronously; it reads the point from here.
        pendingCapturePoint = normalized

        let menu = NSMenu()
        let capture = NSMenuItem(title: String(localized: "Capture Artwork Here…"), action: #selector(captureArtworkHere), keyEquivalent: "")
        capture.target = self
        menu.addItem(capture)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func captureArtworkHere() {
        guard let point = pendingCapturePoint else { return }
        pendingCapturePoint = nil
        onCaptureArtwork?(point)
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
    }

    private func reportZoomState() {
        guard lastFitScale > 0 else { return }
        zoomController?.reportZoomLevel(magnification / lastFitScale)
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

private struct IOSZoomableImageView: UIViewRepresentable {
    let image: ProcessedPageImage
    let turningToward: ProcessedPageImage.ContentID?
    let controller: ImageZoomController
    let displaysHDR: Bool
    let insets: UIEdgeInsets
    let onCaptureArtwork: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> IOSZoomableScrollView {
        let view = IOSZoomableScrollView()
        apply(to: view)
        return view
    }

    func updateUIView(_ view: IOSZoomableScrollView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: IOSZoomableScrollView) {
        view.zoomController = controller
        controller.target = view
        view.displaysHDR = displaysHDR
        view.baseInsets = insets
        view.onCaptureArtwork = onCaptureArtwork
        // Rotation animation: first where the page is headed, then the bitmap — which may be the one the picture is turning toward.
        view.turnImage(toward: turningToward)
        view.setImage(image.cgImage, contentID: image.contentID)
    }
}

/// UIScrollView subclass owning all zoom/fit behavior. Fit maintenance runs in
/// `layoutSubviews`, so rotation, split-view resizes, and inspector changes
/// re-fit synchronously. Centering is done through contentInset, which plays
/// correctly with bouncesZoom and rubber-band panning.
final class IOSZoomableScrollView: UIScrollView, UIScrollViewDelegate, UIContextMenuInteractionDelegate, ImageZoomTarget {
    weak var zoomController: ImageZoomController?

    /// "Capture Artwork Here" from the long-press menu; receives the normalized, upper-left-origin point.
    var onCaptureArtwork: ((CGPoint) -> Void)?

    private let imageView = UIImageView()
    private var lastCGImage: CGImage?
    private var currentContentID: ProcessedPageImage.ContentID?
    /// Rotation animation.
    private let turn = PageTurnAnimator()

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

    var baseInsets: UIEdgeInsets = .zero {
        didSet {
            if baseInsets != oldValue {
                setNeedsLayout()
            }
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

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        // Long-press → context menu with "Capture Artwork Here".
        imageView.isUserInteractionEnabled = true
        imageView.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: Context menu (artwork capture)

    /// The image view's bounds equal the bitmap's pixel size (zoom is applied by the scroll view's transform), so the interaction's location in the image view divided by its bounds is the normalized position; UIKit is already top-down.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let onCaptureArtwork, imageView.image != nil, imageView.bounds.width > 0, imageView.bounds.height > 0 else { return nil }
        let normalized = CGPoint(
            x: min(max(location.x / imageView.bounds.width, 0), 1),
            y: min(max(location.y / imageView.bounds.height, 0), 1)
        )
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Capture Artwork Here…"), image: UIImage(systemName: "crop")) { _ in
                    onCaptureArtwork(normalized)
                }
            ])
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

        pendingFitReset = true
        setNeedsLayout()
        fitToViewportIfNeeded() // fit immediately if we already have a viewport — no flash
        centerContent()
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
        let newInset = UIEdgeInsets(
            top: baseInsets.top + extraY,
            left: baseInsets.left + extraX,
            bottom: baseInsets.bottom + extraY,
            right: baseInsets.right + extraX
        )
        if contentInset != newInset {
            contentInset = newInset
        }
    }

    // MARK: Zoom Commands

    func zoomIn() {
        setZoomScale(min(zoomScale * 1.25, maximumZoomScale), animated: true)
    }

    func zoomOut() {
        setZoomScale(max(zoomScale * 0.8, minimumZoomScale), animated: true)
    }

    func zoomToFit() {
        setZoomScale(minimumZoomScale, animated: true)
    }

    // MARK: Gestures

    /// Double-tap toggles between fit and 2.5× fit at the tap point.
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let fit = minimumZoomScale
        if zoomScale > fit * 1.01 {
            setZoomScale(fit, animated: true)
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
            zoom(to: rect, animated: true)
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
        reportZoomState()
    }

    // MARK: Zoom Reporting

    private func reportZoomState() {
        guard lastFitScale > 0 else { return }
        zoomController?.reportZoomLevel(zoomScale / lastFitScale)
    }
}

#endif

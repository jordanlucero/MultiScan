//
//  ReviewOverlay.swift
//  MultiScan
//
//  What the review view can show *on top of the page*: a mode the viewer is in, drawn over the picture, with a line in the status bar at the top. Capturing artwork was the first (`ArtworkCaptureOverlay.swift`), the Line Guide is the second (`LineGuideOverlay.swift`); this file is everything such a mode has in common, so that the next one is a file of its own and a line in `ReviewView` that starts it.
//
//  ## The pieces
//  - **`ReviewOverlay`** — the mode: the page it is about, what the status bar says (if anything), and what it draws. `ReviewView` owns the one that is up (`overlay`), hands it to `ImageViewer`, and takes it down when another page comes on screen, on Cancel / Escape, or when the overlay says it is finished. An overlay that is a way of looking at *every* page (`staysAcrossPages`: the Line Guide) is kept beside that one instead, and stands back while it is up.
//  - **`ViewerViewport`** — where the picture is on screen. The platform scroll views report it as it is scrolled and zoomed; an overlay turns its own normalized rectangles (0…1, upper-left origin, on the page as displayed — the space captures are stored in) into frames with it. It is also how an overlay asks for a part of the picture to be scrolled into view (`reveal`).
//  - **`ViewerPointerResponder`** — what the pointer does over the picture: hovering, a click or tap, a drag. The scroll views send these to the overlay. **This is instead of SwiftUI gestures on the overlay**, and the reason the overlay's own views don't take hits: a view drawn over the scroll view that can be hit takes scrolling and pinching away from it — on a page that is one large picture, all of it. Only real controls (a button, a selection's handles) are hit-testable. How much of the viewer's own behavior stands back meanwhile is the responder's to say (`pointerClaims`), and it can put items of its own into the viewer's context menu (`pointerMenuItems`).
//  - **`ReviewOverlayHost`** — puts an overlay's content over the picture, in the scroll view's own coordinates.
//  - **`PictureDimming`**, **`View.placed(over:in:)`**, **`PictureAreaOutline`**, **`PictureAreaButton`**, **`SelectionHandles`** — what an overlay is drawn with: the dimming with the areas of interest left bright (and what has left the page's frame dimmed further), the line around an area — tinted lightly while it is the one in question — the capsule button in the middle of one, and the handles of a rectangle made by hand (`SelectionHandle` is their arithmetic).
//  - **`pictureWarp`** and **`controls(in:)`** — two things an overlay may add: the picture itself shown turned in space while it is up (`PictureWarp`; the viewer turns it back when the overlay goes), and controls of its own at the viewer's edges. `PerspectiveControls.swift` is both, for any overlay that wants them.
//  - **`ReviewStatus`** / **`ReviewStatusBar`** — the bar at the top of the review view. A page operation's progress and an overlay's prompt are the same bar. The bar itself tells VoiceOver nothing when it comes up or changes: whoever shows it does, with what the status has for that (`spoken`).
//
//  ## Without a pointer
//  An overlay that is worked with the pointer needs another way in for everyone who has none: `ViewerPointerResponder` hears nothing from VoiceOver, Switch Control or a keyboard. What it offers on the page is there as accessibility elements and as buttons that can be tabbed to, the handles of a selection answer the arrow keys and say where their edge is, and what a click on bare page does is a second button in the status bar (`ReviewStatus.secondaryAction`). ⚠️ `position` and `placed(over:in:)` come after everything that is about the view itself: what follows them applies to a view as large as the viewer. (For VoiceOver, a selection's eight handles once lay on top of each other that way, each covering the whole page.)
//
//  ## Adding an overlay
//  A class that is `@Observable` and conforms to `ReviewOverlay` (and to `ViewerPointerResponder`, if it wants the pointer), with a view for its content; `ReviewView.present(_:)` to start it. Nothing in the viewer or the scroll views knows which overlay is up.
//

import SwiftUI
import SwiftData

// MARK: - The overlay

/// A mode of the review view, drawn on top of the page.
protocol ReviewOverlay: AnyObject, Observable {
    /// The page the overlay is about. It is taken down when another page comes on screen — unless it `staysAcrossPages`.
    var page: Page { get }

    /// What the status bar says while the overlay is up — what to do next, or what is being done. `nil`: nothing, and no bar.
    var status: ReviewStatus? { get }

    /// What is drawn over `picture`. `viewport` says where the picture is; both change under the overlay (the page is zoomed, turned, adjusted).
    func content(over picture: ProcessedPageImage, in viewport: ViewerViewport) -> AnyView

    /// How the picture itself is shown while the overlay is up: turned in space, if the overlay has a use for that. The viewer shows it, and turns the picture back when the overlay goes. Not turned, unless an overlay says otherwise.
    var pictureWarp: PictureWarp { get }

    /// Controls of the overlay's own at the edges of the viewer — laid out in the part of it that bars and panels leave free, unlike `content`. `nil`: none, which is the default.
    func controls(in viewport: ViewerViewport) -> AnyView?

    /// How much of the viewer's bottom edge those controls take up all the time, measured from that edge: the picture is fitted above it, so that none of the page is under them. 0, the default, for none — and for controls that come and go.
    var bottomControlsHeight: CGFloat { get }

    /// The overlay is a way of looking at the project rather than something done to one page: it goes on from page to page (its `page` follows), and it is shown over whatever picture is on screen — the one before included, for the moment the next is being decoded, so that the dimming doesn't blink at every turn of a page. What it draws has to be about the `picture` it is given. `false`, the default: an overlay is about one page and is shown over that page only.
    var staysAcrossPages: Bool { get }

    /// The person called the overlay off — Cancel, Escape, the tool that started it — and it is about to be taken down: what it still has under way is to come to nothing. Not called when it goes for another reason (another page, the project closed), where what was asked for is still wanted. Nothing to do, by default.
    func cancel()
}

extension ReviewOverlay {
    /// The overlay itself, if it takes the pointer.
    var pointerResponder: (any ViewerPointerResponder)? {
        self as? any ViewerPointerResponder
    }

    var pictureWarp: PictureWarp { .identity }

    func controls(in viewport: ViewerViewport) -> AnyView? { nil }

    var bottomControlsHeight: CGFloat { 0 }

    var staysAcrossPages: Bool { false }

    func cancel() {}
}

// MARK: - Where the picture is

/// Where the page's picture is on screen, as the platform scroll view reports it — frame by frame while it is scrolled and zoomed. Only overlay views read it, so only they are laid out again when it moves.
@Observable
final class ViewerViewport {
    /// The picture's frame in the viewer's own coordinates (points, upper-left origin). Empty until a picture has been laid out.
    private(set) var pictureFrame: CGRect = .zero
    /// The part of the viewer that the bars and panels floating over it leave free, in the same coordinates.
    private(set) var visibleFrame: CGRect = .zero

    var hasPicture: Bool {
        pictureFrame.width > 0 && pictureFrame.height > 0
    }

    /// The scroll view showing the picture, for `reveal`. Set by the scroll view itself when it is given this viewport.
    @ObservationIgnored weak var scroller: (any ViewerScrolling)?

    /// Asks for a normalized rectangle of the picture to be brought into the part of the viewer that is free — scrolled there, never zoomed; nothing happens when it is in view already, or when the picture can't be moved that far.
    func reveal(_ normalized: CGRect, animated: Bool = true) {
        scroller?.revealPictureRect(normalized, animated: animated)
    }

    /// Called by the scroll view. `animation` is set when the scroll view is animating to this place itself (a zoom command), so that what is drawn over the picture arrives with it.
    func report(pictureFrame: CGRect, visibleFrame: CGRect, animation: Animation? = nil) {
        guard !Self.isSame(pictureFrame, self.pictureFrame) || !Self.isSame(visibleFrame, self.visibleFrame) else { return }
        if let animation {
            withAnimation(animation) {
                self.pictureFrame = pictureFrame
                self.visibleFrame = visibleFrame
            }
        } else {
            self.pictureFrame = pictureFrame
            self.visibleFrame = visibleFrame
        }
    }

    private static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
    }

    /// Where a normalized rectangle of the picture is in the viewer.
    func frame(of normalized: CGRect) -> CGRect {
        CGRect(
            x: pictureFrame.minX + normalized.minX * pictureFrame.width,
            y: pictureFrame.minY + normalized.minY * pictureFrame.height,
            width: normalized.width * pictureFrame.width,
            height: normalized.height * pictureFrame.height
        )
    }

    /// The place on the picture that is in the middle of what is in view, normalized. The middle of the picture, as long as nothing is known.
    ///
    /// - Parameter covered: how much of it, from the top, the status bar lies over. Counted up to half of what is in view.
    func visibleCenter(below covered: CGFloat = 0) -> CGPoint {
        guard hasPicture, !visibleFrame.isEmpty else { return CGPoint(x: 0.5, y: 0.5) }
        let middle = visibleFrame.midY + min(max(covered, 0), visibleFrame.height / 2) / 2
        return CGPoint(
            x: min(max((visibleFrame.midX - pictureFrame.minX) / pictureFrame.width, 0), 1),
            y: min(max((middle - pictureFrame.minY) / pictureFrame.height, 0), 1)
        )
    }

    /// A distance on screen as a fraction of the picture.
    func normalized(_ translation: CGSize) -> CGSize {
        guard hasPicture else { return .zero }
        return CGSize(width: translation.width / pictureFrame.width, height: translation.height / pictureFrame.height)
    }
}

/// What can scroll the picture for an overlay: the platform scroll views.
protocol ViewerScrolling: AnyObject {
    /// Scrolls so that `normalized` — a rectangle of the picture, 0…1 with an upper-left origin — is in the part of the viewer bars and panels leave free. Out of view above or below, it is put a little above the middle of that part rather than at its very edge, so that the lines after it are in view as well.
    func revealPictureRect(_ normalized: CGRect, animated: Bool)
}

// MARK: - The pointer

/// A place the pointer is at, in terms of the picture.
nonisolated struct ViewerPointerLocation: Equatable, Sendable {
    /// Normalized to the picture (0…1, upper-left origin). Outside that range beside the picture.
    var point: CGPoint
    /// The picture's size on screen, in points — for telling how far apart two places are as the eye sees them.
    var pictureSize: CGSize
    /// The same place in the viewer itself, in the coordinates `ViewerViewport` reports in — and the part of the viewer that bars and panels leave free. For what an overlay keeps at the viewer's edges. `nil` where the place isn't known that way (a test, a preview).
    var viewPoint: CGPoint?
    var visibleFrame: CGRect?

    var isOnPicture: Bool {
        point.x >= 0 && point.x <= 1 && point.y >= 0 && point.y <= 1
    }
}

/// What of the viewer's own behavior stands back while an overlay has the pointer.
nonisolated struct ViewerPointerClaims: OptionSet, Sendable {
    let rawValue: Int

    /// A click or tap is the overlay's (`pointerTapped`), and double-click / double-tap to zoom waits.
    static let taps = ViewerPointerClaims(rawValue: 1 << 0)
    /// The viewer's own context menu ("Capture Artwork Here…") isn't offered.
    static let contextMenu = ViewerPointerClaims(rawValue: 1 << 1)

    static let all: ViewerPointerClaims = [.taps, .contextMenu]
}

/// An item an overlay puts into the viewer's context menu.
struct ViewerMenuItem {
    var title: String
    var systemImage: String?
    /// A checkmark: on, off — or `nil` for an item that is not a setting.
    var isOn: Bool?
    var action: () -> Void
}

/// Receives what the pointer does over the picture while an overlay is up. The scroll views call it; they go on scrolling and zooming as always, and give up only what the responder claims (`pointerClaims`) — by default double-click-to-zoom and their context menu.
protocol ViewerPointerResponder: AnyObject {
    /// What of the viewer's own stands back. Everything, unless the responder says otherwise; a responder that only wants drags on something of its own claims nothing.
    var pointerClaims: ViewerPointerClaims { get }

    /// Items for the viewer's context menu at a place on the picture — above the viewer's own, where those are still offered. None, unless the responder says otherwise.
    func pointerMenuItems(at location: ViewerPointerLocation) -> [ViewerMenuItem]

    /// The pointer moved over the viewer with no button down (a Mac's pointer, an iPad's). `nil`: it left the viewer. An iPad never says so — there, leaving looks the same as moving onto a control drawn over the picture — so what was under the pointer last stays.
    func pointerMoved(to location: ViewerPointerLocation?)

    /// A click, or a tap.
    func pointerTapped(at location: ViewerPointerLocation)

    /// Asked on a touch screen, where a drag otherwise scrolls the page: whether one that starts here is the overlay's instead. (A Mac's mouse drag scrolls nothing and is always the overlay's.)
    func pointerDragReplacesScrolling(at location: ViewerPointerLocation) -> Bool

    func pointerDragBegan(at location: ViewerPointerLocation)
    func pointerDragMoved(to location: ViewerPointerLocation)
    func pointerDragEnded()
}

extension ViewerPointerResponder {
    var pointerClaims: ViewerPointerClaims { .all }

    func pointerMenuItems(at location: ViewerPointerLocation) -> [ViewerMenuItem] { [] }
}

// MARK: - Hosting

/// An overlay's content, laid over the picture. Attached to the scroll view itself (`ImageViewer`), so its coordinates are the ones `ViewerViewport` reports in.
struct ReviewOverlayHost: View {
    let overlay: any ReviewOverlay
    let picture: ProcessedPageImage
    let viewport: ViewerViewport

    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        overlay.content(over: picture, in: viewport)
            // Frames come from the scroll view, which counts from the left whatever the language.
            .environment(\.layoutDirection, .leftToRight)
            .environment(\.overlayLayoutDirection, layoutDirection)
    }
}

extension EnvironmentValues {
    /// The interface's own layout direction, for the controls of an overlay (the overlay as a whole is laid out left to right — see `ReviewOverlayHost`).
    @Entry var overlayLayoutDirection: LayoutDirection = .leftToRight
}

// MARK: - Drawing: dimming

/// The slight dimming an overlay lays over the viewer, with the areas it is about left bright — and, where the picture has been turned out of its frame, what has left the frame dimmed further.
struct PictureDimming: View {
    /// An area left at full brightness, in the viewer's coordinates.
    struct Spotlight: Identifiable, Equatable {
        var id: AnyHashable
        var frame: CGRect
        var cornerRadius: CGFloat = 2
    }

    var spotlights: [Spotlight] = []
    /// The picture's frame, when what lies outside it is to be dimmed further: the picture is shown turned (`PictureWarp`), and the parts of it that have left the frame are not part of anything that can be captured. `nil`: nothing has left.
    var croppingTo: CGRect? = nil

    static let opacity = 0.32
    /// On top of `opacity`, outside the frame. Together they leave about a third of the light.
    static let croppedOpacity = 0.5

    var body: some View {
        ZStack {
            Color.black.opacity(Self.opacity)
            if let croppingTo {
                Surroundings(hole: croppingTo)
                    .fill(.black.opacity(Self.croppedOpacity), style: FillStyle(eoFill: true))
                    .transition(.opacity)
            }
            ForEach(spotlights) { spotlight in
                RoundedRectangle(cornerRadius: spotlight.cornerRadius, style: .continuous)
                    // Fully opaque, to take the dimming out completely. (The default fill is the label color, which is not.)
                    .fill(.black)
                    .frame(width: max(spotlight.frame.width, 0), height: max(spotlight.frame.height, 0))
                    .position(x: spotlight.frame.midX, y: spotlight.frame.midY)
                    .blendMode(.destinationOut)
                    .transition(.opacity)
            }
        }
        .compositingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Everything but a rectangle. (Filled by the even-odd rule: the rectangle is drawn inside the whole, and so left out.)
    private nonisolated struct Surroundings: Shape {
        var hole: CGRect

        var animatableData: CGRect.AnimatableData {
            get { hole.animatableData }
            set { hole.animatableData = newValue }
        }

        func path(in rect: CGRect) -> Path {
            var path = Path(rect)
            path.addRect(hole)
            return path
        }
    }
}

// MARK: - Drawing: areas of the picture

extension View {
    /// Sizes and places the view over a normalized rectangle of the picture — `outset` points larger all round, for a pane that is to sit around its area rather than on its edge.
    func placed(over normalized: CGRect, in viewport: ViewerViewport, outset: CGFloat = 0) -> some View {
        let frame = viewport.frame(of: normalized).insetBy(dx: -outset, dy: -outset)
        return self
            .frame(width: max(frame.width, 0), height: max(frame.height, 0))
            .position(x: frame.midX, y: frame.midY)
    }
}

/// The line around an area of the picture: thin and white while the area is only being offered, in the accent color — over the lightest wash of it — while it is the one under the pointer, the one that would be added. Never hit-testable: the pointer comes through `ViewerPointerResponder`.
///
/// Deliberately this little. The first version framed each area in glass, and filled the one under the pointer with tinted glass: the frame read as a container around the handles and the suggestions, and the tint hid the picture one was about to add (both by request, both taken out again). What says "this area" is the dimming being absent from it; the line only makes its edge exact.
///
/// Should a frame of glass be wanted somewhere else: a `Shape` with a hole in it is filled in on both platforms, and a mask is ignored on iOS, so it takes four overlapping bars in one `GlassEffectContainer`. A pane of `.clear` glass blurs what is under it on iOS.
struct PictureAreaOutline: View {
    var isHighlighted = false
    /// A rectangle made by hand: square-cornered, where it will be cut.
    var isSelection = false

    /// How much of the accent color lies over the area under the pointer. Slight: the picture has to stay what one is looking at.
    static let highlightOpacity = 0.14
    static let cornerRadius: CGFloat = 3

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isSelection ? 0 : Self.cornerRadius, style: .continuous)
        let lineWidth: CGFloat = (isHighlighted || isSelection ? 2 : 1) + (contrast == .increased ? 1 : 0)
        shape
            .fill(Color.accentColor.opacity(isHighlighted ? Self.highlightOpacity : 0))
            .overlay {
                shape.strokeBorder(isHighlighted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.white), lineWidth: lineWidth)
            }
            .compositingGroup()
            // What lets a white line be seen on white paper.
            .shadow(color: .black.opacity(0.4), radius: 1.5)
            .allowsHitTesting(false)
    }
}

/// The capsule in the middle of an area: what to do with it.
struct PictureAreaButton: View {
    let title: String
    var isBusy = false
    let action: () -> Void

    @Environment(\.overlayLayoutDirection) private var layoutDirection

    /// Roughly what the capsule takes up at the usual text sizes, for deciding whether an area has room for it. At the larger ones it takes up more (`PictureAreaButtonLayout`).
    nonisolated static let footprint = CGSize(width: 96, height: 44)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isBusy { ProgressView().controlSize(.small) }
                Text(title)
                    .fontWeight(.semibold)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .disabled(isBusy)
        .environment(\.layoutDirection, layoutDirection)
        .fixedSize()
    }

    /// Where the capsule goes for an area at `frame`: its middle, or just under it (over it, at the bottom of the viewer) when the area is too small to hold it. All of it stays in the visible part of the viewer for as long as some of the area is there.
    nonisolated static func center(for frame: CGRect, in visible: CGRect, size: CGSize = footprint) -> CGPoint {
        var center = CGPoint(x: frame.midX, y: frame.midY)
        if frame.width < size.width + 16 || frame.height < size.height + 16 {
            let below = frame.maxY + size.height / 2 + 8
            center.y = below + size.height / 2 <= visible.maxY || visible.isEmpty ? below : frame.minY - size.height / 2 - 8
        }
        guard visible.intersects(frame) else { return center }
        if visible.width >= size.width {
            center.x = min(max(center.x, visible.minX + size.width / 2), visible.maxX - size.width / 2)
        }
        if visible.height >= size.height {
            center.y = min(max(center.y, visible.minY + size.height / 2), visible.maxY - size.height / 2)
        }
        return center
    }
}

extension View {
    /// Places a `PictureAreaButton` for an area at `frame`, both in the viewer's coordinates.
    func placedAsButton(for frame: CGRect, in visible: CGRect) -> some View {
        PictureAreaButtonLayout(area: frame, visible: visible) { self }
    }
}

/// A layout, because where the button goes depends on how large it is. At the largest text sizes it is more than twice its `footprint`, and in the middle of a rectangle just opened it covered the handles.
private nonisolated struct PictureAreaButtonLayout: Layout {
    let area: CGRect
    let visible: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for button in subviews {
            let size = button.sizeThatFits(.unspecified)
            let footprint = PictureAreaButton.footprint
            let center = PictureAreaButton.center(for: area, in: visible, size: CGSize(width: max(size.width, footprint.width), height: max(size.height, footprint.height)))
            button.place(at: CGPoint(x: bounds.minX + center.x, y: bounds.minY + center.y), anchor: .center, proposal: .unspecified)
        }
    }
}

// MARK: - Drawing: a rectangle made by hand

/// One of the eight handles of a selection, and what dragging it does.
nonisolated enum SelectionHandle: CaseIterable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    /// The smallest a selection gets, as a fraction of the picture.
    static let minimumSize: CGFloat = 0.03

    func position(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .top: CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .right: CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .left: CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .topLeft: String(localized: "Top left handle")
        case .top: String(localized: "Top handle")
        case .topRight: String(localized: "Top right handle")
        case .right: String(localized: "Right handle")
        case .bottomRight: String(localized: "Bottom right handle")
        case .bottom: String(localized: "Bottom handle")
        case .bottomLeft: String(localized: "Bottom left handle")
        case .left: String(localized: "Left handle")
        }
    }

    private var movesLeft: Bool { self == .topLeft || self == .left || self == .bottomLeft }
    private var movesRight: Bool { self == .topRight || self == .right || self == .bottomRight }
    private var movesTop: Bool { self == .topLeft || self == .top || self == .topRight }
    private var movesBottom: Bool { self == .bottomLeft || self == .bottom || self == .bottomRight }

    /// Where the edges it holds are on the page, for VoiceOver, which reads this after every adjustment: "20% from the left, 35% from the top". One that stays as it was has reached the page's edge, or the smallest size.
    func accessibilityValue(for rect: CGRect) -> String {
        func percent(_ value: CGFloat) -> String { Double(value).formatted(.percent.precision(.fractionLength(0))) }
        let across = movesLeft ? rect.minX : movesRight ? rect.maxX : nil
        let down = movesTop ? rect.minY : movesBottom ? rect.maxY : nil
        return [
            across.map { String(localized: "\(percent($0)) from the left", comment: "VoiceOver, on a handle of a selection on the page: where the edge it moves is. The placeholder is a percentage of the page’s width") },
            down.map { String(localized: "\(percent($0)) from the top", comment: "VoiceOver, on a handle of a selection on the page: where the edge it moves is. The placeholder is a percentage of the page’s height") }
        ].compactMap(\.self).formatted(.list(type: .and, width: .narrow))
    }

    /// How far, as a fraction of the picture, an arrow key takes the edges this handle holds: in the arrow's own direction. `nil` for an arrow that is nothing to it, such as up and down on the left handle.
    func shift(for key: KeyEquivalent, by step: CGFloat) -> CGSize? {
        switch key {
        case .leftArrow where movesLeft || movesRight: CGSize(width: -step, height: 0)
        case .rightArrow where movesLeft || movesRight: CGSize(width: step, height: 0)
        case .upArrow where movesTop || movesBottom: CGSize(width: 0, height: -step)
        case .downArrow where movesTop || movesBottom: CGSize(width: 0, height: step)
        default: nil
        }
    }

    /// `rect` with the edges this handle holds put where a normalized drag has taken them from `start` (`rect` itself, if not given: a single step), kept inside the picture and no smaller than `minimumSize`. The other edges stay where they are in `rect` — another finger may be dragging them.
    func resized(_ rect: CGRect, from start: CGRect? = nil, dx: CGFloat, dy: CGFloat, minimumSize: CGFloat = SelectionHandle.minimumSize) -> CGRect {
        let start = start ?? rect
        var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        if movesLeft { minX = start.minX + dx }
        if movesRight { maxX = start.maxX + dx }
        if movesTop { minY = start.minY + dy }
        if movesBottom { maxY = start.maxY + dy }
        minX = min(max(minX, 0), 1); maxX = min(max(maxX, 0), 1)
        minY = min(max(minY, 0), 1); maxY = min(max(maxY, 0), 1)
        if maxX - minX < minimumSize {
            if movesLeft { minX = maxX - minimumSize } else { maxX = minX + minimumSize }
        }
        if maxY - minY < minimumSize {
            if movesTop { minY = maxY - minimumSize } else { maxY = minY + minimumSize }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// `rect` moved by a normalized drag, kept inside the picture.
    static func moved(_ rect: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        var moved = rect
        moved.origin.x = min(max(rect.minX + dx, 0), max(0, 1 - rect.width))
        moved.origin.y = min(max(rect.minY + dy, 0), max(0, 1 - rect.height))
        return moved
    }

    /// The rectangle between two places on the picture, kept inside it and no smaller than `minimumSize`.
    static func rect(from start: CGPoint, to end: CGPoint, minimumSize: CGFloat = SelectionHandle.minimumSize) -> CGRect {
        func clamped(_ value: CGFloat) -> CGFloat { min(max(value, 0), 1) }
        let a = CGPoint(x: clamped(start.x), y: clamped(start.y))
        let b = CGPoint(x: clamped(end.x), y: clamped(end.y))
        let width = max(abs(b.x - a.x), minimumSize)
        let height = max(abs(b.y - a.y), minimumSize)
        return CGRect(
            x: min(min(a.x, b.x), 1 - width),
            y: min(min(a.y, b.y), 1 - height),
            width: width,
            height: height
        )
    }

    #if os(macOS)
    fileprivate var pointerPosition: FrameResizePosition {
        switch self {
        case .topLeft: .topLeading
        case .top: .top
        case .topRight: .topTrailing
        case .right: .trailing
        case .bottomRight: .bottomTrailing
        case .bottom: .bottom
        case .bottomLeft: .bottomLeading
        case .left: .leading
        }
    }
    #endif
}

/// The eight handles of a selection. These *are* hit-testable — they are small, and they are controls: each is dragged with a SwiftUI gesture, measured on screen, and reports what that does to the selection.
struct SelectionHandles: View {
    /// The selection, normalized to the picture: where the handles are drawn.
    let rect: CGRect
    let viewport: ViewerViewport
    /// A handle was dragged. What it is given is a change, to be made to the selection **as it is at that moment**, and not a rectangle: with a finger on each of two handles, both report before either is drawn again, and a rectangle made from the one last drawn would put the other's edge back.
    let onResize: (_ change: (CGRect) -> CGRect) -> Void

    var body: some View {
        ZStack {
            ForEach(SelectionHandle.allCases, id: \.self) { handle in
                SelectionHandleView(handle: handle, rect: rect, viewport: viewport, onResize: onResize)
            }
        }
    }
}

/// One of them. A view of its own, so that each has its own drag: two can be dragged at once, with two fingers.
private struct SelectionHandleView: View {
    let handle: SelectionHandle
    let rect: CGRect
    let viewport: ViewerViewport
    let onResize: (_ change: (CGRect) -> CGRect) -> Void

    /// The selection when the drag that is under way began.
    @State private var dragStart: CGRect?
    /// Whether one is. A drag the system takes away (a system gesture, an alert) never reaches `onEnded`; this goes back to `false` all the same, and `dragStart` with it. Left behind, that one would be what the next drag starts from.
    @GestureState private var isDragging = false

    #if os(macOS)
    private static let hitSize: CGFloat = 24
    private static let dotSize: CGFloat = 11
    #else
    private static let hitSize: CGFloat = 40
    private static let dotSize: CGFloat = 14
    #endif

    var body: some View {
        Circle()
            .fill(.white)
            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
            .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
            .frame(width: Self.dotSize, height: Self.dotSize)
            .frame(width: Self.hitSize, height: Self.hitSize)
            .contentShape(Rectangle())
            #if os(macOS)
            .pointerStyle(.frameResize(position: handle.pointerPosition))
            #endif
            .gesture(resizeGesture)
            .onChange(of: isDragging) { _, isDragging in
                if !isDragging { dragStart = nil }
            }
            // The keyboard, as on the rulers (`RulerSlider`).
            .focusable(interactions: .activate)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                guard let shift = handle.shift(for: press.key, by: press.modifiers.contains(.shift) ? 0.05 : 0.005) else { return .ignored }
                onResize { handle.resized($0, dx: shift.width, dy: shift.height) }
                return .handled
            }
            .accessibilityElement()
            .accessibilityLabel(handle.accessibilityLabel)
            .accessibilityValue(handle.accessibilityValue(for: rect))
            .accessibilityAdjustableAction { direction in
                nudge(direction == .increment ? 1 : -1)
            }
            // Last: from here on the view is as large as the viewer.
            .position(handle.position(in: viewport.frame(of: rect)))
    }

    private var resizeGesture: some Gesture {
        // Measured in the window: the handle itself moves with the rectangle it is resizing.
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { value in
                let translation = viewport.normalized(value.translation)
                onResize { current in
                    let start = dragStart ?? current
                    dragStart = start
                    return handle.resized(current, from: start, dx: translation.width, dy: translation.height)
                }
            }
            .onEnded { _ in dragStart = nil }
    }

    /// VoiceOver's adjust: the handle's edges out (increment) or in by a step.
    private func nudge(_ steps: CGFloat) {
        let step = 0.02 * steps
        // Outward is left for a left handle, up for a top one.
        let position = handle.position(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let dx = position.x == 0 ? -step : (position.x == 1 ? step : 0)
        let dy = position.y == 0 ? -step : (position.y == 1 ? step : 0)
        onResize { handle.resized($0, dx: dx, dy: dy) }
    }
}

// MARK: - The status bar

/// What the bar at the top of the review view says: a page operation under way, or what the overlay that is up expects next.
struct ReviewStatus: Equatable {
    var title: String
    /// A second, smaller line: where a run through several pages stands, or what else can be done.
    var detail: String?
    /// A spinner: something is being worked on.
    var showsActivity = false
    var action: Action?
    /// A second button, in front of the first: something to do, where the first one ends it.
    var secondaryAction: Action?
    /// What VoiceOver is told instead of the title and the second line, where those are about the pointer. Empty for nothing, where it moves to what has changed anyway.
    var announcement: String?

    /// A button of the bar's.
    struct Action: Equatable {
        var title: String
        var hint: String?
        /// The button ends what the bar is about. It answers Escape, too.
        var isCancellation = false
        /// What the button does, where that isn't the business of whoever shows the bar (`ReviewStatusBar.onAction`).
        var perform: (() -> Void)?

        /// By what is seen of it.
        static func == (a: Action, b: Action) -> Bool {
            a.title == b.title && a.hint == b.hint && a.isCancellation == b.isCancellation
        }
    }

    /// What to announce when this comes up or takes the place of another status. `nil`: nothing.
    var spoken: String? {
        let spoken = announcement ?? [title, detail].compactMap(\.self).formatted(.list(type: .and, width: .narrow))
        return spoken.isEmpty ? nil : spoken
    }

    /// The button an overlay offers to leave it.
    static var cancel: Action {
        Action(title: String(localized: "Cancel"), isCancellation: true)
    }
}

struct ReviewStatusBar: View {
    let status: ReviewStatus
    var onAction: () -> Void = {}

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    /// The buttons under the text, where beside it they would leave it no room: at the largest text sizes, and two of them on an iPhone.
    private var isStacked: Bool {
        #if os(iOS)
        if status.secondaryAction != nil, horizontalSizeClass == .compact { return true }
        #endif
        return dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        let layout = isStacked ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(spacing: 10) {
                if status.showsActivity {
                    ProgressView().controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 1) {
                    // In full: beside the spinner, and under the page's edge, a long one was cut off.
                    Text(status.title)
                        .fixedSize(horizontal: false, vertical: isStacked)
                    if let detail = status.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if status.action != nil || status.secondaryAction != nil {
                // At the largest text sizes two buttons beside each other broke their titles in the middle of words.
                let buttons = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
                buttons {
                    if let action = status.secondaryAction { button(for: action) }
                    if let action = status.action { button(for: action) }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        // A capsule as tall as two rows would cut into the corners of what is in it.
        .glassEffect(.regular, in: isStacked ? AnyShape(.rect(cornerRadius: 24)) : AnyShape(.capsule))
        .padding(.horizontal, 12)
    }

    private func button(for action: ReviewStatus.Action) -> some View {
        Button(action.title, action: action.perform ?? onAction)
            .buttonStyle(.bordered)
            #if os(macOS)
            .controlSize(.small)
            #else
            // A size up from small, for a finger: under the button is the page, where a tap that misses it does something else. The bar stays as high as it was.
            .controlSize(.regular)
            .padding(.vertical, -3)
            #endif
            .keyboardShortcut(action.isCancellation ? .cancelAction : nil)
            .accessibilityHint(action.hint ?? "")
    }
}

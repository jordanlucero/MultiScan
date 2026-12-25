import SwiftUI
import SwiftData

/// Background color options for the image viewer
enum ViewerBackground: String, CaseIterable {
    case `system` = "system"
    case white = "white"
    case lightGray = "lightGray"
    case gray = "gray"
    case mediumGray = "mediumGray"
    case darkGray = "darkGray"
    case black = "black"

    var label: LocalizedStringResource {
        switch self {
        case .system: LocalizedStringResource("System", comment: "Viewer background option: system default")
        case .white: LocalizedStringResource("White", comment: "Viewer background option: white color")
        case .lightGray: LocalizedStringResource("Light Gray", comment: "Viewer background option: light gray color")
        case .gray: LocalizedStringResource("Gray", comment: "Viewer background option: gray color")
        case .mediumGray: LocalizedStringResource("Medium Gray", comment: "Viewer background option: medium gray color")
        case .darkGray: LocalizedStringResource("Dark Gray", comment: "Viewer background option: dark gray color")
        case .black: LocalizedStringResource("Black", comment: "Viewer background option: black color")
        }
    }

    var color: Color? {
        switch self {
        case .system: nil
        case .white: .white
        case .lightGray: Color(white: 0.9)
        case .gray: Color(white: 0.6)
        case .mediumGray: Color(white: 0.4)
        case .darkGray: Color(white: 0.2)
        case .black: .black
        }
    }
}

struct ImageViewer: View {
    let navigationState: NavigationState

    /// What the review view is drawing on top of the page, if it is in such a mode (`ReviewOverlay.swift`). Shown once the page it is about is the one on screen.
    var overlay: (any ReviewOverlay)? = nil

    /// Right-click / long-press "Capture Artwork Here…" — the point is normalized (0…1, upper-left) within the displayed page image.
    var onCaptureArtwork: ((CGPoint) -> Void)? = nil

    /// Where the iPhone's text sheet is, when what is on top of the page has to know: the sheet is no part of the viewer's safe area, and covers its lower part. `nil`: nothing to know. The picture is fitted as always; it can be scrolled up out from under the sheet, and an overlay is told that part isn't free (see `ZoomableImageView.obscuredBottom`).
    var textSheet: TextSheetPlace? = nil

    /// What the menu bar's zoom commands act on in place of this viewer, while a sheet over it shows a picture of its own (`OriginalScanView`). The sheet publishes the same controller: which of the two the commands get while it is up isn't documented, so both name the right one.
    var zoomCommandTarget: ImageZoomController? = nil

    /// The page `overlay` is about has no picture to draw it on.
    var onMissingPicture: (() -> Void)? = nil

    // Settings
    @AppStorage(DefaultsKey.viewerBackground) private var viewerBackgroundRaw = ViewerBackground.system.rawValue
    /// Display HDR photos with full headroom; when off, the system tone-maps them to SDR.
    /// Toggled from the Image menu (macOS + iPadOS menu bar).
    @AppStorage(DefaultsKey.viewerShowsHDR) private var viewerShowsHDR = true

    private var viewerBackground: ViewerBackground {
        ViewerBackground(rawValue: viewerBackgroundRaw) ?? .system
    }

    /// Zoom command/state bridge shared with the platform scroll view and menu commands
    @State private var zoomController = ImageZoomController()
    /// Where the picture is on screen, reported by the scroll view for whatever is drawn over it.
    @State private var viewport = ViewerViewport()
    /// Processed image ready for display (rotation + adjustments baked in)
    @State private var displayImage: ProcessedPageImage?
    /// The page on screen has no picture to show: its image isn't on this device (a page that synced ahead of its scan), or it couldn't be decoded. Without this the viewer said "Loading image…" for as long as the page was open.
    @State private var imageIsUnavailable = false
    /// Which page that was found out about. `imageIsUnavailable` goes on for a moment when another page comes on screen.
    @State private var pageWithoutImage: PersistentIdentifier?
    /// Counts the times a missing image is looked for again — when a download from iCloud ends (`body`).
    @State private var retryCount = 0
    private let syncMonitor = CloudSyncMonitor.shared
    @State private var isHovering: Bool = false
    /// With Reduce Motion on, a rotated page's picture is replaced rather than turned.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedButton: ZoomButton?

    enum ZoomButton {
        case fit, zoomIn, zoomOut
    }

    /// Everything that requires re-decoding the display image. Drives `.task(id:)`,
    /// which cancels any in-flight decode when the page or its settings change.
    /// `nonisolated`: read by the decode, off the main actor.
    private nonisolated struct ImageRequest: Equatable, Sendable {
        var pageID: PersistentIdentifier?
        var rotation: Int
        var increaseContrast: Bool
        var increaseBlackPoint: Bool
        /// The region of the scan the page shows. Changes when a page is separated or rejoined in place, which must re-decode even though the page is the same.
        var crop: CGRect?
        /// Changes when a missing image should be looked for again.
        var retry = 0
    }

    private var imageRequest: ImageRequest {
        let page = navigationState.currentPage
        return ImageRequest(
            pageID: page?.persistentModelID,
            rotation: page?.rotation ?? 0,
            increaseContrast: page?.increaseContrast ?? false,
            increaseBlackPoint: page?.increaseBlackPoint ?? false,
            crop: page?.imageCrop,
            retry: retryCount
        )
    }

    var body: some View {
        ZStack {
            // Background color
            if let backgroundColor = viewerBackground.color {
                backgroundColor
                    .backgroundExtensionEffect()
            }

            if let displayImage {
                let activeOverlay = activeOverlay(over: displayImage)
                GeometryReader { geometry in
                    WarpedPicture(overlay: activeOverlay) { warp in
                        ZoomableImageView(
                            image: displayImage,
                            // Ahead of `displayImage` from the moment the page is rotated until the new orientation is decoded: the picture turns meanwhile.
                            turningToward: reduceMotion ? nil : contentID(of: imageRequest),
                            controller: zoomController,
                            displaysHDR: viewerShowsHDR,
                            // With room left at the bottom for controls the overlay keeps there: none of the page is under them.
                            safeAreaInsets: insets(geometry.safeAreaInsets, clearing: activeOverlay?.bottomControlsHeight ?? 0),
                            onCaptureArtwork: onCaptureArtwork,
                            viewport: viewport,
                            pointerResponder: activeOverlay?.pointerResponder,
                            warp: warp,
                            obscuredBottom: obscuredBottom(in: geometry)
                        )
                    }
                    // `zoomLevel` updates continuously while pinching. Reading it in a
                    // modifier keeps that dependency off this body, so a zoom gesture
                    // doesn't re-run the representable's update pass every frame.
                    .modifier(PageImageAccessibility(controller: zoomController, navigationState: navigationState))
                    // Where VoiceOver lands when a page is chosen in a rotor.
                    .modifier(PageRotorTarget(navigationState: navigationState))
                    // On the scroll view itself, inside `ignoresSafeArea`: the overlay is laid out in the scroll view's own coordinates, which is what the viewport reports in.
                    .overlay {
                        if let activeOverlay {
                            ReviewOverlayHost(overlay: activeOverlay, picture: displayImage, viewport: viewport)
                                // Another overlay is another view, not this one with new contents.
                                .id(ObjectIdentifier(activeOverlay))
                                .transition(.opacity)
                        }
                    }
                    .ignoresSafeArea()
                }
                // The overlay's own controls, at the viewer's edges — in the part of it that bars and panels leave free, unlike what it draws on the page.
                if let activeOverlay, let controls = activeOverlay.controls(in: viewport) {
                    controls
                        .id(ObjectIdentifier(activeOverlay))
                        .transition(.opacity)
                }
            } else if imageIsUnavailable {
                ContentUnavailableView(
                    "No Image",
                    systemImage: "photo",
                    description: Text(syncMonitor.isDownloading
                        ? "This page’s image hasn’t finished downloading yet."
                        : "This page’s image isn’t available.")
                )
                .accessibilityElement(children: .combine)
                .modifier(PageRotorTarget(navigationState: navigationState))
            } else {
                ProgressView("Loading image…")
                    .modifier(PageRotorTarget(navigationState: navigationState))
            }
        }
        // A page can arrive from iCloud before its image (or before the scan a separated page shows). When a download ends, look again.
        .onChange(of: syncMonitor.isDownloading) { _, downloading in
            if !downloading, imageIsUnavailable { retryCount += 1 }
        }
        .onChange(of: overlayHasNoPicture) { _, hasNoPicture in
            if hasNoPicture { onMissingPicture?() }
        }
        .overlay(alignment: .topTrailing) {
            ImageZoomControls(
                controller: zoomController,
                isVisible: controlsVisible,
                focusedButton: $focusedButton
            )
            .padding()
        }
        // Only the binding, and not this view with the picture in it: while an accessibility client is running, SwiftUI goes on holding the closure it was given first (macOS 27.4), and the first page's picture stayed in memory for as long as the project was open. That is up to 190 MB.
        .onHover { [isHovering = $isHovering] hovering in
            isHovering.wrappedValue = hovering
        }
        .task(id: imageRequest) {
            await loadImage(for: imageRequest)
        }
        .focusedSceneValue(\.imageZoomController, zoomCommandTarget ?? zoomController)
    }

    private var overlayHasNoPicture: Bool {
        guard let overlay, !overlay.staysAcrossPages else { return false }
        return overlay.page.persistentModelID == pageWithoutImage
    }

    private var controlsVisible: Bool {
        isHovering || focusedButton != nil
    }

    /// `insets` with at least `height` left free at the bottom.
    private func insets(_ insets: EdgeInsets, clearing height: CGFloat) -> EdgeInsets {
        var insets = insets
        insets.bottom = max(insets.bottom, height)
        return insets
    }

    /// The overlay, once the picture on screen is the page it is about — not over the page before it, while that one's picture is still up. An overlay that stays from page to page is over whatever is on screen, and sees to it itself that what it draws is about that picture.
    private func activeOverlay(over picture: ProcessedPageImage) -> (any ReviewOverlay)? {
        guard let overlay, overlay.staysAcrossPages || overlay.page.persistentModelID == picture.contentID.pageID else { return nil }
        return overlay
    }

    /// How much of the scroll view's bottom the text sheet covers. The scroll view reaches past the safe area, to the bottom of the window.
    private func obscuredBottom(in geometry: GeometryProxy) -> CGFloat {
        guard let top = textSheet?.top else { return 0 }
        return max(0, geometry.frame(in: .global).maxY + geometry.safeAreaInsets.bottom - top)
    }

    // MARK: - Image Processing

    /// What the viewer shows once `request` has been decoded.
    private func contentID(of request: ImageRequest) -> ProcessedPageImage.ContentID {
        .init(pageID: request.pageID, rotation: request.rotation, crop: request.crop)
    }

    private func loadImage(for request: ImageRequest) async {
        guard let page = navigationState.currentPage, page.persistentModelID == request.pageID else {
            displayImage = nil
            // No page at all is Import Status's business, not a missing image.
            imageIsUnavailable = navigationState.currentPage != nil
            return
        }
        // Not `page.imageSource`: see PageImageLoading.swift.
        let source = await page.loadImageSource()
        guard !Task.isCancelled else { return }
        guard let source else {
            displayImage = nil
            imageIsUnavailable = true
            pageWithoutImage = request.pageID
            return
        }

        // There is something to decode: back to "Loading image…" if the page before this one had nothing.
        imageIsUnavailable = false
        pageWithoutImage = nil

        // Decode + crop + rotate + adjust, off the main actor and in turn: a page already left behind is skipped.
        let cgImage = await PageImageDecoder.shared.picture {
            PlatformImage.processedCGImage(
                from: source,
                userRotation: request.rotation,
                increaseContrast: request.increaseContrast,
                increaseBlackPoint: request.increaseBlackPoint
            )
        }

        guard !Task.isCancelled else { return }

        if let cgImage {
            displayImage = ProcessedPageImage(cgImage: cgImage, contentID: contentID(of: request))
            imageIsUnavailable = false
        } else {
            displayImage = nil
            imageIsUnavailable = true
            pageWithoutImage = request.pageID
        }
    }
}

// MARK: - The text sheet over the viewer

/// Where the iPhone's text sheet is: its top edge, as a height in the window. Reported by the sheet's content as the sheet is moved, read by the viewer under it — an object of its own so that only the viewer follows it.
@Observable
final class TextSheetPlace {
    /// `nil` while the sheet isn't up.
    var top: CGFloat?
}

// MARK: - The overlay's perspective

/// Gives the scroll view the perspective the overlay wants the picture shown in (`ReviewOverlay.pictureWarp`). A view of its own: a ruler being dragged changes that many times a second, and this — not the viewer — is what follows it.
private struct WarpedPicture<Content: View>: View {
    let overlay: (any ReviewOverlay)?
    @ViewBuilder let content: (PictureWarp) -> Content

    var body: some View {
        content(overlay?.pictureWarp ?? .identity)
    }
}

// MARK: - Zoom Controls

struct ImageZoomControls: View {
    let controller: ImageZoomController
    let isVisible: Bool
    @FocusState.Binding var focusedButton: ImageViewer.ZoomButton?

    var body: some View {
        HStack {
            Button(action: { controller.zoomToFit() }) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .accessibilityLabel("Fit to Window")
            .help("Fit to Window")
            .focused($focusedButton, equals: .fit)

            Button(action: { controller.zoomIn() }) {
                Image(systemName: "plus.magnifyingglass")
            }
            .accessibilityLabel("Zoom In")
            .help("Zoom In")
            .focused($focusedButton, equals: .zoomIn)

            Button(action: { controller.zoomOut() }) {
                Image(systemName: "minus.magnifyingglass")
            }
            .accessibilityLabel("Zoom Out")
            .help("Zoom Out")
            .focused($focusedButton, equals: .zoomOut)
        }
        .padding()
        .glassEffect()
        .opacity(isVisible ? 1.0 : 0.0)
        .animation(.easeInOut(duration: 0.25), value: isVisible)
        .accessibilityHidden(false) // Keep accessible to VoiceOver regardless of opacity
    }
}

// MARK: - Zoom Accessibility

/// The page's picture, named after the page: "Page image, Page 12". A modifier of its own because a page's name can depend on the numbers of all the others, and this — not the viewer — is what follows them.
private struct PageImageAccessibility: ViewModifier {
    let controller: ImageZoomController
    let navigationState: NavigationState

    private var label: String {
        let image = String(localized: "Page image")
        guard let page = navigationState.currentPage, page.isLive else { return image }
        // As in the page lists: during an import a page may not have its number yet.
        let place = navigationState.displayLabel(of: page)
        let name = ImportActivity.name(of: page, otherwise: place, in: page.document.flatMap { ProjectImportPipeline.shared.activity(for: $0) })?.short ?? place.importOrder
        return [image, name].formatted(.list(type: .and, width: .narrow))
    }

    func body(content: Content) -> some View {
        content.modifier(ZoomAccessibility(controller: controller, label: label))
    }
}

/// What a picture in the zoomable viewer is to assistive technologies: one image, with its zoom as its value, and zooming and scrolling as actions.
///
/// It takes the place of what the platform scroll view offers by itself, which on a Mac is a scroll area with a nameless image and two scroll bars in it, and may be nothing at all on iOS, where neither a `UIScrollView` nor its image view is an element. The scroll view can't be scrolled from inside such an element, so that is an action here as well (VoiceOver's swipe with three fingers).
///
/// Holds the continuously-changing `zoomLevel` read so it doesn't become a
/// dependency of the view hosting the platform scroll view.
struct ZoomAccessibility: ViewModifier {
    let controller: ImageZoomController
    let label: String

    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(label)
            // Rounded: the level is a quotient, and 1.25 can come out a hair under it.
            .accessibilityValue("Zoom \(Int((controller.zoomLevel * 100).rounded())) percent")
            .accessibilityAction(named: "Zoom In") {
                controller.zoomIn()
            }
            .accessibilityAction(named: "Zoom Out") {
                controller.zoomOut()
            }
            .accessibilityAction(named: "Fit to Window") {
                controller.zoomToFit()
            }
            .accessibilityScrollAction { edge in
                // The edge is one of the interface's, and the controller means the picture's.
                switch edge {
                case .leading where layoutDirection == .rightToLeft: controller.scrollByPage(toward: .trailing)
                case .trailing where layoutDirection == .rightToLeft: controller.scrollByPage(toward: .leading)
                default: controller.scrollByPage(toward: edge)
                }
            }
    }
}

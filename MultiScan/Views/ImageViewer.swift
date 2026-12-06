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

    /// Right-click / long-press "Capture Artwork Here…" — the point is normalized (0…1, upper-left) within the displayed page image.
    var onCaptureArtwork: ((CGPoint) -> Void)? = nil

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
    /// Processed image ready for display (rotation + adjustments baked in)
    @State private var displayImage: ProcessedPageImage?
    /// The page on screen has no picture to show: its image isn't on this device (a page that synced ahead of its scan), or it couldn't be decoded. Without this the viewer said "Loading image…" for as long as the page was open.
    @State private var imageIsUnavailable = false
    /// Counts the times a missing image is looked for again — see `retryWhenDownloadEnds`.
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
    /// `nonisolated`: handed to the `@concurrent` decode.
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
                GeometryReader { geometry in
                    ZoomableImageView(
                        image: displayImage,
                        // Ahead of `displayImage` from the moment the page is rotated until the new orientation is decoded: the picture turns meanwhile.
                        turningToward: reduceMotion ? nil : contentID(of: imageRequest),
                        controller: zoomController,
                        displaysHDR: viewerShowsHDR,
                        safeAreaInsets: geometry.safeAreaInsets,
                        onCaptureArtwork: onCaptureArtwork
                    )
                    .ignoresSafeArea()
                }
                // `zoomLevel` updates continuously while pinching. Reading it in a
                // modifier keeps that dependency off this body, so a zoom gesture
                // doesn't re-run the representable's update pass every frame.
                .modifier(ZoomAccessibility(controller: zoomController))
            } else if imageIsUnavailable {
                ContentUnavailableView(
                    "No Image",
                    systemImage: "photo",
                    description: Text(syncMonitor.isDownloading
                        ? "This page’s image isn't yet finished downloading."
                        : "This page’s image isn’t available.")
                )
            } else {
                ProgressView("Loading image…")
            }
        }
        // A page can arrive from iCloud before its image (or before the scan a separated page shows). When a download ends, look again.
        .onChange(of: syncMonitor.isDownloading) { _, downloading in
            if !downloading, imageIsUnavailable { retryCount += 1 }
        }
        .overlay(alignment: .topTrailing) {
            ImageZoomControls(
                controller: zoomController,
                isVisible: controlsVisible,
                focusedButton: $focusedButton
            )
            .padding()
        }
        .onHover { hovering in
            isHovering = hovering
        }
        .task(id: imageRequest) {
            await loadImage(for: imageRequest)
        }
        .focusedSceneValue(\.imageZoomController, zoomController)
    }

    private var controlsVisible: Bool {
        isHovering || focusedButton != nil
    }

    // MARK: - Image Processing

    /// What the viewer shows once `request` has been decoded.
    private func contentID(of request: ImageRequest) -> ProcessedPageImage.ContentID {
        .init(pageID: request.pageID, rotation: request.rotation, crop: request.crop)
    }

    private func loadImage(for request: ImageRequest) async {
        guard let page = navigationState.currentPage,
              page.persistentModelID == request.pageID,
              let source = page.imageSource else {
            displayImage = nil
            // No page at all is Import Status's business, not a missing image.
            imageIsUnavailable = navigationState.currentPage != nil
            return
        }

        // There is something to decode: back to "Loading image…" if the page before this one had nothing.
        imageIsUnavailable = false

        // Decode + crop + rotate + adjust off the main actor
        let cgImage = await Self.decode(source, for: request)

        guard !Task.isCancelled else { return }

        if let cgImage {
            displayImage = ProcessedPageImage(cgImage: cgImage, contentID: contentID(of: request))
            imageIsUnavailable = false
        } else {
            displayImage = nil
            imageIsUnavailable = true
        }
    }

    @concurrent
    private nonisolated static func decode(_ source: PageImageSource, for request: ImageRequest) async -> CGImage? {
        PlatformImage.processedCGImage(
            from: source,
            userRotation: request.rotation,
            increaseContrast: request.increaseContrast,
            increaseBlackPoint: request.increaseBlackPoint
        )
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

/// Holds the continuously-changing `zoomLevel` read so it doesn't become a
/// dependency of the view hosting the platform scroll view.
private struct ZoomAccessibility: ViewModifier {
    let controller: ImageZoomController

    func body(content: Content) -> some View {
        content
            .accessibilityLabel("Page image")
            .accessibilityValue("Zoom \(Int(controller.zoomLevel * 100)) percent")
            .accessibilityAction(named: "Zoom In") {
                controller.zoomIn()
            }
            .accessibilityAction(named: "Zoom Out") {
                controller.zoomOut()
            }
            .accessibilityAction(named: "Fit to Window") {
                controller.zoomToFit()
            }
    }
}

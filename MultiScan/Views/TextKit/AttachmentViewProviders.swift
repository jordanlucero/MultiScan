//
//  AttachmentViewProviders.swift
//  MultiScan
//
//  TextKit 2 view providers for MultiScan's inline attachments: their registration, the one for artwork captures with its view, and the small main-actor store the capture views read their pixels from. The one for tables is in `TableAttachmentView.swift`.
//
//  ## How TextKit 2 shows an attachment as a *view*
//  1. `InlineAttachmentViewProviders.registerAll()` (called once at launch) registers a `NSTextAttachmentViewProvider` subclass per file type with `NSTextAttachment.registerViewProviderClass(_:forFileType:)`.
//  2. When a layout fragment containing an attachment is laid out, the text view asks the attachment for a provider (`viewProvider(for:location:textContainer:)`), which the framework instantiates from the registered class.
//  3. The provider's `loadView()` builds the platform view; `attachmentBounds(for:location:textContainer:proposedLineFragment:position:)` tells layout how much room it takes. The text view adds/removes the view as the fragment enters and leaves the viewport — only visible attachments have live views, so a page with many captures stays cheap.
//
//  Attachment views work identically in the editor, the export preview, and the Digest because all three are `PageTextView`s.
//
//  ## Data flow
//  Views never touch SwiftData. `CaptureImageStore` (main actor) holds a decoded thumbnail + metadata per capture uuid; `PageTextController` puts a page's captures there for as long as it has the page (`hold`), and updates the store when a draft flag flips. A view that can't find its uuid in the store (a capture synced from another device whose asset hasn't arrived yet) shows a placeholder.
//
//  Interaction: clicking (macOS) / tapping (iOS) a capture opens a native menu — Mark as Draft, Recapture…, Remove — which acts through the controller of the text view the illustration is in (`PageTextView.controller`). There can be several, one per window. On the Mac VoiceOver opens the same menu, and the text's own menu has its items too, which is how the keyboard gets to them (`PageTextView.menu(for:)`). On iOS they are among VoiceOver's actions for the text. A menu rather than a SwiftUI popover because the view lives inside AppKit/UIKit text layout; anchoring a SwiftUI popover to a TextKit fragment is fragile.
//
//  ⚠️ Written without a compiler. `NSTextAttachmentViewProvider` API per the UIKit/AppKit docs: `init(textAttachment:parentView:textLayoutManager:location:)`, `loadView()`, `view`, `tracksTextAttachmentViewBounds`, `attachmentBounds(for:location:textContainer:proposedLineFragment:position:)`.
//

import Foundation
import CoreGraphics
import ImageIO
#if os(macOS)
import AppKit
typealias PlatformView = NSView
#else
import UIKit
typealias PlatformView = UIView
#endif

// MARK: - Registration

enum InlineAttachmentViewProviders {
    /// Registers the providers once per process. Call from `MultiScanApp.init`.
    static func registerAll() {
        NSTextAttachment.registerViewProviderClass(CaptureAttachmentViewProvider.self, forFileType: InlineAttachments.captureTypeIdentifier)
        NSTextAttachment.registerViewProviderClass(TableAttachmentViewProvider.self, forFileType: InlineAttachments.tableTypeIdentifier)
    }

    /// Layout constants shared by both providers.
    nonisolated static let maximumWidth: CGFloat = 420
    nonisolated static let verticalPadding: CGFloat = 6

    /// How tall an illustration's box is at a given width: the picture's proportions, plus the padding above and below it.
    nonisolated static func height(forWidth width: CGFloat, aspectRatio: CGFloat) -> CGFloat {
        width / max(aspectRatio, 0.05) + verticalPadding
    }
}

// MARK: - Capture store

/// What a capture view needs to draw, decoded once per capture per process.
struct CaptureDisplayInfo {
    var thumbnail: CGImage?
    var aspectRatio: CGFloat
    var isDraft: Bool
}

/// Process-wide, main-actor cache of capture thumbnails + flags, keyed by `PageCapture.uuid`.
///
/// An entry is there as long as someone holds it: the editor of the page the illustration is on, and the Digest, which shows every page's. Each gives back what it held when it closes (`release`). Without that, a decoded thumbnail of every illustration of every page ever visited stayed for the life of the process.
final class CaptureImageStore {
    static let shared = CaptureImageStore()

    /// Posted (on the main actor) when a capture's info changes; `object` is the `UUID`. Attachment views observe it to refresh their badge without re-laying-out text.
    nonisolated static let didChangeNotification = Notification.Name("co.jservices.MultiScan.captureInfoDidChange")

    private var infos: [UUID: CaptureDisplayInfo] = [:]
    /// How many hold each entry. A count can outlast its entry: an illustration that was removed can come back by undo.
    private var holders: [UUID: Int] = [:]

    private init() {}

    func info(for id: UUID) -> CaptureDisplayInfo? {
        infos[id]
    }

    /// Decodes the capture's thumbnail (small — ≤ 400 px) and keeps it with its flags until `release`.
    func hold(_ capture: PageCapture) {
        guard let id = capture.uuid else { return }
        holders[id, default: 0] += 1
        refresh(capture)
    }

    /// Reads a capture's picture and flags again, if someone is showing it.
    func refresh(_ capture: PageCapture) {
        guard let id = capture.uuid, holders[id] != nil else { return }
        let thumbnail = capture.thumbnailData.flatMap(Self.decodeImage) ?? capture.imageData.flatMap(Self.decodeImage)
        let aspect: CGFloat
        if let thumbnail { aspect = CGFloat(thumbnail.width) / CGFloat(max(thumbnail.height, 1)) } else { aspect = capture.aspectRatio }
        infos[id] = CaptureDisplayInfo(thumbnail: thumbnail, aspectRatio: aspect, isDraft: capture.isDraft)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: id)
    }

    /// `hold` for a view that shows a great many (the Digest, which shows every page's): the thumbnails the store doesn't have yet are decoded off the main actor, one after another.
    /// - Returns: what is held now, to hand to `release` when the view goes away.
    func holdForReading(_ captures: [PageCapture]) async -> Set<UUID> {
        var held: Set<UUID> = []
        var pending: [(id: UUID, data: Data?, aspectRatio: CGFloat, isDraft: Bool)] = []
        for capture in captures {
            guard let id = capture.uuid, held.insert(id).inserted else { continue }
            holders[id, default: 0] += 1
            guard infos[id] == nil else { continue }
            pending.append((id, capture.thumbnailData ?? capture.imageData, capture.aspectRatio, capture.isDraft))
        }
        guard !pending.isEmpty else { return held }

        let thumbnails = await Self.decodeImages(pending.map { ($0.id, $0.data) })
        // The editor may have brought one of them during the wait; its entry stands. (Or the illustration was removed: then nobody asks for this one.)
        for item in pending where infos[item.id] == nil {
            let thumbnail = thumbnails[item.id]
            let aspect = thumbnail.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) } ?? item.aspectRatio
            infos[item.id] = CaptureDisplayInfo(thumbnail: thumbnail, aspectRatio: aspect, isDraft: item.isDraft)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: item.id)
        }
        return held
    }

    /// Gives back what was held. An entry nobody else holds goes, without a notification: the view that showed it is on its way out, and would be seen going blank.
    func release(_ ids: Set<UUID>) {
        for id in ids {
            guard let count = holders[id] else { continue }
            holders[id] = count > 1 ? count - 1 : nil
            if count <= 1 { infos.removeValue(forKey: id) }
        }
    }

    /// One at a time on purpose: image decodes block their thread, and a batch fanned out across the pool has stopped the app before (see `ThumbnailCache.decode` and `OCRService.thumbnails`).
    @concurrent
    private static func decodeImages(_ items: [(UUID, Data?)]) async -> [UUID: CGImage] {
        var result: [UUID: CGImage] = [:]
        for (id, data) in items {
            if Task.isCancelled { break }
            if let data, let image = decodeImage(data) { result[id] = image }
        }
        return result
    }

    func update(_ id: UUID, isDraft: Bool) {
        guard var info = infos[id] else { return }
        info.isDraft = isDraft
        infos[id] = info
        NotificationCenter.default.post(name: Self.didChangeNotification, object: id)
    }

    /// The illustration is no more.
    func remove(_ id: UUID) {
        infos.removeValue(forKey: id)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: id)
    }

    private nonisolated static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        // Thumbnail-with-transform honors EXIF so the view never shows a sideways crop.
        return PlatformImage.thumbnail(from: source, maxPixelSize: 800)
    }
}

// MARK: - Shared bounds math

private nonisolated func inlineAttachmentBounds(aspectRatio: CGFloat, proposedLineFragment: CGRect, maximumWidth: CGFloat) -> CGRect {
    // Fill the line (minus a little breathing room), capped, and never wider than the container.
    let available = max(proposedLineFragment.width - 8, 40)
    let width = min(available, maximumWidth)
    return CGRect(x: 0, y: 0, width: width, height: InlineAttachmentViewProviders.height(forWidth: width, aspectRatio: aspectRatio))
}

// The providers are `nonisolated` because `NSTextAttachmentViewProvider` is; TextKit 2 calls them during layout on the main thread, so the bodies that touch views or the store assume main-actor isolation.

// MARK: - Capture provider

nonisolated final class CaptureAttachmentViewProvider: NSTextAttachmentViewProvider {
    private var captureID: UUID? {
        guard let attachment = textAttachment, case .capture(let id) = InlineAttachments.kind(of: attachment) else { return nil }
        return id
    }

    override init(textAttachment: NSTextAttachment, parentView: PlatformView?, textLayoutManager: NSTextLayoutManager?, location: any NSTextLocation) {
        super.init(textAttachment: textAttachment, parentView: parentView, textLayoutManager: textLayoutManager, location: location)
        tracksTextAttachmentViewBounds = true
    }

    override func loadView() {
        let captureID = captureID
        nonisolated(unsafe) let provider = self
        MainActor.assumeIsolated {
            let view = CaptureAttachmentView(captureID: captureID)
            #if os(iOS)
            view.attachment = provider.textAttachment
            #endif
            provider.view = view
        }
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation, textContainer: NSTextContainer?, proposedLineFragment: CGRect, position: CGPoint) -> CGRect {
        let captureID = captureID
        let aspect = MainActor.assumeIsolated {
            captureID.flatMap { CaptureImageStore.shared.info(for: $0)?.aspectRatio }
        } ?? (4.0 / 3.0)
        return inlineAttachmentBounds(aspectRatio: aspect, proposedLineFragment: proposedLineFragment, maximumWidth: InlineAttachmentViewProviders.maximumWidth)
    }
}

// MARK: - Capture view

#if os(macOS)

/// Image + draft badge; click opens the capture menu.
final class CaptureAttachmentView: NSView {
    private let captureID: UUID?
    private let imageLayer = CALayer()
    private let badge = NSTextField(labelWithString: "")
    private var observer: NSObjectProtocol?

    init(captureID: UUID?) {
        self.captureID = captureID
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(imageLayer)

        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        // Plain black: the orange is bright in Dark Mode as well, and white on it is hard to read.
        badge.textColor = .black
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        badge.isHidden = true
        // The value says it.
        badge.setAccessibilityElement(false)
        badge.cell?.setAccessibilityElement(false)
        addSubview(badge)
        updateLayerColors()

        // A plain view isn't one by itself, and VoiceOver would pass over it.
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        reload()

        observer = NotificationCenter.default.addObserver(forName: CaptureImageStore.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let id = note.object as? UUID, id == self.captureID else { return }
            MainActor.assumeIsolated { self.reload() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// A layer's color is fixed when it is set; it doesn't follow the appearance.
    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            badge.layer?.backgroundColor = NSColor.systemOrange.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
    }

    private func reload() {
        guard let captureID, let info = CaptureImageStore.shared.info(for: captureID) else {
            imageLayer.contents = nil
            badge.isHidden = true
            setAccessibilityLabel(String(localized: "Illustration (not yet downloaded)", comment: "Accessibility label for a capture whose image isn't available"))
            return
        }
        imageLayer.contents = info.thumbnail
        badge.isHidden = !info.isDraft
        badge.stringValue = "  " + String(localized: "DRAFT", comment: "Badge on a draft illustration capture") + "  "
        badge.sizeToFit()
        setAccessibilityLabel(String(localized: "Illustration", comment: "Accessibility label for an inline capture"))
        setAccessibilityValue(info.isDraft ? String(localized: "Draft") : nil)
        // A recapture can give the picture another shape. The attachment's box follows this view's bounds (`tracksTextAttachmentViewBounds`), so the view takes the new proportions itself; `PageTextController.captureDidChange` then has the line laid out again. (It takes both — see there.)
        let height = InlineAttachmentViewProviders.height(forWidth: bounds.width, aspectRatio: info.aspectRatio)
        if bounds.width > 0, abs(height - bounds.height) > 0.5 {
            setFrameSize(NSSize(width: bounds.width, height: height))
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        imageLayer.frame = bounds.insetBy(dx: 0, dy: InlineAttachmentViewProviders.verticalPadding / 2)
        badge.frame.origin = NSPoint(x: 8, y: bounds.height - badge.frame.height - 8)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        toolTip = PageTextView.containing(self)?.isEditable == true ? String(localized: "Click for illustration options", comment: "Tooltip on an inline artwork capture") : nil
    }

    // MARK: Menu

    /// Mark as Draft, Recapture…, Remove. The items act on the page that is open in the editor this sits in. A read-only text view (the Digest, which shows *every* page's illustrations) has none, and no menu. A right click asks for it.
    override func menu(for event: NSEvent) -> NSMenu? {
        optionsMenu()
    }

    private func optionsMenu() -> NSMenu? {
        guard let captureID, let items = PageTextView.containing(self)?.illustrationMenuItems(for: captureID), !items.isEmpty else { return nil }
        let menu = NSMenu()
        items.forEach(menu.addItem)
        return menu
    }

    override func mouseDown(with event: NSEvent) {
        guard let menu = optionsMenu() else { return super.mouseDown(with: event) }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func accessibilityPerformPress() -> Bool { showMenuForAccessibility() }
    override func accessibilityPerformShowMenu() -> Bool { showMenuForAccessibility() }

    /// The two aren't offered where there is no menu.
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformPress) || selector == #selector(accessibilityPerformShowMenu) {
            return PageTextView.containing(self)?.controller != nil
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    private func showMenuForAccessibility() -> Bool {
        guard optionsMenu() != nil else { return false }
        // Later: showing a menu ends when it is closed, and VoiceOver would wait for the answer that long. Through the run loop and not in a `Task`, or nothing else on the main actor would run while the menu is open.
        perform(#selector(showMenuInMiddle), with: nil, afterDelay: 0)
        return true
    }

    @objc private func showMenuInMiddle() {
        guard window != nil else { return }
        optionsMenu()?.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
    }
}

#else

/// Image + draft badge; tap opens the capture menu (a `UIButton` with `showsMenuAsPrimaryAction`).
final class CaptureAttachmentView: UIView {
    private let captureID: UUID?
    private let imageView = UIImageView()
    private let badge = UILabel()
    private let menuButton = UIButton(type: .custom)
    private var observer: NSObjectProtocol?

    /// What this stands for in the text. VoiceOver goes by the attachment there and not by this view (see `PageTextView`), so it has to know when the draft flag changes.
    weak var attachment: NSTextAttachment?

    init(captureID: UUID?) {
        self.captureID = captureID
        super.init(frame: .zero)
        layer.cornerRadius = 6
        clipsToBounds = true
        backgroundColor = .quaternarySystemFill

        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = false
        addSubview(imageView)

        badge.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 11, weight: .semibold))
        badge.adjustsFontForContentSizeCategory = true
        // Plain black: see the macOS view.
        badge.textColor = .black
        badge.backgroundColor = .systemOrange
        badge.layer.cornerRadius = 4
        badge.clipsToBounds = true
        badge.textAlignment = .center
        badge.isHidden = true
        addSubview(badge)

        menuButton.showsMenuAsPrimaryAction = true
        menuButton.backgroundColor = .clear
        menuButton.accessibilityLabel = String(localized: "Illustration options")
        addSubview(menuButton)

        isAccessibilityElement = true
        accessibilityTraits = [.image, .button]
        reload()
        // The badge has another size then.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: CaptureAttachmentView, _: UITraitCollection) in
            view.setNeedsLayout()
        }

        observer = NotificationCenter.default.addObserver(forName: CaptureImageStore.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let id = note.object as? UUID, id == self.captureID else { return }
            MainActor.assumeIsolated { self.reload() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func reload() {
        guard let captureID, let info = CaptureImageStore.shared.info(for: captureID) else {
            imageView.image = nil
            badge.isHidden = true
            accessibilityLabel = String(localized: "Illustration (not yet downloaded)", comment: "Accessibility label for a capture whose image isn't available")
            menuButton.menu = nil
            return
        }
        imageView.image = info.thumbnail.map { UIImage(cgImage: $0) }
        badge.isHidden = !info.isDraft
        badge.text = "  " + String(localized: "DRAFT", comment: "Badge on a draft illustration capture") + "  "
        if let attachment { PageTextView.setSpokenName(of: attachment) }
        accessibilityLabel = String(localized: "Illustration", comment: "Accessibility label for an inline capture")
        accessibilityValue = info.isDraft ? String(localized: "Draft") : nil
        menuButton.menu = makeMenu(isDraft: info.isDraft)
        // A recapture can give the picture another shape — see the macOS view: the attachment's box follows this view's bounds, so the view takes the new proportions itself.
        let height = InlineAttachmentViewProviders.height(forWidth: bounds.width, aspectRatio: info.aspectRatio)
        if bounds.width > 0, abs(height - bounds.height) > 0.5 {
            bounds.size.height = height
        }
        setNeedsLayout()
    }

    private func makeMenu(isDraft: Bool) -> UIMenu {
        UIMenu(children: [
            UIAction(title: isDraft ? String(localized: "Clear Draft Flag") : String(localized: "Mark as Draft"), image: UIImage(systemName: isDraft ? "flag.slash" : "flag")) { [weak self] _ in
                guard let self, let captureID else { return }
                controller?.toggleDraft(forCapture: captureID)
            },
            UIAction(title: String(localized: "Recapture…"), image: UIImage(systemName: "crop")) { [weak self] _ in
                guard let self, let captureID else { return }
                controller?.recapture(captureID)
            },
            UIAction(title: String(localized: "Remove Illustration"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                guard let self, let captureID else { return }
                controller?.removeCapture(captureID)
            }
        ])
    }

    /// The editor this sits in, which the menu acts through — see the macOS view.
    private var controller: PageTextController? {
        PageTextView.containing(self)?.controller
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // A read-only text view (the Digest) has no menu.
        let isEditable = PageTextView.containing(self)?.isEditable == true
        menuButton.isHidden = !isEditable
        accessibilityTraits = isEditable ? [.image, .button] : [.image]
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds.insetBy(dx: 0, dy: InlineAttachmentViewProviders.verticalPadding / 2)
        badge.sizeToFit()
        badge.frame.size.width = min(badge.frame.width, max(bounds.width - 16, 0))
        badge.frame.origin = CGPoint(x: 8, y: 8 + InlineAttachmentViewProviders.verticalPadding / 2)
        menuButton.frame = bounds
    }
}

#endif

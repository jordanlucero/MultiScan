//
//  DetachablePopover.swift
//  MultiScan
//
//  macOS only, and the only AppKit behind the Progress window (`ProgressWindow.swift`): the two things SwiftUI has no public way to do.
//
//  1. **A popover that can be dragged off its anchor.** `NSPopover` does this when its delegate says it may (`popoverShouldDetach`). SwiftUI's `popover` is an `NSPopover` underneath and even has the switch — `popoverCore(…isDetachable:)` in the SDK's interface — but it is internal and the public modifier passes `false`. So the popover is presented here, around SwiftUI content in a hosting controller.
//  2. **Putting a window where something was dropped.** `openWindow` takes no position, so `WindowPlacement` moves the window a SwiftUI view is in.
//
//  Everything else — the window itself, what it shows, its menu command — is SwiftUI.
//

#if os(macOS)
import SwiftUI
import AppKit

// MARK: - Popover

/// Shows SwiftUI content in a popover hanging from `DetachablePopoverAnchor`, and lets it be dragged away.
///
/// Dragging the popover off its anchor turns it into a small window that follows the pointer — AppKit's own behavior. When it is let go, `onDetach` is told where its content is on screen; the popover stays up, detached, until `close()` is called, so whatever takes its place can be on screen first.
///
/// One per presenting view (`@State`). Not observable: nothing in a `body` depends on it.
final class DetachablePopoverPresenter: NSObject, NSPopoverDelegate {
    /// Called when a dragged-off popover is released, with its content's frame in screen coordinates. `nil`: the popover can't be detached.
    var onDetach: ((CGRect) -> Void)?

    /// Every anchor view made for this presenter. More than one can exist — a toolbar item's content is also built for the customization palette — so the popover hangs from one that is in a window.
    private let anchors = NSHashTable<NSView>.weakObjects()
    private var popover: NSPopover?
    /// The mouse click that closed the popover, if a click did (see `toggle`).
    private var dismissingEventNumber: Int?

    fileprivate func register(_ anchor: NSView) {
        anchors.add(anchor)
    }

    private var anchor: NSView? {
        anchors.allObjects.first { $0.window?.isVisible == true && !$0.isHiddenOrHasHiddenAncestor }
    }

    var isShown: Bool {
        popover?.isShown == true
    }

    /// Shows the popover, or closes it when it is showing.
    /// - Returns: `false` when there is nothing on screen to hang it from — the button is in the toolbar's overflow menu, say — and nothing was shown.
    @discardableResult
    func toggle<Content: View>(@ViewBuilder content: () -> Content) -> Bool {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return true
        }
        // A click on the button while the popover is up closes it twice over: the press dismisses a transient popover, and the release then fires the button — which would open it again.
        if let dismissingEventNumber, let event = NSApp.currentEvent, event.isMouseClick, event.eventNumber == dismissingEventNumber {
            self.dismissingEventNumber = nil
            return true
        }
        dismissingEventNumber = nil
        guard let anchor else { return false }

        let host = NSHostingController(rootView: content())
        // The popover takes its size from the content's ideal size, and follows it.
        host.sizingOptions = [.preferredContentSize]

        let popover = NSPopover()
        popover.contentViewController = host
        popover.behavior = .transient
        popover.delegate = self
        self.popover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        return true
    }

    func close() {
        guard let popover else { return }
        // No fade: when a detached popover closes, something else is already in its place.
        if popover.isDetached { popover.animates = false }
        popover.close()
    }

    // MARK: NSPopoverDelegate

    func popoverShouldDetach(_ popover: NSPopover) -> Bool {
        onDetach != nil
    }

    /// The dragged-off popover was let go.
    func popoverDidDetach(_ popover: NSPopover) {
        guard let onDetach else { return }
        guard let view = popover.contentViewController?.view, let window = view.window else {
            close()
            return
        }
        onDetach(window.convertToScreen(view.convert(view.bounds, to: nil)))
    }

    func popoverDidClose(_ notification: Notification) {
        if let event = NSApp.currentEvent, event.isMouseClick {
            dismissingEventNumber = event.eventNumber
        }
        popover = nil
    }
}

private extension NSEvent {
    /// A press or release of the primary button. (`eventNumber` is only defined for mouse events, and is the same for a press and its release.)
    var isMouseClick: Bool {
        type == .leftMouseDown || type == .leftMouseUp
    }
}

/// Where a `DetachablePopoverPresenter`'s popover hangs from: put it in the background of the control that opens it.
struct DetachablePopoverAnchor: NSViewRepresentable {
    let presenter: DetachablePopoverPresenter

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        presenter.register(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        presenter.register(view)
    }
}

// MARK: - Window placement

/// Moves the window a SwiftUI view is in, for a window that `openWindow` opens — which takes no position. Put a `WindowPlacementReader` in the window's content; ask for a place before or after the window exists.
final class WindowPlacement {
    private struct Request {
        let contentTopLeft: () -> CGPoint
        let completion: () -> Void
    }

    fileprivate weak var view: NSView? {
        didSet { resolve() }
    }
    private var request: Request?
    private var visibilityObserver: NSObjectProtocol?
    private var deadline: Task<Void, Never>?

    /// Puts the window so that the top-left corner of its content is at `contentTopLeft` (screen coordinates), kept on its screen.
    /// - Parameters:
    ///   - contentTopLeft: Asked for each time the window is moved, so it can depend on what the window's content has measured by then.
    ///   - completion: Called once the window is on screen there — or after a moment without one, so that whoever waits for it doesn't wait forever.
    func place(contentAt contentTopLeft: @escaping () -> CGPoint, completion: @escaping () -> Void = {}) {
        finish()
        request = Request(contentTopLeft: contentTopLeft, completion: completion)
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.finish()
        }
        resolve()
    }

    /// Something changed — a request, the view's window, the window's visibility.
    fileprivate func resolve() {
        guard let request, let window = view?.window else { return }
        move(window, for: request)
        if window.isVisible {
            // Once more when this turn of the run loop is over: a window that has only just come up may not have laid its content out yet.
            DispatchQueue.main.async { [weak self] in
                guard let self, let current = self.request else { return }
                self.move(window, for: current)
                self.finish()
            }
        } else if visibilityObserver == nil {
            // A window that is about to be shown: it may be put somewhere else on its way to the screen (its remembered frame), so it is moved again when it arrives.
            visibilityObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resolve() }
            }
        }
    }

    private func finish() {
        deadline?.cancel()
        deadline = nil
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
        visibilityObserver = nil
        let completion = request?.completion
        request = nil
        completion?()
    }

    private func move(_ window: NSWindow, for request: Request) {
        let contentTopLeft = request.contentTopLeft()
        let screen = NSScreen.screens.first { $0.frame.contains(contentTopLeft) } ?? window.screen ?? NSScreen.main
        window.setFrameOrigin(Self.frameOrigin(
            contentTopLeft: contentTopLeft,
            frameSize: window.frame.size,
            contentLayoutRect: window.contentLayoutRect,
            visibleFrame: screen?.visibleFrame
        ))
    }

    /// Where a window's frame goes (its lower-left corner, as AppKit counts) for its content's top-left corner to be at `contentTopLeft` — moved as little as it takes to keep the whole window inside `visibleFrame`.
    /// - Parameter contentLayoutRect: The content's area within the window, in the window's own coordinates: what is above it is the title bar.
    nonisolated static func frameOrigin(contentTopLeft: CGPoint, frameSize: CGSize, contentLayoutRect: CGRect, visibleFrame: CGRect?) -> CGPoint {
        let titleBarHeight = frameSize.height - contentLayoutRect.maxY
        var origin = CGPoint(
            x: contentTopLeft.x - contentLayoutRect.minX,
            y: contentTopLeft.y + titleBarHeight - frameSize.height
        )
        if let visibleFrame {
            // A window larger than the screen keeps its top-left corner on it: that is where its title bar is.
            origin.x = max(min(origin.x, visibleFrame.maxX - frameSize.width), visibleFrame.minX)
            origin.y = min(max(origin.y, visibleFrame.minY), visibleFrame.maxY - frameSize.height)
        }
        return origin
    }
}

/// Tells a `WindowPlacement` which window it is in. Takes no space: use it as a background.
struct WindowPlacementReader: NSViewRepresentable {
    let placement: WindowPlacement

    func makeNSView(context: Context) -> NSView {
        let view = WindowTrackingView()
        view.placement = placement
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? WindowTrackingView)?.placement = placement
    }

    private final class WindowTrackingView: NSView {
        var placement: WindowPlacement? {
            didSet { if window != nil { placement?.view = self } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            placement?.view = window == nil ? nil : self
        }
    }
}
#endif

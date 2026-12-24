//
//  WindowRaiser.swift
//  MultiScan
//
//  Tells `AppRouter` how to bring a window forward. SwiftUI can open windows and close them, but it can't bring forward one of several that a `WindowGroup` has open, so the window itself is needed. On iPad it also names the window.
//

import SwiftUI
#if os(macOS)
import AppKit

private typealias AnchorRepresentable = NSViewRepresentable
#else
import UIKit

private typealias AnchorRepresentable = UIViewRepresentable
#endif

/// Takes no space: use it as a background of what the window shows.
struct WindowRaiser: View {
    let window: UUID
    /// What iPadOS calls the window in the Window menu and among the open windows, where all of them were "MultiScan". `nil`: the app's name. (The Mac takes the navigation title. On iPad that is empty, to leave the bar to the tools.)
    let title: String?
    @Environment(AppRouter.self) private var router

    /// Where the view is, which is all that is wanted of it. An object, so that the router isn't given the view itself.
    @State private var anchor = WindowAnchor()

    var body: some View {
        WindowAnchorView(anchor: anchor, title: title)
            .accessibilityHidden(true)
            // ⚠️ Not taken back in `onDisappear`: when the window switches between Home and a project there are two of these for a moment, and on iPad the one that goes away does so after the new one has registered. The window then couldn't be brought forward for as long as it showed the project. `ContentView` takes it back when the window goes away.
            .onAppear { router.window(window, comesForwardBy: anchor.raise) }
    }
}

private final class WindowAnchor {
    weak var view: PlatformView?

    /// What the router is given. It doesn't keep the window's view alive.
    var raise: () -> Bool {
        { [weak self] in self?.raiseWindow() ?? false }
    }

    /// - Returns: `false` when there is no window (any more).
    private func raiseWindow() -> Bool {
        #if os(macOS)
        guard let window = view?.window else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
        #else
        guard let session = view?.window?.windowScene?.session else { return false }
        UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session))
        return true
        #endif
    }
}

private struct WindowAnchorView: AnchorRepresentable {
    let anchor: WindowAnchor
    let title: String?

    #if os(macOS)
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    #else
    func makeUIView(context: Context) -> SceneTitleView {
        let view = SceneTitleView()
        view.isUserInteractionEnabled = false
        anchor.view = view
        return view
    }
    func updateUIView(_ view: SceneTitleView, context: Context) { view.title = title }
    #endif
}

#if os(iOS)
/// Names the scene it is in, once it is in one.
private final class SceneTitleView: UIView {
    var title: String? {
        didSet { if title != oldValue { nameScene() } }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        nameScene()
    }

    private func nameScene() {
        window?.windowScene?.title = title
    }
}
#endif

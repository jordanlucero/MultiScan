//
//  LineGuideOverlay.swift
//  MultiScan
//
//  The Line Guide: the page dimmed slightly, and a band of it left bright over the line the editor is at — so that the place being read in the text and the place on the scan are found with one look. A `ReviewOverlay` (see `ReviewOverlay.swift`), but unlike capturing artwork a way of looking at every page rather than something done to one: it stays up from page to page (`staysAcrossPages`), has no status bar to speak of, leaves the iPhone's text sheet where it is, and gives way to another overlay for as long as that one is up.
//
//  ## What the band follows
//  **Auto** (the default): the selected text, or else the insertion point (`PageTextController.readingPosition()`), found on the page by its words (`LineGuideMatcher.swift`) among the lines Vision read there. Text that isn't on the page — and typing what the page doesn't say is ordinary — has no line: the band dissolves, and comes back when the editor is somewhere that has one. The dimming stays; it is the mode.
//
//  **By hand**: a drag that starts on the band moves it line by line, and "Move Line Guide Here" in the page's context menu puts it on the line under the pointer. Either turns Auto off — the band then stays where it was put, on each page from its first line — until **Auto** is checked again in the band's own context menu (right-click, or touch and hold).
//
//  ## Where the lines come from
//  1. The layout Vision stored when the page was read (`Page.visionLayout`), turned the way the page is displayed. No Vision request.
//  2. **A closer look at the picture on screen** (`PageLineReader.read`), once per page and session (again only when its lines have been forgotten, `CloserLooks`), in the background — when the page has no stored layout (it is from before 2.0), when the layout has no corners and the page was photographed at an angle, or **when what the editor is at can't be found in the stored lines** and has stayed unfound for a moment. The closer look reads the page in narrow bands and takes their reading over the stored one, so a line the first reading garbled or ran together with its neighbor can be found after all. Nothing of it is stored.
//
//  ## How it moves
//  - Between lines the band glides (0.32 s, no bounce), taking the next line's length, height and slant on the way. A band that *appears* does so where it belongs: it is a new view there, not the old one sliding over from where it last was.
//  - **While text is being typed the band is slow to change its mind**: a line found or lost because of a keystroke has to stay that way for a moment (`appearDelay` / `disappearDelay`) before anything is seen. Typed text passes through shapes that match some line or other, and a band that flickered in for the length of a word would be the distraction this is meant to remove. Moving the insertion point is answered at once.
//  - Zooming and scrolling need nothing from here: the band is drawn in the picture's own frame, which the scroll view reports as it changes (`ViewerViewport`).
//  - When the band goes somewhere by itself and that is out of view — the line is under the iPhone's text sheet, or the page is zoomed in elsewhere — the page is scrolled to it (`ViewerViewport.reveal`), never zoomed. The same when what is free of the viewer changes under a band that is following the editor (the sheet was moved, the keyboard went away) and has come to rest.
//  - With Reduce Motion the band fades out where it was and in where it is.
//
//  ⚠️ Not yet tried by a person: the band dragged with a Mac's pointer, its right-click menu there, and VoiceOver. (`ViewerOverlayTests` covers the pointer's path; iPhone and iPad were tried in the simulator.)
//

import SwiftUI
import SwiftData
import CoreGraphics

// MARK: - Session

/// The Line Guide while it is on: the lines of the page on screen, where the band is, and what it follows. The model behind `LineGuideOverlay`, and what the viewer's pointer reports to.
@Observable
final class LineGuideSession: ReviewOverlay, ViewerPointerResponder {
    /// The band on a page: which lines it is around, and its shape.
    struct Guide: Equatable {
        /// The lines of the page's layout the band is around.
        var lines: ClosedRange<Int>
        /// In page widths (see `LineGuideBand`).
        var band: LineGuideBand
        /// The picture's height over its width — what turns page widths into a place on the picture.
        var aspect: CGFloat
        /// How far along its first line the editor is, 0…1.
        var progress: Double
        /// What the lines say, for VoiceOver.
        var text: String
        /// The picture these lines are on. Another picture — the page before, the same page turned — is not this band's.
        var pictureID: ProcessedPageImage.ContentID
    }

    /// The page on screen. Follows the review view (`follow`).
    private(set) var page: Page

    /// The band follows the editor. Off once the band has been moved by hand, until it is switched on again from the band's menu.
    private(set) var isAutomatic = true

    /// Where the band is — or was, while it is not visible.
    private(set) var guide: Guide?
    private(set) var isGuideVisible = false
    /// Counts the times the band has appeared: each time it is a new view, in its place from the start.
    private(set) var appearance = 0
    /// The pointer is on the band, or dragging it.
    private(set) var isHighlighted = false
    /// The picture is being looked at for its lines, and there are none to go by meanwhile.
    private(set) var isReadingPage = false
    /// Counts the times the band has gone somewhere by itself: the view scrolls it into view.
    private(set) var revealRequest = 0
    /// Where the first line of the page on screen is on its picture, normalized. `nil` until there are lines. While the band isn't to be seen, this is where VoiceOver finds the Line Guide. (`layout` isn't observed.)
    private(set) var firstLineBounds: CGRect?

    /// Set by the view: the band changes places without gliding.
    @ObservationIgnored var reducesMotion = false

    @ObservationIgnored private weak var controller: PageTextController?
    /// The lines of the picture on screen, measured.
    @ObservationIgnored private(set) var layout: PageLineLayout?
    @ObservationIgnored private var layoutID: ProcessedPageImage.ContentID?
    /// The page's stored layout (`Page.visionLayoutData`) as it was when `layout` was made: a page that is read while it is on screen gets a new one.
    @ObservationIgnored private var storedLayoutData: Data?
    /// The band was made from the lines `layout` had before these: its line numbers and its shape are theirs.
    @ObservationIgnored private var isGuideOutdated = false
    /// The picture last shown, whether or not it is this page's yet.
    @ObservationIgnored private var latestPicture: ProcessedPageImage?

    @ObservationIgnored private var closerLooks = CloserLooks()
    @ObservationIgnored private var isLooking = false
    /// The picture to look at next, when one is being looked at already: only ever the latest asked for.
    @ObservationIgnored private var nextToLookAt: ProcessedPageImage?

    @ObservationIgnored private var pendingEvaluation: Task<Void, Never>?
    /// Whether the text was edited since the editor's place was last looked up.
    @ObservationIgnored private var editedSinceEvaluation = false
    /// A change of the band that is waiting to see whether it lasts (see "How it moves").
    @ObservationIgnored private var pendingChange: Task<Void, Never>?
    @ObservationIgnored private var pendingLines: ClosedRange<Int>??
    @ObservationIgnored private var pendingCloserLook: Task<Void, Never>?
    @ObservationIgnored private var isDragging = false
    @ObservationIgnored private var lastPointer: ViewerPointerLocation?

    /// How long the editor's place is left to settle before it is looked up: a keystroke moves the insertion point and changes the text, and both are one event.
    static let settleDelay: Duration = .milliseconds(70)
    /// While typing: how long a newly found line has to stay found before the band goes to it, and how long a lost one stays lost before the band goes.
    static let appearDelay: Duration = .milliseconds(350)
    static let disappearDelay: Duration = .milliseconds(600)
    /// How long what the editor is at has to stay unfound before the picture is looked at more closely.
    static let closerLookDelay: Duration = .milliseconds(900)
    /// The least there has to be to go by before not finding it is worth a closer look: a few new words are not.
    static let closerLookMinimum = 16

    /// Lines read from pictures this session, so that a page come back to isn't read again. A picture whose lines are forgotten may be looked at again: it could otherwise be left without any.
    struct CloserLooks {
        /// How many pictures' lines are remembered.
        static let capacity = 24

        private var lines: [ProcessedPageImage.ContentID: [PageLine]] = [:]
        /// The pictures in `lines`, the one read first at the front.
        private var order: [ProcessedPageImage.ContentID] = []
        /// Pictures that have been looked at closely, or are being — those nothing was found on included.
        private var lookedAt: Set<ProcessedPageImage.ContentID> = []

        func lines(for id: ProcessedPageImage.ContentID) -> [PageLine]? { lines[id] }

        func hasLooked(at id: ProcessedPageImage.ContentID) -> Bool { lookedAt.contains(id) }

        mutating func beginLooking(at id: ProcessedPageImage.ContentID) { lookedAt.insert(id) }

        mutating func remember(_ found: [PageLine], for id: ProcessedPageImage.ContentID) {
            if lines.updateValue(found, forKey: id) == nil { order.append(id) }
            while order.count > Self.capacity {
                let oldest = order.removeFirst()
                lines[oldest] = nil
                lookedAt.remove(oldest)
            }
        }
    }

    init(page: Page, controller: PageTextController? = nil) {
        self.page = page
        attach(controller)
    }

    // MARK: Following the review view

    /// Another page is on screen, or the page on screen has another editor (its text was read again; there is none for a page that is waiting to be read).
    func follow(_ page: Page, controller: PageTextController?) {
        let isAnotherPage = page !== self.page
        if isAnotherPage {
            self.page = page
            // The lines were the other page's. The band goes with them; the new page's picture brings its own.
            layout = nil
            layoutID = nil
            firstLineBounds = nil
            // If the page left behind is still being read, that is no longer what is being waited for.
            isReadingPage = false
            cancelPending()
            hideGuide()
            if let latestPicture, latestPicture.contentID.pageID == page.persistentModelID {
                // Its picture is on screen already.
                prepare(for: latestPicture)
            }
        }
        if controller !== self.controller {
            attach(controller)
            if !isAnotherPage { takeUpNewStoredLayout() }
            scheduleEvaluation(after: .zero)
        }
    }

    /// The page on screen has just been read, for the first time or again, and its picture is the same: nothing but its new editor says that there is a new layout to go by. (A closer look at the picture, where there has been one, still comes first.)
    private func takeUpNewStoredLayout() {
        guard let latestPicture, let id = layoutID, latestPicture.contentID == id, closerLooks.lines(for: id) == nil,
              page.existsInStore, page.visionLayoutData != storedLayoutData else { return }
        layoutID = nil
        prepare(for: latestPicture)
    }

    private func attach(_ controller: PageTextController?) {
        self.controller?.onReadingPositionChanged = nil
        self.controller = controller
        controller?.onReadingPositionChanged = { [weak self] byEditing in
            self?.positionChanged(byEditing: byEditing)
        }
    }

    /// The Line Guide is being switched off.
    func end() {
        controller?.onReadingPositionChanged = nil
        controller = nil
        cancelPending()
    }

    private func cancelPending() {
        pendingEvaluation?.cancel()
        pendingChange?.cancel()
        pendingCloserLook?.cancel()
        pendingLines = nil
    }

    // MARK: ReviewOverlay

    var staysAcrossPages: Bool { true }

    /// Nothing, as a rule: the band is the whole interface. Only a page that is being read for the first time, with nothing to show meanwhile, says so.
    var status: ReviewStatus? {
        guard isReadingPage else { return nil }
        return ReviewStatus(title: String(localized: "Looking for text…", comment: "Status while the Line Guide reads a page that has no stored text layout"), showsActivity: true)
    }

    func content(over picture: ProcessedPageImage, in viewport: ViewerViewport) -> AnyView {
        AnyView(LineGuideOverlay(session: self, picture: picture, viewport: viewport))
    }

    // MARK: The page's lines

    /// The picture on screen: its lines are what the band can be on. Called by the view for every picture, this page's or not.
    func prepare(for picture: ProcessedPageImage) {
        latestPicture = picture
        let id = picture.contentID
        // The page before, still up while this one's picture is being decoded: its lines are no longer wanted.
        guard id.pageID == page.persistentModelID, layoutID != id, page.existsInStore else { return }
        storedLayoutData = page.visionLayoutData
        let size = CGSize(width: picture.cgImage.width, height: picture.cgImage.height)

        if let known = closerLooks.lines(for: id) {
            use(known, for: id, pictureSize: size)
            return
        }
        if let stored = page.visionLayout {
            // The layout is in the space of the picture Vision was shown: upright, or already turned the way the page was displayed then.
            let lines = PageLineReader.lines(of: stored, turnedClockwise: page.rotation - (stored.recognizedAtRotation ?? 0))
            use(lines, for: id, pictureSize: size)
            if PageLineReader.needsCloserLook(stored) { lookCloser(at: picture) }
        } else {
            // Never read with its layout kept (a page from before 2.0), or its layout was dropped (rejoined). A page still waiting to be read is the import's to read.
            use([], for: id, pictureSize: size)
            if page.recognitionState != .pending { lookCloser(at: picture) }
        }
    }

    /// The same page with other pixels (contrast, black point): what a closer look reads.
    func use(_ picture: ProcessedPageImage) {
        if latestPicture?.contentID == picture.contentID { latestPicture = picture }
    }

    private func use(_ lines: [PageLine], for id: ProcessedPageImage.ContentID, pictureSize: CGSize) {
        let previous = guide
        let wasShowing = isGuideVisible && previous?.pictureID == id
        let layout = PageLineLayout(lines: lines, pictureSize: pictureSize)
        self.layout = layout
        layoutID = id
        firstLineBounds = layout.isEmpty ? nil : layout.band(for: 0...0)?.normalizedBounds(aspect: layout.aspect)
        isGuideOutdated = true
        if !layout.isEmpty { isReadingPage = false }
        cancelPending()
        if isAutomatic {
            // Line numbers are another layout's: what is shown stays until the editor's place has been found in this one.
            if !wasShowing { hideGuide() }
            scheduleEvaluation(after: .zero)
        } else if wasShowing, let previous, let line = layout.nearestLine(to: previous.band.normalizedPoint(atProgress: 0.5, aspect: previous.aspect)) {
            // Put there by hand: on the same line of the picture, as this layout has it.
            show(line...line, progress: previous.progress, animation: .smooth(duration: 0.25), reveals: false)
        } else {
            // By hand, on a page it hasn't been on: from the top.
            show(layout.isEmpty ? nil : 0...0, progress: 0, animation: nil, reveals: false)
        }
    }

    /// Reads the picture for its lines, in the background, once (`PageLineReader.read`). One picture at a time; asked for another meanwhile, that one is next — and only the last asked for.
    private func lookCloser(at picture: ProcessedPageImage) {
        let id = picture.contentID
        guard !closerLooks.hasLooked(at: id) else { return }
        guard !isLooking else {
            nextToLookAt = picture
            // Waiting its turn behind another page's reading: with no lines to go by, that is still "looking".
            isReadingPage = layout?.isEmpty != false && layoutID == id
            return
        }
        closerLooks.beginLooking(at: id)
        isLooking = true
        isReadingPage = layout?.isEmpty != false && layoutID == id
        Task { [weak self] in
            let lines = await PageLineReader.read(picture.cgImage)
            guard let self else { return }
            self.isLooking = false
            // Only if this is still the page being waited for: another may be next in line, with nothing to show either.
            if self.layoutID == id { self.isReadingPage = false }
            if let lines, !lines.isEmpty {
                self.closerLooks.remember(lines, for: id)
                if self.layoutID == id {
                    self.use(lines, for: id, pictureSize: CGSize(width: picture.cgImage.width, height: picture.cgImage.height))
                }
            }
            if let next = self.nextToLookAt {
                self.nextToLookAt = nil
                // Still the picture on screen? Otherwise it is read when it is come back to.
                if next.contentID == self.layoutID {
                    self.lookCloser(at: next)
                } else {
                    self.isReadingPage = false
                }
            }
        }
    }

    // MARK: Following the editor

    private func positionChanged(byEditing: Bool) {
        guard isAutomatic else { return }
        editedSinceEvaluation = editedSinceEvaluation || byEditing
        scheduleEvaluation(after: Self.settleDelay)
    }

    private func scheduleEvaluation(after delay: Duration) {
        pendingEvaluation?.cancel()
        pendingEvaluation = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.evaluate()
        }
    }

    /// Looks the editor's place up on the page, and has the band go there — or go.
    private func evaluate() async {
        guard isAutomatic, let layout, let id = layoutID, page.isLive else { return }
        let byEditing = editedSinceEvaluation
        editedSinceEvaluation = false
        // An editor for this page: none for one that is waiting to be read, and for a moment the one of the page before.
        guard let controller, controller.page === page else {
            settle(nil, progress: 0, byEditing: false)
            return
        }
        let position = controller.readingPosition()
        let match = await Self.locate(position, in: layout)
        guard !Task.isCancelled, isAutomatic, layoutID == id, page.isLive else { return }
        if match == nil {
            considerCloserLook(for: position)
        } else {
            pendingCloserLook?.cancel()
        }
        settle(match.map { layout.stackedRun(in: $0.lines) }, progress: match?.progress ?? 0, byEditing: byEditing)
    }

    /// The matching, off the main actor: a page of small print is a few hundred thousand steps, which a debug build takes its time over.
    @concurrent
    private nonisolated static func locate(_ position: ReadingPosition, in layout: PageLineLayout) async -> LineGuideMatch? {
        layout.index.locate(position)
    }

    /// What the editor is at isn't among the lines. If there was enough to go by, and it stays that way, the picture is looked at more closely — once.
    private func considerCloserLook(for position: ReadingPosition) {
        guard let picture = latestPicture, picture.contentID == layoutID, !closerLooks.hasLooked(at: picture.contentID),
              page.recognitionState != .pending, position.evidenceLength >= Self.closerLookMinimum else { return }
        pendingCloserLook?.cancel()
        pendingCloserLook = Task { [weak self] in
            try? await Task.sleep(for: Self.closerLookDelay)
            guard !Task.isCancelled, let self, self.isAutomatic, !self.isGuideVisible, picture.contentID == self.layoutID else { return }
            self.lookCloser(at: picture)
        }
    }

    /// The band is to be around `lines` (or gone). Asked for by a move of the insertion point, that happens now; asked for by typing, only once it has stayed the answer for a moment.
    private func settle(_ lines: ClosedRange<Int>?, progress: Double, byEditing: Bool) {
        let shown: ClosedRange<Int>? = isGuideVisible && guide?.pictureID == layoutID ? guide?.lines : nil
        if lines == shown {
            pendingChange?.cancel()
            pendingLines = nil
            if lines != nil, isGuideOutdated {
                // The number is the same, the lines are others: the band as these have it. It isn't going anywhere, so nothing is scrolled to it.
                show(lines, progress: progress, animation: .smooth(duration: 0.25), reveals: false)
            } else if lines != nil {
                guide?.progress = progress
            }
            return
        }
        guard byEditing else {
            pendingChange?.cancel()
            pendingLines = nil
            show(lines, progress: progress, animation: .smooth(duration: 0.32), reveals: true)
            return
        }
        // Already waiting to become this: the wait began when it first was the answer.
        if let pendingLines, pendingLines == lines { return }
        pendingChange?.cancel()
        pendingLines = .some(lines)
        pendingChange = Task { [weak self] in
            try? await Task.sleep(for: lines == nil ? Self.disappearDelay : Self.appearDelay)
            guard !Task.isCancelled, let self else { return }
            self.pendingLines = nil
            self.show(lines, progress: progress, animation: .smooth(duration: 0.32), reveals: true)
        }
    }

    // MARK: The band

    /// Puts the band around `lines` of the layout — gliding there with `animation` when it is on screen already, appearing there when it isn't — or takes it away (`nil`).
    private func show(_ lines: ClosedRange<Int>?, progress: Double, animation: Animation?, reveals: Bool) {
        guard let layout, let id = layoutID, let lines, var band = layout.band(for: lines) else {
            hideGuide()
            return
        }
        let covered = layout.stackedRun(in: lines)
        let text = layout.lines[covered].map(\.text).joined(separator: " ")
        let isOnScreen = isGuideVisible && guide?.pictureID == id
        if isOnScreen, let current = guide {
            band = band.angled(near: current.band.angle)
        }
        let next = Guide(lines: covered, band: band, aspect: layout.aspect, progress: progress, text: text, pictureID: id)
        if isOnScreen, !reducesMotion, let animation {
            withAnimation(animation) { guide = next }
        } else if isOnScreen, guide == next {
            // Nothing to see.
        } else {
            // A new view, where it belongs — fading in; with Reduce Motion this is how it changes lines as well.
            withAnimation(.easeInOut(duration: reducesMotion ? 0.2 : 0.3)) {
                guide = next
                appearance += 1
                isGuideVisible = true
            }
        }
        isGuideOutdated = false
        if reveals { revealRequest += 1 }
        // The band has moved, and the pointer may not have.
        #if os(macOS)
        updateHighlight()
        #else
        // Where the pointer was last is not where it is once it has left the page, which isn't reported here (`ViewerPointerResponder`): that can take the highlight away, but not bring it on.
        if isHighlighted { updateHighlight() }
        #endif
    }

    private func hideGuide() {
        guard isGuideVisible else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            isGuideVisible = false
            isHighlighted = false
        }
    }

    // MARK: By hand

    /// Auto, from the band's menu: on, the band goes to where the editor is; off, it stays where it is.
    func setAutomatic(_ automatic: Bool) {
        guard automatic != isAutomatic else { return }
        isAutomatic = automatic
        cancelPending()
        if automatic {
            editedSinceEvaluation = false
            scheduleEvaluation(after: .zero)
        }
    }

    /// Puts the band on a line of the page by hand — the line a drag is over, or the one "Move Line Guide Here" was chosen on, or the one before or after for VoiceOver. Auto goes off.
    func moveByHand(toLine line: Int, animation: Animation? = .snappy(duration: 0.2)) {
        guard let layout, layout.lines.indices.contains(line) else { return }
        if isAutomatic {
            isAutomatic = false
            cancelPending()
        }
        guard guide?.lines != line...line || !isGuideVisible || isGuideOutdated else { return }
        show(line...line, progress: 0.5, animation: animation, reveals: false)
    }

    /// For VoiceOver: the line after the band's (or before it).
    func step(by offset: Int) {
        guard let layout, !layout.isEmpty else { return }
        let current = isGuideVisible ? (offset > 0 ? guide?.lines.upperBound : guide?.lines.lowerBound) : nil
        let line = min(max((current ?? (offset > 0 ? -1 : layout.lines.count)) + offset, 0), layout.lines.count - 1)
        moveByHand(toLine: line)
        revealRequest += 1
    }

    /// Whether a place on the picture is on the band — with enough around it, on a touch screen, for a finger.
    private func isOnGuide(_ location: ViewerPointerLocation) -> Bool {
        guard isGuideVisible, let guide, guide.pictureID == layoutID, location.pictureSize.width > 0 else { return false }
        let heightOnScreen = guide.band.size.height * location.pictureSize.width
        let slop = max(Self.grabSlop, (Self.minimumGrabHeight - heightOnScreen) / 2) / location.pictureSize.width
        return guide.band.contains(CGPoint(x: location.point.x, y: location.point.y * guide.aspect), slop: slop)
    }

    #if os(macOS)
    private static let grabSlop: CGFloat = 3
    private static let minimumGrabHeight: CGFloat = 0
    #else
    private static let grabSlop: CGFloat = 6
    private static let minimumGrabHeight: CGFloat = 44
    #endif

    // MARK: ViewerPointerResponder

    /// Nothing of the viewer's stands back for the Line Guide: a double click still zooms, and the page keeps its context menu.
    var pointerClaims: ViewerPointerClaims { [] }

    func pointerMenuItems(at location: ViewerPointerLocation) -> [ViewerMenuItem] {
        if isOnGuide(location) {
            return [
                ViewerMenuItem(
                    title: String(localized: "Auto", comment: "Checkable item in the Line Guide's context menu: the guide follows the text being edited by itself"),
                    isOn: isAutomatic
                ) { [weak self] in
                    guard let self else { return }
                    self.setAutomatic(!self.isAutomatic)
                }
            ]
        }
        // Anywhere else on the page with a line near: the way to put the band there without dragging it.
        guard let layout, location.isOnPicture, let nearest = layout.nearestLine(to: location.point),
              let band = layout.band(for: nearest...nearest),
              band.distance(to: layout.pagePoint(location.point)) <= max(layout.typicalHeight, band.size.height) else { return [] }
        return [
            ViewerMenuItem(
                title: String(localized: "Move Line Guide Here", comment: "Item in the page's context menu while the Line Guide is on: puts the guide on the line under the pointer"),
                systemImage: "text.line.magnify"
            ) { [weak self] in
                // The line there now: a closer look may have numbered the lines anew since the menu was opened.
                guard let self, let line = self.layout?.nearestLine(to: location.point) else { return }
                self.moveByHand(toLine: line, animation: .smooth(duration: 0.32))
            }
        ]
    }

    func pointerMoved(to location: ViewerPointerLocation?) {
        lastPointer = location
        updateHighlight()
    }

    /// The band is highlighted while the pointer is on it — and for as long as it is being dragged.
    private func updateHighlight() {
        guard !isDragging else { return }
        let isOn = lastPointer.map(isOnGuide) ?? false
        if isOn != isHighlighted {
            withAnimation(.easeOut(duration: 0.15)) { isHighlighted = isOn }
        }
    }

    /// Never called: taps are not claimed.
    func pointerTapped(at location: ViewerPointerLocation) {}

    /// On a touch screen a drag scrolls the page — except one that starts on the band, which moves it.
    func pointerDragReplacesScrolling(at location: ViewerPointerLocation) -> Bool {
        isOnGuide(location)
    }

    func pointerDragBegan(at location: ViewerPointerLocation) {
        guard isOnGuide(location) else { return }
        isDragging = true
        if !isHighlighted {
            withAnimation(.easeOut(duration: 0.15)) { isHighlighted = true }
        }
        // Taken hold of: it is the hand's from here, whether or not it ends up on another line.
        if isAutomatic {
            isAutomatic = false
            cancelPending()
        }
    }

    func pointerDragMoved(to location: ViewerPointerLocation) {
        guard isDragging, let layout, let line = layout.nearestLine(to: location.point) else { return }
        moveByHand(toLine: line)
    }

    func pointerDragEnded() {
        guard isDragging else { return }
        isDragging = false
        updateHighlight()
    }
}

// MARK: - View

/// What the Line Guide draws over the page: the dimming with the band left bright, a line around the band while the pointer has it, and — with nothing to see — what VoiceOver finds there. Nothing here takes a hit: the pointer comes through `ViewerPointerResponder`.
struct LineGuideOverlay: View {
    let session: LineGuideSession
    let picture: ProcessedPageImage
    let viewport: ViewerViewport

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    /// The band on this picture, while it is to be seen.
    private var guide: LineGuideSession.Guide? {
        guard session.isGuideVisible, let guide = session.guide, guide.pictureID == picture.contentID else { return nil }
        return guide
    }

    var body: some View {
        let frame = viewport.pictureFrame
        ZStack {
            ZStack {
                Color.black.opacity(contrast == .increased ? 0.5 : PictureDimming.opacity)
                if viewport.hasPicture, let guide {
                    LineGuideBandShape(band: guide.band)
                        // Fully opaque, to take the dimming out completely. (The default fill is the label color, which is not.)
                        .fill(.black)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .blendMode(.destinationOut)
                        .transition(.opacity)
                        .id(session.appearance)
                }
            }
            .compositingGroup()
            .accessibilityHidden(true)

            if viewport.hasPicture, let guide {
                // What says the band can be taken hold of — and, with Increase Contrast, where exactly it is.
                if session.isHighlighted || contrast == .increased {
                    LineGuideBandShape(band: guide.band)
                        .stroke(session.isHighlighted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.white), lineWidth: session.isHighlighted ? 2 : 1)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .shadow(color: .black.opacity(0.35), radius: 1.5)
                        .transition(.opacity)
                        .accessibilityHidden(true)
                }
            }

            // Not with the band: while the text is somewhere that isn't on the page there is none, and this is how it is put on a line all the same. One element that moves and not two, so that VoiceOver stays on it when the band comes and goes.
            if viewport.hasPicture, let place = guide.map({ $0.band.normalizedBounds(aspect: $0.aspect) }) ?? session.firstLineBounds {
                accessibilityElement(at: place)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .task(id: picture.contentID) {
            session.prepare(for: picture)
        }
        .onChange(of: ObjectIdentifier(picture.cgImage)) {
            session.use(picture)
        }
        .onChange(of: reduceMotion, initial: true) {
            session.reducesMotion = reduceMotion
        }
        .onChange(of: session.revealRequest) {
            reveal()
        }
        .task(id: viewport.visibleFrame) {
            // The part of the viewer that is free has changed — the iPhone's text sheet was moved, the keyboard came or went, the window was resized — and may have left the band under something. Once it has come to rest, the band is brought back into view; only while it follows the editor, though: put somewhere by hand, it is where the reader wants it.
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, session.isAutomatic else { return }
            reveal()
        }
    }

    /// What VoiceOver finds where the band is: the line it is on, read out; a swipe up or down to move it by a line; and Auto. Without a band it is on the page's first line and has no value, and a swipe brings the band to the first line, or the last.
    private func accessibilityElement(at place: CGRect) -> some View {
        Color.clear
            .accessibilityElement()
            .accessibilityLabel(Text("Line Guide"))
            .accessibilityValue(Text(guide?.text ?? ""))
            .accessibilityAdjustableAction { direction in
                session.step(by: direction == .increment ? 1 : -1)
            }
            .accessibilityAction(named: session.isAutomatic ? Text("Turn Off Auto", comment: "VoiceOver action on the Line Guide: stop following the text being edited") : Text("Turn On Auto", comment: "VoiceOver action on the Line Guide: follow the text being edited again")) {
                session.setAutomatic(!session.isAutomatic)
            }
            .placed(over: place, in: viewport)
    }

    /// Scrolls the band into the part of the viewer that is free, with a line's height of the page above and below it. A band longer than the viewer is wide is shown where the editor is along it.
    private func reveal() {
        guard let guide, viewport.hasPicture else { return }
        var rect = guide.band.normalizedBounds(aspect: guide.aspect)
        let margin = (session.layout?.typicalHeight ?? 0) / guide.aspect
        rect = rect.insetBy(dx: 0, dy: -margin)
        let visibleWidth = viewport.visibleFrame.width / viewport.pictureFrame.width
        if rect.width > visibleWidth, visibleWidth > 0 {
            let focus = guide.band.normalizedPoint(atProgress: guide.progress, aspect: guide.aspect)
            let width = visibleWidth * 0.8
            rect.origin.x = min(max(focus.x - width / 2, rect.minX), rect.maxX - width)
            rect.size.width = width
        }
        viewport.reveal(rect, animated: !reduceMotion)
    }
}

/// The band, as a shape in the picture's own frame: page widths times the frame's width are points. Its place, size and slant are what is animated when it goes from line to line; the frame is the viewer's and follows zooming and scrolling at once.
private nonisolated struct LineGuideBandShape: Shape {
    var band: LineGuideBand

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<AnimatablePair<CGFloat, CGFloat>, Double>> {
        get {
            AnimatablePair(AnimatablePair(band.center.x, band.center.y), AnimatablePair(AnimatablePair(band.size.width, band.size.height), band.angle))
        }
        set {
            band.center = CGPoint(x: newValue.first.first, y: newValue.first.second)
            band.size = CGSize(width: newValue.second.first.first, height: newValue.second.first.second)
            band.angle = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let scale = rect.width
        let size = CGSize(width: max(band.size.width * scale, 0), height: max(band.size.height * scale, 0))
        let center = CGPoint(x: rect.minX + band.center.x * scale, y: rect.minY + band.center.y * scale)
        let radius = min(size.height * 0.3, 7)
        let upright = Path(roundedRect: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height), cornerRadius: radius, style: .continuous)
        return upright.applying(CGAffineTransform(translationX: center.x, y: center.y).rotated(by: band.angle))
    }
}

// MARK: - Previews

#if DEBUG
/// The viewer with the Line Guide over it, on the drawn page the capture overlay's previews use — whose text is known, so that the editor can be put at a place in it.
private struct LineGuidePreview: View {
    let document: Document
    /// Where the insertion point is put: in the first paragraph, in the narrow column at the bottom, or in text the page doesn't have.
    var selection: NSRange = NSRange(location: 0, length: 0)

    @State private var navigationState = NavigationState()
    @State private var session: LineGuideSession?
    @State private var controller: PageTextController?

    var body: some View {
        ImageViewer(navigationState: navigationState, overlay: session)
            .task {
                navigationState.setupNavigation(for: document)
                guard let page = navigationState.currentPage else { return }
                let controller = PageTextController(page: page)
                controller.select(selection)
                self.controller = controller
                session = LineGuideSession(page: page, controller: controller)
            }
    }
}

private func lineGuidePreviewProject(in container: ModelContainer) -> Document {
    let document = ArtworkCaptureSamples.makeProject(in: container)
    document.unwrappedPages.first?.attributedText = NSAttributedString(string: ArtworkCaptureSamples.text, attributes: [.font: PageTextStyle.storageFont])
    return document
}

#Preview("Line Guide — first line") {
    let container = previewContainer()
    LineGuidePreview(document: lineGuidePreviewProject(in: container))
        .modelContainer(container)
        #if os(macOS)
        .frame(width: 760, height: 820)
        #endif
}

#Preview("Line Guide — a narrow column") {
    let container = previewContainer()
    // Well into the third paragraph, which is set in the column beside the diagram.
    LineGuidePreview(document: lineGuidePreviewProject(in: container), selection: NSRange(location: ArtworkCaptureSamples.location(ofParagraph: 2) + 90, length: 0))
        .modelContainer(container)
        #if os(macOS)
        .frame(width: 760, height: 820)
        #endif
}

#Preview("Line Guide — a selection") {
    let container = previewContainer()
    LineGuidePreview(document: lineGuidePreviewProject(in: container), selection: NSRange(location: ArtworkCaptureSamples.location(ofParagraph: 1) + 40, length: 260))
        .modelContainer(container)
        #if os(macOS)
        .frame(width: 760, height: 820)
        #endif
}
#endif

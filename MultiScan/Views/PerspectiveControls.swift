//
//  PerspectiveControls.swift
//  MultiScan
//
//  The rulers that turn the picture in space while an overlay is up (`PictureWarp`): straighten, vertical perspective, horizontal perspective. An overlay offers them by returning `PerspectiveControls` from `controls(in:)` and giving back what they set as its `pictureWarp`; capturing artwork does (`ArtworkCaptureOverlay.swift`).
//
//  ## Two arrangements
//  - **Mac** — a glass capsule along the bottom edge of the viewer (Straighten, Horizontal) and one down its right edge (Vertical), each a ruler with its name at one end and its angle at the other, after the sliders of Photos' crop tool. A capsule is there while the pointer is near its edge, while its ruler is being dragged or has the keyboard, for a moment when the overlay starts (so that they can be found at all), and always for someone using VoiceOver or Switch Control, who has no pointer to bring near an edge.
//  - **iPhone, iPad** — one bar at the bottom edge, as in Photos on iPhone: a ruler dragged from side to side, and at its leading end a menu that says which of the three it is for. The menu's label is the name where there is room for it and the symbol where there isn't — it is the room that decides (`ViewThatFits`), not the kind of device. The bar's corners are concentric with the display's.
//
//  ## The ruler
//  `RulerSlider` is drawn here. The system's `Slider` can have tick marks and a neutral value, but it is a slider with dots under its track, not a ruler under a needle (looked at on macOS 27.4). To assistive technologies it *is* a `Slider` (`accessibilityRepresentation`), named and with its angle read in degrees; it answers the arrow keys; and a double click or tap puts it back to zero.
//

import SwiftUI

// MARK: - The ruler

/// A ruler pulled along under a needle: the value is what is under the needle. Photos' way of setting an angle.
struct RulerSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// What it adjusts: its name to VoiceOver, and shown at its leading end unless `showsTitle` is off.
    let title: String
    /// Off where something beside the ruler says what it is for.
    var showsTitle = true
    /// The direction the ruler runs in on screen. `.vertical` is for one whose owner has turned it on its side — a quarter turn counterclockwise, its leading end at the bottom; the ruler itself is always laid out from left to right.
    var axis: Axis = .horizontal
    /// Being dragged, or holding the keyboard: for an owner that is only there while it is needed.
    var onActivityChanged: (Bool) -> Void = { _ in }

    /// The value when the drag that is under way began.
    @State private var dragStart: Double?
    /// Whether one is. A drag the system takes away — the home gesture, an alert, the controls being disabled — never reaches `onEnded`; this goes back to `false` all the same, and `dragStart` with it. Left behind, that one would be where the next drag starts from.
    @GestureState private var isDragging = false
    @FocusState private var isFocused: Bool

    /// How far the ruler is pulled for one degree.
    #if os(macOS)
    static let pointsPerDegree = 5.0
    #else
    static let pointsPerDegree = 6.0
    #endif
    /// Within this of zero is zero: the one place on the ruler worth finding again.
    static let zeroSnap = 0.35

    private var isActive: Bool { dragStart != nil || isFocused }

    var body: some View {
        HStack(spacing: 8) {
            if showsTitle {
                Text(title)
                    .lineLimit(1)
                    .fixedSize()
            }
            scale
            Text(Self.valueText(value))
                .monospacedDigit()
                .foregroundStyle(value == 0 ? .secondary : .primary)
                .lineLimit(1)
                .frame(minWidth: 40, alignment: .trailing)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(drag)
        .onChange(of: isDragging) { _, isDragging in
            if !isDragging { dragStart = nil }
        }
        .onTapGesture(count: 2) { reset() }
        #if os(macOS)
        .pointerStyle(dragStart == nil ? .grabIdle : .grabActive)
        .sensoryFeedback(trigger: value == 0) { _, isZero in isZero ? .alignment : nil }
        #else
        .sensoryFeedback(.selection, trigger: Int(value.rounded()))
        #endif
        // The keyboard, where the system has it move between controls: not a click, which would leave a focus ring behind.
        .focusable(interactions: .activate)
        .focused($isFocused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let direction: Double = press.key == .rightArrow || press.key == .upArrow ? 1 : -1
            set(value + direction * (press.modifiers.contains(.shift) ? 5 : 0.5))
            return .handled
        }
        .onChange(of: isActive) { _, isActive in onActivityChanged(isActive) }
        .accessibilityRepresentation {
            Slider(value: $value, in: range, step: 1) { Text(title) }
                .accessibilityValue(Self.valueText(value, width: .wide))
                .accessibilityAction(named: Text("Reset")) { reset() }
        }
    }

    /// The ticks, a degree apart, sliding under the needle in the middle.
    private var scale: some View {
        Canvas { context, size in
            let middle = size.width / 2
            let reach = Int((middle / Self.pointsPerDegree).rounded(.up)) + 1
            let nearest = Int(value.rounded())
            for degree in (nearest - reach)...(nearest + reach) where range.contains(Double(degree)) {
                let x = middle + (Double(degree) - value) * Self.pointsPerDegree
                let isZero = degree == 0
                let isMajor = degree % 5 == 0
                let height = size.height * (isZero ? 0.62 : isMajor ? 0.42 : 0.22)
                let width: CGFloat = isZero ? 2 : 1
                let tick = CGRect(x: x - width / 2, y: (size.height - height) / 2, width: width, height: height)
                context.fill(Path(roundedRect: tick, cornerRadius: width / 2), with: .color(.primary.opacity(isZero ? 0.9 : isMajor ? 0.5 : 0.26)))
            }
        }
        // Fading out toward both ends: the ruler goes on under what is beside it.
        .mask {
            LinearGradient(
                stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.22), .init(color: .black, location: 0.78), .init(color: .clear, location: 1)],
                startPoint: .leading, endPoint: .trailing
            )
        }
        .overlay {
            // The needle.
            Capsule()
                .fill(.tint)
                .frame(width: 2)
                .padding(.vertical, 4)
        }
        .frame(minWidth: 60, maxWidth: .infinity)
        // An angle is the same thing in every language: more is to the right.
        .environment(\.layoutDirection, .leftToRight)
    }

    private var drag: some Gesture {
        // Measured on screen, so that a ruler turned on its side is dragged along its length.
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { gesture in
                let start = dragStart ?? value
                dragStart = start
                let along = axis == .horizontal ? gesture.translation.width : -gesture.translation.height
                // The ruler goes with the finger, so what is under the needle goes the other way.
                set(start - along / Self.pointsPerDegree)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func set(_ proposed: Double) {
        var next = min(max(proposed, range.lowerBound), range.upperBound)
        if abs(next) < Self.zeroSnap { next = 0 }
        next = (next * 10).rounded() / 10
        if next != value { value = next }
    }

    private func reset() {
        guard value != 0 else { return }
        withAnimation(.smooth(duration: 0.45)) { value = 0 }
    }

    /// "3.5°" — or, read out, "3.5 degrees".
    static func valueText(_ value: Double, width: Measurement<UnitAngle>.FormatStyle.UnitWidth = .narrow) -> String {
        // Not "-0°".
        Measurement(value: value == 0 ? 0 : value, unit: UnitAngle.degrees)
            .formatted(.measurement(width: width, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...1))))
    }
}

// MARK: - The controls

/// The rulers for a picture's perspective, at the edges of the viewer. See the file's header for the two arrangements.
struct PerspectiveControls: View {
    /// What the rulers show.
    let warp: PictureWarp
    /// The edges of the viewer the pointer is near (`edges(near:)`). A Mac's capsule is there while the pointer is near its edge.
    var nearbyEdges: Edge.Set = []
    /// A ruler was moved. Called inside an animation when the change is to be seen as one (a ruler put back to zero).
    let onChange: (PictureWarp) -> Void
    /// The pointer went onto one of the capsules, or left it: what is under them on the page is not what it is pointing at.
    var onHover: (Bool) -> Void = { _ in }

    /// How near an edge the pointer has to be for the capsule there to show itself.
    static let revealDistance: CGFloat = 76

    /// How much of the viewer's bottom edge the controls take up all the time, measured from that edge — the bar of a touch screen, with a little air over it. Nothing on a Mac, whose capsules come and go.
    static var bottomReserve: CGFloat {
        #if os(macOS)
        0
        #else
        margin + height + 10
        #endif
    }

    /// The edges of the viewer that a pointer at `location` is near.
    static func edges(near location: ViewerPointerLocation?) -> Edge.Set {
        guard let point = location?.viewPoint, let visible = location?.visibleFrame else { return [] }
        var edges: Edge.Set = []
        if visible.maxY - point.y <= revealDistance { edges.insert(.bottom) }
        if visible.maxX - point.x <= revealDistance { edges.insert(.trailing) }
        return edges
    }

    private func value(of adjustment: PictureWarp.Adjustment) -> Binding<Double> {
        Binding {
            warp[adjustment]
        } set: { value in
            var changed = warp
            changed[adjustment] = value
            onChange(changed)
        }
    }

    #if os(macOS)

    // MARK: Mac: a capsule at the bottom edge, one down the right edge

    /// The rulers that are being dragged or hold the keyboard.
    @State private var activeAdjustments: Set<PictureWarp.Adjustment> = []
    /// Shown for a moment when the overlay starts.
    @State private var isIntroducing = true
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled

    private static let thickness: CGFloat = 34
    private static let margin: CGFloat = 12

    var body: some View {
        ZStack {
            capsule(showing: [.straighten, .horizontal], near: .bottom) {
                ruler(.straighten)
                Divider().frame(height: 16)
                ruler(.horizontal)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

            // The same capsule, turned on its side: its name reads upward, and its ruler is dragged up and down.
            capsule(showing: [.vertical], near: .trailing) {
                ruler(.vertical, axis: .vertical)
            }
            .fixedSize()
            .rotationEffect(.degrees(-90))
            .frame(width: Self.thickness, height: 262)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        .padding(Self.margin)
        // The right edge is the right edge in every language; the rulers' names are in the interface's own direction all the same.
        .environment(\.layoutDirection, .leftToRight)
        .task {
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation(.easeOut(duration: 0.5)) { isIntroducing = false }
        }
    }

    private func ruler(_ adjustment: PictureWarp.Adjustment, axis: Axis = .horizontal) -> some View {
        RulerSlider(value: value(of: adjustment), range: adjustment.range, title: adjustment.title, axis: axis) { isActive in
            if isActive { activeAdjustments.insert(adjustment) } else { activeAdjustments.remove(adjustment) }
        }
        .frame(minWidth: 150, idealWidth: 230, maxWidth: 240)
    }

    private func capsule(showing adjustments: Set<PictureWarp.Adjustment>, near edge: Edge.Set, @ViewBuilder content: () -> some View) -> some View {
        let isShown = isIntroducing || voiceOverEnabled || switchControlEnabled
            || !nearbyEdges.isDisjoint(with: edge) || !activeAdjustments.isDisjoint(with: adjustments)
        return HStack(spacing: 14) { content() }
            .font(.callout)
            .padding(.horizontal, 16)
            .frame(height: Self.thickness)
            .glassEffect(.regular, in: .capsule)
            .onHover { onHover($0) }
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .animation(.easeInOut(duration: 0.2), value: isShown)
    }

    #else

    // MARK: iPhone, iPad: one bar at the bottom edge

    /// Which of the three the ruler is for.
    @State private var adjustment = PictureWarp.Adjustment.straighten

    /// From the bar to the edges of the display — the same at the bottom as at the sides, which is what lets its corners follow the display's.
    private static let margin: CGFloat = 18
    private static let height: CGFloat = 52

    var body: some View {
        // The first that fits: the adjustment's name in the menu's label, or only its symbol.
        ViewThatFits(in: .horizontal) {
            bar(namesAdjustment: true)
            bar(namesAdjustment: false)
        }
        .frame(maxWidth: 620)
        .padding(Self.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        // Down to the edge of the display, past the home indicator's strip: the bar floats the way the system's own bars do.
        .ignoresSafeArea(.container, edges: .bottom)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func bar(namesAdjustment: Bool) -> some View {
        HStack(spacing: 4) {
            menu(namesAdjustment: namesAdjustment)
            RulerSlider(value: value(of: adjustment), range: adjustment.range, title: adjustment.title, showsTitle: false)
                // The ideal width is what decides between the two bars: wide enough that no iPhone held upright has room for the one with the name.
                .frame(minWidth: 150, idealWidth: 300, maxWidth: .infinity)
        }
        .font(.subheadline)
        .padding(.leading, 4)
        .padding(.trailing, 18)
        .frame(height: Self.height)
        // Concentric with the display's corners where the bar is near them; never less round than a capsule of its own height.
        .glassEffect(.regular, in: .rect(corners: .concentric(minimum: .fixed(Self.height / 2)), isUniform: true))
    }

    private func menu(namesAdjustment: Bool) -> some View {
        Menu {
            Picker(selection: $adjustment) {
                ForEach(PictureWarp.Adjustment.allCases) { adjustment in
                    Label(adjustment.title, systemImage: adjustment.symbol).tag(adjustment)
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            Section {
                Button {
                    withAnimation(.smooth(duration: 0.45)) { onChange(.identity) }
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                }
                .disabled(warp.isIdentity)
            }
        } label: {
            Group {
                if namesAdjustment {
                    // As wide as the longest of the three names, so that choosing another doesn't move the ruler.
                    ZStack(alignment: .leading) {
                        ForEach(PictureWarp.Adjustment.allCases) { name(of: $0).hidden() }
                        name(of: adjustment)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                } else {
                    Image(systemName: adjustment.symbol)
                        .font(.title3)
                        .frame(width: 44)
                }
            }
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Adjustment", comment: "VoiceOver label of the menu that chooses which perspective adjustment the ruler is for"))
        .accessibilityValue(adjustment.title)
        .accessibilityShowsLargeContentViewer {
            Label(adjustment.title, systemImage: adjustment.symbol)
        }
    }

    /// An adjustment's name as the menu's label has it: with the mark of a menu after it.
    private func name(of adjustment: PictureWarp.Adjustment) -> some View {
        HStack(spacing: 5) {
            Text(adjustment.title)
            Image(systemName: "chevron.up.chevron.down")
                .imageScale(.small)
                .foregroundStyle(.secondary)
        }
    }

    #endif
}

// MARK: - Previews

#if DEBUG
private struct PerspectiveControlsPreview: View {
    @State private var warp = PictureWarp(straighten: 4.5, vertical: -8, horizontal: 0)

    var body: some View {
        ZStack {
            LinearGradient(colors: [.orange, .indigo], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            PerspectiveControls(warp: warp, nearbyEdges: [.bottom, .trailing]) { warp = $0 }
        }
    }
}

#Preview("Perspective controls") {
    PerspectiveControlsPreview()
        #if os(macOS)
        .frame(width: 640, height: 420)
        #endif
}
#endif

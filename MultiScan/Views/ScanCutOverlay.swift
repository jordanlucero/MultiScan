//
//  ScanCutOverlay.swift
//  MultiScan
//
//  The line a scan is separated along, drawn over the scan in `OriginalScanView`: dragged anywhere, the whole line moves sideways; dragged at one of its ends, it tilts. A double-click on the line, or Make Upright, sets it straight again.
//
//  Like everything that lies over the zoomable picture it is placed with `ViewerViewport`, and only what is meant to be dragged takes hits, so that scrolling and pinching go on beside it (ReviewOverlay.swift says why).
//
//  ## Without a pointer
//  The line and each of its ends are three adjustable elements for VoiceOver and Switch Control, which say where they are, in percent of the scan's width. With the keyboard they are reached with Tab, where the system has it move between controls, and moved with the arrow keys, ten times as far with Shift.
//

import SwiftUI

struct ScanCutOverlay: View {
    @Binding var cut: ScanCut
    let viewport: ViewerViewport

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if viewport.hasPicture {
            let line = LineShape(start: place(.top), end: place(.bottom))
            ZStack {
                // White around it, to be seen on any scan, and both thin: the fold is what one is looking at.
                line.stroke(.white.opacity(0.9), lineWidth: contrast == .increased ? 6 : 4)
                    .shadow(color: .black.opacity(0.4), radius: 1.5)
                    .allowsHitTesting(false)
                line.stroke(Color.accentColor, lineWidth: contrast == .increased ? 3 : 2)
                    .allowsHitTesting(false)
                ScanCutHandle(part: .line, cut: $cut, viewport: viewport, line: line)
                ScanCutHandle(part: .end(.top), cut: $cut, viewport: viewport, line: line)
                ScanCutHandle(part: .end(.bottom), cut: $cut, viewport: viewport, line: line)
            }
            // The viewport counts from the left whatever the language.
            .environment(\.layoutDirection, .leftToRight)
        }
    }

    private func place(_ end: ScanCut.End) -> CGPoint {
        let frame = viewport.pictureFrame
        return CGPoint(x: frame.minX + cut[end] * frame.width, y: end == .top ? frame.minY : frame.maxY)
    }

    nonisolated struct LineShape: Shape {
        var start: CGPoint
        var end: CGPoint

        var animatableData: AnimatablePair<CGPoint.AnimatableData, CGPoint.AnimatableData> {
            get { AnimatablePair(start.animatableData, end.animatableData) }
            set {
                start.animatableData = newValue.first
                end.animatableData = newValue.second
            }
        }

        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: start)
                path.addLine(to: end)
            }
        }
    }
}

/// What can be taken hold of: the line, or one of its ends. A view of its own for each, so that each has its own drag.
private struct ScanCutHandle: View {
    enum Part: Hashable {
        case line
        case end(ScanCut.End)
    }

    let part: Part
    @Binding var cut: ScanCut
    let viewport: ViewerViewport
    let line: ScanCutOverlay.LineShape

    /// The line as it was when the drag that is under way began.
    @State private var dragStart: ScanCut?
    /// Whether one is. Goes back by itself when the system takes the drag away, as in `SelectionHandles`.
    @GestureState private var isDragging = false

    #if os(macOS)
    private static let hitSize: CGFloat = 24
    private static let dotSize: CGFloat = 13
    #else
    private static let hitSize: CGFloat = 44
    private static let dotSize: CGFloat = 18
    #endif

    var body: some View {
        control
            .onChange(of: isDragging) { _, isDragging in
                if !isDragging { dragStart = nil }
            }
    }

    @ViewBuilder
    private var control: some View {
        switch part {
        case .line:
            interactive(
                Color.clear
                    .contentShape(line.path(in: .infinite).strokedPath(StrokeStyle(lineWidth: Self.hitSize)))
            )
            .onTapGesture(count: 2) { straighten() }
        case .end:
            interactive(
                Circle()
                    .fill(.white)
                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: Self.dotSize, height: Self.dotSize)
                    .frame(width: Self.hitSize, height: Self.hitSize)
                    .contentShape(Rectangle())
            )
            // Last: from here on the view is as large as the viewer.
            .position(part == .end(.top) ? line.start : line.end)
        }
    }

    private func interactive(_ content: some View) -> some View {
        content
            #if os(macOS)
            .pointerStyle(.columnResize)
            #endif
            .gesture(drag)
            .focusable(interactions: .activate)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                move(by: (press.key == .rightArrow ? 1 : -1) * (press.modifiers.contains(.shift) ? 0.02 : 0.002))
                return .handled
            }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityAdjustableAction { direction in
                move(by: direction == .increment ? 0.01 : -0.01)
            }
            .accessibilityActions {
                if part == .line, cut.isSlanted {
                    Button("Make Upright") { straighten() }
                }
            }
    }

    // MARK: Moving

    private var drag: some Gesture {
        // Measured in the window: the handle itself moves with the line.
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { value in
                let start = dragStart ?? cut
                dragStart = start
                cut = moved(start, by: viewport.normalized(value.translation).width)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func move(by distance: CGFloat) {
        cut = moved(cut, by: distance)
    }

    private func moved(_ start: ScanCut, by distance: CGFloat) -> ScanCut {
        switch part {
        case .line:
            return start.moved(by: distance)
        case .end(let end):
            // The other end stays where it is now.
            var result = cut
            result[end] = start[end] + distance
            // An upright line is worth finding again: within three points of it the end holds on.
            let other = result[end == .top ? .bottom : .top]
            if dragStart != nil, abs(result[end] - other) * viewport.pictureFrame.width < 3 { result[end] = other }
            return result
        }
    }

    private func straighten() {
        withAnimation(.smooth(duration: 0.2)) { cut = cut.straightened }
    }

    // MARK: For VoiceOver

    private var label: Text {
        switch part {
        case .line: Text("Separation line", comment: "VoiceOver: the line on a scan along which it is separated into two pages")
        case .end(.top): Text("Top end of the line", comment: "VoiceOver: the upper end of the line on a scan along which it is separated into two pages")
        case .end(.bottom): Text("Bottom end of the line", comment: "VoiceOver: the lower end of the line on a scan along which it is separated into two pages")
        }
    }

    private var value: Text {
        func percent(_ value: CGFloat) -> String { Double(value).formatted(.percent.precision(.fractionLength(0))) }
        switch part {
        case .line:
            guard cut.isSlanted else { return Text("\(percent(cut.center)) from the left") }
            return Text("Tilted, \(percent(cut.top)) from the left at the top and \(percent(cut.bottom)) at the bottom", comment: "VoiceOver, on the line along which a scan is separated. The placeholders are percentages of the scan’s width")
        case .end(let end):
            return Text("\(percent(cut[end])) from the left")
        }
    }
}

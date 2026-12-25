//
//  RenameSuggestions.swift
//  MultiScan
//
//  The names the on-device model suggests while a project is being renamed on Home: small glass capsules beside the name field, one for each name as it arrives. Choosing one renames the project. (The Finder does the same with a menu under the file name.)
//
//  The same capsules serve a chapter's title being typed in the page list (`ChapterTitleField` in `ThumbnailSidebar.swift`; the overlay is on the sidebar's and the page grid's scroll views). There they go *above* the field (`RenameSuggestions.prefersAbove`) and are drawn in the list's smaller type, on two lines when a name is longer than the column is wide (`RenameSuggestionStyle.pageList`).
//
//  ## Who does what
//  `DocumentCardName` asks the model (`ProjectTitleSuggester.titleSuggestions`) for as long as its text field is open, and publishes what it has — the names, where the field is, what to do with a choice — as a preference (`RenameSuggestionsKey`). The capsules themselves are drawn here, by `renameSuggestionsOverlay()` on the grid's scroll view.
//
//  Why not an overlay on the card: a card is a cell of a lazy grid inside a scroll view. Capsules hanging below it would be covered by the next row and cut off at the scroll view's edge, and the card has no way to know how much room there is around it. Above the grid there is nothing in front of them, and the overlay is as large as what can be seen — which on iOS and iPadOS ends where the keyboard begins.
//
//  ## Without a pointer
//  Tab can't reach the capsules: focus leaving the field ends the rename. Instead the up and down arrow keys put the names into the field one after another, with what was typed before the first of them, and Return keeps the one that is there. VoiceOver and Switch Control find each name among the field's actions. Both are `renameSuggestionKeys(_:text:choose:)`, on the field; that names have arrived is announced once (`RenameSuggestions.announce`).
//
//  ## Where they go
//  Under the field, their leading edges in line with it. When they don't fit there — the card sits at the bottom of the window, or the keyboard has taken that space — they go above the field instead (`RenameSuggestionPlacement.origin`). They are never laid out past the sides.
//

import SwiftUI

// MARK: - What a name field publishes

/// The suggestions for the name field being edited.
nonisolated struct RenameSuggestions {
    /// The text field's bounds.
    let field: Anchor<CGRect>
    /// The names, in the order the model gave them.
    let titles: [String]
    /// Whether the capsules go above the field when there is room there (a chapter's title in the page list), rather than under it (a project's name on Home).
    var prefersAbove = false
    var style = RenameSuggestionStyle.card
    let choose: @MainActor (String) -> Void
}

/// How the capsules are drawn, to suit the field they belong to.
nonisolated enum RenameSuggestionStyle: Sendable {
    /// Beside a project's name on Home: one line each, a step below the headline being edited.
    case card
    /// Beside a chapter's title in the page list: the list's smaller type, and a second line for a name wider than the column.
    case pageList
}

nonisolated struct RenameSuggestionsKey: PreferenceKey {
    static var defaultValue: RenameSuggestions? { nil }

    /// One field is typed in at a time; should two publish, the first stands.
    static func reduce(value: inout RenameSuggestions?, nextValue: () -> RenameSuggestions?) {
        value = value ?? nextValue()
    }
}

extension RenameSuggestions {
    /// Says how many names there are, once, when the last has arrived: the capsules are drawn away from the field, and nothing else tells someone who doesn't see them. Not for a rename that ended meanwhile, which cancels the task that calls this.
    @MainActor static func announce(_ titles: [String]) {
        guard !titles.isEmpty, !Task.isCancelled else { return }
        AccessibilityNotification.Announcement(String(localized: "\(titles.count) suggestions")).post()
    }
}

// MARK: - From the keyboard

/// Going through the names with the arrow keys. What was typed is the first entry, so that it can be come back to.
nonisolated struct RenameSuggestionSteps {
    /// What the field said before the first name was put into it.
    private var typed = ""
    /// The entry in the field: 0 is what was typed, 1 the first name.
    private var position = 0

    /// What the field says after a step down (`1`) or up (`-1`) from `text`; `nil` at either end, where there is nothing to step to.
    mutating func step(_ offset: Int, from text: String, through titles: [String]) -> String? {
        // Typing since the last step — into one of the names, too — starts over from what is there now.
        if position == 0 || position > titles.count || titles[position - 1] != text {
            typed = text
            position = 0
        }
        let next = position + offset
        guard (0...titles.count).contains(next) else { return nil }
        position = next
        return next == 0 ? typed : titles[next - 1]
    }
}

extension View {
    /// On the name field: the arrow keys step through the suggested names, and assistive technologies get each as an action. See the file comment.
    func renameSuggestionKeys(_ titles: [String], text: Binding<String>, choose: @escaping (String) -> Void) -> some View {
        modifier(RenameSuggestionKeys(titles: titles, text: text, choose: choose))
    }
}

private struct RenameSuggestionKeys: ViewModifier {
    let titles: [String]
    @Binding var text: String
    let choose: (String) -> Void

    @State private var steps = RenameSuggestionSteps()

    func body(content: Content) -> some View {
        content
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                // With a modifier the arrows go to the start or end of the text, or select.
                guard !titles.isEmpty, press.modifiers.isDisjoint(with: [.shift, .control, .option, .command]), !isComposing,
                      let title = steps.step(press.key == .downArrow ? 1 : -1, from: text, through: titles) else { return .ignored }
                text = title
                return .handled
            }
            .accessibilityActions {
                ForEach(titles, id: \.self) { title in
                    Button { choose(title) } label: { Text(verbatim: title) }
                }
            }
    }

    /// An input method is waiting for a choice (Japanese, Chinese): the arrows are for its candidates.
    private var isComposing: Bool {
        #if os(macOS)
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
        #else
        false
        #endif
    }
}

// MARK: - The overlay

extension View {
    /// Shows the rename suggestions of whichever name field inside this view is being edited. Meant for the scroll view the project cards are in.
    func renameSuggestionsOverlay() -> some View {
        overlayPreferenceValue(RenameSuggestionsKey.self) { suggestions in
            RenameSuggestionsOverlay(suggestions: suggestions)
        }
    }
}

private struct RenameSuggestionsOverlay: View {
    let suggestions: RenameSuggestions?

    var body: some View {
        // The reader's own space is what the field's bounds are resolved in and what the capsules have to fit.
        GeometryReader { proxy in
            // Only there while there is something to show, so the capsules come into being beside the field (kept around, they would slide in from wherever they were last) and are gone the moment the rename ends.
            if let suggestions, !suggestions.titles.isEmpty {
                RenameSuggestionPlacement(field: proxy[suggestions.field], prefersAbove: suggestions.prefersAbove) {
                    RenameSuggestionChips(titles: suggestions.titles, style: suggestions.style, choose: suggestions.choose)
                    RenameSuggestionChips.fullColumnSizer(suggestions.style)
                }
            }
        }
    }
}

// MARK: - The capsules

/// The names as a column of glass capsules, each a button. A name that is new — the first included — animates in.
struct RenameSuggestionChips: View {
    let titles: [String]
    var style = RenameSuggestionStyle.card
    let choose: (String) -> Void

    /// What is on screen: `titles`, taken over inside an animation.
    @State private var shown: [String] = []

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How a capsule arrives. With Reduce Motion it only fades in.
    private var transition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.8, anchor: style == .pageList ? .bottomLeading : .topLeading).combined(with: .opacity)
    }

    var body: some View {
        // The container's spacing is smaller than the stack's, so the capsules stay separate shapes at rest.
        GlassEffectContainer(spacing: 4) {
            VStack(alignment: .leading, spacing: Self.spacing) {
                ForEach(shown, id: \.self) { title in
                    Button {
                        choose(title)
                    } label: {
                        Self.label(title, style: style)
                            .contentShape(Self.shape(for: style))
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Self.shape(for: style))
                    .glassEffectTransition(.materialize)
                    .transition(transition)
                }
            }
        }
        .onChange(of: titles, initial: true) {
            withAnimation(.snappy) { shown = titles }
        }
    }

    private static let spacing: CGFloat = 6

    /// A capsule's contents; the glass takes its shape from this.
    private static func label(_ title: String, style: RenameSuggestionStyle) -> some View {
        Text(verbatim: title)
            .font(font(for: style))
            .lineLimit(style == .pageList ? 2 : 1)
            .multilineTextAlignment(.leading)
            .truncationMode(.tail)
            .padding(.horizontal, style == .pageList ? 11 : 14)
            .padding(.vertical, style == .pageList ? 6 : 8)
    }

    /// A capsule while the name is on one line. In the page list a name may take two, and the same corner then makes a rounded rectangle rather than a lozenge.
    private static func shape(for style: RenameSuggestionStyle) -> AnyShape {
        switch style {
        case .card: AnyShape(.capsule)
        case .pageList: AnyShape(.rect(cornerRadius: 15))
        }
    }

    /// As tall as a full column of names, and never seen: what `RenameSuggestionPlacement` measures to know how much room the column may come to need while it still holds one name.
    static func fullColumnSizer(_ style: RenameSuggestionStyle = .card) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(0..<ProjectTitleSuggester.maximumSuggestions, id: \.self) { _ in
                label("M", style: style)
            }
        }
        .hidden()
    }

    /// A step below the name being edited (a headline on a project's card, a subheadline in the page list).
    private static func font(for style: RenameSuggestionStyle) -> Font {
        switch style {
        case .card:
            #if os(macOS)
            .body
            #else
            .callout
            #endif
        case .pageList:
            #if os(macOS)
            .callout
            #else
            .subheadline
            #endif
        }
    }
}

// MARK: - Placement

/// Fills the space it is given and places its first subview beside `field`: under it, or above it when there is no room underneath — or the other way around with `prefersAbove`. A second subview, if there is one, is only measured — its height is the room to allow for (`RenameSuggestionChips.fullColumnSizer`).
struct RenameSuggestionPlacement: Layout {
    /// The name field, in this layout's coordinate space.
    let field: CGRect
    /// Above the field when a full column fits there, under it otherwise.
    var prefersAbove = false

    /// Between the field and the capsules.
    nonisolated static let gap: CGFloat = 6
    /// Kept clear at the container's edges.
    nonisolated static let margin: CGFloat = 8
    /// How far the capsules start before the field's leading edge, so their text sits near where the name's does.
    nonisolated static let leadingOutset: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let chips = subviews.first else { return }
        // No wider than the container: a long name is cut short rather than laid out past the edge.
        let size = chips.sizeThatFits(ProposedViewSize(width: max(0, bounds.width - 2 * Self.margin), height: nil))
        // The side is chosen for a full set of names: decided on the first one alone, the column could start under the field and have to jump above it when the third arrives.
        let sizer = subviews.dropFirst().first
        let full = sizer?.sizeThatFits(.unspecified)
        let origin = Self.origin(for: size, reserving: full?.height, beside: field, in: bounds.size, prefersAbove: prefersAbove)
        if let sizer, let full {
            sizer.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(full))
        }
        chips.place(
            at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
            anchor: .topLeading,
            proposal: ProposedViewSize(size)
        )
    }

    /// Where something of `size` goes: under the field when `height` — the room it may come to need — fits between the field and the container's bottom edge, otherwise above the field when it fits there, otherwise under it after all (a container too small for either). Above, it sits on the field: it grows upward. Sideways it starts just before the field and is moved in from the trailing edge when it would cross it.
    ///
    /// With `prefersAbove` the first choice is the other one: above the field when `height` fits there, under it when it doesn't.
    nonisolated static func origin(for size: CGSize, reserving height: CGFloat? = nil, beside field: CGRect, in container: CGSize, prefersAbove: Bool = false) -> CGPoint {
        let needed = max(size.height, height ?? 0)
        let below = field.maxY + gap
        let fitsBelow = below + needed <= container.height - margin
        let fitsAbove = field.minY - gap - needed >= margin
        let goesBelow = prefersAbove ? !fitsAbove : (fitsBelow || !fitsAbove)
        let y = goesBelow ? below : field.minY - gap - size.height

        let furthest = max(margin, container.width - margin - size.width)
        let x = min(max(field.minX - leadingOutset, margin), furthest)
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Previews

/// A stand-in for a card being renamed: a name with suggestions that arrive one at a time. Tap the name to start over.
private struct RenameSuggestionsPreview: View {
    var atBottom = false

    @State private var titles: [String] = []
    @State private var run = 0
    private let all = ["Can’t We All Live in the Same House?", "The Pioneer", "Newspaper Archive"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if atBottom { Spacer() }
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.25))
                .frame(width: 200, height: atBottom ? 120 : 200)
            Text(verbatim: "Import May 10, 2026 at 9:41 AM")
                .font(.headline)
                .frame(width: 200, alignment: .leading)
                .anchorPreference(key: RenameSuggestionsKey.self, value: .bounds) { field in
                    titles.isEmpty ? nil : RenameSuggestions(field: field, titles: titles) { _ in run += 1 }
                }
                .onTapGesture { run += 1 }
            Text(verbatim: "0 of 12 pages reviewed (0%)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !atBottom { Spacer() }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .renameSuggestionsOverlay()
        .task(id: run) {
            titles = []
            for title in all {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                titles.append(title)
            }
        }
    }
}

#Preview("Under the field") {
    RenameSuggestionsPreview()
        .frame(width: 420, height: 460)
}

#Preview("No room underneath") {
    RenameSuggestionsPreview(atBottom: true)
        .frame(width: 420, height: 460)
}

#Preview("Capsules") {
    RenameSuggestionChips(titles: ["Can’t We All Live in the Same House?", "The Pioneer", "Newspaper Archive"]) { _ in }
        .padding(40)
        .background(Color.gray.opacity(0.2))
}

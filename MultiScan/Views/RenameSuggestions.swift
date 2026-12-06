//
//  RenameSuggestions.swift
//  MultiScan
//
//  The names the on-device model suggests while a project is being renamed on Home: small glass capsules beside the name field, one for each name as it arrives. Choosing one renames the project. (The Finder does the same with a menu under the file name.)
//
//  ## Who does what
//  `DocumentCardName` asks the model (`ProjectTitleSuggester.titleSuggestions`) for as long as its text field is open, and publishes what it has — the names, where the field is, what to do with a choice — as a preference (`RenameSuggestionsKey`). The capsules themselves are drawn here, by `renameSuggestionsOverlay()` on the grid's scroll view.
//
//  Why not an overlay on the card: a card is a cell of a lazy grid inside a scroll view. Capsules hanging below it would be covered by the next row and cut off at the scroll view's edge, and the card has no way to know how much room there is around it. Above the grid there is nothing in front of them, and the overlay is as large as what can be seen — which on iOS and iPadOS ends where the keyboard begins.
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
    let choose: @MainActor (String) -> Void
}

nonisolated struct RenameSuggestionsKey: PreferenceKey {
    static var defaultValue: RenameSuggestions? { nil }

    /// One field is typed in at a time; should two publish, the first stands.
    static func reduce(value: inout RenameSuggestions?, nextValue: () -> RenameSuggestions?) {
        value = value ?? nextValue()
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
                RenameSuggestionPlacement(field: proxy[suggestions.field]) {
                    RenameSuggestionChips(titles: suggestions.titles, choose: suggestions.choose)
                    RenameSuggestionChips.fullColumnSizer
                }
            }
        }
    }
}

// MARK: - The capsules

/// The names as a column of glass capsules, each a button. A name that is new — the first included — animates in.
struct RenameSuggestionChips: View {
    let titles: [String]
    let choose: (String) -> Void

    /// What is on screen: `titles`, taken over inside an animation.
    @State private var shown: [String] = []

    var body: some View {
        // The container's spacing is smaller than the stack's, so the capsules stay separate shapes at rest.
        GlassEffectContainer(spacing: 4) {
            VStack(alignment: .leading, spacing: Self.spacing) {
                ForEach(shown, id: \.self) { title in
                    Button {
                        choose(title)
                    } label: {
                        Self.label(title)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectTransition(.materialize)
                    .transition(.scale(scale: 0.8, anchor: .topLeading).combined(with: .opacity))
                }
            }
        }
        .onChange(of: titles, initial: true) {
            withAnimation(.snappy) { shown = titles }
        }
    }

    private static let spacing: CGFloat = 6

    /// A capsule's contents; the glass takes its shape from this.
    private static func label(_ title: String) -> some View {
        Text(verbatim: title)
            .font(font)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
    }

    /// As tall as a full column of names, and never seen: what `RenameSuggestionPlacement` measures to know how much room the column may come to need while it still holds one name.
    static var fullColumnSizer: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(0..<ProjectTitleSuggester.maximumSuggestions, id: \.self) { _ in
                label("M")
            }
        }
        .hidden()
    }

    /// A step below the name being edited (which is a headline).
    private static var font: Font {
        #if os(macOS)
        .body
        #else
        .callout
        #endif
    }
}

// MARK: - Placement

/// Fills the space it is given and places its first subview beside `field`: under it, or above it when there is no room underneath. A second subview, if there is one, is only measured — its height is the room to allow for (`RenameSuggestionChips.fullColumnSizer`).
struct RenameSuggestionPlacement: Layout {
    /// The name field, in this layout's coordinate space.
    let field: CGRect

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
        let origin = Self.origin(for: size, reserving: full?.height, beside: field, in: bounds.size)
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
    nonisolated static func origin(for size: CGSize, reserving height: CGFloat? = nil, beside field: CGRect, in container: CGSize) -> CGPoint {
        let needed = max(size.height, height ?? 0)
        let below = field.maxY + gap
        let fitsBelow = below + needed <= container.height - margin
        let fitsAbove = field.minY - gap - needed >= margin
        let y = fitsBelow || !fitsAbove ? below : field.minY - gap - size.height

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

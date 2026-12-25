//
//  SearchResultsView.swift
//  MultiScan
//
//  App-wide search results (projects by name, pages by recognized text) shown in place of the Home grid while the search field has a query. Queries run on `ProjectStore` (off the main thread, SQLite `#Predicate` over the stored `Page.plainText` column) and are debounced per keystroke. Once the typing has rested, VoiceOver says what was found (`SearchResults.announcement`): the grid gives way to the results while focus stays in the search field.
//

import SwiftUI

struct SearchResultsView: View {
    let term: String

    @Environment(AppRouter.self) private var router
    @Environment(\.routerWindow) private var window
    @State private var results: SearchResults = .empty
    @State private var isSearching = false

    var body: some View {
        Group {
            if results.isEmpty && results.term == term && !isSearching {
                ContentUnavailableView.search(text: term)
            } else {
                SearchResultsList(
                    results: results,
                    term: term,
                    isSearching: isSearching,
                    onOpenProject: { router.open(project: $0, in: window) },
                    onOpenPage: { router.open(project: $0, page: $1, pageID: $2, in: window) }
                )
            }
        }
        .task(id: term) {
            isSearching = true
            // Let typing settle before hitting the database.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let hits = await ProjectStore.shared.search(term: term)
            guard !Task.isCancelled else { return }
            results = hits
            isSearching = false
            // Longer than the pause before the query, or VoiceOver would talk between two words. The next keystroke cancels this.
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            AccessibilityNotification.Announcement(hits.announcement).post()
        }
    }

}

extension SearchResults {
    /// What the search found, in a few words: "2 projects and 14 pages".
    var announcement: String {
        var parts: [String] = []
        if !projects.isEmpty { parts.append(String(localized: "\(projects.count) projects")) }
        if hasMorePages {
            // Only so many are listed.
            parts.append(String(localized: "more than \(pages.count) pages", comment: "VoiceOver, after a search on Home: more pages match than are listed; the number is always large. Can follow a count of projects, as in “2 projects and more than 200 pages”"))
        } else if !pages.isEmpty {
            parts.append(String(localized: "\(pages.count) pages"))
        }
        guard !parts.isEmpty else { return String(localized: "No results", comment: "VoiceOver, after a search on Home that found nothing") }
        return parts.formatted(.list(type: .and))
    }
}

// MARK: - Results List

struct SearchResultsList: View {
    let results: SearchResults
    let term: String
    let isSearching: Bool
    let onOpenProject: (UUID) -> Void
    /// Project, the page's number, and the page itself: the number is only where it was when the search ran.
    let onOpenPage: (UUID, Int, UUID) -> Void

    var body: some View {
        List {
            if !results.projects.isEmpty {
                Section("Projects") {
                    ForEach(results.projects) { hit in
                        Button {
                            onOpenProject(hit.id)
                        } label: {
                            ProjectSearchRow(hit: hit, term: term)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !results.pages.isEmpty {
                Section("Pages") {
                    ForEach(results.pages) { hit in
                        Button {
                            onOpenPage(hit.projectID, hit.pageNumber, hit.id)
                        } label: {
                            PageSearchRow(hit: hit, term: term)
                        }
                        .buttonStyle(.plain)
                    }
                    if results.hasMorePages {
                        Text("More pages match than are shown here. Open a project to search all of its pages, or search for something more specific.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .overlay {
            if isSearching && results.isEmpty {
                ProgressView()
            }
        }
    }
}

// MARK: - Rows

/// Separate View types so the term-highlighting scan runs per row only when that row's hit or the term changes — not whenever `isSearching` flips.
struct ProjectSearchRow: View {
    let hit: ProjectSearchHit
    let term: String

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            Text(hit.emoji ?? "📄")
                .font(.title2)
                .frame(minWidth: 32)
                // It stands for a project without an emoji, and says nothing.
                .accessibilityHidden(hit.emoji == nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(highlighted(hit.name, matching: term))
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                Text(hit.pageCount == 1 ? "1 page" : "\(hit.pageCount) pages")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the project")
    }
}

struct PageSearchRow: View {
    let hit: PageSearchHit
    let term: String

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var projectTitle: String {
        let emoji = hit.projectEmoji ?? ""
        return emoji.isEmpty ? hit.projectName : "\(emoji) \(hit.projectName)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // The project under the page where the largest text sizes leave its name a few letters.
            let isStacked = dynamicTypeSize.isAccessibilitySize
            let layout = isStacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                Text(hit.label)
                    .font(.headline)
                if !isStacked {
                    Text(verbatim: "·")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(projectTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(isStacked ? nil : 1)
                    // The row had the height for all of the name, and still showed one line of it.
                    .fixedSize(horizontal: false, vertical: isStacked)
            }
            Text(highlighted(hit.snippet, matching: term))
                .font(.callout)
                .lineLimit(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the project at this page")
    }
}

/// Bolds every case/diacritic-insensitive occurrence of the search term.
private func highlighted(_ text: String, matching term: String) -> AttributedString {
    var attributed = AttributedString(text)
    guard !term.isEmpty else { return attributed }
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    var searchStart = text.startIndex
    while searchStart < text.endIndex,
          let range = text.range(of: term, options: options, range: searchStart..<text.endIndex) {
        if let lower = AttributedString.Index(range.lowerBound, within: attributed),
           let upper = AttributedString.Index(range.upperBound, within: attributed) {
            attributed[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }
        searchStart = range.upperBound
    }
    return attributed
}

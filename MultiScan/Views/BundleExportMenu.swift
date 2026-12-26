//
//  BundleExportMenu.swift
//  MultiScan
//
//  The ellipsis beside Share… in the export panel, with its one item: Export project as bundle (48.31 MB). It saves what the panel exports, a project, some of its pages, or several projects, as files another copy of MultiScan imports (ProjectBundle.swift, ProjectBundleExport.swift).
//
//  Project Options ▸ Project Details has the same for its one project as a plain button (`BundleExportButton`).
//
//  The system's exporter does the asking and the saving. For one project that is `fileExporter` with a `WritableDocument`, which writes off the main actor. On iPhone and iPad the file is written first and the dialog comes up afterwards, so for a large project there is a moment in which a spinner stands in the ellipsis' place. There is no progress bar, by decision: the exporter has nowhere to show one.
//
//  ## The size
//  It is the exact size of the file, so the whole project is read for it (`ProjectBundleSource.measure`). That waits until the panel's text is ready, stops when the panel closes, and happens once for each choice of pages. Until it is known the item has no size.
//

import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct BundleExportMenu: View {
    let projects: [Document]
    /// Only these pages of the one project; `nil` is all.
    var pageIDs: Set<PersistentIdentifier>?
    /// The panel is still putting its text together. Measuring waits for that.
    var isPanelLoading = false

    /// What a size is for.
    private struct Content: Equatable {
        var projects: [PersistentIdentifier]
        var pageIDs: Set<PersistentIdentifier>?
    }

    private struct Measuring: Equatable {
        var content: Content
        var waits: Bool
    }

    @State private var measured: (content: Content, bytes: Int)?
    @State private var document: ProjectBundleDocument?
    @State private var items: [ProjectBundleItem] = []
    @State private var exportsOne = false
    @State private var exportsSeveral = false
    @State private var problem: String?

    private var content: Content {
        Content(projects: projects.map(\.persistentModelID), pageIDs: pageIDs)
    }

    private var title: Text {
        let size = measured.flatMap { $0.content == content ? BundleSize.text(for: $0.bytes) : nil }
        if projects.count > 1 {
            return if let size {
                Text("Export \(projects.count) projects as bundles (\(size))", comment: "Export panel, ellipsis menu: saves each project as a file that can be imported in another copy of MultiScan. Placeholders are the number of projects and the size of all files, e.g. 48.31 MB")
            } else {
                Text("Export \(projects.count) projects as bundles", comment: "Export panel, ellipsis menu, while the size isn't known yet")
            }
        }
        if let pageIDs {
            return if let size {
                Text(pageIDs.count == 1 ? "Export selected page as bundle (\(size))" : "Export selected pages as bundle (\(size))", comment: "Export panel, ellipsis menu: saves the selected pages as a project file; the placeholder is its size, e.g. 48.31 MB")
            } else {
                Text(pageIDs.count == 1 ? "Export selected page as bundle" : "Export selected pages as bundle", comment: "Export panel, ellipsis menu, while the size isn't known yet")
            }
        }
        return if let size {
            Text("Export project as bundle (\(size))", comment: "Export panel, ellipsis menu: saves the project as a file that can be imported in another copy of MultiScan; the placeholder is its size, e.g. 48.31 MB")
        } else {
            Text("Export project as bundle", comment: "Export panel, ellipsis menu, while the size isn't known yet")
        }
    }

    var body: some View {
        let isExporting = exportsOne || exportsSeveral
        ZStack {
            Menu {
                Button(action: export) { title }
            } label: {
                #if os(macOS)
                // As text: the symbol alone is three dots high, and the button would be, too.
                Text(Image(systemName: "ellipsis"))
                    .accessibilityLabel("More Export Options")
                #else
                Label("More Export Options", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                #endif
            }
            .menuIndicator(.hidden)
            #if os(macOS)
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .fixedSize()
            .help("More Export Options")
            #endif
            .disabled(isExporting)
            .opacity(isExporting ? 0 : 1)
            .fileExporter(isPresented: $exportsOne, document: document, contentType: .multiScanBundle, defaultFilename: document?.source.fileName) { result in
                finished(result.map { _ in })
            } onCancellation: {
                cleanUp()
            }

            if isExporting {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Preparing export…")
            }
        }
        // On another view than the exporter for one: of two on the same view only one comes up.
        .fileExporter(isPresented: $exportsSeveral, items: items, contentTypes: [.multiScanBundle]) { result in
            finished(result.map { _ in })
        } onCancellation: {
            cleanUp()
        }
        .alert("Couldn’t Export as a Bundle", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(problem ?? "")
        }
        .task(id: Measuring(content: content, waits: isPanelLoading || isExporting)) { await measure() }
    }

    private func sources() throws -> [ProjectBundleSource] {
        try projects.map { try ProjectBundleSource($0, only: projects.count == 1 ? pageIDs : nil) }
    }

    /// Without a word when it can't be done: choosing the item says why.
    private func measure() async {
        let content = content
        guard !isPanelLoading, !exportsOne, !exportsSeveral, measured?.content != content, let sources = try? sources() else { return }
        var bytes = 0
        for source in sources {
            guard let size = try? await source.measure() else { return }
            bytes += size
        }
        guard !Task.isCancelled else { return }
        measured = (content, bytes)
    }

    private func export() {
        do {
            let sources = try sources()
            if sources.count == 1 {
                document = ProjectBundleDocument(sources[0])
                exportsOne = true
            } else {
                let drafts = BundleDrafts()
                items = zip(sources, TextExporter.uniqueNames(sources.map(\.fileName))).map { ProjectBundleItem(source: $0, fileName: $1, drafts: drafts) }
                exportsSeveral = true
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    /// The dialog is done, one way or another.
    private func cleanUp() {
        document?.drafts.remove()
        document = nil
        items.first?.drafts.remove()
        items = []
    }

    private func finished(_ result: Result<Void, any Error>) {
        cleanUp()
        switch result {
        case .success:
            AccessibilityNotification.Announcement(String(localized: "Project exported", comment: "VoiceOver announcement when a project has been saved as a bundle file")).post()
        case .failure(let error):
            guard !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled else { return }
            problem = error.localizedDescription
        }
    }
}

/// Saves one project as a bundle: a button for a form, without the size.
struct BundleExportButton: View {
    let document: Document

    @State private var file: ProjectBundleDocument?
    @State private var isExporting = false
    @State private var problem: String?

    var body: some View {
        HStack {
            Button("Export Project Bundle…", action: export)
                .disabled(isExporting)
            if isExporting {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Preparing export…")
            }
        }
        .fileExporter(isPresented: $isExporting, document: file, contentType: .multiScanBundle, defaultFilename: file?.source.fileName) { result in
            cleanUp()
            switch result {
            case .success:
                AccessibilityNotification.Announcement(String(localized: "Project exported", comment: "VoiceOver announcement when a project has been saved as a bundle file")).post()
            case .failure(let error):
                guard !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled else { return }
                problem = error.localizedDescription
            }
        } onCancellation: {
            cleanUp()
        }
        .alert("Couldn’t Export as a Bundle", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(problem ?? "")
        }
    }

    private func export() {
        do {
            file = ProjectBundleDocument(try ProjectBundleSource(document))
            isExporting = true
        } catch {
            problem = error.localizedDescription
        }
    }

    private func cleanUp() {
        file?.drafts.remove()
        file = nil
    }
}

/// The size of a bundle as its menu item says it: whole kilobytes, megabytes with two decimals, gigabytes and terabytes with one. Counted as the Finder counts, a thousand to the next. (The system's own format decides on the decimals by itself.)
nonisolated enum BundleSize {
    static func text(for bytes: Int, locale: Locale = .autoupdatingCurrent) -> String {
        /// The amount as it is written, or `nil` when that would be a thousand of the unit or more: 999.999 MB are 1.0 GB.
        func amount(of unit: Double, decimals: Int) -> String? {
            let scale = pow(10, Double(decimals))
            let amount = (Double(bytes) / unit * scale).rounded() / scale
            guard amount < 1_000 else { return nil }
            return max(amount, 1 / scale).formatted(.number.precision(.fractionLength(decimals)).locale(locale))
        }
        if let amount = amount(of: 1e3, decimals: 0) { return String(localized: "\(amount) KB", comment: "A file size in kilobytes") }
        if let amount = amount(of: 1e6, decimals: 2) { return String(localized: "\(amount) MB", comment: "A file size in megabytes") }
        if let amount = amount(of: 1e9, decimals: 1) { return String(localized: "\(amount) GB", comment: "A file size in gigabytes") }
        let amount = (Double(bytes) / 1e12).formatted(.number.precision(.fractionLength(1)).locale(locale))
        return String(localized: "\(amount) TB", comment: "A file size in terabytes")
    }
}

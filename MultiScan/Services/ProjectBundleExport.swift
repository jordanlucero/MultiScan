//
//  ProjectBundleExport.swift
//  MultiScan
//
//  Putting a project, or some of its pages, into a bundle file (ProjectBundle.swift). The menu it is started from is BundleExportMenu.swift.
//
//  ## Two steps
//  1. `ProjectBundleSource(_:only:)`, on the main actor: saves what isn't saved yet, and notes down which pages go in, in what order. Quick, and without looking at a picture.
//  2. `write(to:)` or `measure()`, off it: every page is read from the store through a context of its own, which goes again with its pictures (PageImageLoading.swift says what happens otherwise). One page's row, pictures and text are read in one fetch, so they belong together even when another device changes the page a moment later.
//
//  `measure()` does the same as `write(to:)` and throws the bytes away. That is how the size in the menu can be exact. **SwiftData can't say how long a picture is without reading it**, so this reads the whole project once. 200 scans of 8 MB took 0.2 s, and held 1.6 GB when it was done on page objects that stay.
//
//  ## What goes in
//  The bytes as the library has them: pictures are not encoded again, and a page's text keeps its format. A scan that two pages share goes in once, also when it was cut at a slant and each of the two has a picture of its own besides. Left out is what can be made again or is about this library: the text cache, the storage figure, and `Page.boundingBoxesData`, which nothing reads any more.
//
//  **Where a photo was taken stays behind** (`PictureLocation`), by decision: a bundle is for other people. Everything else its file says goes along, the camera and the date and time for example. The picture in the library keeps its location, and one that has none goes in to the byte as it is. `measure()` does this as well, or the size would be off by a few hundred bytes for every photo.
//
//  ## Some of the pages
//  They become a project of their own, so what they had from the pages around them is written down with them, the way it is when those pages are deleted:
//  - the chapter they are in, when its first page isn't among them: the first page of it that is opens it (ChapterSections.swift);
//  - the printed number, where it was worked out from the neighbors (`PageNumberKeeper`) or counted from a range that begins on another page (`ResolvedPrintedNumbering.plan(forPages:)`).
//

import Foundation
import SwiftData
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// A project ready to be written into a bundle: which pages, and what of them is different from what the store says.
nonisolated struct ProjectBundleSource: Sendable {
    /// What stands in the way of exporting a project right now.
    enum Obstacle: LocalizedError, Equatable {
        case importing
        case incomplete
        case noPages
        case notSaved(String)

        var errorDescription: String? {
            switch self {
            case .importing: String(localized: "A project can’t be exported as a bundle while its pages are being processed. Please try again when finished.")
            case .incomplete: String(localized: "Some pages of this project are still in iCloud. Please try again when all of its pages have been downloaded.")
            case .noPages: String(localized: "There are no pages to export.")
            case .notSaved(let reason): String(localized: "Your latest changes couldn’t be saved, so they would be missing from the bundle. \(reason)", comment: "The placeholder is the system's reason, a full sentence")
            }
        }
    }

    struct PageEntry: Sendable {
        let id: PersistentIdentifier
        /// Which half of a scan it was then (`Page.splitPosition`). A page that was separated since is half of what it was, and the other half isn't among the pages.
        let splitPosition: Int
        /// Set when only some pages go in, and then in place of what is stored.
        var overrides: Overrides?
    }

    struct Overrides: Sendable, Equatable {
        var chapterMark: ChapterMark?
        var printedNumber: String?
        var printedNumberOrigin: PrintedNumberOrigin
    }

    let project: ProjectBundle.ProjectRecord
    let pages: [PageEntry]
    let container: ModelContainer

    /// What the file is called.
    var fileName: String { RichText.fileBaseName(for: project.name) }

    // MARK: Gathering

    /// - Parameter pageIDs: only these pages; `nil` is all of them.
    @MainActor
    init(_ document: Document, only pageIDs: Set<PersistentIdentifier>? = nil) throws {
        guard document.existsInStore, let context = document.modelContext else { throw Obstacle.noPages }
        guard !ProjectImportPipeline.shared.hasImportWork(document) else { throw Obstacle.importing }
        guard !document.isAwaitingCloudData else { throw Obstacle.incomplete }

        let all = document.pagesInStore().inPageOrder()
        // The numbering plan names a page by this.
        for page in all where page.uuid == nil { page.uuid = UUID() }
        // The pages are read from the store.
        if context.hasChanges, !context.saveOrReport() { throw Obstacle.notSaved(StoreSaveStatus.shared.failure ?? "") }

        let chosen = all.filter { pageIDs?.contains($0.persistentModelID) ?? true }
        guard !chosen.isEmpty else { throw Obstacle.noPages }
        let isWhole = chosen.count == all.count

        container = context.container
        pages = isWhole
            ? chosen.map { PageEntry(id: $0.persistentModelID, splitPosition: $0.splitPosition) }
            : zip(chosen, Self.overrides(for: chosen, of: all, in: document)).map { PageEntry(id: $0.persistentModelID, splitPosition: $0.splitPosition, overrides: $1) }
        var numbering = document.printedNumbering
        if !isWhole {
            numbering = numbering?.resolved(against: all).plan(forPages: chosen.compactMap { page in page.uuid.map { (page.pageNumber, $0) } })
        }
        project = ProjectBundle.ProjectRecord(
            name: isWhole ? document.name : TextExporter.name(of: document, pages: chosen.map(\.pageNumber)),
            emoji: document.emoji,
            createdAt: document.createdAt,
            lastModified: document.lastModifiedDate,
            numbering: numbering?.encoded(),
            usesDetectedPageNumbers: document.usesDetectedPageNumbers
        )
    }

    /// What `chosen` have from the pages that stay behind (see the file comment).
    @MainActor
    private static func overrides(for chosen: [Page], of all: [Page], in document: Document) -> [Overrides] {
        var chapters: [PersistentIdentifier: (mark: ChapterMark, opening: PersistentIdentifier)] = [:]
        var current: (ChapterMark, PersistentIdentifier)?
        for page in all {
            if let mark = page.chapterMark { current = (mark, page.persistentModelID) }
            chapters[page.persistentModelID] = current
        }

        let labels = document.pageLabels(of: all)
        var opened = Set<PersistentIdentifier>()
        return chosen.map { page in
            var overrides = Overrides(printedNumber: page.printedNumber, printedNumberOrigin: page.printedNumberOrigin)
            if let chapter = chapters[page.persistentModelID], opened.insert(chapter.opening).inserted { overrides.chapterMark = chapter.mark }
            if document.usesDetectedPageNumbers, page.isNumberWorkedOut {
                let label = labels[page.pageNumber].printedLabel
                overrides.printedNumber = label
                overrides.printedNumberOrigin = label == nil ? .isNot : .settled
            }
            return overrides
        }
    }

    // MARK: Writing

    /// Writes the bundle to `url`, where it appears when it is finished. A file that is there stays as it is until then, and for good when the bundle can't be written: it may be the last good copy of the same project.
    /// - Parameter pageDone: called after each page.
    func write(to url: URL, pageDone: () -> Void = {}) throws {
        let files = FileManager.default
        // On the same drive, and a place the sandbox allows beside a file the user has chosen. Where there is none, the bundle is written in place.
        let folder = try? files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { if let folder { try? files.removeItem(at: folder) } }
        let draft = folder?.appending(path: url.lastPathComponent) ?? url
        do {
            var writer = try ProjectBundle.Writer(writingTo: draft)
            try compose(with: &writer, pageDone: pageDone)
            guard folder != nil else { return }
            if files.fileExists(atPath: url.path(percentEncoded: false)) {
                _ = try files.replaceItemAt(url, withItemAt: draft)
            } else {
                try files.moveItem(at: draft, to: url)
            }
        } catch {
            // The beginning of a bundle is of no use to anybody.
            if folder == nil { try? files.removeItem(at: url) }
            if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { throw ProjectBundle.BundleError.notEnoughSpace }
            if let error = error as? POSIXError, error.code == .ENOSPC { throw ProjectBundle.BundleError.notEnoughSpace }
            throw error
        }
    }

    /// How many bytes the bundle has. Reads the whole project, see the file comment.
    @concurrent
    func measure() async throws -> Int {
        var writer = ProjectBundle.Writer()
        try compose(with: &writer)
        return writer.byteCount
    }

    private func compose(with writer: inout ProjectBundle.Writer, pageDone: () -> Void = {}) throws {
        var records: [ProjectBundle.PageRecord] = []
        records.reserveCapacity(pages.count)
        var scans: [ProjectBundle.ScanRecord] = []
        var scanPlaces: [PersistentIdentifier: Int] = [:]
        var pageIDs = Set<UUID>()

        for entry in pages {
            try Task.checkCancellation()
            // The bytes of a picture are Objective-C's until they are written: without the pool they would all be there until the end.
            try autoreleasepool {
                let id = entry.id
                let context = ModelContext(container)
                var descriptor = FetchDescriptor<Page>(predicate: #Predicate { $0.persistentModelID == id })
                descriptor.fetchLimit = 1
                // A bundle that quietly lacks a page would pass for the whole project.
                guard let page = try context.fetch(descriptor).first, page.splitPosition == entry.splitPosition else { throw ProjectBundle.BundleError.projectChanged }

                var scanPlace: Int?
                if let scan = page.sharedScan, page.imageData == nil || page.isCutOut {
                    if let known = scanPlaces[scan.persistentModelID] {
                        scanPlace = known
                    } else if let image = try writer.append(ifAny: scan.imageData.map(PictureLocation.removed)) {
                        scanPlace = scans.count
                        scanPlaces[scan.persistentModelID] = scans.count
                        scans.append(ProjectBundle.ScanRecord(createdAt: scan.createdAt, fileName: scan.originalFileName, image: image, cut: scan.cutLine?.values))
                    }
                }
                var record = try record(of: page, scan: scanPlace, overrides: entry.overrides, with: &writer)
                // Two pages can have one identity (a page that was inserted twice, see StoreSaving.swift), and a file with that in it is refused. The numbering means the first.
                if !pageIDs.insert(record.id).inserted {
                    record.id = UUID()
                    pageIDs.insert(record.id)
                }
                records.append(record)
            }
            pageDone()
        }
        try writer.finish(ProjectBundle.Manifest(project: project, pages: records, scans: scans))
    }

    private func record(of page: Page, scan: Int?, overrides: Overrides?, with writer: inout ProjectBundle.Writer) throws -> ProjectBundle.PageRecord {
        let mark = overrides == nil ? page.chapterMark : overrides?.chapterMark
        // Two on one page can have one identity, like pages. The text means the first.
        var captureIDs = Set<UUID>()
        let crop = page.imageCrop.map { [$0.minX, $0.minY, $0.width, $0.height].map(Double.init) }
        return ProjectBundle.PageRecord(
            id: page.uuid ?? UUID(),
            createdAt: page.createdAt,
            lastModified: page.lastModified,
            isDone: page.isDone,
            rotation: page.rotation,
            increaseContrast: page.increaseContrast,
            increaseBlackPoint: page.increaseBlackPoint,
            fileName: page.originalFileName,
            chapterTitle: mark?.title,
            isChapterAutomatic: mark?.isAutomatic ?? false,
            splitPosition: page.splitPosition,
            crop: crop,
            recognitionState: page.recognitionStateRaw,
            engine: page.ocrEngine,
            printedNumber: overrides == nil ? page.printedNumber : overrides?.printedNumber,
            printedNumberOrigin: overrides?.printedNumberOrigin.rawValue ?? page.printedNumberOriginRaw,
            image: try writer.append(ifAny: page.imageData.map(PictureLocation.removed)),
            scan: scan,
            thumbnail: try writer.append(ifAny: page.thumbnailData),
            text: try writer.append(ifAny: page.richTextData),
            plainText: page.plainText.isEmpty ? nil : try writer.append(Data(page.plainText.utf8)),
            transcript: try writer.append(ifAny: page.visionTranscript.map { Data($0.utf8) }),
            layout: try writer.append(ifAny: page.visionLayoutData),
            captures: try page.unwrappedCaptures.sorted { $0.createdAt < $1.createdAt }.compactMap { capture in
                // Nothing in the text can refer to one without an identity.
                guard let id = capture.uuid else { return nil }
                return ProjectBundle.CaptureRecord(
                    id: captureIDs.insert(id).inserted ? id : UUID(),
                    createdAt: capture.createdAt,
                    lastModified: capture.lastModified,
                    rect: [capture.rectX, capture.rectY, capture.rectWidth, capture.rectHeight],
                    pixelWidth: capture.pixelWidth,
                    pixelHeight: capture.pixelHeight,
                    isDraft: capture.isDraft,
                    image: try writer.append(ifAny: capture.imageData.map(PictureLocation.removed)),
                    thumbnail: try writer.append(ifAny: capture.thumbnailData)
                )
            }
        )
    }
}

nonisolated extension ResolvedPrintedNumbering {
    /// The numbering of a project that has only some of the pages, each called what it is called here. A new range begins wherever the count doesn't go on.
    /// - Parameter pages: number and `Page.uuid` of each, in order.
    func plan(forPages pages: [(number: Int, id: UUID)]) -> PrintedNumberingPlan? {
        var ranges: [PrintedNumberingRange] = []
        var unnumbered = Set<UUID>()
        var last: (style: PrintedNumberingStyle, next: Int)?
        for (number, id) in pages {
            guard !unnumberedPages.contains(number) else {
                unnumbered.insert(id)
                continue
            }
            let range = range(forProjectPage: number)
            let style = range?.style ?? .none
            let value = range.map { range in
                range.startValue + number - range.startPage - unnumberedPages.count { $0 >= range.startPage && $0 < number }
            } ?? 1
            // Pages without numbers need no count.
            if last?.style != style || (style != .none && last?.next != value) {
                ranges.append(PrintedNumberingRange(startPageID: id, style: style, startValue: value))
            }
            last = (style, value + 1)
        }
        guard ranges.contains(where: { $0.style != .none }) else { return nil }
        return PrintedNumberingPlan(ranges: ranges, unnumberedPageIDs: unnumbered)
    }
}

// MARK: - The system's save dialog

/// One project for `fileExporter(isPresented:document:…)`, which asks where to save it and has it written off the main actor.
///
/// On the Mac the file is written after a place was chosen, and goes there directly (macOS 27.4). On iPhone and iPad it is written into the temporary folder before the dialog comes up, and moved from there. After Cancel the system leaves it behind, all of its gigabytes (iOS 27.3): `drafts` takes it away.
final class ProjectBundleDocument: WritableDocument {
    static var writableContentTypes: [UTType] { [.multiScanBundle] }

    let source: ProjectBundleSource
    let drafts = BundleDrafts()

    init(_ source: ProjectBundleSource) {
        self.source = source
    }

    func writer(configuration: sending WriteConfiguration) -> sending Writer { Writer(drafts: drafts) }

    func snapshot(contentType: UTType) async throws -> sending ProjectBundleSource { source }

    nonisolated struct Writer: DocumentWriter {
        let drafts: BundleDrafts

        @concurrent
        func write(snapshot: sending ProjectBundleSource, to destination: sending URL, previous: sending ProjectBundleSource?, progress: consuming Subprogress) async throws {
            drafts.note(destination)
            let progress = progress.start(totalCount: snapshot.pages.count)
            try snapshot.write(to: destination) { progress.complete(count: 1) }
        }
    }
}

/// One of several projects for `fileExporter(isPresented:items:…)`. The form of it that takes several `WritableDocument`s has no place for their names, and called every file "Exported" and its type (iOS 27.3).
nonisolated struct ProjectBundleItem: Transferable {
    let source: ProjectBundleSource
    /// Without the extension. Different for each of the projects saved together.
    let fileName: String
    let drafts: BundleDrafts

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .multiScanBundle) { item in
            let url = try ExportFile.makeFolder().appending(path: item.fileName).appendingPathExtension(ProjectBundle.fileExtension)
            item.drafts.note(url)
            try await item.write(to: url)
            return SentTransferredFile(url)
        }
        .suggestedFileName { "\($0.fileName).\(ProjectBundle.fileExtension)" }
    }

    @concurrent
    private func write(to url: URL) async throws {
        try source.write(to: url)
    }
}

/// The bundles an export wrote into the temporary folder on their way to the place the user chooses. They go when the dialog is done with them; what an export leaves behind because the app ended is cleared away at the next launch (`ImportScratch.removeLeftovers`).
nonisolated final class BundleDrafts: Sendable {
    private let urls = Mutex<[URL]>([])

    /// - Parameter url: where the bundle is being written. Only noted if that is in the temporary folder: on the Mac it can be the file the user wants.
    func note(_ url: URL) {
        func path(_ folder: URL) -> String { folder.resolvingSymlinksInPath().path(percentEncoded: false) }
        // The folders, which exist: of a file that doesn't yet, the way isn't resolved.
        guard path(url.deletingLastPathComponent()).hasPrefix(path(FileManager.default.temporaryDirectory)) else { return }
        urls.withLock { $0.append(url) }
    }

    /// Deletes them, each with the folder that was made for it, and the copies the system made of several: after Cancel those stay as well (iOS 27.3).
    /// - Parameter temporary: tests have a folder of their own.
    func remove(in temporary: URL = FileManager.default.temporaryDirectory) {
        let drafts = urls.withLock { urls in
            defer { urls = [] }
            return urls
        }
        guard !drafts.isEmpty else { return }
        for url in drafts { ExportFile.remove(url) }
        let names = Set(drafts.map(\.lastPathComponent))
        for folder in (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)) ?? [] {
            if let held = ImportScratch.bundleNames(inSystemFolder: folder), held.isSubset(of: names) { ImportScratch.remove(folder) }
        }
    }
}

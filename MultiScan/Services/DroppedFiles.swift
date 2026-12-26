//
//  DroppedFiles.swift
//  MultiScan
//
//  Turns a drop's item providers into file URLs the import pipeline can read — every item of the drop, not just the first.
//
//  Two shapes of drop arrive:
//  - **A file URL** (Finder, and anything else that drags real files): used where it is. This is the only shape that can carry a file MultiScan can't import, which is how the "unsupported file" alert learns about it.
//  - **File contents with no URL** (Files and Photos on iPadOS, an image dragged out of another app): the provider hands over a temporary file that exists only until its completion handler returns, so it is copied into a directory of our own first. `Loaded.cleanUp()` removes that directory once the import is done. ⚠️ Not yet tried on an iPad itself.
//
//  **What was dropped has to be asked for before the drop's closure returns.** That is the documented contract of `onDrop` ("for security reasons, the drop receiver can access the dropped payload only before this closure returns"), and on the Mac nothing happens to a load that starts later, so forgetting it goes unnoticed there. So loading is in two parts: `begin(loading:)`, which asks every provider and returns at once, and `Delivery.finished()`, which waits.
//
//  An item that should have been a file and couldn't be had (a photo that is only in iCloud, with no connection; no room for the copy) is in `Loaded.failures`, so the drop can say what is missing. An item of a kind MultiScan has no use for, a piece of text among the pictures, is passed over.
//
//  `nonisolated`: the providers call back on their own queues. Under approachable concurrency the async functions still run on their caller's actor, so the (non-Sendable) providers never change isolation.
//

import Foundation
import UniformTypeIdentifiers
import os

nonisolated enum DroppedFiles {
    /// What a drop target should accept. `.fileURL` covers any dragged file; the content types cover drags that carry data instead.
    static let acceptedTypes: [UTType] = [.fileURL, .pdf, .image, .multiScanBundle, .folder]

    /// The files of one drop.
    struct Loaded: Sendable {
        var urls: [URL] = []
        /// The items that couldn't be loaded.
        var failures: [ProjectImportPipeline.ImportFailure] = []
        /// Holds the copies made for providers that had no file URL; `nil` when there were none.
        var temporaryDirectory: URL?

        /// Call when the import that used `urls` has finished.
        func cleanUp() {
            guard let temporaryDirectory else { return }
            ImportScratch.remove(temporaryDirectory)
        }
    }

    /// The folder in the temporary directory that holds a folder for each drop.
    static let stagingFolderName = "DroppedImports"

    /// A drop whose items have been asked for and are on their way.
    struct Delivery: Sendable {
        fileprivate struct Item: Sendable {
            /// What to call it if it doesn't arrive.
            let name: String?
            /// Each gives one answer: the file, or `nil` when it couldn't be had. No stream: the provider doesn't have it in that shape.
            var original: AsyncStream<URL?>?
            var copy: AsyncStream<URL?>?
        }

        fileprivate var items: [Item] = []
        fileprivate let staging: URL

        /// Waits for all of them. The files are in the order the drop delivered them.
        func finished() async -> Loaded {
            var loaded = Loaded()
            // Set for a copy that failed as well: it may have got part of the way.
            if items.contains(where: { $0.copy != nil }) { loaded.temporaryDirectory = staging }
            for item in items {
                if let url = await answer(of: item.original) {
                    loaded.urls.append(url)
                } else if let url = await answer(of: item.copy) {
                    loaded.urls.append(url)
                } else {
                    let name = item.name ?? String(localized: "Dropped Item", comment: "Stands in for the filename of a dropped file that has none, in an alert that says it couldn't be imported")
                    loaded.failures.append(.unreadable(name))
                }
            }
            return loaded
        }

        private func answer(of stream: AsyncStream<URL?>?) async -> URL? {
            guard let stream else { return nil }
            for await url in stream { return url }
            return nil
        }
    }

    /// Asks every provider for its file. **Call it in the drop's own closure**, before that returns: afterwards the system no longer gives out what was dropped. Only the waiting (`Delivery.finished()`) can come later, which is why everything is asked for at once here, the copy for the case that the file URL can't be had included.
    static func begin(loading providers: [NSItemProvider]) -> Delivery {
        var delivery = Delivery(staging: FileManager.default.temporaryDirectory
            .appending(path: stagingFolderName, directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory))

        for (index, provider) in providers.enumerated() {
            var item = Delivery.Item(name: provider.suggestedName)
            /// Set when the original has arrived: then there is nothing to copy.
            let hasOriginal = OSAllocatedUnfairLock(initialState: false)
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                item.original = originalFile(of: provider) { hasOriginal.withLock { $0 = true } }
            }
            if let type = contentType(of: provider) {
                // Each copy gets its own folder: two dropped items may share a filename.
                let directory = delivery.staging.appending(path: String(index), directoryHint: .isDirectory)
                item.copy = copiedFile(of: type, from: provider, into: directory) { !hasOriginal.withLock { $0 } }
            }
            // Neither: nothing MultiScan has a use for.
            guard item.original != nil || item.copy != nil else { continue }
            delivery.items.append(item)
        }
        return delivery
    }

    /// `begin(loading:)` and `finished()` in one, for where nothing expires in between.
    static func load(from providers: [NSItemProvider]) async -> Loaded {
        await begin(loading: providers).finished()
    }

    /// The provider's file URL (a web link doesn't count).
    private static func originalFile(of provider: NSItemProvider, onArrival: @escaping @Sendable () -> Void) -> AsyncStream<URL?> {
        let (stream, continuation) = AsyncStream<URL?>.makeStream()
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            let file = url.flatMap { $0.isFileURL ? $0 : nil }
            if file != nil { onArrival() }
            continuation.yield(file)
            continuation.finish()
        }
        return stream
    }

    /// The provider's type for a PDF, image, or folder, when it has the contents of one to give.
    private static func contentType(of provider: NSItemProvider) -> UTType? {
        let wanted: [UTType] = [.pdf, .image, .multiScanBundle, .folder]
        return wanted.lazy.compactMap { provider.registeredContentTypes(conformingTo: $0).first }.first
    }

    /// A copy of those contents, for providers that deliver them rather than a URL. `nil` when they couldn't be delivered or copied, or aren't needed any more.
    private static func copiedFile(of type: UTType, from provider: NSItemProvider, into directory: URL, isNeeded: @escaping @Sendable () -> Bool) -> AsyncStream<URL?> {
        let (stream, continuation) = AsyncStream<URL?>.makeStream()
        _ = provider.loadFileRepresentation(for: type) { url, _, _ in
            defer { continuation.finish() }
            // The file is deleted when this handler returns — copy it now.
            guard let url, isNeeded() else { return }
            let destination = directory.appending(path: url.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: destination)
                continuation.yield(destination)
            } catch {}
        }
        return stream
    }
}

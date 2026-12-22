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
//  `nonisolated`: the providers call back on their own queues. Under approachable concurrency the async functions still run on their caller's actor, so the (non-Sendable) providers never change isolation.
//

import Foundation
import UniformTypeIdentifiers

nonisolated enum DroppedFiles {
    /// What a drop target should accept. `.fileURL` covers any dragged file; the content types cover drags that carry data instead.
    static let acceptedTypes: [UTType] = [.fileURL, .pdf, .image, .folder]

    /// The files of one drop.
    struct Loaded: Sendable {
        var urls: [URL] = []
        /// Holds the copies made for providers that had no file URL; `nil` when there were none.
        var temporaryDirectory: URL?

        /// Call when the import that used `urls` has finished.
        func cleanUp() {
            guard let temporaryDirectory else { return }
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    /// Loads every provider, in the order the drop delivered them.
    static func load(from providers: [NSItemProvider]) async -> Loaded {
        var loaded = Loaded()
        let staging = FileManager.default.temporaryDirectory
            .appending(path: "DroppedImports", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)

        for (index, provider) in providers.enumerated() {
            if let url = await fileURL(from: provider) {
                loaded.urls.append(url)
                continue
            }
            // Each copy gets its own folder: two dropped items may share a filename.
            let directory = staging.appending(path: String(index), directoryHint: .isDirectory)
            if let url = await copiedFile(from: provider, into: directory) {
                loaded.urls.append(url)
                loaded.temporaryDirectory = staging
            }
        }
        return loaded
    }

    /// The provider's file URL, when it carries one (a web link doesn't count).
    private static func fileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        let url: URL? = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
        guard let url, url.isFileURL else { return nil }
        return url
    }

    /// A copy of the provider's PDF, image, or folder, for providers that deliver contents rather than a URL.
    private static func copiedFile(from provider: NSItemProvider, into directory: URL) async -> URL? {
        let wanted: [UTType] = [.pdf, .image, .folder]
        guard let type = wanted.lazy.compactMap({ provider.registeredContentTypes(conformingTo: $0).first }).first else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type) { url, _, _ in
                // The file is deleted when this handler returns — copy it now.
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let destination = directory.appending(path: url.lastPathComponent)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: destination)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

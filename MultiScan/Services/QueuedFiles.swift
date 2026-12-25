//
//  QueuedFiles.swift
//  MultiScan
//
//  Holds on to the files of an import while it waits for its turn, so that the user can move, rename or delete them meanwhile.
//
//  An import can wait for hours behind a long one, and its files are only read when its turn comes (`ProjectImportPipeline`). So a copy is made of what was picked the moment the import is queued, and the import reads that. It is deleted when the files have been read, or when the import is called off (`release()`).
//
//  ## Not in memory
//  The copies are files in the temporary folder, for the reason given in ImportScratch.swift: on iPhone and iPad an app that holds much in memory is ended. Usually they cost nothing at all. On one APFS volume a copy is a clone, which takes no space and no time, whatever the size (a folder of 600 MB: 0.6 ms). Deleting the original then frees its space only once the import has read the clone.
//
//  ## What is too large
//  From another drive or a server a copy takes time and space, and a file that is still in iCloud has to be downloaded for it. Those copies are counted (`CountedCopies`), and only made up to a limit for the whole queue. What is over it stays where it is and is read from there, as long as it is still there. **If it isn't, it is passed over without a word**, on purpose: whoever deleted it knows. A file that is missing for any other reason is reported as ever, one that was gone before it could be copied included.
//
//  ## When the app quits
//  The copies don't outlive it: the next launch clears them away (`ImportScratch.removeLeftovers`) and says which imports it never got to (`ImportJournal.Waiting`).
//

import Foundation

final class QueuedFiles {
    /// What was picked. For names; `urls()` says where to read it.
    let originals: [URL]

    private let folder: URL
    private let copies: CountedCopies
    private let copying: Task<[Item], Never>
    private var isReleased = false

    private nonisolated struct Item: Sendable {
        let original: URL
        var copy: URL?
        /// What the copy counts for in `CountedCopies`.
        var countedBytes = 0
        var isTooLarge = false
    }

    /// Begins to copy the files at once.
    /// - Parameters:
    ///   - copies: keeps count of the copies that aren't clones. A test has its own.
    ///   - clones: `false` counts every copy, as if the files were on another drive (for tests).
    init(_ urls: [URL], copies: CountedCopies = .shared, clones: Bool = true) {
        originals = urls
        let folder = ImportScratch.unusedURL()
        self.folder = folder
        self.copies = copies
        copying = Task { await Self.copy(urls, into: folder, copies: copies, clones: clones) }
    }

    /// Where to read the files, in the order they were picked: the copies, and the originals of what couldn't be copied. Without those that were too large to copy and are gone. Waits until the copies have been made.
    func urls() async -> [URL] {
        await Self.present(copying.value)
    }

    /// Deletes the copies. The files have been read, or won't be.
    func release() {
        guard !isReleased else { return }
        isReleased = true
        copying.cancel()
        Task { await Self.remove(copying.value, in: folder, copies: copies) }
    }

    // MARK: Off the main actor

    @concurrent
    private nonisolated static func copy(_ urls: [URL], into folder: URL, copies: CountedCopies, clones: Bool) async -> [Item] {
        var items: [Item] = []
        for (index, url) in urls.enumerated() {
            var item = Item(original: url)
            // The copy of a link would still lead to the original.
            let source = url.resolvingSymlinksInPath()
            // Each has a folder of its own, because two can have the same name. The name stays: it can become the project's, or a chapter's.
            let destination = folder.appending(path: String(index), directoryHint: .isDirectory).appending(path: url.lastPathComponent)
            if !Task.isCancelled, FileManager.default.fileExists(atPath: source.path) {
                let bytes = bytesToCopy(source, to: FileManager.default.temporaryDirectory, clones: clones)
                if bytes == 0 {
                    if makeCopy(of: source, at: destination) { item.copy = destination }
                } else {
                    switch await copies.copy(source, to: destination, bytes: bytes) {
                    case .copied: (item.copy, item.countedBytes) = (destination, bytes)
                    case .tooLarge: item.isTooLarge = true
                    case .failed: break
                    }
                }
            }
            items.append(item)
        }
        return items
    }

    @concurrent
    private nonisolated static func present(_ items: [Item]) async -> [URL] {
        items.compactMap { item in
            if let copy = item.copy { return copy }
            return item.isTooLarge && !FileManager.default.fileExists(atPath: item.original.path) ? nil : item.original
        }
    }

    @concurrent
    private nonisolated static func remove(_ items: [Item], in folder: URL, copies: CountedCopies) async {
        ImportScratch.remove(folder)
        await copies.forget(items.reduce(0) { $0 + $1.countedBytes })
    }

    /// All of `source` or nothing: part of a folder would pass for the whole of it.
    fileprivate nonisolated static func makeCopy(of source: URL, at destination: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: destination)
            return true
        } catch {
            ImportScratch.remove(destination)
            return false
        }
    }

    /// The bytes that have to be moved for a copy of `source`, a file or a folder: none for a clone, unless it has to come from iCloud first.
    private nonisolated static func bytesToCopy(_ source: URL, to folder: URL, clones: Bool) -> Int {
        let volumeKeys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeSupportsFileCloningKey]
        let volume = try? source.resourceValues(forKeys: volumeKeys)
        let isCloned = clones && volume?.volumeSupportsFileCloning == true
            && volume?.volumeIdentifier?.isEqual(try? folder.resourceValues(forKeys: volumeKeys).volumeIdentifier) == true

        let fileKeys: Set<URLResourceKey> = [.fileSizeKey, .ubiquitousItemDownloadingStatusKey]
        func bytes(of file: URL) -> Int {
            guard let values = try? file.resourceValues(forKeys: fileKeys) else { return 0 }
            return isCloned && values.ubiquitousItemDownloadingStatus != .notDownloaded ? 0 : values.fileSize ?? 0
        }
        var total = bytes(of: source)
        // Nothing comes out of this for a file.
        if let contents = FileManager.default.enumerator(at: source, includingPropertiesForKeys: Array(fileKeys)) {
            for case let file as URL in contents { total += bytes(of: file) }
        }
        return total
    }
}

/// Makes the copies that take time and space, one after another, and keeps count of them. See `QueuedFiles`.
actor CountedCopies {
    static let shared = CountedCopies(limit: 2_000_000_000)

    nonisolated enum Outcome {
        case copied, tooLarge, failed
    }

    private let limit: Int
    private var bytesHeld = 0

    init(limit: Int) {
        self.limit = limit
    }

    func copy(_ source: URL, to destination: URL, bytes: Int) -> Outcome {
        // Called off while it waited for the copies before it.
        guard !Task.isCancelled else { return .failed }
        // Most of the free space is left alone: the project itself has yet to be saved there.
        guard bytesHeld + bytes <= limit, hasRoom(for: bytes, at: FileManager.default.temporaryDirectory) else { return .tooLarge }
        guard QueuedFiles.makeCopy(of: source, at: destination) else { return .failed }
        bytesHeld += bytes
        return .copied
    }

    /// Copies of that many bytes have been deleted.
    func forget(_ bytes: Int) {
        bytesHeld -= bytes
    }

    private func hasRoom(for bytes: Int, at folder: URL) -> Bool {
        guard let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else { return true }
        return bytes <= free / 4
    }
}

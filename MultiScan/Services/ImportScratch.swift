//
//  ImportScratch.swift
//  MultiScan
//
//  Keeps the scans of an import out of the app's memory footprint while they wait their turn.
//
//  An import holds every scan from the moment its files are read until the last page has gone into the project: a folder of 800 photographs, or an 800-page PDF rendered to HEIC, is gigabytes. Held as ordinary `Data` that is all *dirty* memory — it counts against the app's limit, and on iPhone and iPad going over that limit ends the app without a crash report.
//
//  The bytes are needed exactly as they are (recognition reads the pixels as imported, and the stored page is the file as picked), so nothing here downsamples or re-encodes anything. It only changes **where the bytes live**: in a scratch file that is mapped and unlinked at once. The pages of a mapped file are backed by the file itself, so the system can drop them whenever it wants and read them back on demand; they don't count toward the footprint. The mapping keeps the storage alive after the file's name is gone, so the space is released when the last reference to the `Data` goes away — nothing to clean up, and nothing left behind if the app quits.
//
//  - `contents(of:)` is for a file someone else owns (a picked or dropped file, a photo the picker hands over, a share batch). **The file itself is never mapped**: a mapping reads from the file as it is *now*, and a file that is truncated underneath one takes the app down the next time a page of it is touched. The file is copied into the scratch file first — on the volumes this runs on that is an APFS clone, which costs neither time nor space and stays as it was whatever happens to the original — and the copy is what is mapped.
//  - `spilled(_:)` is for bytes that were *made* in memory (a rendered PDF page, a photo handed over as data): written to the scratch file and mapped the same way.
//  - `collected(_:fill:)` is for a part of a larger file (a picture in a project bundle), which can't be cloned.
//
//  **The copy of a locked file is locked too.** `copyItem` brings along the Finder's lock and the access list, and either can forbid deleting the copy, which then stayed in the temporary folder for good. So copies are deleted with `remove(_:)`, here and wherever else the app copies someone's file (a drop, a shortcut's files). What an import that never got to its end leaves behind is cleared at the next launch (`removeLeftovers`).
//
//  The first two fall back to plain bytes in memory — the scratch file can't be written, the address space for another mapping has run out — because an import must not fail over a missing optimization.
//
//  `nonisolated`: called from the `@concurrent` scan and PDF rendering.
//

import Foundation

nonisolated enum ImportScratch {
    /// The bytes of the file at `url`, held in a private, mapped copy rather than in memory (see the file comment). Throws only when the file can't be read at all.
    static func contents(of url: URL) throws -> Data {
        let source = url.resolvingSymlinksInPath()
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size >= minimumSpillSize else { return try Data(contentsOf: source) }

        let scratch = unusedURL()
        do {
            try FileManager.default.copyItem(at: source, to: scratch)
            defer { remove(scratch) }
            return try Data(contentsOf: scratch, options: .alwaysMapped)
        } catch {
            remove(scratch)
            return try Data(contentsOf: source)
        }
    }

    /// `data`, moved out of the heap into a mapped, already-unlinked scratch file. Returns `data` itself when it is too small to be worth a file, or when that can't be done.
    static func spilled(_ data: Data) -> Data {
        guard data.count >= minimumSpillSize else { return data }
        let scratch = unusedURL()
        do {
            try data.write(to: scratch)
            defer { try? FileManager.default.removeItem(at: scratch) }
            return try Data(contentsOf: scratch, options: .alwaysMapped)
        } catch {
            try? FileManager.default.removeItem(at: scratch)
            return data
        }
    }

    /// `count` bytes that arrive piece by piece (`fill` hands over each), in a mapped scratch file. For what is too large to be put together in memory first. A few bytes are kept in memory.
    static func collected(_ count: Int, fill: (_ write: (Data) throws -> Void) throws -> Void) throws -> Data {
        guard count >= minimumSpillSize else {
            var data = Data()
            data.reserveCapacity(count)
            try fill { data.append($0) }
            return data
        }
        let scratch = unusedURL()
        defer { try? FileManager.default.removeItem(at: scratch) }
        try Data().write(to: scratch)
        let file = try FileHandle(forWritingTo: scratch)
        defer { try? file.close() }
        try fill { try file.write(contentsOf: $0) }
        return try Data(contentsOf: scratch, options: .alwaysMapped)
    }

    // MARK: Deleting copies

    /// Deletes a file or folder the app made as a copy, locked or not (see the file comment).
    static func remove(_ url: URL) {
        let fileManager = FileManager.default
        guard (try? fileManager.removeItem(at: url)) == nil else { return }
        // Deleting an item takes an unlocked item in a folder that may be changed, so everything in it is unlocked, and each folder before what it holds.
        unlock(url)
        if let contents = fileManager.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let item as URL in contents { unlock(item) }
        }
        try? fileManager.removeItem(at: url)
    }

    /// Takes the lock and the access list off one item and lets its owner change it. The calls for links, because the copy of a link still leads to the original.
    private static func unlock(_ url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            _ = lchflags(path, 0)
            if let emptyList = acl_init(0) {
                _ = acl_set_link_np(path, ACL_TYPE_EXTENDED, emptyList)
                acl_free(UnsafeMutableRawPointer(emptyList))
            }
            _ = lchmod(path, S_IRWXU)
        }
    }

    /// Clears out what imports of an earlier run left in the temporary folder, because the app ended in the middle of one: scratch files, the files of imports that were waiting (QueuedFiles.swift), dropped files, the files of a shortcut. They are full copies of someone's scans.
    ///
    /// **Call it at launch, before anything can be imported.** What there is to delete is settled in the call itself, and only the deleting happens later, so nothing an import of this run makes is ever among it.
    static func removeLeftovers() {
        var found = leftovers(in: FileManager.default.temporaryDirectory)
        #if os(iOS)
        found += abandonedDeliveries(in: .documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory), before: Date(timeIntervalSinceNow: -86_400))
        #endif
        guard !found.isEmpty else { return }
        Task(priority: .utility) { await remove(found) }
    }

    @concurrent
    private static func remove(_ urls: [URL]) async {
        for url in urls { remove(url) }
    }

    /// The copies in `directory` that an import made.
    static func leftovers(in directory: URL) -> [URL] {
        func contents(of url: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        }
        return contents(of: directory).flatMap { url in
            let name = url.lastPathComponent
            // The folder all drops share stays, and with it a drop made while this is being cleared.
            if name == DroppedFiles.stagingFolderName { return contents(of: url) }
            // The second is what `CreateProjectIntent` names its folders.
            if name.hasPrefix(scratchPrefix) || name.hasPrefix("intent-import-") { return [url] }
            return bundleNames(inSystemFolder: url) == nil ? [] : [url]
        }
    }

    /// iPhone and iPad: files that were handed over to the app (`ProjectImportPipeline.removeDeliveredCopy`) before `date`, whose import the app didn't live to end. **Not the latest ones**: a file the app is being opened with is there already when it launches.
    static func abandonedDeliveries(in inbox: URL, before date: Date) -> [URL] {
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .creationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: Array(keys))) ?? []
        return files.filter { url in
            guard url.pathExtension == ProjectBundle.fileExtension, let values = try? url.resourceValues(forKeys: keys),
                  // When it came: a copy keeps the date its original was made.
                  let arrival = values.addedToDirectoryDate ?? values.creationDate else { return false }
            return arrival < date
        }
    }

    /// iPhone and iPad: the project bundles in a folder the system made for the save dialog, by a name that is a UUID (iOS 27.3). `nil` for every other folder, one with anything else in it included.
    static func bundleNames(inSystemFolder url: URL) -> Set<String>? {
        guard UUID(uuidString: url.lastPathComponent) != nil,
              let files = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil),
              !files.isEmpty, files.allSatisfy({ $0.pathExtension == ProjectBundle.fileExtension }) else { return nil }
        return Set(files.map(\.lastPathComponent))
    }

    private static let scratchPrefix = "ImportScratch-"

    /// A place in the temporary folder for a copy, under a name `leftovers` recognizes.
    static func unusedURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: scratchPrefix + UUID().uuidString, directoryHint: .notDirectory)
    }

    /// Below this a mapping saves nothing (mappings are whole pages) and costs a file.
    private static let minimumSpillSize = 256 * 1024
}

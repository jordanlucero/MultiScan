//
//  SharedImportInbox.swift
//  MultiScan
//
//  The hand-off between the share extension and the app.
//
//  A share extension can't run OCR or open the SwiftData store (tight memory limit, short lifetime, and the store lives in the app's own container), so it only *stages* the shared files here, in the App Group container. The app drains the inbox through `ProjectImportPipeline` the next time it is active (`SharedImportCoordinator`).
//
//  Layout: `<group container>/SharedImportInbox/<uuid>/{manifest.plist, files/…}`. A batch is written under `<uuid>.staging` and renamed once complete, so the app never sees a half-copied batch.
//

import Foundation
import UniformTypeIdentifiers

/// `nonisolated`: plain file-system work with Codable manifests, called from the extension's model and the app's coordinator alike.
nonisolated enum SharedImportInbox {
    static let appGroupIdentifier = "group.co.jservices.MultiScan"

    /// Darwin notification posted by the extension after committing a batch, for the case where the app is already active (iPad multitasking, a visible Mac window). Prefixed with the app group so the macOS sandbox lets it through.
    static let didChangeNotificationName = "\(appGroupIdentifier).shared-import-inbox"

    /// Opened by the share extension to bring the app forward once a batch is committed.
    static let openAppURL = URL(string: "jservicesmultiscan://shared-import")!

    enum InboxError: Error {
        /// The App Group container isn't available (missing entitlement / provisioning).
        case containerUnavailable
    }

    fileprivate struct Manifest: Codable {
        var name: String?
        var createdAt: Date
        /// File names inside `files/`, in the order they were shared.
        var fileNames: [String]
        /// What was shared and isn't here. Optional, like every field added later: a batch from an older version of the extension has to be readable.
        var omissions: [Omission]?
    }

    /// Something that was shared but didn't make it into the batch. The app tells the user: the share sheet is gone by then, and it only stays up as long as the copying takes.
    struct Omission: Codable, Sendable, Equatable {
        /// What it was called, or what kind of file it is when the sharing app didn't say.
        var name: String
        /// Why it couldn't be loaded, in words for the user. `nil`: it is neither an image nor a PDF.
        var reason: String?
    }

    private static let manifestFileName = "manifest.plist"
    private static let filesDirectoryName = "files"
    private static let stagingSuffix = "staging"
    private static let importingSuffix = "importing"

    // MARK: File names from outside

    /// A name that is safe to use as **one** path component, made from a name MultiScan was handed — an item provider's `suggestedName` (whatever the sharing app chose), an `IntentFile`'s filename (whatever a shortcut set).
    ///
    /// Such a name is joined onto a directory, so it must not be able to leave it: path separators become hyphens (which also keeps a title like "A/B Test" meaningful, where taking the last component would leave "B Test"), and "." / ".." — which *are* path components — are refused. Control characters go too, and the base name is kept to a length every file system takes; the extension, which says what the file is, is always kept whole.
    static func safeFileName(_ proposed: String, fallback: String = "File") -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in proposed.unicodeScalars {
            if scalar == "/" || scalar == ":" || scalar == "\\" {
                scalars.append("-")
            } else if !CharacterSet.controlCharacters.contains(scalar) {
                scalars.append(scalar)
            }
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return fallback }

        let fileExtension = (cleaned as NSString).pathExtension
        let base = (cleaned as NSString).deletingPathExtension
        guard base.count > maximumBaseNameLength else { return cleaned }
        let shortened = String(base.prefix(maximumBaseNameLength)).trimmingCharacters(in: .whitespaces)
        return fileExtension.isEmpty ? shortened : "\(shortened).\(fileExtension)"
    }

    private static let maximumBaseNameLength = 120

    /// Whether `name` ends in the extension of an image or a PDF. Asked before anything after the last period is taken for an extension: in "Invoice v1.2", `pathExtension` is "2".
    private static func hasImportableExtension(_ name: String) -> Bool {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return false }
        return type.conforms(to: .pdf) || type.conforms(to: .image)
    }

    /// The name for a project made from the one file called `name`: without its extension, if it has one.
    static func title(forFileNamed name: String) -> String {
        hasImportableExtension(name) ? (name as NSString).deletingPathExtension : name
    }

    /// `name` with the extension that says it is a `type`, unless it has one. The import goes by what a file *is*, which on disk is its extension: a PDF called "Scan" or "Invoice v1.2" is passed by as unsupported.
    static func fileName(_ name: String, ofType type: UTType?) -> String {
        guard !hasImportableExtension(name), let fileExtension = type?.preferredFilenameExtension else { return name }
        return "\(name).\(fileExtension)"
    }

    /// Whether `name` names a file directly inside a directory — nothing that climbs out of it or reaches into another. What the app requires of a manifest's file names before it reads them: the manifest sits in the App Group container, which the app does not get to assume only its own extension has written.
    static func isSingleFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }

    /// `preferred`, or "name 2.ext", "name 3.ext"… — whichever isn't in `taken` yet. Compared without regard to case: the volumes these files land on usually are.
    static func uniqueFileName(for preferred: String, among taken: some Collection<String>) -> String {
        let used = Set(taken.map { $0.lowercased() })
        guard used.contains(preferred.lowercased()) else { return preferred }
        let base = (preferred as NSString).deletingPathExtension
        let ext = (preferred as NSString).pathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            if !used.contains(candidate.lowercased()) { return candidate }
            counter += 1
        }
    }

    private static func inboxDirectory() throws -> URL {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) else {
            throw InboxError.containerUnavailable
        }
        let inbox = container.appendingPathComponent("SharedImportInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return inbox
    }

    // MARK: Writing (share extension)

    /// A batch being assembled by the share extension. Invisible to the app until `commit`.
    struct StagingBatch {
        private let directory: URL
        private var fileNames: [String] = []

        fileprivate init(directory: URL) {
            self.directory = directory
        }

        private var filesDirectory: URL {
            directory.appendingPathComponent(SharedImportInbox.filesDirectoryName, isDirectory: true)
        }

        /// Moves a file into the batch under `preferredName` — made safe to use as a file name first (it comes from the app that is sharing), then uniqued against the files already staged.
        mutating func add(fileAt url: URL, preferredName: String) throws {
            let name = SharedImportInbox.uniqueFileName(for: SharedImportInbox.safeFileName(preferredName), among: fileNames)
            let destination = filesDirectory.appendingPathComponent(name)
            do {
                try FileManager.default.moveItem(at: url, to: destination)
            } catch {
                // Half a file, if it had to be copied. The batch goes on without it.
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            fileNames.append(name)
        }

        /// Publishes the batch to the app.
        /// - Parameter omissions: what was shared and couldn't be added.
        func commit(name: String?, omissions: [Omission] = []) throws {
            let manifest = Manifest(name: name, createdAt: Date(), fileNames: fileNames, omissions: omissions.isEmpty ? nil : omissions)
            let data = try PropertyListEncoder().encode(manifest)
            try data.write(to: directory.appendingPathComponent(SharedImportInbox.manifestFileName))
            try FileManager.default.moveItem(at: directory, to: directory.deletingPathExtension())
        }

        func discard() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static func beginBatch() throws -> StagingBatch {
        let directory = try inboxDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathExtension(stagingSuffix)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(filesDirectoryName, isDirectory: true),
            withIntermediateDirectories: true
        )
        return StagingBatch(directory: directory)
    }

    // MARK: Reading (app)

    /// A committed batch waiting to become a project.
    struct Batch: Sendable {
        fileprivate let directory: URL
        /// Project name typed in the share sheet, if any.
        let name: String?
        let createdAt: Date
        fileprivate let fileNames: [String]
        /// What was shared along with the files and isn't among them.
        let omissions: [Omission]

        /// Which batch this is: the name of its folder, the same before and after it is claimed. The app keeps it to tell a batch it has already queued from one that just arrived.
        var id: String { directory.deletingPathExtension().lastPathComponent }

        /// The shared files, in the order they were shared. A manifest entry that isn't a plain file name is left out: it could only point somewhere other than the batch's own `files` folder.
        var fileURLs: [URL] {
            let files = directory.appendingPathComponent(SharedImportInbox.filesDirectoryName, isDirectory: true)
            return fileNames
                .filter(SharedImportInbox.isSingleFileName)
                .map { files.appendingPathComponent($0) }
        }

        fileprivate init(directory: URL, name: String?, createdAt: Date, fileNames: [String], omissions: [Omission]) {
            self.directory = directory
            self.name = name
            self.createdAt = createdAt
            self.fileNames = fileNames
            self.omissions = omissions
        }

        fileprivate init(directory: URL, manifest: Manifest) {
            self.init(directory: directory, name: manifest.name, createdAt: manifest.createdAt, fileNames: manifest.fileNames, omissions: manifest.omissions ?? [])
        }
    }

    /// Committed batches, oldest first. Also sweeps staging directories abandoned by an extension that was killed mid-copy.
    static func pendingBatches() -> [Batch] {
        guard let inbox = try? inboxDirectory(),
              let entries = try? FileManager.default.contentsOfDirectory(
                at: inbox,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles
              ) else { return [] }

        var batches: [Batch] = []
        for entry in entries {
            if entry.pathExtension == stagingSuffix {
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, modified.timeIntervalSinceNow < -24 * 60 * 60 {
                    try? FileManager.default.removeItem(at: entry)
                }
                continue
            }
            guard entry.pathExtension.isEmpty,
                  let data = try? Data(contentsOf: entry.appendingPathComponent(manifestFileName)),
                  let manifest = try? PropertyListDecoder().decode(Manifest.self, from: data) else { continue }
            batches.append(Batch(directory: entry, manifest: manifest))
        }
        return batches.sorted { $0.createdAt < $1.createdAt }
    }

    /// Marks a batch as being imported, so it is attempted **at most once**: if the import takes the app down (a huge PDF exhausting memory), the next launch discards it instead of crashing on it again.
    static func claim(_ batch: Batch) -> Batch? {
        let claimed = batch.directory.appendingPathExtension(importingSuffix)
        guard (try? FileManager.default.moveItem(at: batch.directory, to: claimed)) != nil else { return nil }
        return Batch(directory: claimed, name: batch.name, createdAt: batch.createdAt, fileNames: batch.fileNames, omissions: batch.omissions)
    }

    /// Removes batches a previous run claimed but never finished. Call once per launch, before claiming anything.
    /// - Returns: how many were discarded.
    static func discardInterruptedBatches() -> Int {
        guard let inbox = try? inboxDirectory(),
              let entries = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else { return 0 }
        let interrupted = entries.filter { $0.pathExtension == importingSuffix }
        for entry in interrupted {
            try? FileManager.default.removeItem(at: entry)
        }
        return interrupted.count
    }

    static func remove(_ batch: Batch) {
        try? FileManager.default.removeItem(at: batch.directory)
    }
}

//
//  ProjectBundle.swift
//  MultiScan
//
//  The `.jservicesmultiscan` file: a whole project in one file, for any other copy of MultiScan. This file is the format — what is in it, the writer and the reader. What goes in is gathered in ProjectBundleExport.swift, and what comes out is checked and made into pages in ProjectBundleImport.swift.
//
//  ## One flat file
//  Not a folder that looks like one (a package): mail, web storage and drives that aren't Apple's take those apart. All numbers are little-endian.
//
//  | Part     | Bytes  | Contents                                                                          |
//  |----------|--------|-----------------------------------------------------------------------------------|
//  | header   | 32     | `magic` (8), format version (UInt32), flags (UInt32), 16 that are zero            |
//  | blobs    | any    | the pictures (less their location), texts and layouts of the library, back to back|
//  | manifest | any    | JSON (`Manifest`): everything small. It names a blob by its place, from 0 on      |
//  | table    | 40 × n | for each blob its length (UInt64) and its SHA-256 (32)                            |
//  | trailer  | 56     | the manifest's length (UInt64), n (UInt64), a SHA-256 (32), `endMagic` (8)        |
//
//  The manifest and the table come last because only then is everything known, so that a bundle is written in one go, from one page after another, with never more than one page in memory. The SHA-256 in the trailer is that of header, manifest, table and the two numbers before it. The table has those of the blobs, so nothing in the file can change without being noticed.
//
//  Nothing is compressed. The pictures are already, and the rest is small beside them. It also means that the size is known without writing the file (`Writer.init()`), and that a small file can't unpack into an enormous one.
//
//  ## What the checksums say
//  That the file is as it was written: not cut off, not damaged on a bad drive. **Not who wrote it**, and nothing in it is secret: a bundle has no password, by decision, and whoever has the file can read it, like a PDF. So a bundle is a stranger's file however well its checksums fit. `Reader` believes nothing it says about sizes and counts, and ProjectBundleImport.swift nothing it says about pages.
//
//  ## Changing the format
//  Bundles are kept for years and opened by other versions.
//  - Something new in the manifest is an optional property: earlier versions pass over it, later ones have to do without.
//  - Something an earlier version must not pass over raises `formatVersion`, and such a version says that it has to be updated.
//  - The flags are for what a reader has to know before it reads anything else. None is in use. The first is meant for bundles with a password; a version that doesn't know a flag that is set refuses the file.
//

import CryptoKit
import Foundation
import UniformTypeIdentifiers

nonisolated extension UTType {
    /// A project bundle. Declared in Info.plist, and the app is what opens it.
    static let multiScanBundle = UTType(exportedAs: ProjectBundle.typeIdentifier, conformingTo: .data)
}

nonisolated enum ProjectBundle {
    static let typeIdentifier = "co.jservices.multiscan.project-bundle"
    static let fileExtension = "jservicesmultiscan"

    static let formatVersion: UInt32 = 1

    /// Begins like a PNG does: a byte that isn't text, and line breaks that a transfer as text would change.
    static let magic = Data([0x89, 0x4D, 0x53, 0x42, 0x0D, 0x0A, 0x1A, 0x0A])
    static let endMagic = Data("MSB-END\n".utf8)

    static let headerSize = 32
    static let tableEntrySize = 40
    static let trailerSize = 56

    // MARK: Manifest

    struct Manifest: Codable, Sendable {
        var project: ProjectRecord
        /// In page order. A page's number is its place here.
        var pages: [PageRecord]
        /// Scans that several pages show a part of (`SharedScan`).
        var scans: [ScanRecord]
    }

    struct ProjectRecord: Codable, Sendable, Equatable {
        var name: String
        var emoji: String?
        var createdAt: Date
        /// `Document.lastModifiedDate`: the project's or its newest page's.
        var lastModified: Date
        /// A `PrintedNumberingPlan`, encoded. It goes by the pages' `id`.
        var numbering: Data?
        var usesDetectedPageNumbers: Bool
    }

    /// A page. The blobs are places in the table.
    struct PageRecord: Codable, Sendable {
        /// What the numbering plan calls the page. Only good within the file: an imported page gets an identity of its own.
        var id: UUID
        var createdAt: Date
        var lastModified: Date
        var isDone: Bool
        var rotation: Int
        var increaseContrast: Bool
        var increaseBlackPoint: Bool
        var fileName: String?
        var chapterTitle: String?
        var isChapterAutomatic: Bool
        var splitPosition: Int
        /// The part of the picture the page shows: x, y, width and height. `nil` is all of it.
        var crop: [Double]?
        var recognitionState: Int
        /// `Page.ocrEngine`: what read the page.
        var engine: String?
        var printedNumber: String?
        var printedNumberOrigin: Int

        /// The page's own picture, or its place in `Manifest.scans`. Both for one half of a scan that was cut at a slant (`Page.isCutOut`): the half by itself, which `crop` is not for, and the scan it was cut from.
        var image: Int?
        var scan: Int?
        var thumbnail: Int?
        /// `Page.richTextData` as stored.
        var text: Int?
        /// `Page.plainText` and `Page.visionTranscript`, UTF-8.
        var plainText: Int?
        var transcript: Int?
        var layout: Int?
        var captures: [CaptureRecord]
    }

    struct CaptureRecord: Codable, Sendable {
        /// What the page's text calls the illustration (`InlineAttachments`).
        var id: UUID
        var createdAt: Date
        var lastModified: Date
        /// x, y, width and height.
        var rect: [Double]
        var pixelWidth: Int
        var pixelHeight: Int
        var isDraft: Bool
        var image: Int?
        var thumbnail: Int?
    }

    struct ScanRecord: Codable, Sendable {
        var createdAt: Date
        var fileName: String?
        var image: Int
        /// `ScanCutLine.values`, for a scan that was cut at a slant.
        var cut: [Double]?
    }

    // MARK: Errors

    enum BundleError: LocalizedError, Equatable {
        case notABundle
        /// The end is missing.
        case incomplete
        case damaged
        case madeByNewerVersion
        /// A page went away while the project was being written.
        case projectChanged
        case notEnoughSpace

        var errorDescription: String? {
            switch self {
            case .notABundle: String(localized: "This isn’t a MultiScan project file.")
            case .incomplete: String(localized: "This project file is incomplete. It may not have been copied or downloaded in full. Copy it again, or export the project once more.")
            case .damaged: String(localized: "This project file is damaged, so nothing was imported from it. Copy it again, or export the project once more.")
            case .madeByNewerVersion: String(localized: "This project file was made by a newer version of MultiScan. Update MultiScan to import it.")
            case .projectChanged: String(localized: "The project was changed while it was being exported. Please try again.")
            case .notEnoughSpace: String(localized: "There isn’t enough storage space left for this. Please free storage and try again.")
            }
        }
    }

    // MARK: - Writer

    /// Writes a bundle from front to back: every blob with `append`, then the manifest with `finish`. Made without a file (`init()`) it writes nothing and only counts, which is how the size is found out: the same calls, and so the same number.
    struct Writer {
        private let file: FileHandle?
        private var table = Data()
        private(set) var blobCount = 0
        /// How large the file is so far.
        private(set) var byteCount = 0

        /// Counts.
        init() {
            file = nil
            byteCount = ProjectBundle.headerSize
        }

        /// Writes to `url`. What is there is replaced.
        init(writingTo url: URL) throws {
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            self.file = file
            let header = Self.header
            try file.write(contentsOf: header)
            byteCount = header.count
        }

        private static var header: Data {
            var header = ProjectBundle.magic
            header.append(littleEndian: ProjectBundle.formatVersion)
            header.append(littleEndian: UInt32(0))
            header.append(Data(count: ProjectBundle.headerSize - header.count))
            return header
        }

        /// - Returns: the blob's place, for the manifest.
        mutating func append(_ blob: Data) throws -> Int {
            table.append(littleEndian: UInt64(blob.count))
            if let file {
                table.append(contentsOf: SHA256.hash(data: blob))
                try file.write(contentsOf: blob)
            } else {
                table.append(Data(count: 32))
            }
            byteCount += blob.count
            blobCount += 1
            return blobCount - 1
        }

        /// The same for a blob there may not be.
        mutating func append(ifAny blob: Data?) throws -> Int? {
            guard let blob else { return nil }
            return try append(blob)
        }

        mutating func finish(_ manifest: Manifest) throws {
            let manifest = try JSONEncoder().encode(manifest)
            byteCount += manifest.count + table.count + ProjectBundle.trailerSize
            guard let file else { return }

            var counts = Data()
            counts.append(littleEndian: UInt64(manifest.count))
            counts.append(littleEndian: UInt64(blobCount))
            try file.write(contentsOf: manifest)
            try file.write(contentsOf: table)
            try file.write(contentsOf: counts)
            try file.write(contentsOf: Data(ProjectBundle.digest(header: Self.header, manifest: manifest, table: table, counts: counts)))
            try file.write(contentsOf: ProjectBundle.endMagic)
            // On the drive, and not only on its way there, before anybody is told that the project is saved.
            try file.synchronize()
            try file.close()
        }
    }

    fileprivate static func digest(header: Data, manifest: Data, table: Data, counts: Data) -> SHA256.Digest {
        var hasher = SHA256()
        for part in [header, manifest, table, counts] { hasher.update(data: part) }
        return hasher.finalize()
    }

    // MARK: - Reader

    /// Reads a bundle. Made only for a file that is whole: `init` checks everything but the blobs, and each of those is checked as it is read (`contents(of:limit:)`).
    ///
    /// The file is never mapped, for the reason given in ImportScratch.swift, and never read as a whole.
    final class Reader: Sendable {
        let manifest: Manifest
        let fileSize: Int
        private let file: FileHandle
        private let blobs: [(offset: Int, length: Int, digest: Data)]

        /// A manifest is well under a kilobyte per page.
        private static let manifestLimit = 100_000_000
        private static let blobLimit = 2_000_000
        static let pageLimit = 100_000

        init(_ url: URL) throws {
            file = try FileHandle(forReadingFrom: url)
            fileSize = Int(try file.seekToEnd())
            let file = file, fileSize = fileSize

            let magic = try Self.read(min(fileSize, ProjectBundle.magic.count), at: 0, from: file)
            guard magic == ProjectBundle.magic else { throw fileSize == 0 ? BundleError.incomplete : .notABundle }
            guard fileSize >= ProjectBundle.headerSize + ProjectBundle.trailerSize else { throw BundleError.incomplete }
            let header = try Self.read(ProjectBundle.headerSize, at: 0, from: file)
            guard header.littleEndian(UInt32.self, at: 8) == ProjectBundle.formatVersion, header.littleEndian(UInt32.self, at: 12) == 0 else {
                throw header.littleEndian(UInt32.self, at: 8) == 0 ? BundleError.damaged : .madeByNewerVersion
            }

            let trailer = try Self.read(ProjectBundle.trailerSize, at: fileSize - ProjectBundle.trailerSize, from: file)
            guard trailer.suffix(8) == ProjectBundle.endMagic else { throw BundleError.incomplete }
            // Within bounds first: after that nothing below can overflow.
            guard let manifestSize = Int(exactly: trailer.littleEndian(UInt64.self, at: 0)), manifestSize <= Self.manifestLimit,
                  let blobCount = Int(exactly: trailer.littleEndian(UInt64.self, at: 8)), blobCount <= Self.blobLimit else { throw BundleError.damaged }
            let tableStart = fileSize - ProjectBundle.trailerSize - blobCount * ProjectBundle.tableEntrySize
            let manifestStart = tableStart - manifestSize
            guard manifestStart >= ProjectBundle.headerSize else { throw BundleError.damaged }

            let manifestData = try Self.read(manifestSize, at: manifestStart, from: file)
            let table = try Self.read(blobCount * ProjectBundle.tableEntrySize, at: tableStart, from: file)
            let digest = ProjectBundle.digest(header: header, manifest: manifestData, table: table, counts: trailer.prefix(16))
            guard Data(digest) == trailer.subdata(in: 16..<48) else { throw BundleError.damaged }

            // The blobs fill the space between header and manifest exactly.
            var blobs: [(offset: Int, length: Int, digest: Data)] = []
            blobs.reserveCapacity(blobCount)
            var offset = ProjectBundle.headerSize
            for index in 0..<blobCount {
                let entry = index * ProjectBundle.tableEntrySize
                guard let length = Int(exactly: table.littleEndian(UInt64.self, at: entry)), length <= manifestStart - offset else { throw BundleError.damaged }
                blobs.append((offset, length, table.subdata(in: entry + 8..<entry + ProjectBundle.tableEntrySize)))
                offset += length
            }
            guard offset == manifestStart else { throw BundleError.damaged }
            self.blobs = blobs

            guard let manifest = try? JSONDecoder().decode(Manifest.self, from: manifestData) else { throw BundleError.damaged }
            try Self.check(manifest, blobCount: blobCount)
            self.manifest = manifest
        }

        /// Whether the manifest fits together: there are pages, no two of them are called the same, nor two illustrations of one page, and it names only what is there. (Illustrations of different pages can be: of a page that was inserted twice, both have the same. Each page's text means its own.)
        ///
        /// **No blob twice.** A page that isn't there would cost the file 40 bytes and the library a whole picture: one of 5 MB named a hundred thousand times is half a terabyte. With each used once, a project is never larger than its file.
        private static func check(_ manifest: Manifest, blobCount: Int) throws {
            let pages = manifest.pages
            guard !pages.isEmpty, pages.count <= pageLimit, manifest.scans.count <= pages.count else { throw BundleError.damaged }

            let captures = pages.flatMap(\.captures)
            guard Set(pages.map(\.id)).count == pages.count, pages.allSatisfy({ Set($0.captures.map(\.id)).count == $0.captures.count }) else { throw BundleError.damaged }
            guard pages.allSatisfy({ $0.scan.map(manifest.scans.indices.contains) ?? true }) else { throw BundleError.damaged }

            var used = Set<Int>()
            var named = manifest.scans.map(\.image)
            for page in pages { named += [page.image, page.thumbnail, page.text, page.plainText, page.transcript, page.layout].compactMap(\.self) }
            for capture in captures { named += [capture.image, capture.thumbnail].compactMap(\.self) }
            for blob in named {
                guard (0..<blobCount).contains(blob), used.insert(blob).inserted else { throw BundleError.damaged }
            }
        }

        func size(of blob: Int) -> Int { blobs[blob].length }

        /// A blob, as it was written. A large one comes in a mapped scratch file and not in memory (ImportScratch.swift): a batch of pages holds many.
        /// - Parameter limit: `nil` comes back for one that is larger.
        func contents(of blob: Int, limit: Int = .max) throws -> Data? {
            let (offset, length, digest) = blobs[blob]
            guard length <= limit else { return nil }
            var hasher = SHA256()
            let data = try ImportScratch.collected(length) { write in
                var position = 0
                while position < length {
                    // Checked is what is kept, not what a second look at the file would find.
                    let piece = try Self.read(min(4_000_000, length - position), at: offset + position, from: file)
                    hasher.update(data: piece)
                    try write(piece)
                    position += piece.count
                }
            }
            guard Data(hasher.finalize()) == digest else { throw BundleError.damaged }
            return data
        }

        /// Without the file's own position, so that several can read at a time.
        private static func read(_ count: Int, at offset: Int, from file: FileHandle) throws -> Data {
            guard count > 0 else { return Data() }
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { buffer in
                var done = 0
                while done < count {
                    let read = pread(file.fileDescriptor, buffer.baseAddress! + done, count - done, off_t(offset + done))
                    if read < 0, errno == EINTR { continue }
                    guard read >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    // Shorter than a moment ago.
                    guard read > 0 else { throw BundleError.incomplete }
                    done += read
                }
            }
            return data
        }
    }
}

// MARK: - Numbers

nonisolated private extension Data {
    mutating func append(littleEndian value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    /// - Parameter position: counted from the beginning of this data, whatever its indices are.
    func littleEndian<Number: FixedWidthInteger>(_ type: Number.Type, at position: Int) -> Number {
        withUnsafeBytes { Number(littleEndian: $0.loadUnaligned(fromByteOffset: position, as: type)) }
    }
}

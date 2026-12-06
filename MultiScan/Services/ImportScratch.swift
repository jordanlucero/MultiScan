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
//
//  Both fall back to plain bytes in memory — the scratch file can't be written, the address space for another mapping has run out — because an import must not fail over a missing optimization.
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

        let scratch = scratchURL()
        do {
            try FileManager.default.copyItem(at: source, to: scratch)
            defer { try? FileManager.default.removeItem(at: scratch) }
            return try Data(contentsOf: scratch, options: .alwaysMapped)
        } catch {
            try? FileManager.default.removeItem(at: scratch)
            return try Data(contentsOf: source)
        }
    }

    /// `data`, moved out of the heap into a mapped, already-unlinked scratch file. Returns `data` itself when it is too small to be worth a file, or when that can't be done.
    static func spilled(_ data: Data) -> Data {
        guard data.count >= minimumSpillSize else { return data }
        let scratch = scratchURL()
        do {
            try data.write(to: scratch)
            defer { try? FileManager.default.removeItem(at: scratch) }
            return try Data(contentsOf: scratch, options: .alwaysMapped)
        } catch {
            try? FileManager.default.removeItem(at: scratch)
            return data
        }
    }

    private static func scratchURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "ImportScratch-\(UUID().uuidString)", directoryHint: .notDirectory)
    }

    /// Below this a mapping saves nothing (mappings are whole pages) and costs a file.
    private static let minimumSpillSize = 256 * 1024
}

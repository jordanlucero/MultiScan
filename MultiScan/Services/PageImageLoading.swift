//
//  PageImageLoading.swift
//  MultiScan
//
//  Getting a page's picture out of the store and decoded, for whatever shows or reads one page after another: the bytes through a short-lived context (`Page.loadImageSource`), then the decode, one at a time (`PageImageDecoder`). And putting a smaller one in its place the same way (`optimizeStoredImage`).
//
//  ## Why not `Page.imageSource`
//  It is right about *which* bytes (the page's own, or those of the scan it shares), and both ways go through it. But it reads them on the page object at hand, and the pages of an open project live as long as the project is open:
//  - **The bytes stay.** Once read, an image is part of its page object until that goes. Sixty pages of 8 MB looked at in turn left 480 MB in use, and neither saving nor waiting gave any of it back; through a context of their own they left 12.
//  - **It can crash.** The object remembers which file its image is in. When another device has replaced the image since (Optimize Images, a scan separated or rejoined) that file is gone, and reading it raises an exception that ends the app. A context made for the one read looks the page up as it is now.
//
//  Code that changes a page's image, or counts its bytes, has to use the page object. When it does so after a wait, it calls `refetch()` first, which makes the object look for the file that is there now.
//

import CoreGraphics
import Foundation
import SwiftData

nonisolated extension Page {
    /// The bytes this page draws from and the part of them it shows, read off the main actor and without leaving them attached to the page. `nil` when there is no image (it may not have arrived from iCloud yet) or the page is gone.
    ///
    /// The page may be deleted while this waits: check it before touching it again.
    func loadImageSource() async -> PageImageSource? {
        guard isLive, let container = modelContext?.container else { return nil }
        // Never saved, so no other context can see it. (A saved page's image is always found in the store. Its *crop* may be ahead of what is saved, while the picture is the same one: it moves between page and scan, and is re-encoded, but not changed.)
        guard persistentModelID.storeIdentifier != nil else { return imageSource }
        let crop = imageCrop
        guard let (data, isCutOut) = await Self.imageData(ofPage: persistentModelID, in: container) else { return nil }
        return PageImageSource(data: data, crop: isCutOut ? nil : crop)
    }

    /// The whole scan a page shows, also where the page is one half of it with a picture of its own (`isCutOut`). `nil` when the scan isn't on this device yet: that half is not the scan. Read like `loadImageSource()`.
    func loadWholeScan() async -> Data? {
        guard isLive, let container = modelContext?.container else { return nil }
        guard persistentModelID.storeIdentifier != nil else { return wholeScanData }
        return await Self.wholeScan(ofPage: persistentModelID, in: container)
    }

    /// - Returns: also whether the picture is the page's half by itself. Said by the row it came from, and not by the page at hand: with a separation that isn't saved yet the store still has the whole scan, and the crop is needed.
    @concurrent
    private static func imageData(ofPage id: PersistentIdentifier, in container: ModelContainer) async -> (data: Data, isCutOut: Bool)? {
        let context = ModelContext(container)
        guard let page = storedPage(id, in: context), let data = page.sourceImageData else { return nil }
        return (data, page.isCutOut)
    }

    @concurrent
    private static func wholeScan(ofPage id: PersistentIdentifier, in container: ModelContainer) async -> Data? {
        let context = ModelContext(container)
        return storedPage(id, in: context)?.wholeScanData
    }

    private var wholeScanData: Data? {
        sharedScan?.imageData ?? (isCutOut ? nil : imageData)
    }

    private static func storedPage(_ id: PersistentIdentifier, in context: ModelContext) -> Page? {
        var descriptor = FetchDescriptor<Page>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }
}

nonisolated extension PersistentModel {
    /// Has the context look this model's row up again, so that the object finds its image where another context or device has put it since. Changes not saved yet are kept. See the top of the file for when it is needed.
    func refetch() {
        guard let modelContext, !persistentModelID.isTemporary else { return }
        let id = persistentModelID
        var descriptor = FetchDescriptor<Self>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        _ = try? modelContext.fetch(descriptor)
    }
}

// MARK: - Optimize Images

/// A model that stores a scan: a page, or what two separated pages share.
nonisolated protocol ScanStoring: PersistentModel {
    var imageData: Data? { get set }
}
nonisolated extension Page: ScanStoring {}
nonisolated extension SharedScan: ScanStoring {}

extension ScanStoring {
    /// Re-encodes the stored image as HEIC and keeps that when it is a good deal smaller (`isWorthReplacing`). For the main context. The original is gone afterwards, here and on the user's other devices.
    ///
    /// Both the reading and the writing go through contexts of their own: written on this object, the new image would stay attached to it like one that was read (see the top of the file). It is saved at once, in the turn in which the stored image is found to be still the one that was re-encoded; the project stays usable during the encoding, and a scan can be separated or rejoined, or the page deleted.
    /// - Parameter hasRoom: whether the disk has room for that many bytes more. Tests pass their own answer.
    /// - Returns: by how many bytes the stored image shrank; 0 when it was left alone, also for want of room to write the new one.
    func optimizeStoredImage(hasRoom: (ModelContext, Int) -> Bool = { $0.hasRoom(forBytes: $1) }) async -> Int64 {
        guard isLive, let container = modelContext?.container else { return 0 }
        let id = persistentModelID
        guard let smaller = await Self.smallerImage(of: id, in: container), isLive, AppModelContainer.isStoreUsable else { return 0 }

        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Self>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        guard let stored = try? context.fetch(descriptor).first, stored.imageData?.count == smaller.originalCount else { return 0 }
        // The new file is written while the old one is still there, and people optimize when the disk is nearly full.
        guard hasRoom(context, smaller.data.count) else { return 0 }
        stored.imageData = smaller.data
        guard (try? context.save()) != nil else { return 0 }
        refetch()
        return Int64(smaller.originalCount - smaller.data.count)
    }

    @concurrent
    private nonisolated static func smallerImage(of id: PersistentIdentifier, in container: ModelContainer) async -> (data: Data, originalCount: Int)? {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Self>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        guard let original = try? context.fetch(descriptor).first?.imageData,
              let data = PlatformImage.heicReencoding(original), isWorthReplacing(byteCount: original.count, with: data.count) else { return nil }
        return (data, original.count)
    }

    /// A tenth smaller at least. An image that has been through this once comes out about a percent smaller each time it is encoded again, so "smaller" alone let every further Optimize Images take a little more of its quality, and sent every scan through iCloud again. (Going by the format instead would leave out the photos of an iPhone: they are HEIC too, and come out at about half.)
    nonisolated static func isWorthReplacing(byteCount: Int, with newByteCount: Int) -> Bool {
        newByteCount * 10 <= byteCount * 9
    }
}

// MARK: - Decoding

/// Decodes the pictures the viewers show, off the main actor and **one at a time**.
///
/// A decode can't be stopped once it runs. Turning pages quickly asks for a picture per page passed; side by side, they were all decoded in full — several scans' worth of memory, and blocking calls on as many threads of the cooperative pool (see `ThumbnailCache.decode`) — while the page someone stopped at waited behind them. In a queue, those already left behind are skipped.
actor PageImageDecoder {
    nonisolated static let shared = PageImageDecoder()

    /// What `decode` returns; `nil` too when the task that asked was cancelled before its turn came.
    func picture(_ decode: @Sendable () -> CGImage?) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return decode()
    }
}

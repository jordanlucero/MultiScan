//
//  PageImageLoadingTests.swift
//  MultiScanTests
//
//  Reading a page's image through a context of its own (`Page.loadImageSource`): it finds what `Page.imageSource` finds, and what another device has put in its place since. The memory it saves was measured outside the app. The exception it avoids takes a store on disk, which the last tests make.
//

import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Loading page images")
@MainActor
struct PageImageLoadingTests {
    @Test func findsAPagesOwnImageAndASharedScans() async throws {
        let container = Fixtures.container()
        let context = container.mainContext
        let document = Fixtures.makeScannedProject(imageData: Data([1, 2, 3]), extraPages: ["no image", "half of a scan"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        let scan = SharedScan(imageData: Data([4, 5]), originalFileName: "scan.jpg", document: document)
        context.insert(scan)
        pages[2].sharedScan = scan
        pages[2].imageCrop = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        try context.save()

        let own = try #require(await pages[0].loadImageSource())
        #expect(own.data == Data([1, 2, 3]) && own.crop == nil)
        #expect(await pages[1].loadImageSource() == nil)
        let half = try #require(await pages[2].loadImageSource())
        #expect(half.data == Data([4, 5]) && half.crop == CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
    }

    @Test func findsWhatAnotherContextPutInItsPlace() async throws {
        let container = Fixtures.container()
        let document = Fixtures.makeScannedProject(imageData: Data([1]), in: container.mainContext)
        let page = try #require(document.unwrappedPages.first)

        let elsewhere = ModelContext(container)
        let copy = try #require(elsewhere.fetch(FetchDescriptor<Page>()).first)
        let scan = SharedScan(imageData: Data([2, 2]), originalFileName: nil, document: copy.document)
        elsewhere.insert(scan)
        copy.imageData = nil
        copy.sharedScan = scan
        try elsewhere.save()
        #expect(await page.loadImageSource()?.data == Data([2, 2]))

        elsewhere.delete(copy)
        try elsewhere.save()
        #expect(await page.loadImageSource() == nil)
    }

    @Test func aPageThatWasNeverSavedHasItsImageToo() async throws {
        let container = Fixtures.container()
        let context = container.mainContext
        context.autosaveEnabled = false
        let page = Page(pageNumber: 1, text: "", imageData: Data([7]), originalFileName: "new.jpg")
        context.insert(page)
        #expect(await page.loadImageSource()?.data == Data([7]))
    }

    @Test func aDecodeNobodyWaitsForAnyMoreIsSkipped() async {
        let decoded = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PageImageDecoder.shared.picture {
                Issue.record("Decoded for a page already left behind")
                return nil
            }
        }.value
        #expect(decoded == nil)
    }

    // MARK: With a store on disk

    /// A saved project of one page, in a store that keeps large images in files, as the app's does.
    private func projectOnDisk(imageData: Data) throws -> (folder: URL, container: ModelContainer, page: Page) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PageImageLoadingTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let container = try ModelContainer(for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self, configurations: ModelConfiguration(url: folder.appending(path: "test.store"), cloudKitDatabase: .none))
        let document = Fixtures.makeScannedProject(imageData: imageData, in: ModelContext(container))
        try document.modelContext?.save()
        let page = try #require(container.mainContext.fetch(FetchDescriptor<Page>()).first)
        return (folder, container, page)
    }

    /// A picture of noise, which takes far more room as a JPEG of the highest quality than as HEIC.
    private func largeJPEG() throws -> Data {
        var generator = SystemRandomNumberGenerator()
        let side = 1024
        var pixels = (0..<side * side).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let image = try #require(CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage())
        return try #require(PlatformImage.encode(image, as: .jpeg, quality: 1))
    }

    @Test func optimizingReplacesTheStoredImageAndLeavesThePageReadable() async throws {
        let original = try largeJPEG()
        let (folder, container, page) = try projectOnDisk(imageData: original)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Typed and not saved yet: optimizing goes around it.
        page.plainText = "typed meanwhile"

        let saved = await page.optimizeStoredImage()
        #expect(saved > 0)
        let stored = try #require(ModelContext(container).fetch(FetchDescriptor<Page>()).first?.imageData)
        #expect(stored.count == original.count - Int(saved))
        // Without another look at the row, the page object would ask for the file that is gone.
        #expect(page.imageData == stored)
        #expect(page.plainText == "typed meanwhile")
    }

    /// Core Data ends the app when it can't write an image's file, so nothing may be tried.
    @Test func optimizingLeavesTheImageAloneWhenTheDiskIsFull() async throws {
        let original = try largeJPEG()
        let (folder, container, page) = try projectOnDisk(imageData: original)
        defer { try? FileManager.default.removeItem(at: folder) }

        var bytesAskedFor = 0
        let saved = await page.optimizeStoredImage { _, bytes in
            bytesAskedFor = bytes
            return false
        }
        #expect(saved == 0)
        #expect(bytesAskedFor > 0 && bytesAskedFor < original.count)
        #expect(try ModelContext(container).fetch(FetchDescriptor<Page>()).first?.imageData == original)
    }

    @Test func aPageFindsTheImageAnotherDevicePutInItsPlace() async throws {
        let (folder, container, page) = try projectOnDisk(imageData: Data(repeating: 1, count: 2_000_000))
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(page.plainText == "placeholder")

        let elsewhere = ModelContext(container)
        let copy = try #require(elsewhere.fetch(FetchDescriptor<Page>()).first)
        copy.imageData = Data(repeating: 2, count: 1_500_000)
        try elsewhere.save()

        #expect(await page.loadImageSource()?.data.count == 1_500_000)
        page.refetch()
        #expect(page.imageData?.count == 1_500_000)
    }
}

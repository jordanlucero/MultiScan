//
//  PictureLocationTests.swift
//  MultiScanTests
//
//  That a picture loses where it was taken, and nothing else, on its way into a project bundle (PictureLocation.swift).
//

import CoreGraphics
import Foundation
import ImageIO
import SwiftData
import Testing
import UniformTypeIdentifiers
@testable import MultiScan

@Suite("Picture location")
struct PictureLocationTests {
    private static func image() -> CGImage {
        let context = CGContext(data: nil, width: 160, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for index in 0..<60 {
            context.setFillColor(CGColor(red: CGFloat(index % 7) / 7, green: CGFloat(index % 5) / 5, blue: CGFloat(index % 11) / 11, alpha: 1))
            context.fill(CGRect(x: index * 37 % 160, y: index * 53 % 120, width: 30, height: 20))
        }
        return context.makeImage()!
    }

    /// A photo as a phone takes it, lying on its side.
    private static func photo(_ type: UTType, count: Int = 1, hasLocation: Bool = true) -> Data {
        var properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:05 19:35:44", kCGImagePropertyExifOffsetTimeOriginal: "-06:00", kCGImagePropertyExifLensModel: "Back Camera"
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 17 Pro"] as [CFString: Any],
            kCGImagePropertyMakerAppleDictionary: ["33": 1.01, "48": 0.009] as [String: Any]
        ]
        if hasLocation {
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 41.8781, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 87.6298, kCGImagePropertyGPSLongitudeRef: "W", kCGImagePropertyGPSAltitude: 181.0
            ] as [CFString: Any]
            properties[kCGImagePropertyIPTCDictionary] = [
                kCGImagePropertyIPTCCity: "Chicago", kCGImagePropertyIPTCSubLocation: "Hyde Park", kCGImagePropertyIPTCCountryPrimaryLocationName: "United States", kCGImagePropertyIPTCCaptionAbstract: "A page"
            ] as [CFString: Any]
        }
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, count, nil)!
        for _ in 0..<count { CGImageDestinationAddImage(destination, image(), properties as CFDictionary) }
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private static func properties(of data: Data, at index: Int = 0) -> [CFString: Any] {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, index, nil) as? [CFString: Any] } ?? [:]
    }

    private static func pixels(of data: Data, at index: Int = 0) -> Data? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, index, nil)?.dataProvider?.data as Data? }
    }

    private static func hasLocation(_ data: Data, at index: Int = 0) -> Bool {
        let properties = properties(of: data, at: index)
        let words = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        let city = words?[kCGImagePropertyIPTCCity] as? String ?? ""
        let text = String(decoding: data, as: UTF8.self)
        return properties[kCGImagePropertyGPSDictionary] != nil || !city.allSatisfy(\.isWhitespace) || text.contains("Chicago") || text.contains("Hyde Park") || text.contains("exif:GPSL")
    }

    @Test(arguments: [UTType.jpeg, .heic, .png, .tiff])
    func onlyTheLocationGoes(type: UTType) throws {
        let photo = Self.photo(type)
        #expect(Self.hasLocation(photo))
        let result = try PictureLocation.removed(from: photo)
        #expect(!Self.hasLocation(result))
        #expect(Self.pixels(of: result) == Self.pixels(of: photo))
        #expect(CGImageSourceCreateWithData(result as CFData, nil).flatMap(CGImageSourceGetType) as String? == type.identifier)

        let (before, after) = (Self.properties(of: photo), Self.properties(of: result))
        #expect(after[kCGImagePropertyOrientation] as? Int == 6)
        let (exif, tiff) = (after[kCGImagePropertyExifDictionary] as? [CFString: Any], after[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:12:05 19:35:44")
        #expect(exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String == "-06:00")
        #expect(exif?[kCGImagePropertyExifLensModel] as? String == "Back Camera")
        #expect(tiff?[kCGImagePropertyTIFFModel] as? String == "iPhone 17 Pro")
        #expect((after[kCGImagePropertyMakerAppleDictionary] as? [String: Any])?.count == (before[kCGImagePropertyMakerAppleDictionary] as? [String: Any])?.count)
        // Once is enough.
        #expect(try PictureLocation.removed(from: result) == result)
    }

    @Test(arguments: [UTType.jpeg, .heic, .png, .tiff, .gif])
    func aPictureWithoutALocationIsNotTouched(type: UTType) throws {
        let photo = Self.photo(type, hasLocation: false)
        #expect(try PictureLocation.removed(from: photo) == photo)
    }

    @Test func whatIsNoPictureIsNotTouched() throws {
        for data in [Data(), Data([1, 2, 3]), Data("not a picture".utf8)] {
            #expect(try PictureLocation.removed(from: data) == data)
        }
    }

    /// Every page of a TIFF says where it was taken, and the file stays as long as it was: only the location is overwritten.
    @Test func eachPageOfATIFFLosesItInPlace() throws {
        let photo = Self.photo(.tiff, count: 3)
        let result = try PictureLocation.removed(from: photo)
        #expect(result.count == photo.count)
        for index in 0..<3 {
            #expect(!Self.hasLocation(result, at: index))
            #expect(Self.pixels(of: result, at: index) == Self.pixels(of: photo, at: index))
        }
    }

    /// What photo programs write: names of places in the XMP text, in one of its several forms, beside words that are to stay.
    @Test func placesInTheXMPTextOfATIFFAreBlanked() throws {
        let metadata = CGImageMetadataCreateMutable()
        for (path, value) in [("Iptc4xmpCore:Location", "Hyde Park"), ("photoshop:City", "Chicago"), ("xmp:Label", "Keep me"), ("exif:DateTimeOriginal", "2026-12-05T19:35:44")] {
            _ = CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFString)
        }
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(destination, Self.image(), metadata, nil)
        #expect(CGImageDestinationFinalize(destination))
        let photo = output as Data
        #expect(Self.hasLocation(photo))

        let result = try PictureLocation.removed(from: photo)
        #expect(result.count == photo.count)
        #expect(!Self.hasLocation(result))
        #expect(String(decoding: result, as: UTF8.self).contains("Keep me"))
        #expect(Self.pixels(of: result) == Self.pixels(of: photo))
    }

    /// The picture of a bundle can be anybody's file. Places and lengths in it can be anything.
    @Test func aDamagedTIFFDoesNoHarm() {
        let photo = Self.photo(.tiff)
        var random = SystemRandomNumberGenerator()
        // The directories are at one end of the file or the other.
        let places = Array(0..<64) + Array((photo.count - 2_500)..<photo.count)
        for _ in 0..<400 {
            var damaged = photo
            for _ in 0..<Int.random(in: 1...12, using: &random) { damaged[places.randomElement(using: &random)!] = [0, 1, 0x7F, 0x80, 0xFF, .random(in: 0...255)].randomElement()! }
            let result = TIFFLocation.blanked(in: damaged)
            #expect(result == nil || result?.count == damaged.count)
        }
        for length in [0, 3, 7, 8, 9, 200] { _ = TIFFLocation.blanked(in: photo.prefix(length)) }
        // One directory that leads to itself.
        _ = TIFFLocation.blanked(in: Data([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0, 0, 0, 8, 0, 0, 0]))
    }

    @Test func aBundleSaysNothingAboutWhereAndTheLibraryKeepsIt() async throws {
        let context = AppModelContainer.shared.mainContext
        let photo = Self.photo(.heic)
        let document = Fixtures.makeScannedProject(imageData: photo, in: context)
        let page = try #require(document.unwrappedPages.first)
        let scan = SharedScan(imageData: Self.photo(.jpeg), originalFileName: "spread.jpg", document: document)
        context.insert(scan)
        for number in 2...3 {
            let half = Page(pageNumber: number, text: "Half", imageData: nil)
            half.splitPosition = number - 1
            half.document = document
            half.sharedScan = scan
            document.pages?.append(half)
        }
        document.totalPages = 3
        let capture = PageCapture(page: page, imageData: Self.photo(.jpeg), thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1), pixelSize: .zero)
        context.insert(capture)
        page.captures?.append(capture)
        try context.save()

        let folder = ImportScratch.unusedURL()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Where.\(ProjectBundle.fileExtension)")
        let source = try ProjectBundleSource(document)
        try source.write(to: url)
        // The size in the menu is that of what is written.
        #expect(try await source.measure() == Data(contentsOf: url).count)

        let batch = try await BundledProject.open(url).batch(from: 0, having: [])
        let pictures = [batch.pages[0].imageData, batch.scans[0]?.imageData, batch.pages[0].captures.first?.imageData].compactMap(\.self)
        #expect(pictures.count == 3)
        for picture in pictures {
            #expect(!Self.hasLocation(picture))
            #expect((Self.properties(of: picture)[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String == "iPhone 17 Pro")
        }
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("Chicago"))
        #expect(page.imageData == photo)
        #expect(Self.hasLocation(photo))
    }
}

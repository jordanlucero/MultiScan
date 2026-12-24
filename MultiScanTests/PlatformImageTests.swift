//
//  PlatformImageTests.swift
//  MultiScanTests
//

import CoreGraphics
import CoreImage
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import MultiScan

@Suite("Platform image")
struct PlatformImageTests {
    @Test func aPagesRotationTurnsItsThumbnailClockwise() {
        #expect([0, 90, 180, 270, 360, -90].map(PlatformImage.imageOrientation(rotation:)) == [.up, .right, .down, .left, .up, .left])
    }

    /// A solid 100×50 image.
    private func makeImage() throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 100, height: 50, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 50))
        return try #require(context.makeImage())
    }

    private func decode(_ data: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    @Test func encodesAndDecodesJPEG() throws {
        let jpeg = try #require(PlatformImage.encode(try makeImage(), as: .jpeg, quality: 0.8))
        let decoded = try decode(jpeg)
        #expect(decoded.width == 100)
        #expect(decoded.height == 50)
    }

    @Test func thumbnailsRespectMaxPixelSize() throws {
        let jpeg = try #require(PlatformImage.encode(try makeImage(), as: .jpeg, quality: 0.8))
        let thumbnail = try #require(PlatformImage.thumbnailData(from: jpeg, maxPixelSize: 20, as: .jpeg, quality: 0.5))
        let decoded = try decode(thumbnail)
        #expect(max(decoded.width, decoded.height) <= 20)
        #expect(PlatformImage.thumbnailData(from: nil, maxPixelSize: 20, as: .jpeg, quality: 0.5) == nil)
    }

    @Test func processedImageAppliesRotation() throws {
        let jpeg = try #require(PlatformImage.encode(try makeImage(), as: .jpeg, quality: 0.8))

        let upright = try #require(PlatformImage.processedCGImage(from: jpeg))
        #expect(upright.width == 100 && upright.height == 50)

        let rotated = try #require(PlatformImage.processedCGImage(from: jpeg, userRotation: 90))
        #expect(rotated.width == 50 && rotated.height == 100)

        let adjusted = try #require(PlatformImage.processedCGImage(from: jpeg, increaseContrast: true, increaseBlackPoint: true))
        #expect(adjusted.width == 100 && adjusted.height == 50)

        #expect(PlatformImage.processedCGImage(from: Data("not an image".utf8)) == nil)
    }

    // MARK: What a picture looks like once processed

    /// Four quarters: red and green over blue and white.
    private func fourColors(width: Int = 120, height: Int = 80) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let colors = [[1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 1, 1]].map { CGColor(srgbRed: $0[0], green: $0[1], blue: $0[2], alpha: 1) }
        return try quarters(colors, in: space, bits: 8, info: CGImageAlphaInfo.noneSkipLast.rawValue, width: width, height: height)
    }

    /// Four quarters, one color each: top left, top right, bottom left, bottom right.
    private func quarters(_ colors: [CGColor], in space: CGColorSpace, bits: Int, info: UInt32, width: Int = 120, height: Int = 80) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space, bitmapInfo: info))
        for (index, color) in colors.enumerated() {
            context.setFillColor(color)
            context.fill(CGRect(x: index % 2 * width / 2, y: index < 2 ? height / 2 : 0, width: width / 2, height: height / 2))
        }
        return try #require(context.makeImage())
    }

    private func file(_ image: CGImage, as type: UTType, exifOrientation: Int = 1) throws -> Data {
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: exifOrientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// The color (red, green, blue in `space`) in the middle of each quarter, in the order of `quarters`.
    private func colors(of image: CGImage, in space: CFString = CGColorSpace.sRGB) throws -> [[Int]] {
        let side = 40
        let colorSpace = try #require(CGColorSpace(name: space))
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return [(10, 10), (30, 10), (10, 30), (30, 30)].map { x, y in
            (0..<3).map { Int(bytes[(y * side + x) * 4 + $0]) }
        }
    }

    private func shown(_ data: Data, crop: CGRect? = nil, rotation: Int) throws -> [[Int]] {
        let image = try #require(PlatformImage.processedCGImage(from: data, crop: crop, userRotation: rotation))
        return try colors(of: image)
    }

    @Test("The user's turn is clockwise whatever the EXIF orientation is, mirrored ones included", arguments: 1...8)
    func turnsClockwise(exifOrientation: Int) throws {
        let data = try file(try fourColors(), as: .tiff, exifOrientation: exifOrientation)
        let upright = try shown(data, rotation: 0)
        // Clockwise: what was at the bottom left is at the top left.
        let turned = try shown(data, rotation: 90)
        #expect(turned == [upright[2], upright[0], upright[3], upright[1]])
        // The recognizers read the page the same way up, and so does a page that shows only a part of a scan.
        let read = try #require(PlatformImage.recognitionImage(from: PageImageSource(data: data, crop: nil), userRotation: 90))
        #expect(try colors(of: read) == turned)
        #expect(try shown(data, crop: CGRect(x: 0, y: 0, width: 1, height: 1), rotation: 90) == turned)
        // And as the file says: 2 is mirrored left to right.
        if exifOrientation == 2 { #expect(upright == [[0, 255, 0], [255, 0, 0], [255, 255, 255], [0, 0, 255]]) }
    }

    @Test("A scan that isn't 8-bit RGB can be turned, cut, adjusted and seen at an angle", arguments: [
        (CGColorSpace.genericGrayGamma2_2 as String, 16), (CGColorSpace.genericGrayGamma2_2 as String, 8),
        (CGColorSpace.genericCMYK as String, 16), (CGColorSpace.genericCMYK as String, 8), (CGColorSpace.sRGB as String, 16)
    ])
    func anyScanCanBeProcessed(space name: String, bits: Int) throws {
        let space = try #require(CGColorSpace(name: name as CFString))
        let shades = [0.2, 0.4, 0.6, 1].map { CGColor(gray: $0, alpha: 1) }
        let alpha: CGImageAlphaInfo = space.model == .rgb ? .noneSkipLast : .none
        let image = try quarters(shades, in: space, bits: bits, info: alpha.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0))
        let data = try file(image, as: .tiff)

        let plain = try #require(PlatformImage.processedCGImage(from: data))
        let shown = try colors(of: plain)
        let turned = try #require(PlatformImage.processedCGImage(from: data, userRotation: 90))
        #expect(turned.width == 80 && turned.height == 120)
        for (a, b) in zip(try colors(of: turned), [shown[2], shown[0], shown[3], shown[1]]) {
            #expect(zip(a, b).allSatisfy { abs($0 - $1) <= 2 })
        }
        let right = try #require(PlatformImage.processedCGImage(from: data, crop: CGRect(x: 0.5, y: 0, width: 0.5, height: 1)))
        #expect(right.width == 60 && right.height == 80)
        // The right half, and not an empty bitmap of its size.
        for (a, b) in zip(try colors(of: right), [shown[1], shown[1], shown[3], shown[3]]) {
            #expect(zip(a, b).allSatisfy { abs($0 - $1) <= 2 })
        }
        #expect(PlatformImage.processedCGImage(from: data, increaseContrast: true) != nil)
        #expect(PictureWarp(straighten: 5).applied(to: plain) != nil)
        #expect(PlatformImage.recognitionImage(from: PageImageSource(data: data, crop: nil), userRotation: 270) != nil)
    }

    @Test func aTurnedDisplayP3PictureKeepsItsColors() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let red = try #require(CGColor(colorSpace: space, components: [1, 0, 0, 1]))
        let data = try file(try quarters([red, red, red, red], in: space, bits: 8, info: CGImageAlphaInfo.noneSkipLast.rawValue), as: .png)
        let turned = try #require(PlatformImage.processedCGImage(from: data, userRotation: 90))
        // Clipped to sRGB it was 234, 51, 35.
        #expect(try colors(of: turned, in: CGColorSpace.displayP3)[0] == [255, 0, 0])
    }

    // MARK: Size

    @Test func aPictureWithMorePixelsThanAskedForIsScaledDownAndNoOtherIs() throws {
        let image = try fourColors(width: 1200, height: 800)
        let data = try file(image, as: .tiff, exifOrientation: 6)

        let whole = try #require(PlatformImage.decoded(data, maximumPixels: 1200 * 800))
        #expect(whole.image.width == 800 && whole.image.height == 1200 && whole.orientation == .up)
        // As stored, with the turn left to do.
        let stored = try #require(PlatformImage.decoded(data, maximumPixels: 10_000_000, turnedUpright: false))
        #expect(stored.image.width == 1200 && stored.image.height == 800 && stored.orientation == .right)

        // A quarter of the pixels: half as long each way, and everything where it was.
        let bounded = try #require(PlatformImage.decoded(data, maximumPixels: 1200 * 800 / 4))
        #expect(bounded.image.width == 400 && bounded.image.height == 600)
        #expect(try colors(of: bounded.image) == colors(of: whole.image))
    }

    @Test func aLongPictureIsDecodedAtItsFullLength() throws {
        // Not given a size, the decoder stops at 10,000 pixels.
        let image = try fourColors(width: 40, height: 12_000)
        let data = try file(image, as: .png)
        #expect(PlatformImage.processedCGImage(from: data)?.height == 12_000)
        #expect(PlatformImage.recognitionImage(from: PageImageSource(data: data, crop: nil), userRotation: 0)?.height == 12_000)
    }

    // MARK: Re-encoding

    @Test func optimizingAPhotoKeepsItsHDR() throws {
        let base = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 256, height: 256))
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let extended = try #require(CGColorSpace(name: CGColorSpace.extendedSRGB))
        let bright = try #require(CIColor(red: 3, green: 3, blue: 3, colorSpace: extended))
        let hdr = CIImage(color: bright).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 256)).composited(over: base)
        let photo = try #require(CIContext().jpegRepresentation(of: base, colorSpace: space, options: [.hdrImage: hdr]))
        let before = try #require(PlatformImage.processedCGImage(from: photo))
        try #require(before.contentHeadroom > 1)

        let optimized = try #require(PlatformImage.heicReencoding(photo))
        let after = try #require(PlatformImage.processedCGImage(from: optimized))
        #expect(abs(after.contentHeadroom - before.contentHeadroom) < 0.1)
        let turned = try #require(PlatformImage.processedCGImage(from: optimized, userRotation: 90))
        #expect(turned.contentHeadroom > 1)
    }
}

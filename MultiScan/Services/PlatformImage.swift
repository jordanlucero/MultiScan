//
//  PlatformImage.swift
//  MultiScan
//
//  Cross-platform image decoding and encoding on CGImage/ImageIO — the one place that knows about EXIF orientation, HEIC/JPEG encoding, and thumbnail generation.
//  `nonisolated`: called from the main actor (thumbnails), `@concurrent` work (OCR, PDF rendering, the viewer decode), and `ProjectStore`.
//
//  ## A stored picture becomes a bitmap in one place
//  `decoded(_:maximumPixels:…)` decodes every page picture, for the viewer and for the recognizers. It is `CGImageSourceCreateThumbnailAtIndex` at the picture's full size, not `CGImageSourceCreateImageAtIndex`, because that one:
//  - **is finished when it returns.** The other gives an image that is decoded when it is first drawn — on the main actor, for the viewer — and again for every reader: a color TIFF of an A4 page at 600 dpi, LZW-compressed, took Vision 7 s instead of 0.7, and 5 s to draw once it was rotated. Asking for the pixels at once (`kCGImageSourceShouldCacheImmediately`) didn't change that for `CreateImageAtIndex`.
//  - **can be told how large.** Pictures of any size may be imported, and are stored as they came. What is bounded is the bitmap (`displayPixels`, `recognitionPixels`), and asked for smaller, a 200-megapixel photo never takes up its full size in memory either (HEIC: 0.35 GB instead of 1.6).
//  - keeps what the other keeps — the color space, 16 bits, HDR — and can turn the picture upright on the way.
//  Everything measured on a bitmap is a fraction of it (0…1), so a smaller one changes nothing about where things are.
//
//  ## And is rendered in one place
//  `rendered(_:from:like:)` ends every Core Image chain, `PictureWarp`'s too.
//

import SwiftUI
import SwiftData
import CoreGraphics
import CoreImage
import CoreVideo
import ImageIO
import VideoToolbox
import UniformTypeIdentifiers

nonisolated enum PlatformImage {

    // MARK: - The user's rotation

    /// A page's user rotation (degrees clockwise) as the orientation SwiftUI draws its thumbnail in. Thumbnails are stored upright, so there is no EXIF orientation to add.
    static func imageOrientation(rotation: Int) -> Image.Orientation {
        [.up, .right, .down, .left][quarterTurns(rotation)]
    }

    /// The same for a bitmap that is already upright.
    private static func orientation(rotation: Int) -> CGImagePropertyOrientation {
        [.up, .right, .down, .left][quarterTurns(rotation)]
    }

    /// 0…3, whatever multiple of 90 `degrees` is.
    private static func quarterTurns(_ degrees: Int) -> Int {
        ((degrees % 360) + 360) % 360 / 90
    }

    // MARK: - Capture date

    /// When the picture was taken, from the file's own metadata: EXIF `DateTimeOriginal` (with its sub-seconds and UTC offset when the camera wrote them), else `DateTimeDigitized`, else TIFF `DateTime`. `nil` when the file says none of these. Reads the header only — nothing is decoded.
    /// This is what orders photos picked from Photos: the private picker gives no library access, so the asset's creation date isn't available — but the file carries it.
    static func captureDate(of data: Data) -> Date? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]

        let stamped: (stamp: String, subseconds: String?, offset: String?)? =
            if let stamp = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                (stamp, exif[kCGImagePropertyExifSubsecTimeOriginal] as? String, exif[kCGImagePropertyExifOffsetTimeOriginal] as? String)
            } else if let stamp = exif[kCGImagePropertyExifDateTimeDigitized] as? String {
                (stamp, exif[kCGImagePropertyExifSubsecTimeDigitized] as? String, exif[kCGImagePropertyExifOffsetTimeDigitized] as? String)
            } else if let stamp = tiff[kCGImagePropertyTIFFDateTime] as? String {
                (stamp, exif[kCGImagePropertyExifSubsecTime] as? String, exif[kCGImagePropertyExifOffsetTime] as? String)
            } else {
                nil
            }
        guard let stamped else { return nil }
        return exifDate(stamped.stamp, subseconds: stamped.subseconds, offset: stamped.offset)
    }

    /// Parses an EXIF date ("2026:12:05 19:35:44"), its sub-second digits ("123" = 0.123 s), and its UTC offset ("-08:00"). Without an offset the time is local, as the camera wrote it.
    static func exifDate(_ stamp: String, subseconds: String?, offset: String?) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        let trimmedStamp = stamp.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        let date: Date?
        if let offset = offset?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)), !offset.isEmpty {
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ssxxx"
            date = formatter.date(from: trimmedStamp + offset)
        } else {
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            formatter.timeZone = .current
            date = formatter.date(from: trimmedStamp)
        }
        guard let date else { return nil }
        let digits = subseconds?.filter(\.isWholeNumber) ?? ""
        guard !digits.isEmpty, let fraction = Double("0." + digits) else { return date }
        return date.addingTimeInterval(fraction)
    }

    // MARK: - Decoding

    /// The largest bitmap a picture is decoded to for being shown, in pixels. Not a limit on what can be imported, and never a reason to refuse a picture: one with more pixels than this is shown scaled down.
    ///
    /// From the memory of the device, so that a larger one shows more. Showing a picture takes 13 to 25 bytes for each of its pixels at the worst moment (the decoder's copies and the rendered one; the most for HDR and for 16 bits per component), and a quarter of the memory is about half of what iOS lets an app use before ending it. That makes 53 megapixels with 4 GB — everything an iPhone's camera takes — and an A4 page at 1200 dpi whole with 12.
    ///
    /// Not from the memory free at the moment (`os_proc_available_memory`): the same page has to come out at the same size each time, because the viewer puts an adjusted picture in the place of the one before.
    static let displayPixels = Int(ProcessInfo.processInfo.physicalMemory / 4 / 20)

    /// The largest bitmap the recognizers are given, in pixels: an A4 page at about 650 dpi. Vision reads at a fixed working resolution and gains nothing from more. A number of pixels and not a longest side, which would leave a long, narrow scan too few across.
    static let recognitionPixels = min(40_000_000, displayPixels)

    /// A stored picture as a bitmap (`decoded`).
    struct DecodedPicture {
        let image: CGImage
        /// What is still to be applied to `image`: `.up` when it was turned while decoding.
        let orientation: CGImagePropertyOrientation
        /// Whether the decoder made the bitmap on a surface, which an image view shows without another copy (see `rendered`). HEIC is, and so is anything HDR.
        let isOnSurface: Bool
    }

    /// `data` decoded, at full size or — with more pixels than `maximumPixels` — scaled down to that. See the file comment. Blocking, and up to a second of work for the largest scans: not for the main actor.
    /// - Parameters:
    ///   - decodingHDR: HDR as HDR; otherwise it comes out tone-mapped.
    ///   - turnedUpright: Have the decoder apply the EXIF orientation. It costs nothing there, but an HDR picture turned by it loses what says how to tone-map it (its highlights then clip where it is shown in standard range), so the viewer's path turns the picture itself.
    static func decoded(
        _ data: Data,
        maximumPixels: Int,
        decodingHDR: Bool = false,
        turnedUpright: Bool = true
    ) -> DecodedPicture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double,
              width >= 1, height >= 1 else { return nil }
        let scale = min(1, (Double(maximumPixels) / (width * height)).squareRoot())
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: turnedUpright,
            kCGImageSourceShouldCacheImmediately: true,
            // Always given: left out, the longest side is held to 10,000 pixels. A picture is never enlarged to it.
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int((max(width, height) * scale).rounded(.down)))
        ]
        var image: CGImage?
        if decodingHDR {
            // SDR sources decode normally under this request. Without it is the fallback for any decoder that rejects it.
            options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            options[kCGImageSourceDecodeRequest] = nil
        }
        guard let image = image ?? CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:))
        let type = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
        return DecodedPicture(
            image: image,
            orientation: turnedUpright ? .up : orientation ?? .up,
            isOnSurface: type?.conforms(to: .heif) == true || type?.conforms(to: .heic) == true || image.contentHeadroom > 1
        )
    }

    /// The bitmap the recognizers read for a page: standard dynamic range, EXIF-upright, cut to the page's region of the scan, and turned by the user's rotation — i.e. the page as displayed, minus the display adjustments.
    static func recognitionImage(from source: PageImageSource, userRotation: Int) -> CGImage? {
        guard var image = decoded(source.data, maximumPixels: recognitionPixels)?.image else { return nil }
        // Transparent pixels have no color, and count as black: a wedge of it beside the text.
        if hasTransparency(image) { image = onWhite(image) ?? image }
        if let crop = source.crop, let region = cropped(image, to: crop) {
            image = region
        }
        return rotated(image, clockwise: userRotation) ?? image
    }

    // MARK: - Rendering

    /// Shared CIContext for image processing (thread-safe, reusable).
    private static let ciContext = CIContext()

    /// Renders the part `region` of `image`, which was made from `source`, to a bitmap that is finished when this returns.
    ///
    /// - **Color**: the source's own space and depth where a bitmap can have them, so that a Display P3 picture keeps its colors and an HDR one its headroom (half floats). Anything that isn't RGB — grayscale, CMYK, a palette — becomes sRGB: Core Image renders nothing at all when a pixel format and a color space don't go together, which made "No Image" of every 16-bit grayscale scan that was rotated.
    /// - **Backed by a surface**: what an image view shows without another copy. From an ordinary bitmap that copy is made on the main actor, at the moment the picture is put up: 95 ms for 48 megapixels, 650 ms for a 16-bit A3 scan, against none (measured with an `NSImageView`). A picture larger than a surface can be gets the ordinary bitmap.
    static func rendered(_ image: CIImage, from region: CGRect, like source: CGImage) -> CGImage? {
        let region = region.integral
        guard region.width >= 1, region.height >= 1, !region.isInfinite else { return nil }
        let isDeep = source.bitsPerComponent > 8
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let colorSpace = source.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? sRGB

        if let onSurface = renderedOnSurface(image, from: region, isDeep: isDeep, colorSpace: colorSpace) { return onSurface }
        return ciContext.createCGImage(image, from: region, format: isDeep ? .RGBAh : .RGBA8, colorSpace: colorSpace, deferred: false)
    }

    /// `nil` when there can be no surface of that size, or the rendering failed.
    private static func renderedOnSurface(_ image: CIImage, from region: CGRect, isDeep: Bool, colorSpace: CGColorSpace) -> CGImage? {
        guard max(region.width, region.height) <= 16_384 else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, Int(region.width), Int(region.height),
            isDeep ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &buffer
        )
        guard let buffer else { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        let destination = CIRenderDestination(pixelBuffer: buffer)
        destination.colorSpace = colorSpace
        // As a task, and not `render(_:to:)`: that one doesn't say whether it worked, and an empty page would be shown for the picture.
        guard let task = try? ciContext.startTask(toRender: image, from: region, to: destination, at: .zero),
              (try? task.waitUntilCompleted()) != nil else { return nil }
        var result: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &result)
        return result
    }

    // MARK: - Processed CGImage for Platform Views

    /// A page's picture as it is displayed — upright, cut to the page's part of the scan, turned by the user's rotation, adjusted — ready for UIImageView / NSImageView, with nothing left to do when it is drawn. Off the main actor (`PageImageDecoder` for the viewer).
    /// - Parameters:
    ///   - data: Image data in any system-supported format
    ///   - crop: The region of the EXIF-upright image to show (normalized 0…1, upper-left origin), applied *before* `userRotation` — a page Smart Separate split off a two-page scan shows only its half (`Page.imageCrop`). `nil` shows the whole image.
    ///   - userRotation: User-applied rotation in degrees (0, 90, 180, 270)
    ///   - increaseContrast: Whether to apply contrast boost (matches SwiftUI .contrast(1.3))
    ///   - increaseBlackPoint: Whether to apply brightness reduction (matches SwiftUI .brightness(-0.1))
    /// - Returns: The picture, or nil if decoding fails. Whether HDR actually *displays* is controlled at the view layer via preferredImageDynamicRange (see ZoomableImageView).
    static func processedCGImage(
        from data: Data,
        crop: CGRect? = nil,
        userRotation: Int = 0,
        increaseContrast: Bool = false,
        increaseBlackPoint: Bool = false
    ) -> CGImage? {
        // What the decoder and Core Image leave behind is as large as the picture: let go of it here, not when the thread's next event comes round.
        autoreleasepool {
            guard let picture = decoded(data, maximumPixels: displayPixels, decodingHDR: true, turnedUpright: false) else { return nil }
            let rotation = orientation(rotation: userRotation)

            // Shown as it is, and ready to be: rendering it again would only double the memory. This is a page of a PDF, and most photos.
            if picture.isOnSurface, picture.orientation == .up, crop == nil, rotation == .up, !increaseContrast, !increaseBlackPoint {
                return picture.image
            }

            // Upright, then the crop, then the user's rotation, then the adjustments. In that order whatever is asked for: the crop is defined on the upright picture, and the user turns what they see — a picture stored mirrored turns the wrong way when the two rotations are added up first.
            var ciImage = CIImage(cgImage: picture.image).oriented(picture.orientation)
            if let crop {
                let extent = ciImage.extent
                // Core Image's origin is lower-left; the stored crop's is upper-left.
                let region = CGRect(
                    x: crop.minX * extent.width,
                    y: (1 - crop.maxY) * extent.height,
                    width: crop.width * extent.width,
                    height: crop.height * extent.height
                ).offsetBy(dx: extent.minX, dy: extent.minY).integral.intersection(extent)
                if region.width >= 1, region.height >= 1 {
                    ciImage = ciImage.cropped(to: region)
                }
            }
            if rotation != .up {
                ciImage = ciImage.oriented(rotation)
            }

            if increaseContrast || increaseBlackPoint {
                if let filter = CIFilter(name: "CIColorControls") {
                    filter.setValue(ciImage, forKey: kCIInputImageKey)
                    if increaseContrast {
                        filter.setValue(1.3, forKey: kCIInputContrastKey)
                    }
                    if increaseBlackPoint {
                        filter.setValue(-0.1, forKey: kCIInputBrightnessKey)
                    }
                    if let output = filter.outputImage {
                        ciImage = output
                    }
                }
            }
            return rendered(ciImage, from: ciImage.extent, like: picture.image)
        }
    }

    /// Convenience for a page's image source (bytes + crop).
    static func processedCGImage(
        from source: PageImageSource,
        userRotation: Int = 0,
        increaseContrast: Bool = false,
        increaseBlackPoint: Bool = false
    ) -> CGImage? {
        processedCGImage(
            from: source.data,
            crop: source.crop,
            userRotation: userRotation,
            increaseContrast: increaseContrast,
            increaseBlackPoint: increaseBlackPoint
        )
    }

    // MARK: - Geometry on decoded images

    /// Crops `image` to a normalized (0…1, upper-left origin) rectangle. `nil` when the region is degenerate.
    static func cropped(_ image: CGImage, to normalizedRect: CGRect) -> CGImage? {
        let size = CGSize(width: image.width, height: image.height)
        let rect = CGRect(
            x: normalizedRect.minX * size.width,
            y: normalizedRect.minY * size.height,
            width: normalizedRect.width * size.width,
            height: normalizedRect.height * size.height
        ).integral.intersection(CGRect(origin: .zero, size: size))
        guard rect.width > 8, rect.height > 8 else { return nil }
        return image.cropping(to: rect)
    }

    /// Whether `image` can have transparent pixels. (One that was rendered here says yes as well.)
    private static func hasTransparency(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    /// `image` on a white sheet, for whoever has no use for transparent pixels: the recognizers, and JPEG.
    private static func onWhite(_ image: CGImage) -> CGImage? {
        let picture = CIImage(cgImage: image)
        return rendered(picture.composited(over: CIImage(color: .white).cropped(to: picture.extent)), from: picture.extent, like: image)
    }

    /// One half of a scan that was cut at a slant, as a picture of its own: the part inside `outline`, and the rest of the rectangle around it transparent.
    ///
    /// HEIC, which keeps transparency beside lossy compression (JPEG has none), in the best quality there is. The colors and the depth are the scan's, and an HDR scan stays HDR. That was tried with 8 bits, 10 bits and HDR on macOS 27.4, Optimize Images on the result included.
    /// - Parameters:
    ///   - outline: the corners of the half on the EXIF-upright picture (normalized, upper-left origin).
    ///   - region: the rectangle around it.
    /// - Returns: the encoded picture, and the bitmap it was made from. `nil` when the picture can't be read, or the half is too small to be one.
    static func cutOut(_ outline: [CGPoint], region: CGRect, of data: Data) -> (data: Data, image: CGImage)? {
        autoreleasepool {
            guard let picture = decoded(data, maximumPixels: displayPixels, decodingHDR: true, turnedUpright: false) else { return nil }
            let upright = CIImage(cgImage: picture.image).oriented(picture.orientation)
            let extent = upright.extent
            // Core Image's origin is lower-left, the outline's is upper-left.
            func place(_ point: CGPoint) -> CGPoint { CGPoint(x: extent.minX + point.x * extent.width, y: extent.minY + (1 - point.y) * extent.height) }
            let corners = [place(CGPoint(x: region.minX, y: region.maxY)), place(CGPoint(x: region.maxX, y: region.minY))]
            let bounds = CGRect(x: corners[0].x, y: corners[0].y, width: corners[1].x - corners[0].x, height: corners[1].y - corners[0].y).integral.intersection(extent)
            guard bounds.width > 8, bounds.height > 8,
                  let context = CGContext(
                    data: nil, width: Int(bounds.width), height: Int(bounds.height), bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return nil }
            context.setFillColor(gray: 1, alpha: 1)
            context.addLines(between: outline.map { point in
                let place = place(point)
                return CGPoint(x: place.x - bounds.minX, y: place.y - bounds.minY)
            })
            context.fillPath()
            guard let shape = context.makeImage() else { return nil }

            let half = upright.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: CIImage(cgImage: shape).transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
            ])
            let isHDR = picture.image.contentHeadroom > 1
            // HDR has to be in a space that says how bright white is: from a linear one the encoder makes a standard picture.
            let own = picture.image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            guard let colorSpace = isHDR ? CGColorSpace(name: CGColorSpace.displayP3_PQ) : own ?? CGColorSpace(name: CGColorSpace.sRGB),
                  let image = ciContext.createCGImage(half, from: bounds, format: isHDR || picture.image.bitsPerComponent > 8 ? .RGBAh : .RGBA8, colorSpace: colorSpace, deferred: false),
                  let encoded = encode(image, as: .heic, quality: 1) else { return nil }
            return (encoded, image)
        }
    }

    /// `image` turned clockwise by a page's user rotation (0, 90, 180, 270).
    static func rotated(_ image: CGImage, clockwise degrees: Int) -> CGImage? {
        oriented(image, orientation(rotation: degrees))
    }

    /// The same for rectangles.
    static func markingRegions(_ regions: [CGRect], highlighted: CGRect?, accent: CGColor, on image: CGImage) -> CGImage? {
        func corners(_ region: CGRect) -> [CGPoint] {
            [CGPoint(x: region.minX, y: region.minY), CGPoint(x: region.maxX, y: region.minY), CGPoint(x: region.maxX, y: region.maxY), CGPoint(x: region.minX, y: region.maxY)]
        }
        return markingRegions(regions.map(corners), highlighted: highlighted.map(corners), accent: accent, on: image)
    }

    /// A copy of `image` with page regions marked on it, for showing where a scan was separated: everything outside `highlighted` is dimmed, and every region is outlined (the highlighted one in `accent`, the rest in white). A region is given by its corners, normalized (0…1, upper-left origin) on `image` as given. An 8-bit sRGB rendering — a reference picture, not the viewer's image pipeline.
    static func markingRegions(_ regions: [[CGPoint]], highlighted: [CGPoint]?, accent: CGColor, on image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: bounds)

        // Core Graphics' origin is lower-left; the regions' is upper-left.
        func path(_ region: [CGPoint]) -> CGPath {
            let path = CGMutablePath()
            path.addLines(between: region.map { CGPoint(x: $0.x * CGFloat(width), y: (1 - $0.y) * CGFloat(height)) })
            path.closeSubpath()
            return path
        }

        if let highlighted {
            context.saveGState()
            context.addRect(bounds)
            context.addPath(path(highlighted))
            context.clip(using: .evenOdd)
            context.setFillColor(CGColor(gray: 0, alpha: 0.45))
            context.fill(bounds)
            context.restoreGState()
        }

        let lineWidth = max(CGFloat(max(width, height)) / 400, 2)
        /// The line lies inside the region: twice as wide, with the outer half cut away.
        func stroke(_ region: [CGPoint], _ color: CGColor) {
            let path = path(region)
            context.saveGState()
            context.addPath(path)
            context.clip()
            context.addPath(path)
            context.setLineWidth(lineWidth * 2)
            context.setStrokeColor(color)
            context.strokePath()
            context.restoreGState()
        }
        for region in regions where region != highlighted { stroke(region, CGColor(gray: 1, alpha: 0.9)) }
        if let highlighted { stroke(highlighted, accent) }
        return context.makeImage()
    }

    // MARK: - Orientation baking

    /// Returns `image` with `orientation` applied to its pixels (so the result is `.up`). Returns the input unchanged for `.up`.
    /// Used by Smart Separate (crops must be taken in upright space).
    static func oriented(_ image: CGImage, _ orientation: CGImagePropertyOrientation) -> CGImage? {
        guard orientation != .up else { return image }
        let ciImage = CIImage(cgImage: image).oriented(orientation)
        return rendered(ciImage, from: ciImage.extent, like: image)
    }

    // MARK: - Encoding

    /// Encodes a CGImage as `type` (HEIC or JPEG) at the given lossy quality.
    static func encode(_ image: CGImage, as type: UTType, quality: CGFloat) -> Data? {
        // JPEG would show transparent pixels black.
        let image = type == .jpeg && hasTransparency(image) ? onWhite(image) ?? image : image
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Re-encodes image data as HEIC ("Optimize images on import" / "Optimize Images…"). Returns nil if the data can't be decoded or encoded.
    ///
    /// Re-encodes **from the image source**, not from a decoded bitmap, so the image's metadata comes along — above all its EXIF orientation. Encoding the bare `CGImage` drops the tag while leaving the pixels as stored, which turned every optimized phone photo sideways (and would misplace the crops of separated pages, which are defined on the upright image). The HDR gain map of an iPhone photo comes along only when asked for (`kCGImageDestinationPreserveGainMap`, off by default).
    static func heicReencoding(_ data: Data, quality: CGFloat = 0.8) -> Data? {
        // A TIFF with several pages stays as it is: only its first page would be in the result.
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              !MultiPageTIFF.hasSeveralPages(source) else {
            return nil
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.heic.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImageDestinationPreserveGainMap: true
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: - Thumbnails

    /// A downscaled, EXIF-corrected thumbnail of the source's first image.
    static func thumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Encoded, downscaled copy of an already-decoded (and already upright) image — the thumbnail of a region cut from a shared scan, which has no encoded file of its own to thumbnail.
    static func thumbnailData(of image: CGImage, maxPixelSize: Int, as type: UTType, quality: CGFloat) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImageDestinationImageMaxPixelSize: maxPixelSize
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Encoded thumbnail of `data`: HEIC at 400 px for page thumbnails, small JPEGs for the Spotlight index.
    static func thumbnailData(from data: Data?, maxPixelSize: Int, as type: UTType, quality: CGFloat) -> Data? {
        guard let data,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = thumbnail(from: source, maxPixelSize: maxPixelSize) else { return nil }
        return encode(thumbnail, as: type, quality: quality)
    }
}

// MARK: - Thumbnail cache

/// Decoded page thumbnails, shared by the thumbnail sidebar and the page grid.
///
/// A thumbnail is stored as ~400 px HEIC bytes on its page. Handing SwiftUI a fresh `CGImage` made from those bytes leaves the actual decode to the moment the cell is drawn — on the main thread, for every cell that scrolls into view, and again whenever the cell's body runs. Here the decode happens once, off the main actor (`decode`), and the result is kept, so a cell that comes back into view is drawn from memory.
///
/// Main-actor isolated (the project default): views read and fill it. `NSCache` drops entries under memory pressure.
final class ThumbnailCache {
    static let shared = ThumbnailCache()

    /// A page's thumbnail at one moment: the page, and the size of the bytes it was decoded from — which changes when the thumbnail is replaced (a scan separated or rejoined).
    nonisolated struct Key: Hashable, Sendable {
        let page: PersistentIdentifier
        let byteCount: Int
    }

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private nonisolated final class KeyBox: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox)?.key == key }
    }

    private let cache: NSCache<KeyBox, Entry> = {
        let cache = NSCache<KeyBox, Entry>()
        cache.totalCostLimit = byteLimit
        return cache
    }()

    /// How much memory the thumbnails may take, by what the device has: 100 MB with 4 GB, 400 MB at most. One takes about half a megabyte, so that is some two hundred on the smallest iPhone and all of an ordinary book on a Mac. A thumbnail that had to go is decoded again when it is scrolled to, in about a millisecond and off the main actor, and looks the same.
    ///
    /// By bytes and not by number: 800 of them, the limit before, came to 375 MB on every device.
    private static let byteLimit = Int(min(ProcessInfo.processInfo.physicalMemory / 40, 400 << 20))

    private init() {}

    func image(for key: Key) -> CGImage? {
        cache.object(forKey: KeyBox(key))?.image
    }

    func store(_ image: CGImage, for key: Key) {
        cache.setObject(Entry(image), forKey: KeyBox(key), cost: image.bytesPerRow * image.height)
    }

    /// Decodes thumbnail bytes into a bitmap that is ready to draw (EXIF orientation applied, pixels decoded now rather than at first draw), off the main actor.
    ///
    /// **One at a time** (`Decoder` is an actor). A fast scroll asks for a screenful of thumbnails at once, and a HEIC decode is a blocking call that waits on the video decoder's own workers: enough of them side by side can block every thread of the cooperative pool (that stopped an import dead in the simulator — see `OCRService.thumbnails`). A 400 px decode takes a few milliseconds, so serial is not something anyone sees. A decode whose cell has already scrolled away is skipped.
    nonisolated static func decode(_ data: Data) async -> CGImage? {
        await decoder.decode(data)
    }

    private nonisolated static let decoder = Decoder()

    private actor Decoder {
        func decode(_ data: Data) -> CGImage? {
            guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }
}

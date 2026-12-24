//
//  MultiPageTIFF.swift
//  MultiScan
//
//  Takes a TIFF that holds several pages apart, one file per page.
//
//  Office scanners and fax software put a whole document into one TIFF. Everything after the import looks at a file's first image only, so such a file has to become separate files on its way in (`ProjectImportPipeline`), and a page's stored image that is one all the same is never re-encoded (`PlatformImage.heicReencoding`): that would keep the first page and drop the others.
//
//  Only TIFF. The further images in a HEIC or GIF are a burst, an animation or a depth map, and not pages.
//
//  ## Not every image in a TIFF is a page
//  It can also hold smaller copies of a page, for previews. ImageIO doesn't count those that are marked as copies. Some software doesn't mark them, so a small image of the same shape as the page before it is passed over as well. The rule is narrow on purpose: a preview that comes in as a page is seen and deleted, a page that was taken for a preview is missed by nobody until it is needed.
//
//  ## Nothing is lost in the copy
//  Orientation and resolution come along, and so do the pixels: ImageIO keeps LZW, ZIP and no compression as they are, and anything else is written as LZW. Left to itself it writes a fax page, 35 KB of it, as almost 4 MB, and encodes a JPEG page as JPEG a second time.
//

import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum MultiPageTIFF {
    struct Pages: Sendable {
        /// The pages in order, each a TIFF of its own. `number` counts from 1.
        var pages: [(number: Int, data: Data)] = []
        /// Numbers of the pages that couldn't be taken out of the file.
        var failedPages: [Int] = []
    }

    /// The pages of `data`, or `nil` when it isn't a TIFF with more than one.
    static func pages(of data: Data) -> Pages? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let indices = pageIndices(in: source)
        guard indices.count > 1 else { return nil }

        var result = Pages()
        for (offset, index) in indices.enumerated() {
            // An import that was stopped has no use for the rest.
            guard !Task.isCancelled else { break }
            if let page = autoreleasepool(invoking: { singlePage(at: index, of: source) }) {
                result.pages.append((offset + 1, ImportScratch.spilled(page)))
            } else {
                result.failedPages.append(offset + 1)
            }
        }
        return result
    }

    /// Whether `source` is a TIFF with more than one page in it.
    static func hasSeveralPages(_ source: CGImageSource) -> Bool {
        pageIndices(in: source).count > 1
    }

    /// Which of the images in a TIFF are pages. Empty for any other kind of file.
    private static func pageIndices(in source: CGImageSource) -> [Int] {
        guard CGImageSourceGetType(source) as String? == UTType.tiff.identifier else { return [] }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return Array(0..<count) }

        var indices: [Int] = []
        var page: CGSize?
        for index in 0..<count {
            let size = size(ofImageAt: index, in: source)
            if let page, let size, isPreview(size, of: page) { continue }
            indices.append(index)
            page = size
        }
        return indices
    }

    /// A picture too small to read, at most half as large as the page before it, and of the same shape.
    static func isPreview(_ size: CGSize, of page: CGSize) -> Bool {
        guard size.width > 0, size.height > 0, page.width > 0, page.height > 0 else { return false }
        let widthScale = size.width / page.width
        let heightScale = size.height / page.height
        return max(size.width, size.height) <= 512
            && max(widthScale, heightScale) <= 0.5
            && abs(widthScale - heightScale) <= 0.02 * max(widthScale, heightScale)
    }

    private static func size(ofImageAt index: Int, in source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: width, height: height)
    }

    private static func singlePage(at index: Int, of source: CGImageSource) -> Data? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let compression = (properties?[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFCompression] as? Int
        // 1 is none, 5 LZW, 8 ZIP.
        let options: [CFString: Any]? = compression.map([1, 5, 8].contains) == true
            ? nil
            : [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]]

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(destination, source, index, options as CFDictionary?)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

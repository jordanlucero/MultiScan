//
//  PictureLocation.swift
//  MultiScan
//
//  Takes out of a picture's file what says where it was taken, and nothing else. For project bundles, which go to other people (ProjectBundleExport.swift). An import keeps a picture as it was picked, location included.
//
//  Gone are the GPS data and the places in words (city, state, country) that photo programs add from them. The camera, the date and time, the lens, the orientation and the HDR data stay, and so do the picture itself and its quality. **A picture that has no location isn't touched**: the bytes that come back are those that went in.
//
//  ## Three ways, each checked
//  No way does it for every kind of file, and none can be believed when it says that it worked. `kCGImageMetadataShouldExcludeGPS`, which is meant for this, reports success and leaves the location in a HEIC, a PNG and a TIFF; of a JPEG it takes all metadata away, the orientation too (macOS 27.4). So the ways are tried in this order, and the first result counts that has no location and still has everything else (`isComplete`):
//  1. **In place**, for files built like a TIFF, which most cameras' raw files are, DNG among them: the GPS data are overwritten with zeros and the places in words with spaces (`TIFFLocation`). The file stays as long as it was. A raw file can't be written by the system, and as anything else it wouldn't be one any more. This has to come first: the copy below puts new metadata at the end of a TIFF, and the old, which nothing leads to any more, stays in the file for whoever looks at its bytes.
//  2. **`CGImageDestinationCopyImageSource`** with the picture's own metadata less the location. The image data is copied and not encoded again. For JPEG and HEIC, which is every photo a phone takes. (Of a PNG it leaves the location in, and it refuses other types.)
//  3. **Written again without loss**, as PNG or TIFF, with the same pixels. For the rest: PNG, WebP, AVIF.
//
//  If all fail, the export fails (`LocationError`): a location must not go out without a word.
//

import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum PictureLocation {
    struct LocationError: LocalizedError {
        var errorDescription: String? {
            String(localized: "The location of an image couldn’t be removed, so the project wasn’t exported.")
        }
    }

    /// `picture` without its location; `picture` itself when it has none, or isn't a picture.
    static func removed(from picture: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(picture as CFData, options), CGImageSourceGetCount(source) > 0 else { return picture }
        let before = Contents(source)
        guard before.hasLocation else { return picture }

        for way in [blanked, copied] {
            if let result = way(picture, source), let after = Contents(result), after.isComplete(comparedTo: before) { return result }
        }
        // Other tags, thumbnails and the like may not survive this. What the photo is known by has to.
        if let result = rewritten(source), let after = Contents(result), !after.hasLocation, after.essentials == before.essentials { return result }
        throw LocationError()
    }

    private static var options: CFDictionary { [kCGImageSourceShouldCache: false] as CFDictionary }

    // MARK: What is in a file

    /// What the file says beside the picture, each image in it by itself.
    private struct Contents {
        /// Path of a tag → its value, without the tags that are about the location.
        private var tags: [[String: String]] = []
        /// HDR, depth and what else a phone puts beside a photo, and how much of the camera's own notes there is.
        private var extras: [String: String] = [:]
        private(set) var hasLocation = false
        /// Size, orientation, camera, date and time.
        private(set) var essentials: [[String: String]] = []

        init?(_ data: Data) {
            guard let source = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetCount(source) > 0 else { return nil }
            self.init(source)
        }

        init(_ source: CGImageSource) {
            for index in 0..<CGImageSourceGetCount(source) {
                var found: [String: String] = [:]
                var saysWhere = false
                if let metadata = CGImageSourceCopyMetadataAtIndex(source, index, options) {
                    CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { path, tag in
                        let path = path as String
                        if isLocation(path) {
                            // One that is blank says nothing.
                            if !Self.text(of: tag).allSatisfy(\.isWhitespace) { saysWhere = true }
                        } else {
                            found[path] = Self.text(of: tag)
                        }
                        return true
                    }
                }
                tags.append(found)
                if saysWhere { hasLocation = true }

                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any] ?? [:]
                if let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any], !gps.isEmpty { hasLocation = true }
                let (exif, tiff) = (properties[kCGImagePropertyExifDictionary] as? [CFString: Any], properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
                var essential: [String: String] = [:]
                func note(_ key: CFString, _ value: Any?) { if let value { essential[key as String] = "\(value)" } }
                for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight] { note(key, properties[key]) }
                // Upright is the same as not said.
                note(kCGImagePropertyOrientation, properties[kCGImagePropertyOrientation] ?? 1)
                for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel] { note(key, tiff?[key]) }
                note(kCGImagePropertyExifDateTimeOriginal, exif?[kCGImagePropertyExifDateTimeOriginal])
                essentials.append(essential)

                if let camera = properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any] { extras["\(index) camera"] = "\(camera.count)" }
            }

            // From the file's list of what is in it. Asking for the data themselves decodes them.
            let file = CGImageSourceCopyProperties(source, options) as? [CFString: Any]
            let images = (file?[kCGImagePropertyFileContentsDictionary] as? [CFString: Any])?[kCGImagePropertyImages] as? [[CFString: Any]] ?? []
            for (index, image) in images.enumerated() {
                for data in image[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]] ?? [] {
                    let kind = "\(index) \(data[kCGImagePropertyAuxiliaryDataType] ?? "")"
                    extras[kind] = "\(data[kCGImagePropertyWidth] ?? 0) × \(data[kCGImagePropertyHeight] ?? 0)"
                }
            }
        }

        /// Whether nothing but the location is missing, and nothing is different. There can be more: a copied HEIC says its date in one more place.
        func isComplete(comparedTo before: Contents) -> Bool {
            !hasLocation && extras == before.extras && essentials == before.essentials && tags.count == before.tags.count
                && zip(tags, before.tags).allSatisfy { now, then in then.allSatisfy { now[$0.key] == $0.value } }
        }

        private static func text(of tag: CGImageMetadataTag) -> String {
            switch CGImageMetadataTagCopyValue(tag) {
            case let text as String: text
            case let number as NSNumber: number.stringValue
            // A list or a structure: its parts are tags of their own.
            case let list as [Any]: "\(list.count)"
            case let structure as [String: Any]: structure.keys.sorted().joined(separator: " ")
            default: ""
            }
        }
    }

    /// The names of the properties that say where, as XMP and `CGImageMetadata` write them. What begins with "exif:GPS" is one as well.
    static let placeNames = ["photoshop:City", "photoshop:State", "photoshop:Country", "Iptc4xmpCore:Location", "Iptc4xmpCore:CountryCode", "Iptc4xmpExt:LocationCreated", "Iptc4xmpExt:LocationShown"]

    private static func isLocation(_ path: String) -> Bool {
        path.hasPrefix("exif:GPS") || placeNames.contains { path == $0 || path.hasPrefix($0 + "[") || path.hasPrefix($0 + ".") }
    }

    // MARK: The three ways

    private static func copied(_ picture: Data, _ source: CGImageSource) -> Data? {
        guard let type = CGImageSourceGetType(source), let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, options) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, CGImageSourceGetCount(source), nil) else { return nil }
        let changes = [kCGImageDestinationMetadata: withoutLocation(metadata), kCGImageMetadataShouldExcludeGPS: true] as [CFString: Any]
        return CGImageDestinationCopyImageSource(destination, source, changes as CFDictionary, nil) ? output as Data : nil
    }

    private static func blanked(_ picture: Data, _: CGImageSource) -> Data? {
        TIFFLocation.blanked(in: picture)
    }

    private static func rewritten(_ source: CGImageSource) -> Data? {
        let count = CGImageSourceGetCount(source)
        let isTIFF = CGImageSourceGetType(source) as String? == UTType.tiff.identifier
        // A PNG is much smaller, but holds one picture, and none in a printer's colors.
        let model = CGImageSourceCopyPropertiesAtIndex(source, 0, options).flatMap { ($0 as? [CFString: Any])?[kCGImagePropertyColorModel] as? String }
        let type: UTType = isTIFF || count > 1 || model == kCGImagePropertyColorModelCMYK as String ? .tiff : .png
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, count, nil) else { return nil }
        for index in 0..<count {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, options) else { return nil }
            let metadata = CGImageSourceCopyMetadataAtIndex(source, index, options).map(withoutLocation)
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any]
            // 5 is LZW. The orientation isn't taken from the metadata.
            CGImageDestinationAddImageAndMetadata(destination, image, metadata, [
                kCGImagePropertyOrientation: properties?[kCGImagePropertyOrientation] ?? 1,
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]
            ] as CFDictionary)
        }
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private static func withoutLocation(_ metadata: CGImageMetadata) -> CGImageMetadata {
        guard let result = CGImageMetadataCreateMutableCopy(metadata) else { return CGImageMetadataCreateMutable() }
        var paths: [CFString] = []
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { path, _ in
            if isLocation(path as String) { paths.append(path) }
            return true
        }
        for path in paths { CGImageMetadataRemoveTagWithPath(result, nil, path) }
        return result
    }
}

// MARK: - Files built like a TIFF

/// Overwrites the location in a TIFF, a DNG or another camera's raw file.
///
/// Such a file is a chain of directories. An entry of one has a tag, a type, a count and four bytes, with the value in them or the place where it is. Tag 0x8825 leads to the directory with the GPS data, 700 is the XMP text, and 0x83BB an older form of it (IPTC), which can also be among Photoshop's data, 0x8649.
nonisolated enum TIFFLocation {
    static func blanked(in file: Data) -> Data? {
        // A copy in any case: the original may be a mapped file.
        var bytes = [UInt8](file)
        guard bytes.count >= 8 else { return nil }
        let isLittleEndian: Bool
        switch Array(bytes[0..<4]) {
        case [0x49, 0x49, 0x2A, 0x00]: isLittleEndian = true
        case [0x4D, 0x4D, 0x00, 0x2A]: isLittleEndian = false
        default: return nil
        }

        /// `nil` beyond the end: a place in the file can be anything.
        func number(_ size: Int, at place: Int) -> Int? {
            guard place >= 0, place <= bytes.count - size else { return nil }
            let part = bytes[place..<place + size]
            return (isLittleEndian ? part.reversed() : Array(part)).reduce(0) { $0 << 8 | Int($1) }
        }
        func blank(_ place: Int, _ count: Int, with byte: UInt8 = 0) {
            guard place >= 0, count > 0, place <= bytes.count, count <= bytes.count - place else { return }
            for index in place..<place + count { bytes[index] = byte }
        }
        /// Parts of 0x1C, a record, a number and a length. In record 2, 90, 92, 95, 100 and 101 are city, district, state and country, 26 and 27 other names of the place.
        func blankPlaces(inIPTC start: Int, _ count: Int) {
            guard start >= 0, count > 0, start <= bytes.count, count <= bytes.count - start else { return }
            var place = start
            while place + 5 <= start + count, bytes[place] == 0x1C {
                let length = Int(bytes[place + 3]) << 8 | Int(bytes[place + 4])
                // The highest bit is for texts longer than any of these.
                guard length < 0x8000 else { return }
                if bytes[place + 1] == 2, [26, 27, 90, 92, 95, 100, 101].contains(bytes[place + 2]) {
                    blank(place + 5, min(length, start + count - place - 5), with: UInt8(ascii: " "))
                }
                place += 5 + length
            }
        }
        typealias Entry = (place: Int, tag: Int, bytes: Int, value: Int)
        func entries(of directory: Int) -> [Entry] {
            guard let count = number(2, at: directory) else { return [] }
            return (0..<count).compactMap { index in
                let place = directory + 2 + index * 12
                guard let tag = number(2, at: place), let type = number(2, at: place + 2), let count = number(4, at: place + 4), let value = number(4, at: place + 8) else { return nil }
                // Bytes in one of each type, from BYTE (1) to IFD (13).
                let sizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4]
                let size = (sizes.indices.contains(type) ? sizes[type] : 0) * count
                return (place, tag, size, size <= 4 ? place + 8 : value)
            }
        }

        var waiting = [number(4, at: 4) ?? 0]
        var seen = Set<Int>()
        while let directory = waiting.popLast(), seen.count < 100 {
            guard directory > 0, seen.insert(directory).inserted else { continue }
            let own = entries(of: directory)
            for entry in own {
                switch entry.tag {
                case 0x8825:
                    guard let gps = number(4, at: entry.place + 8) else { continue }
                    for part in entries(of: gps) {
                        if part.bytes > 4 { blank(part.value, part.bytes) }
                        blank(part.place, 12)
                    }
                    // A directory with nothing in it.
                    blank(gps, 2)
                case 0x014A:
                    // Directories within this one, the full-size picture of a raw file for one.
                    for index in 0..<min(entry.bytes / 4, 100) { waiting.append(number(4, at: entry.value + index * 4) ?? 0) }
                case 700:
                    guard entry.value >= 0, entry.bytes > 0, entry.value <= bytes.count, entry.bytes <= bytes.count - entry.value else { continue }
                    let range = entry.value..<entry.value + entry.bytes
                    bytes.replaceSubrange(range, with: withoutPlaces(Array(bytes[range])))
                case 0x83BB:
                    blankPlaces(inIPTC: entry.value, entry.bytes)
                case 0x8649:
                    // Each part has "8BIM", what it is, a name (as a rule none, two zeros), and its length. Big-endian, whatever the file is.
                    let end = min(entry.value + entry.bytes, bytes.count)
                    var place = entry.value
                    while place >= 0, place + 12 <= end {
                        guard bytes[place..<place + 6].elementsEqual([0x38, 0x42, 0x49, 0x4D, 0x04, 0x04]) else {
                            place += 1
                            continue
                        }
                        let name = Int(bytes[place + 6])
                        let start = place + 6 + (name + 2) / 2 * 2 + 4
                        guard start <= end else { break }
                        blankPlaces(inIPTC: start, bytes[start - 4..<start].reduce(0) { $0 << 8 | Int($1) })
                        place = start
                    }
                default: break
                }
            }
            if let next = number(4, at: directory + 2 + own.count * 12) { waiting.append(next) }
        }
        return Data(bytes)
    }

    /// XMP text with spaces where it said where. As long as before.
    private static func withoutPlaces(_ text: [UInt8]) -> [UInt8] {
        // One character for each byte, so that places in one are places in the other.
        guard let string = String(bytes: text, encoding: .isoLatin1) else { return text }
        let names = "(?:exif:GPS\\w*|\(PictureLocation.placeNames.joined(separator: "|")))"
        // As an element with whatever is in it, an empty element, or an attribute.
        let pattern = "<(\(names))(?=[\\s>])[^>]*(?<!/)>.*?</\\1\\s*>|<\(names)(?=[\\s/])[^>]*/>|\\s\(names)\\s*=\\s*(?:\"[^\"]*\"|'[^']*')"
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) else { return text }
        var result = text
        for match in expression.matches(in: string, range: NSRange(location: 0, length: (string as NSString).length)) {
            for index in match.range.location..<NSMaxRange(match.range) { result[index] = UInt8(ascii: " ") }
        }
        return result
    }
}

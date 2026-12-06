//
//  OCRService.swift
//  MultiScan
//
//  Reading page images: Vision for layout (always), then the primary text — Vision's own transcript, or a transformer model's.
//
//  The import pipeline (`ProjectImportPipeline`) reads a project one page at a time, in two stages, so pages can be shown — and the project opened — while the import is still running:
//
//  1. **`readLayout(of:fileName:smartSeparate:)`** — decode the scan, turn it upright (EXIF), and run `VisionDocumentRecognizer` → `VisionDocumentLayout` + transcript. **Always**, whatever the primary engine, and always on the pixels as imported. With Smart Separate on, `PageSplitter` looks at the line geometry; a two-page scan comes back as two regions, each read by Vision again as its own page (a half's paragraph grouping is not a sub-rectangle of the spread's) and each with its own thumbnail. Nothing is cropped on disk: the pipeline stores the scan once (`SharedScan`) and each page records its region (`Page.imageCrop`).
//  2. **`primaryText(for:layoutData:…)`** — the text that goes into `richTextData`: Vision's transcript as it stands, or — with a transformer engine — the model's markdown via `MarkdownTranscriptConverter`. (Apple Intelligence reads the picture itself; a page Vision found no text on isn't sent to it.) A transformer failure or timeout falls back to Vision's text and is recorded in `ocrEngine` as `vision(fallback: …)`.
//
//  The stages are separate because the engine may not be known when the import starts ("always ask which model"): Vision gets going at once, and the model reads each page when the user has answered.
//
//  `recognize(_:configuration:transcriber:)` (both stages for one bitmap) is what the after-import paths use: `PageSeparationService` for each new half, `PageRecognitionService` to read a page again.
//
//  Everything here is `@concurrent` or pure: nothing touches a model.
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import os

/// What recognition produced for one page-sized bitmap.
nonisolated struct RecognizedPage: Sendable {
    /// Primary plain text (what `Page.plainText` mirrors; attachment placeholders already stripped).
    var text: String
    /// Pre-encoded RTF/RTFD when the primary engine produced formatting; `nil` means "encode `text` on the storage font".
    var richTextData: Data?
    var visionLayoutData: Data?
    var visionTranscript: String
    /// `OCREngineKind.provenanceIdentifier` of whatever produced `text`.
    var ocrEngine: String
}

/// Reading page images (see the file comment).
nonisolated enum OCRService {
    private static let logger = Logger(subsystem: "co.jservices.MultiScan", category: "OCRService")

    // MARK: - Recognition (one bitmap)

    /// Reads one upright, page-sized bitmap: Vision for layout and transcript, then the transformer engine when one is configured. Never throws for the transformer — a failure falls back to Vision's text and says so in `ocrEngine`; only Vision failing fails the page.
    /// - Parameters:
    ///   - layout: pass a layout Vision already produced for exactly this bitmap to skip the Vision pass.
    ///   - rotation: the page's user rotation the bitmap already has applied (0 at import). Recorded in the layout so later readers know which way up its geometry is.
    static func recognize(
        _ image: CGImage,
        layout existingLayout: VisionDocumentLayout? = nil,
        rotation: Int = 0,
        fileName: String,
        configuration: OCREngineConfiguration,
        transcriber: (any PageTranscribing)?
    ) async throws -> RecognizedPage {
        var layout: VisionDocumentLayout
        if let existingLayout {
            layout = existingLayout
        } else {
            layout = try await VisionDocumentRecognizer.recognize(image, orientation: .up)
        }
        layout.recognizedAtRotation = rotation == 0 ? nil : rotation
        let visionText = layout.transcript
        // What the transcriber is handed: this bitmap as Vision read it.
        let visionLayout = layout

        var text = visionText
        var richTextData: Data?
        var engine = OCREngineKind.vision.provenanceIdentifier(modelName: nil)

        // A page Vision found nothing on is left to Vision when the transcriber says so (Apple Intelligence answers "[Illustration]" for a blank page): it stays a blank page.
        let hasNothingToRead = transcriber?.skipsPagesWithoutVisionText == true && visionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if let transcriber, configuration.usesTransformer, !hasNothingToRead {
            do {
                let markdown = try await ModelTranscriber.withTimeout(configuration.transformerTimeout) {
                    try await transcriber.transcribe(image, orientation: .up, prompt: configuration.transcriptionPrompt, layout: visionLayout)
                }
                let attributed = MarkdownTranscriptConverter.attributedString(fromMarkdown: ModelTranscriber.cleanedTranscript(markdown))
                if attributed.length > 0 {
                    richTextData = RichTextArchiver.richTextData(from: attributed)
                    text = InlineAttachments.searchablePlainText(of: attributed)
                    engine = configuration.kind.provenanceIdentifier(modelName: transcriber.modelName)
                } else {
                    // The model said the page is blank; trust Vision's read instead and note the disagreement.
                    engine = "vision(fallback: empty model output)"
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The deadline cancelled the call, so the transcriber never saw a failure of its own: tell it (the circuit breaker counts these).
                if case ModelTranscriptionError.timedOut(let seconds) = error {
                    transcriber.deadlineExpired(after: seconds)
                }
                logger.error("Transformer transcription failed for \(fileName, privacy: .private): \(error.localizedDescription, privacy: .public)")
                engine = "vision(fallback: \(error.localizedDescription.prefix(80)))"
            }
        }

        return RecognizedPage(
            text: text,
            richTextData: richTextData,
            visionLayoutData: layout.encoded(),
            visionTranscript: visionText,
            ocrEngine: engine
        )
    }

    // MARK: - Import, stage 1: layout

    /// What Vision made of one stored scan: one region for an ordinary page, two when Smart Separate found facing pages.
    struct LayoutPass: Sendable {
        struct Region: Sendable {
            /// The part of the upright scan this page shows (normalized, upper-left origin). `nil` = the whole image.
            var crop: NormalizedBox?
            var layoutData: Data?
            var transcript: String
            /// A thumbnail of the region — only for separated pages; a whole page's thumbnail comes from the scan's own bytes.
            var thumbnailData: Data?
            /// 0 = whole scan, 1/2 = first/second page of a separated scan.
            var splitPosition: Int
        }

        var regions: [Region]
    }

    /// Stage 1 for one scan: Vision's layout and transcript, and Smart Separate's decision. `@concurrent` — decode and Vision run on the cooperative pool.
    @concurrent
    static func readLayout(of data: Data, fileName: String, smartSeparate: Bool) async throws -> LayoutPass {
        guard let decoded = PlatformImage.decodedImage(from: data),
              let upright = PlatformImage.oriented(decoded.image, decoded.orientation) else {
            logger.error("Failed to load image: \(fileName, privacy: .private)")
            throw OCRError.imageLoadError
        }

        // Vision, always — on the pixels as imported.
        let layout = try await VisionDocumentRecognizer.recognize(upright, orientation: .up)

        // Smart Separate: two pages showing two regions of the one stored scan.
        if smartSeparate, case .split(let first, let second, _) = PageSplitter.decide(layout: layout) {
            var regions: [LayoutPass.Region] = []
            for (position, region) in [first, second].enumerated() {
                guard let half = PlatformImage.cropped(upright, to: region.cgRect) else {
                    regions.removeAll()
                    break
                }
                let halfLayout = try await VisionDocumentRecognizer.recognize(half, orientation: .up)
                regions.append(LayoutPass.Region(
                    crop: region,
                    layoutData: halfLayout.encoded(),
                    transcript: halfLayout.transcript,
                    thumbnailData: PlatformImage.thumbnailData(of: half, maxPixelSize: thumbnailMaxPixelSize, as: .heic, quality: 0.7),
                    splitPosition: position + 1
                ))
            }
            if regions.count == 2 { return LayoutPass(regions: regions) }
            logger.warning("Smart Separate wanted to split \(fileName, privacy: .private) but a region was too small to use; keeping the whole scan")
        }

        return LayoutPass(regions: [LayoutPass.Region(crop: nil, layoutData: layout.encoded(), transcript: layout.transcript, thumbnailData: nil, splitPosition: 0)])
    }

    // MARK: - Import, stage 2: primary text

    /// Stage 2 for one page: the text that becomes the page's own. With Vision as the engine that is the transcript stage 1 stored — no image is decoded. With a transformer the page's region of the scan is decoded and handed to the model; Vision's layout is reused, not run again.
    @concurrent
    static func primaryText(
        for source: PageImageSource,
        layoutData: Data?,
        fileName: String,
        configuration: OCREngineConfiguration,
        transcriber: (any PageTranscribing)?
    ) async throws -> RecognizedPage {
        let layout = VisionDocumentLayout.decode(layoutData)
        if let layout, transcriber == nil || !configuration.usesTransformer {
            return RecognizedPage(
                text: layout.transcript,
                richTextData: nil,
                visionLayoutData: layoutData,
                visionTranscript: layout.transcript,
                ocrEngine: OCREngineKind.vision.provenanceIdentifier(modelName: nil)
            )
        }
        guard let image = PlatformImage.recognitionImage(from: source, userRotation: 0) else {
            logger.error("Failed to load image: \(fileName, privacy: .private)")
            throw OCRError.imageLoadError
        }
        return try await recognize(image, layout: layout, fileName: fileName, configuration: configuration, transcriber: transcriber)
    }

    // MARK: - Thumbnails and stored copies

    /// Thumbnails (HEIC, 400 px, 0.7) for a batch of scans, made side by side on the cooperative pool. The result lines up with `scans`; an image that can't be read gives `nil`.
    @concurrent
    static func thumbnails(for scans: [Data]) async -> [Data?] {
        await withTaskGroup(of: (Int, Data?).self) { group in
            var result = [Data?](repeating: nil, count: scans.count)
            var next = 0

            func addNext() {
                guard next < scans.count else { return }
                let index = next
                let data = scans[index]
                next += 1
                group.addTask {
                    (index, PlatformImage.thumbnailData(from: data, maxPixelSize: thumbnailMaxPixelSize, as: .heic, quality: 0.7))
                }
            }

            // A few at a time, never the whole batch. Decoding is a *blocking* call on the cooperative pool, and a HEIC decode waits on the video decoder's own workers: sixteen at once blocked every pool thread inside `VTTileDecompressionSessionDecodeTile` and the import stopped dead at 0 % CPU (seen in the simulator). It also bounds memory — each decode holds a full-size bitmap.
            for _ in 0..<min(thumbnailConcurrency, scans.count) { addNext() }
            for await (index, thumbnail) in group {
                result[index] = thumbnail
                addNext()
            }
            return result
        }
    }

    private static let thumbnailConcurrency = 3

    /// "Optimize images on import": the scan re-encoded as HEIC, or `nil` when that isn't smaller. Applied to the *stored* copy after the page has been read, so recognition never sees a recompressed image. Re-encoding keeps the EXIF orientation, so regions defined on the upright image stay valid.
    @concurrent
    static func optimizedCopy(of data: Data) async -> Data? {
        guard let optimized = PlatformImage.heicReencoding(data), optimized.count < data.count else { return nil }
        return optimized
    }

    static let thumbnailMaxPixelSize = 400

    /// "scan.jpg (1 of 2)" — the file name shown for one page of a separated scan.
    static func separatedFileName(_ fileName: String, position: Int) -> String {
        String(localized: "\(fileName) (\(position) of 2)", comment: "File name shown for one half of a scan that Smart Separate split in two")
    }
}

nonisolated enum OCRError: LocalizedError {
    case imageLoadError

    var errorDescription: String? {
        switch self {
        case .imageLoadError:
            return String(localized: "Could not load image file")
        }
    }
}

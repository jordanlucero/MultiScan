//
//  OCRService.swift
//  MultiScan
//
//  Reading page images: Vision for layout (always), then the primary text — Vision's own transcript, or a transformer model's.
//
//  The import pipeline (`ProjectImportPipeline`) reads a project one page at a time, in two stages, so pages can be shown — and the project opened — while the import is still running:
//
//  1. **`readLayout(of:fileName:smartSeparate:)`** — decode the scan upright and at a size Vision gains from (`PlatformImage.decoded`), and run `VisionDocumentRecognizer` → `VisionDocumentLayout` + transcript. **Always**, whatever the primary engine, and always on the scan as imported, not a recompressed copy. With Smart Separate on, `PageSplitter` looks at the line geometry; a two-page scan comes back as two regions, each read by Vision again as its own page (a half's paragraph grouping is not a sub-rectangle of the spread's) and each with its own thumbnail. Nothing is cropped on disk: the pipeline stores the scan once (`SharedScan`) and each page records its region (`Page.imageCrop`).
//  2. **`primaryText(for:layoutData:…)`** — with a transformer engine, the text that goes into `richTextData`: the model's markdown via `MarkdownTranscriptConverter`. (With Apple Vision as the engine there is no second stage: the transcript stage 1 stored is the text, `RecognizedPage.vision`. Apple Intelligence reads the picture itself; a page Vision found no text on isn't sent to it.) A transformer failure or timeout falls back to Vision's text and is recorded in `ocrEngine` as `vision(fallback: …)`, with the reason as a code (`RecognitionProblem`).
//
//  The stages are separate because the engine may not be known when the import starts ("always ask which model"): Vision gets going at once, and the model reads each page when the user has answered.
//
//  `recognize(_:configuration:transcriber:)` (both stages for one bitmap) is what `PageRecognitionService` uses to read a page again. The halves of a scan that is separated after the import go through the two stages like imported pages (`readLayout(ofHalf:…)`).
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

    /// A page whose text is Apple Vision's transcript, because Vision is the engine or its text was asked for again.
    static func vision(transcript: String, layoutData: Data?) -> RecognizedPage {
        RecognizedPage(
            text: transcript,
            richTextData: nil,
            visionLayoutData: layoutData,
            visionTranscript: transcript,
            ocrEngine: OCREngineKind.vision.provenanceIdentifier(modelName: nil)
        )
    }

    /// Why this is Apple Vision's text although a model was asked for it; `nil` when it wasn't asked, or its text is what this is.
    var fallback: RecognitionProblem? { RecognitionProblem(fallbackProvenance: ocrEngine) }
}

/// Why a page has Apple Vision's text although a model was asked for it, or why it could not be read at all. Kept in `Page.ocrEngine` as a code — `vision(fallback: timedOut)`, `vision(failed: imageUnavailable)` — and put into words where it is shown: the page may be read in one language on one device and looked at in another on the next.
///
/// Pages read before there were codes have the start of an error message in the same place, in the language of the device that read them. It is shown as it is.
nonisolated enum RecognitionProblem: String, CaseIterable, Sendable {
    case emptyAnswer
    case timedOut
    /// The model can't run: Apple Intelligence is off or still downloading, or the model server can't be reached.
    case modelUnavailable
    case declined
    case tooLong
    /// What the model wrote isn't the page, or not all of it.
    case incomplete
    case unsupportedLanguage
    /// Pages before this one failed, so the model wasn't asked.
    case skipped
    case imageUnavailable
    /// MultiScan ended twice while processing this page (`ImportJournal.pageToGiveUp`).
    case interrupted
    case other

    init(_ error: any Error) {
        self = switch error {
        case ModelTranscriptionError.emptyTranscript: .emptyAnswer
        case ModelTranscriptionError.timedOut: .timedOut
        case ModelTranscriptionError.appleIntelligenceUnavailable, ModelTranscriptionError.coreAIUnavailable, ModelTranscriptionError.serverUnreachable: .modelUnavailable
        case ModelTranscriptionError.declined: .declined
        case ModelTranscriptionError.pageTooLong, ModelTranscriptionError.outputLimitReached: .tooLong
        case ModelTranscriptionError.incompleteTranscript, ModelTranscriptionError.unfaithfulTranscript, ModelTranscriptionError.repeatingOutput: .incomplete
        case ModelTranscriptionError.unsupportedLanguage: .unsupportedLanguage
        case ModelTranscriptionError.suspended: .skipped
        case OCRError.imageLoadError, PageSeparationError.imageUnavailable: .imageUnavailable
        default: .other
        }
    }

    /// It says nothing about the page: with the model working, the same page could have been read.
    var isAboutTheModel: Bool {
        switch self {
        case .timedOut, .modelUnavailable, .skipped, .other: true
        case .emptyAnswer, .declined, .tooLong, .incomplete, .unsupportedLanguage, .imageUnavailable, .interrupted: false
        }
    }

    private static let failurePrefix = "vision(failed: "

    /// `Page.ocrEngine` of a page that kept Apple Vision's text. (It begins with "vision" because that is whose text it is: `PageRecognitionService.textCameFromModel`.)
    var fallbackProvenance: String { "vision(fallback: \(rawValue))" }

    /// The reverse; `nil` for the provenance of any other page.
    init?(fallbackProvenance provenance: String) {
        guard let problem = Self.allCases.first(where: { $0.fallbackProvenance == provenance }) else { return nil }
        self = problem
    }

    /// `Page.ocrEngine` of a page nothing could read.
    var failureProvenance: String { Self.failurePrefix + rawValue + ")" }

    /// Why a page couldn't be read, from its `Page.ocrEngine`; `nil` for a page that was.
    static func failureReason(inProvenance provenance: String) -> String? {
        guard provenance.hasPrefix(failurePrefix) else { return nil }
        var reason = String(provenance.dropFirst(failurePrefix.count))
        if reason.hasSuffix(")") { reason.removeLast() }
        return text(forStored: reason)
    }

    /// The reason in words: a code's own, or what an older page has in its place.
    static func text(forStored reason: String) -> String {
        RecognitionProblem(rawValue: reason)?.text ?? reason
    }

    /// Stands after a colon or in parentheses.
    var text: String {
        switch self {
        case .emptyAnswer: String(localized: "the model returned no text", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .timedOut: String(localized: "the model took too long", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .modelUnavailable: String(localized: "the model wasn’t available", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .declined: String(localized: "the model declined to read this page", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .tooLong: String(localized: "too much text for the model", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .incomplete: String(localized: "the model’s text didn’t match the page", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .unsupportedLanguage: String(localized: "the model doesn’t support this language", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .skipped: String(localized: "the model was skipped after repeated failures", comment: "Scan submenu: why a page has Apple Vision's text and not the model's, in parentheses")
        case .imageUnavailable: String(localized: "page image was unavailable", comment: "Scan submenu: why a page couldn't be read, after a colon")
        case .interrupted: String(localized: "MultiScan quit while processing this page", comment: "Scan submenu: why a page couldn't be read, after a colon")
        case .other: String(localized: "an error occurred", comment: "Scan submenu: why a page couldn't be read, or has Apple Vision's text and not the model's")
        }
    }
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
            layout = try await VisionDocumentRecognizer.recognize(image)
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
                    try await transcriber.transcribe(image, prompt: configuration.transcriptionPrompt, layout: visionLayout)
                }
                let attributed = MarkdownTranscriptConverter.attributedString(fromMarkdown: ModelTranscriber.cleanedTranscript(markdown))
                if attributed.length > 0 {
                    richTextData = RichTextArchiver.richTextData(from: attributed)
                    text = InlineAttachments.searchablePlainText(of: attributed)
                    engine = configuration.kind.provenanceIdentifier(modelName: transcriber.modelName)
                } else {
                    // The model said the page is blank; trust Vision's read instead and note the disagreement.
                    engine = RecognitionProblem.emptyAnswer.fallbackProvenance
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The deadline cancelled the call, so the transcriber never saw a failure of its own: tell it (the circuit breaker counts these).
                if case ModelTranscriptionError.timedOut(let seconds) = error {
                    transcriber.deadlineExpired(after: seconds)
                }
                logger.error("Transformer transcription failed for \(fileName, privacy: .private): \(error.localizedDescription, privacy: .public)")
                engine = RecognitionProblem(error).fallbackProvenance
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
        /// The scan as one page, when `regions` are two: what it stays if two can't be stored.
        var unseparated: Region?
    }

    /// Stage 1 for one scan: Vision's layout and transcript, and Smart Separate's decision. `@concurrent` — decode and Vision run on the cooperative pool.
    @concurrent
    static func readLayout(of data: Data, fileName: String, smartSeparate: Bool) async throws -> LayoutPass {
        // Decoded once, here: Vision and Smart Separate read this bitmap several times over.
        guard let upright = PlatformImage.decoded(data, maximumPixels: PlatformImage.recognitionPixels)?.image else {
            logger.error("Failed to load image: \(fileName, privacy: .private)")
            throw OCRError.imageLoadError
        }

        // Vision, always.
        let layout = try await VisionDocumentRecognizer.recognize(upright)

        let whole = LayoutPass.Region(crop: nil, layoutData: layout.encoded(), transcript: layout.transcript, thumbnailData: nil, splitPosition: 0)

        // Smart Separate: two pages showing two regions of the one stored scan.
        if smartSeparate, case .split(let first, let second, _) = PageSplitter.decide(layout: layout) {
            var regions: [LayoutPass.Region] = []
            for (position, region) in [first, second].enumerated() {
                guard let half = PlatformImage.cropped(upright, to: region.cgRect) else {
                    regions.removeAll()
                    break
                }
                let halfLayout = try await VisionDocumentRecognizer.recognize(half)
                regions.append(LayoutPass.Region(
                    crop: region,
                    layoutData: halfLayout.encoded(),
                    transcript: halfLayout.transcript,
                    thumbnailData: PlatformImage.thumbnailData(of: half, maxPixelSize: thumbnailMaxPixelSize, as: .heic, quality: 0.7),
                    splitPosition: position + 1
                ))
            }
            if regions.count == 2 { return LayoutPass(regions: regions, unseparated: whole) }
            logger.warning("Smart Separate wanted to split \(fileName, privacy: .private) but a region was too small to use; keeping the whole scan")
        }

        return LayoutPass(regions: [whole])
    }

    /// Stage 1 for one half of a scan that has been separated already: Vision's layout and transcript of that half, turned by `rotation` like the page. The layout says which way up it was read.
    @concurrent
    static func readLayout(ofHalf source: PageImageSource, rotation: Int, fileName: String) async throws -> LayoutPass {
        guard let image = PlatformImage.recognitionImage(from: source, userRotation: rotation) else {
            logger.error("Failed to load image: \(fileName, privacy: .private)")
            throw OCRError.imageLoadError
        }
        var layout = try await VisionDocumentRecognizer.recognize(image)
        layout.recognizedAtRotation = rotation == 0 ? nil : rotation
        return LayoutPass(regions: [LayoutPass.Region(crop: nil, layoutData: layout.encoded(), transcript: layout.transcript, thumbnailData: nil, splitPosition: 0)])
    }

    // MARK: - Import, stage 2: primary text

    /// Stage 2 for one page, with a transformer engine: the page's region of the scan is decoded and handed to the model, for the text that becomes the page's own, the same way up as Vision read it. Vision's layout is reused, not run again.
    @concurrent
    static func primaryText(
        for source: PageImageSource,
        layoutData: Data?,
        fileName: String,
        configuration: OCREngineConfiguration,
        transcriber: any PageTranscribing
    ) async throws -> RecognizedPage {
        let layout = VisionDocumentLayout.decode(layoutData)
        let rotation = layout?.recognizedAtRotation ?? 0
        guard let image = PlatformImage.recognitionImage(from: source, userRotation: rotation) else {
            logger.error("Failed to load image: \(fileName, privacy: .private)")
            throw OCRError.imageLoadError
        }
        return try await recognize(image, layout: layout, rotation: rotation, fileName: fileName, configuration: configuration, transcriber: transcriber)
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

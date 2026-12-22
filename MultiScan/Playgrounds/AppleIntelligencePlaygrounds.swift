//
//  AppleIntelligencePlaygrounds.swift
//  MultiScan
//
//  Playgrounds for every Apple Intelligence feature, to try the system model from Xcode without importing anything: open this file, show the canvas (Editor ▸ Canvas), and pick a tab. Each one runs the app's own code — the same request, the same prompt, the same options a Debug build would use right now — and leaves its values in the canvas to open up.
//
//  | Tab | What it runs |
//  |-----|--------------|
//  | System model | Which model this machine has, its context window, what it can do, and what a scan costs it as a picture |
//  | Automatic title | `ProjectTitleSuggester.titleAnswer` on a sample dossier: the prompt, the model's title and confidence, whether it would be used |
//  | Name suggestions | `ProjectTitleSuggester.titleSuggestions` on the same dossier, as the rename field gets them |
//  | Chapter names | `ChapterTitleSuggester.titleSuggestions` on a sample chapter opening, as the chapter's title field in the page list gets them |
//  | Page pictures | *On trial — goes with `PageImagePlanner.swift`.* The planner on a synthetic page: Vision's layout, the regions, the pictures the model would be sent and what they cost |
//  | Read a page | The Quality engine end to end on a synthetic page — answer, tokens, and how many words came back wrong; one line switches between the scan as it is and prepared pictures |
//  | Free prompt | A bare `LanguageModelSession`, for trying a prompt or an option on its own |
//
//  **The pages are drawn here, with Core Text** (`IntelligenceSamples.page`), because a playground has no scan to open — which is also what makes the reading checkable: the words that were drawn are known. Change `pointSize` and `columns` to see where the model's reading gives way; a real scan is still the test that counts.
//
//  The title tabs start from the request stored by the Debug sections in Settings (`Request.current`), and "Read a page" from the OCR Engine pane's Debug options, so a change made in the running app is what a playground tries next. To try something without touching what is stored, uncomment a line in the tab's `edited { }` block.
//
//  Every tab ends in `IntelligenceSamples.shown(…)`. It does nothing: a playground's values are for the canvas, and without a use the compiler warns about each of them on every build.
//
//  Debug builds only, and only where the Playgrounds and Foundation Models modules exist.
//

#if DEBUG && canImport(Playgrounds) && canImport(FoundationModels)
import Foundation
import CoreGraphics
import CoreText
import FoundationModels
import Playgrounds

// MARK: - System model

#Playground("System model") {
    // "AFM 3 Core Advanced" on newer hardware, "AFM 3 Core" on the rest. A device has one; an app can't choose.
    let name = AppleIntelligence.modelName ?? "unavailable"
    let availability = SystemLanguageModel.default.availability
    let contextSize = AppleIntelligence.contextSize
    let readsImages = AppleIntelligence.readsImages
    let canThink = AppleIntelligence.supportsReasoning
    let languages = SystemLanguageModel.default.supportedLanguages.map(\.minimalIdentifier).sorted()

    // PICTURE PLANNER (consider removing): how it takes a picture in — tiles of so many pixels, so many tokens each, so many at most. Measured by asking what blank pictures cost.
    let geometry = await AppleIntelligence.imageGeometry()

    // What the two prompts cost before any evidence or picture is added.
    let model = SystemLanguageModel.default
    let transcriptionPromptTokens = try await model.tokenCount(for: Instructions(OCREngineConfiguration.defaultPrompt))
    let titleInstructionsTokens = try await model.tokenCount(for: Instructions(ProjectTitleSuggester.titleSessionInstructions))
    let suggestionsInstructionsTokens = try await model.tokenCount(for: Instructions(ProjectTitleSuggester.suggestionsSessionInstructions))

    IntelligenceSamples.shown(name, availability, contextSize, readsImages, canThink, languages, geometry, transcriptionPromptTokens, titleInstructionsTokens, suggestionsInstructionsTokens)
}

// MARK: - Titles

#Playground("Automatic title") {
    // What a Debug build would ask with right now (Settings ▸ Import and Storage); `.standard(for:)` is what ships. Uncomment a line to try something else for this run only.
    let request = IntelligenceSamples.edited(ProjectTitleSuggester.Request.current(for: .automaticTitle)) { request in
        // request.options.sampling = .systemDefault
        // request.options.temperature = 0.7
        // request.instructions = "…"
        // request.includesSchemaInPrompt = false
    }

    let dossier = IntelligenceSamples.bookDossier
    let prompt = ProjectTitleSuggester.prompt(for: dossier, instruction: "\n" + request.closingInstruction)

    // The model's answer with nothing held back, then what the app would do with it.
    let answer = try await ProjectTitleSuggester.titleAnswer(from: dossier, request: request)
    let titleThatWouldBeUsed = answer.flatMap { ProjectTitleSuggester.accepted($0, request: request) }

    // The same request three more times: with greedy sampling every answer is the same; with any other, this is how much they differ.
    var repeats: [String] = []
    for _ in 0..<3 {
        if let again = try await ProjectTitleSuggester.titleAnswer(from: dossier, request: request) {
            repeats.append("\(again.rawTitle) (\(again.confidence))")
        }
    }

    IntelligenceSamples.shown(prompt, answer, titleThatWouldBeUsed, repeats)
}

#Playground("Name suggestions") {
    let request = IntelligenceSamples.edited(ProjectTitleSuggester.Request.current(for: .renameSuggestions)) { request in
        // request.options.sampling = .topK
        // request.closingInstruction = "…"
    }

    let dossier = IntelligenceSamples.bookDossier
    let prompt = ProjectTitleSuggester.prompt(for: dossier, instruction: "\n" + request.closingInstruction)

    // As the rename field gets them: one at a time, best first, never the name the project already has.
    let evidence = ProjectTitleSuggester.Evidence(dossier: dossier, cacheData: nil, fingerprints: [:])
    var names: [String] = []
    let started = ContinuousClock.now
    var secondsToFirstName: Double?
    for await name in ProjectTitleSuggester.titleSuggestions(from: evidence, excluding: "Import May 10, 2026", request: request) {
        if names.isEmpty { secondsToFirstName = (ContinuousClock.now - started) / .seconds(1) }
        names.append(name)
    }
    let seconds = (ContinuousClock.now - started) / .seconds(1)

    // A dossier with little to go on: a receipt. The last name should be a plain description.
    var sparseNames: [String] = []
    let sparse = ProjectTitleSuggester.Evidence(dossier: IntelligenceSamples.receiptDossier, cacheData: nil, fingerprints: [:])
    for await name in ProjectTitleSuggester.titleSuggestions(from: sparse, excluding: "Import May 10, 2026", request: request) {
        sparseNames.append(name)
    }

    IntelligenceSamples.shown(prompt, names, secondsToFirstName, seconds, sparseNames)
}

#Playground("Chapter names") {
    let request = IntelligenceSamples.edited(ProjectTitleSuggester.Request.current(for: .chapterSuggestions)) { request in
        // request.options.sampling = .topK
        // request.instructions = "…"
    }

    // A chapter opening with its running header found (what Smart Cleanup's analysis contributes), then the same pages without it: a chapter marked before the rest of the book has anything in common.
    let dossier = IntelligenceSamples.chapterDossier
    let prompt = ChapterTitleSuggester.prompt(for: dossier, instruction: "\n" + request.closingInstruction)
    let promptTokens = try await SystemLanguageModel.default.tokenCount(for: Instructions(prompt))

    func names(for dossier: ChapterTitleSuggester.Dossier) async -> [String] {
        let evidence = ChapterTitleSuggester.Evidence(
            dossier: dossier, chapterPages: 31...48, endsAtNextChapter: false,
            cacheData: nil, fingerprints: [:], excludedNames: ["Chapter 3", "The Wind in the Willows"] + dossier.otherChapterTitles
        )
        var names: [String] = []
        for await name in ChapterTitleSuggester.titleSuggestions(from: evidence, request: request) { names.append(name) }
        return names
    }
    let started = ContinuousClock.now
    let withRunningHeader = await names(for: dossier)
    let seconds = (ContinuousClock.now - started) / .seconds(1)

    let bare = IntelligenceSamples.edited(dossier) { $0.chapterHeaders = []; $0.visionTitles = [] }
    let fromThePagesAlone = await names(for: bare)

    IntelligenceSamples.shown(prompt, promptTokens, withRunningHeader, seconds, fromThePagesAlone)
}

// MARK: - Reading a page

// PICTURE PLANNER (consider removing): this tab goes with PageImagePlanner.swift.
#Playground("Page pictures") {
    // A letter-size page at 300 dpi. 46 px is 11 pt type, 34 px is 8 pt; `columns: 2` sets the text in two columns under a headline.
    let page = IntelligenceSamples.page(pointSize: 34, columns: 1)

    // Vision's layout of it — what every import has, whatever the engine.
    let layout = try await VisionDocumentRecognizer.recognize(page.image, orientation: .up)
    let lineCount = layout.allLines.count

    // How this machine's model takes pictures in (`.coreAdvanced3` is the measured geometry of AFM 3 Core Advanced, for a machine without the model).
    let geometry = await AppleIntelligence.imageGeometry() ?? .coreAdvanced3

    // The plan: the page whole, or its regions in reading order, each in as few strips as make its print legible.
    let runs = PageImagePlanner.readingRuns(PageImagePlanner.blocks(of: layout)).map(\.count)
    let regions = PageImagePlanner.regions(for: layout, imageWidth: page.image.width, imageHeight: page.image.height, geometry: geometry, maximumImages: PageImagePlanner.maximumPictures)
    let pictures = PageImagePlanner.images(of: page.image, regions: regions, geometry: geometry)
    let pictureSizes = pictures.map { "\($0.width) × \($0.height)" }

    // What they cost, counted by the model — next to what the scan costs as imported, which is less, and is the worse picture.
    let model = SystemLanguageModel.default
    let plannedTokens = try await model.tokenCount(for: Prompt { for picture in pictures { Attachment(picture) } })
    let asImportedTokens = try await model.tokenCount(for: Prompt { Attachment(page.image) })

    IntelligenceSamples.shown(lineCount, runs, pictureSizes, plannedTokens, asImportedTokens)
}

#Playground("Read a page") {
    let page = IntelligenceSamples.page(pointSize: 34, columns: 1)

    // The options a Debug build would read with right now (Settings ▸ OCR Engine), and its prompt.
    let configuration = await MainActor.run { OCREngineSettings.shared.configuration }
    let options = IntelligenceSamples.edited(configuration.appleIntelligence) { options in
        // options.sampling = .systemDefault
        // options.guardrails = .systemDefault
    }
    let pageOptions = IntelligenceSamples.edited(configuration.appleIntelligencePage) { page in
        // PICTURE PLANNER (consider removing): the switch. `false` is the API as documented — the scan as it is, scaled by the framework.
        // page.plansPictures = false
    }

    let layout = try await VisionDocumentRecognizer.recognize(page.image, orientation: .up)
    let transcriber = AppleIntelligenceTranscriber(options: options, page: pageOptions)
    let reading = try await transcriber.read(page.image, orientation: .up, prompt: configuration.transcriptionPrompt, layout: layout)

    let markdown = reading.text
    // PICTURE PLANNER (consider removing): empty when the scan went as it is.
    let pictures = reading.pictureSizes.map { "\(Int($0.width)) × \(Int($0.height))" }
    let tokens = "prompt \(reading.inputTokens), answer \(reading.outputTokens)"
    let seconds = reading.seconds

    // The page's words are known, so the reading can be marked: words of the page that aren't in the answer, and the same for Vision's own reading.
    let wordsOnThePage = IntelligenceSamples.words(of: page.text).count
    let wordsWrong = IntelligenceSamples.wordsMissing(from: reading.text, of: page.text)
    let wordsVisionGotWrong = IntelligenceSamples.wordsMissing(from: layout.transcript, of: page.text)

    IntelligenceSamples.shown(markdown, pictures, tokens, seconds, wordsOnThePage, wordsWrong, wordsVisionGotWrong)
}

// MARK: - Free prompt

#Playground("Free prompt") {
    // A bare session, for trying a prompt or an option on its own.
    let options = IntelligenceSamples.edited(AppleIntelligenceOptions.standard) { options in
        // options.guardrails = .systemDefault
        // options.sampling = .topK
        // options.temperature = 1
    }
    let model = options.makeModel()

    let instructions = "You name scanned documents. Answer with a title only."
    let prompt = "First lines of the first page:\n- THE WIND IN THE WILLOWS\n- by Kenneth Grahame"

    let session = LanguageModelSession(model: model, instructions: instructions)
    let response = try await session.respond(to: prompt, options: options.generationOptions, contextOptions: options.contextOptions(for: model))
    let answer = response.content
    let usage = "prompt \(response.usage.input.totalTokenCount) tokens (\(response.usage.input.cachedTokenCount) cached), answer \(response.usage.output.totalTokenCount)"

    // Everything the session holds afterwards: the instructions, the prompt, the answer.
    let transcript = session.transcript

    IntelligenceSamples.shown(answer, usage, transcript)
}

// MARK: - Samples

/// What the playgrounds work on: dossiers as an import would gather them, and pages drawn with Core Text so their words are known.
nonisolated enum IntelligenceSamples {
    /// `value` after `edit` has had its way with it — so a tab can offer changes as commented-out lines without a `var` the compiler complains was never changed.
    static func edited<Value>(_ value: Value, _ edit: (inout Value) -> Void) -> Value {
        var value = value
        edit(&value)
        return value
    }

    /// Does nothing. A playground's values are there to be looked at in the canvas; naming them here is the use the compiler asks for.
    static func shown(_ values: Any?...) {}

    /// A scanned book: a title page, a running header, chapters.
    static let bookDossier = ProjectTitleSuggester.Dossier(
        firstPageLines: ["THE WIND IN THE WILLOWS", "by Kenneth Grahame", "Methuen & Co.", "London"],
        secondPageLines: ["The Wind in the Willows", "CHAPTER I", "THE RIVER BANK", "The Mole had been working very hard all the morning, spring-cleaning his little home."],
        lastPageLines: ["The Wind in the Willows", "and the Mole was left alone with his thoughts."],
        visionTitles: ["THE WIND IN THE WILLOWS"],
        repeatedHeaders: ["The Wind in the Willows"],
        chapterTitles: ["The River Bank", "The Open Road", "The Wild Wood"],
        fileNameHint: "Scan 0001.jpg",
        pageCount: 212
    )

    /// The third chapter of the same book, as the page list's title field would gather it: the page the chapter opens on, the top of the next, and what Smart Cleanup's analysis found repeated.
    static let chapterDossier = ChapterTitleSuggester.Dossier(
        chapterNumber: 3,
        documentName: "The Wind in the Willows",
        documentPageCount: 212,
        openingPageText: """
            III
            THE WILD WOOD
            THE Mole had long wanted to make the acquaintance of the Badger. He seemed, by all accounts, to be such an important personage and, though rarely visible, to make his unseen influence felt by everybody about the place.
            But whenever the Mole mentioned his wish to the Water Rat he always found himself put off. "It's all right," the Rat would say. "Badger'll turn up some day or other—he's always turning up—and then I'll introduce you."
            """,
        followingPageText: """
            THE WILD WOOD
            "Couldn't you ask him here—dinner or something?" said the Mole.
            "He wouldn't come," replied the Rat simply. "Badger hates Society, and invitations, and dinner, and all that sort of thing."
            """,
        visionTitles: ["THE WILD WOOD"],
        chapterHeaders: ["The Wild Wood"],
        documentHeaders: ["The Wind in the Willows"],
        otherChapterTitles: ["The River Bank", "The Open Road"]
    )

    /// One page with nothing that is clearly a title.
    static let receiptDossier = ProjectTitleSuggester.Dossier(
        firstPageLines: ["HARLOW & SONS HARDWARE", "214 Mill Street", "Tel. 555-0142", "12 box nails 4.20", "1 claw hammer 18.50", "TOTAL 22.70", "Thank you"],
        fileNameHint: "IMG_2231.heic",
        pageCount: 1
    )

    static let headline = "The Harbour at Port Ellery"

    static let paragraphs = [
        "Tobias Crane arrived at Port Ellery on the fourteenth of March, 1887, carrying a single trunk and a letter of introduction addressed to Captain Ignatius Wolcott. The harbour master, a narrow man named Bartholomew Finch, examined the letter twice before admitting that the captain had sailed for Valparaiso nine days earlier aboard the Marguerite.",
        "\"You will find lodging at Mrs. Abernathy's, on Saltmarsh Lane,\" Finch said. \"She charges four shillings a week and does not tolerate pipe smoke.\"",
        "Crane thanked him and walked up the quay. The town was smaller than the gazetteer had promised: two streets of grey stone houses, a chandlery, the Customs office, and a chapel whose bell had cracked in the winter of 1871. Beyond the breakwater, eleven fishing smacks rode at anchor, their tan sails furled against a wind from the north-east.",
        "At the lodging house he was shown a room under the eaves. From its window he could see the lighthouse on Kittiwake Rock, which Wolcott's letters had described so often that Crane felt he already knew its keeper, old Ezekiel Thorne, and the keeper's daughter Rosalind, who kept the logbook.",
        "He unpacked his instruments that evening: a brass sextant by Troughton & Simms, two chronometers, a barometer, and the surveying chain his father had carried through Lincolnshire. The Admiralty had allowed him 240 pounds and six months to chart the shoals between Port Ellery and Dunmorrow Head, where three vessels had been lost since 1879.",
        "\"Six months,\" Mrs. Abernathy said, setting down a plate of herring. \"Mr. Wolcott said the same, and he stayed eleven years.\"",
        "The first soundings were taken on the nineteenth, from a hired yawl called the Petrel. Her owner, Josiah Pengelly, charged two shillings a tide and talked without pause about the wreck of the Corinthian, which had struck the Hag's Teeth in a fog so thick that her bosun, Amos Trevithick, swore he heard the Dunmorrow bell ringing from the wrong quarter. Crane wrote the depths in a green notebook: seven fathoms off the Customs steps, four and a half over the Middle Bank, barely nine feet at low water where the chart of 1852 showed a clear channel.",
        "By April he had measured a base line of 1,640 yards along Hollin Sands and fixed the positions of Kittiwake Rock, St. Petroc's tower, and the beacon on Gallows Point. Rosalind Thorne rowed out twice a week with the lighthouse tide tables, which she had kept in her own hand since she was fourteen. Her figures disagreed with the Admiralty's by as much as forty minutes at the springs, and Crane, after a fortnight of checking, concluded that hers were right.",
        "He wrote to the Hydrographer, Captain Frederick Evans, on the second of May. \"The published tables for this coast appear to have been computed from observations at Falmouth and carried eastward by rule,\" he wrote. \"I enclose a comparison for the months of March and April, with the keeper's record, and respectfully suggest that a tide gauge be established at Port Ellery before the survey proceeds.\"",
        "No reply came for seven weeks. In the meantime the Petrel lost her mast off Dunmorrow Head, Pengelly raised his price to three shillings, and Mrs. Abernathy's nephew Cuthbert, a clerk at the Customs office, began calling at the lodging house on Sundays to ask what, precisely, the gentleman from London was drawing."
    ]

    /// A page of the sample text — a headline and ten paragraphs, about 575 words — black on white at `width` × `height` pixels, and the words that were drawn. Text that doesn't fit at `pointSize` is left off the page *and* out of `text`.
    /// - Parameters:
    ///   - pointSize: the body type's size in pixels (at 300 dpi: 46 is 11 pt, 34 is 8 pt).
    ///   - columns: 1, or 2 for two columns under the headline.
    static func page(pointSize: CGFloat, columns: Int = 1, width: Int = 2550, height: Int = 3300) -> (image: CGImage, text: String) {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        /// Draws `text` into `rect` (Core Graphics coordinates: y runs up) and returns what fit.
        func draw(_ text: String, size: CGFloat, bold: Bool = false, in rect: CGRect) -> String {
            var lineSpacing = size * 0.3
            var paragraphSpacing = size * 0.55
            let style = withUnsafeBytes(of: &lineSpacing) { line in
                withUnsafeBytes(of: &paragraphSpacing) { paragraph in
                    CTParagraphStyleCreate([
                        CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: line.baseAddress!),
                        CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: paragraph.baseAddress!)
                    ], 2)
                }
            }
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName((bold ? "Georgia-Bold" : "Georgia") as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style
            ])
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
            CTFrameDraw(frame, context)
            return (text as NSString).substring(to: CTFrameGetVisibleStringRange(frame).length)
        }

        let margin = CGFloat(width) * 0.118
        let textWidth = CGFloat(width) - 2 * margin
        let headlineHeight = pointSize * 4
        var drawn = draw(headline, size: pointSize * 2, bold: true, in: CGRect(x: margin, y: CGFloat(height) - margin - headlineHeight, width: textWidth, height: headlineHeight))
        let body = CGRect(x: margin, y: margin, width: textWidth, height: CGFloat(height) - 2 * margin - headlineHeight - pointSize)

        if columns == 2 {
            let gutter = CGFloat(width) * 0.047
            let columnWidth = (textWidth - gutter) / 2
            let half = paragraphs.count * 3 / 5
            drawn += "\n" + draw(paragraphs[..<half].joined(separator: "\n"), size: pointSize, in: CGRect(x: body.minX, y: body.minY, width: columnWidth, height: body.height))
            drawn += "\n" + draw(paragraphs[half...].joined(separator: "\n"), size: pointSize, in: CGRect(x: body.minX + columnWidth + gutter, y: body.minY, width: columnWidth, height: body.height))
        } else {
            drawn += "\n" + draw(paragraphs.joined(separator: "\n"), size: pointSize, in: body)
        }
        return (context.makeImage()!, drawn)
    }

    /// The words of `text`: its runs of letters and digits, in lower case.
    static func words(of text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// How many words of `truth` are not in `answer` (each as often as it occurs). Order doesn't count: a page read in the wrong order has every word.
    static func wordsMissing(from answer: String, of truth: String) -> Int {
        var written: [String: Int] = [:]
        for word in words(of: answer) { written[word, default: 0] += 1 }
        var missing = 0
        for word in words(of: truth) {
            if let count = written[word], count > 0 {
                written[word] = count - 1
            } else {
                missing += 1
            }
        }
        return missing
    }
}
#endif

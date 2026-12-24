//
//  DigestView.swift
//  MultiScan
//
//  MultiScan Digest: the project as one continuous, beautifully typeset text — for *reading* what was scanned rather than reviewing it page by page.
//
//  ## Compilation
//  Pages flow into each other. `DigestComposer` joins consecutive pages with a single space when neither side already supplies whitespace (a page ending mid-sentence continues on the next line of the next page); the space exists only in the composed string — nothing is written back to the pages. A table or an illustration keeps a line to itself, so beside one the pages are joined with a line break. **Page numbers and running heads are left out**, or they would stand in the middle of that sentence: "…caught his eye, THE RIVER BANK 7 and as he gazed…". They are found by `DocumentStructure`, in the very text that is about to be typeset, and only what is certain goes (`PageStructure.outsideReadingFlow`). Footnotes stay. Chapter titles (`Page.sectionTitle`) become headings; optional faint page markers show where each scan began. Everything comes from the export cache (one read) with the pages' raw text as the fallback, exactly like export.
//
//  ## Typography
//  `DigestSettings` (UserDefaults-backed, shared across projects) holds the theme (paper/sepia/night/…), font family, size, kerning, and line spacing. The composer re-normalizes every run onto the chosen font — bold/italic traits and heading scale survive via `RichTextArchiver.normalizing(_:to:baseSizeOfExisting:)` — then stamps kerning, paragraph spacing, and the theme's text color. Illustrations render through the same attachment view providers as the editor.
//
//  ## Presentation
//  `ReviewView` presents it as a sheet or full-screen cover (compact size class?). The text sits in a reading column capped at `DigestView.maximumColumnWidth`.
//

import SwiftUI
import SwiftData
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Settings

/// Reading themes. Colors are deliberately fixed (not dynamic system colors) so "Paper" is paper in Dark Mode too.
nonisolated enum DigestTheme: String, CaseIterable, Codable, Sendable {
    case system, paper, sepia, night, highContrast

    var label: LocalizedStringResource {
        switch self {
        case .system: LocalizedStringResource("System", comment: "Digest theme")
        case .paper: LocalizedStringResource("Paper", comment: "Digest theme")
        case .sepia: LocalizedStringResource("Sepia", comment: "Digest theme")
        case .night: LocalizedStringResource("Night", comment: "Digest theme")
        case .highContrast: LocalizedStringResource("High Contrast", comment: "Digest theme")
        }
    }

    /// `nil` = follow the system appearance (dynamic label/background colors).
    var textColor: PlatformColor? {
        switch self {
        case .system: nil
        case .paper: PlatformColor(red: 0.13, green: 0.12, blue: 0.11, alpha: 1)
        case .sepia: PlatformColor(red: 0.36, green: 0.27, blue: 0.17, alpha: 1)
        case .night: PlatformColor(red: 0.85, green: 0.85, blue: 0.83, alpha: 1)
        case .highContrast: .black
        }
    }

    var backgroundColor: Color? {
        switch self {
        case .system: nil
        case .paper: Color(red: 0.98, green: 0.97, blue: 0.94)
        case .sepia: Color(red: 0.96, green: 0.91, blue: 0.80)
        case .night: Color(red: 0.09, green: 0.09, blue: 0.10)
        case .highContrast: .white
        }
    }

    var prefersDarkChrome: Bool { self == .night }
}

/// Font families offered in the Digest. Names resolve through `PlatformFont(name:size:)`; `.system`/`.serif` use the system designs so Dynamic Type and the New York face come for free.
nonisolated enum DigestFontChoice: String, CaseIterable, Codable, Sendable {
    case system, serif, georgia, palatino, charter, times, helvetica, avenir, menlo

    var label: String {
        switch self {
        case .system: String(localized: "System (San Francisco)")
        case .serif: String(localized: "System Serif (New York)")
        case .georgia: "Georgia"
        case .palatino: "Palatino"
        case .charter: "Charter"
        case .times: "Times New Roman"
        case .helvetica: "Helvetica Neue"
        case .avenir: "Avenir Next"
        case .menlo: "Menlo"
        }
    }

    func font(size: CGFloat) -> PlatformFont {
        switch self {
        case .system:
            return .systemFont(ofSize: size)
        case .serif:
            #if os(macOS)
            let descriptor = NSFont.systemFont(ofSize: size).fontDescriptor.withDesign(.serif) ?? NSFont.systemFont(ofSize: size).fontDescriptor
            return NSFont(descriptor: descriptor, size: size) ?? .systemFont(ofSize: size)
            #else
            let descriptor = UIFont.systemFont(ofSize: size).fontDescriptor.withDesign(.serif) ?? UIFont.systemFont(ofSize: size).fontDescriptor
            return UIFont(descriptor: descriptor, size: size)
            #endif
        case .georgia: return PlatformFont(name: "Georgia", size: size) ?? .systemFont(ofSize: size)
        case .palatino: return PlatformFont(name: "Palatino", size: size) ?? .systemFont(ofSize: size)
        case .charter: return PlatformFont(name: "Charter", size: size) ?? .systemFont(ofSize: size)
        case .times: return PlatformFont(name: "Times New Roman", size: size) ?? .systemFont(ofSize: size)
        case .helvetica: return PlatformFont(name: "Helvetica Neue", size: size) ?? .systemFont(ofSize: size)
        case .avenir: return PlatformFont(name: "Avenir Next", size: size) ?? .systemFont(ofSize: size)
        case .menlo: return PlatformFont(name: "Menlo", size: size) ?? .systemFont(ofSize: size)
        }
    }

    /// What stands in for this font in text that leaves the app. The system's own fonts go into a file under private names (".NewYork-Regular") that nothing else can look up, not even the Mac's own RTF reader, which takes Times and loses bold and italic.
    var exported: DigestFontChoice {
        switch self {
        case .system: .helvetica
        case .serif: .georgia
        default: self
        }
    }
}

/// The reader's typography, as a value the composer can take off the main actor. Stored as it is (`DigestSettings`), so the property names are the keys of what is on people's devices.
nonisolated struct DigestTypography: Codable, Equatable, Sendable {
    var theme: DigestTheme
    var font: DigestFontChoice
    var fontSize: Double
    /// Points of extra tracking per glyph (0 = font default).
    var kerning: Double
    /// Line height multiple (1.0 = font default, 1.6 = airy).
    var lineSpacing: Double
    var showsChapterHeadings: Bool
    var showsPageMarkers: Bool

    static let `default` = DigestTypography(theme: .paper, font: .serif, fontSize: 18, kerning: 0, lineSpacing: 1.35, showsChapterHeadings: true, showsPageMarkers: false)
}

/// UserDefaults-backed Digest preferences (one instance per Digest view; the values are global, not per project).
///
/// A property for each value, and not one `typography`: observation goes by stored property, and the reader, which only needs the theme, would be drawn again at every step of a slider.
@Observable
final class DigestSettings {
    private static let key = "digestTypography"
    private let defaults: UserDefaults

    var theme: DigestTheme { didSet { persist() } }
    var font: DigestFontChoice { didSet { persist() } }
    var fontSize: Double { didSet { persist() } }
    var kerning: Double { didSet { persist() } }
    var lineSpacing: Double { didSet { persist() } }
    var showsChapterHeadings: Bool { didSet { persist() } }
    var showsPageMarkers: Bool { didSet { persist() } }

    var typography: DigestTypography {
        DigestTypography(theme: theme, font: font, fontSize: fontSize, kerning: kerning, lineSpacing: lineSpacing, showsChapterHeadings: showsChapterHeadings, showsPageMarkers: showsPageMarkers)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let base = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(DigestTypography.self, from: $0) } ?? .default
        theme = base.theme
        font = base.font
        fontSize = base.fontSize
        kerning = base.kerning
        lineSpacing = base.lineSpacing
        showsChapterHeadings = base.showsChapterHeadings
        showsPageMarkers = base.showsPageMarkers
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(typography) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

// MARK: - Composer

/// The composed Digest text. `NSAttributedString` isn't Sendable; the instance is built inside the compose task and never mutated afterwards (same reasoning as `TextExportResult`).
nonisolated struct DigestText: @unchecked Sendable {
    let attributedText: NSAttributedString
    static let empty = DigestText(attributedText: NSAttributedString())
}

nonisolated enum DigestComposer {

    /// Marks a page marker's run in the composed content, so `styled` can size it against the body font it is given.
    static let pageMarkerAttribute = NSAttributedString.Key("co.jservices.multiscan.digestPageMarker")

    /// The Digest's text before any typography: every page decoded and joined, chapter headings and page markers in place, all on the **storage font** — the form `styled` scales from. Off the main actor; the result is immutable and handed back. Returns `.empty` when the task is cancelled.
    ///
    /// Separate from the typography (`typeset`) on purpose: `DigestView` keeps this and repeats only the other half. What the Digest *says* depends on the pages and two switches, how it *looks* on the typography. Composed in one piece, every step of the size slider decoded every page of the book again.
    ///
    /// Headings, markers, and the joining spaces used to be set in the reader's font at its size and then scaled *again* as if they were storage-size text: at 18 pt a chapter title came out at 40 pt instead of 29, at 32 pt at 126, and a page marker — meant to be smaller than the body — larger than it.
    @concurrent
    static func content(from snapshots: [TextExporter.PageSnapshot], showsChapterHeadings: Bool, showsPageMarkers: Bool) async -> DigestText {
        let baseFont = PageTextStyle.storageFont
        let output = NSMutableAttributedString()
        var dummy = false

        // Every page first: what is a header on one of them, the others tell.
        var texts: [NSMutableAttributedString] = []
        texts.reserveCapacity(snapshots.count)
        for (index, snapshot) in snapshots.enumerated() {
            if index % 50 == 0, Task.isCancelled { return .empty }
            texts.append(NSMutableAttributedString(attributedString: snapshot.decodedText()))
        }
        let structure = DocumentStructure.analyze(zip(snapshots, texts).map { DocumentStructure.Source(pageNumber: $0.pageNumber, text: $1.string) })
        for (page, text) in zip(structure.pages, texts) {
            TextManipulationService.remove(page.outsideReadingFlow, from: text)
        }

        for (index, snapshot) in snapshots.enumerated() {
            if index % 50 == 0, Task.isCancelled { return .empty }

            // Illustrations and tables stay as reference attachments: the Digest renders them with the editor's view providers. (Resolved, every illustration became the text "[Illustration]", and one native table on the Mac took the pictures of the whole book away — see `TextTableRendering`.) `shareable` resolves them.
            let resolved = TextExporter.resolveAttachments(in: texts[index], captures: [], options: digestOptions, baseFont: baseFont, hasImages: &dummy, keepingReferences: true)
            let page = trimmedEdges(resolved)
            let startsWithObject = isObject(at: 0, in: page)

            if showsChapterHeadings, let title = snapshot.sectionTitle, !title.isEmpty {
                if output.length > 0 { output.append(NSAttributedString(string: "\n\n", attributes: [.font: baseFont])) }
                output.append(NSAttributedString(string: title + "\n", attributes: [.font: PageTextStyle.headingFont(level: 1, base: baseFont)]))
            } else if startsWithObject || isObject(at: output.length - 1, in: output) {
                // Tables and illustrations have a line to themselves. (As a real table, in what is shared, one can't even be told from the text it follows on the same line: its first cell joins that.)
                if output.length > 0, !output.mutableString.hasSuffix("\n") {
                    output.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
                }
            } else if output.length > 0, page.length > 0 {
                // Continuous flow: one space between pages, only when neither side already provides whitespace. (Asked of the string's ends directly: `output.string` copies the whole text so far, once per page.)
                let previousEndsWithWhitespace = isWhitespace(output.mutableString.character(at: output.length - 1))
                let nextStartsWithWhitespace = isWhitespace((page.string as NSString).character(at: 0))
                if !previousEndsWithWhitespace && !nextStartsWithWhitespace {
                    output.append(NSAttributedString(string: " ", attributes: [.font: baseFont]))
                }
            }

            if showsPageMarkers {
                let label = snapshot.printedLabel.map { "⟨p. \($0)⟩" } ?? "⟨\(snapshot.pageNumber)⟩"
                // Sized, and colored with the rest, by `styled`.
                output.append(NSAttributedString(string: label + (startsWithObject ? "\n" : " "), attributes: [.font: baseFont, pageMarkerAttribute: true]))
            }

            output.append(page)
        }

        return DigestText(attributedText: output)
    }

    /// `content` set in the reader's typography.
    @concurrent
    static func typeset(_ content: DigestText, typography: DigestTypography) async -> DigestText {
        let bodyFont = typography.font.font(size: typography.fontSize)
        return DigestText(attributedText: styled(content.attributedText, typography: typography, bodyFont: bodyFont))
    }

    /// The Digest text as it leaves the app, encoded: the reference attachments (which only MultiScan can draw) swapped for the illustrations themselves, the font for one that other apps have (`DigestFontChoice.exported`), and the theme's colors taken out — left in, the Night theme's near-white text went into the file, invisible on a white page in any other app.
    ///
    /// Off the main actor: this encodes the whole book as RTF, and as RTFD when it has pictures.
    @concurrent
    static func shareable(_ text: DigestText, captures: [TextExporter.CaptureSnapshot], typography: DigestTypography, suggestedName: String) async -> RichText {
        var options = digestOptions
        options.includeCaptures = true
        var hasImages = false
        let resolved = TextExporter.resolveAttachments(
            in: text.attributedText,
            captures: captures,
            options: options,
            baseFont: typography.font.font(size: typography.fontSize),
            hasImages: &hasImages
        )
        // Takes the colors out as well.
        let shared = RichTextArchiver.normalizing(resolved, to: typography.font.exported.font(size: typography.fontSize), baseSizeOfExisting: typography.fontSize)
        return RichText(shared, suggestedName: suggestedName)
    }

    /// Whether a table or an illustration stands at `index`.
    private static func isObject(at index: Int, in text: NSAttributedString) -> Bool {
        text.length > index && index >= 0 && text.attribute(.attachment, at: index, effectiveRange: nil) != nil
    }

    private static func isWhitespace(_ unit: unichar) -> Bool {
        Unicode.Scalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
    }

    static let digestOptions = ExportOptions(createVisualSeparation: false, separatorStyle: .lineBreak, includePageNumber: false, includeFilename: false, includeStatistics: false, includeChapterHeadings: false, includeCaptures: false, includeDraftReminders: false)

    /// Re-fonts every run onto the Digest font (keeping traits and heading scale), then applies kerning, line spacing, and the theme color.
    static func styled(_ text: NSAttributedString, typography: DigestTypography, bodyFont: PlatformFont) -> NSAttributedString {
        let normalized = NSMutableAttributedString(attributedString: RichTextArchiver.normalizing(text, to: bodyFont, baseSizeOfExisting: PageTextStyle.storageFontSize))
        let fullRange = NSRange(location: 0, length: normalized.length)

        // Set on each paragraph's own style, not laid over the whole text: a table's cells are paragraphs whose style carries their `NSTextTableBlock`, and one style for everything turned a table into a cell per line.
        normalized.enumerateAttribute(.paragraphStyle, in: fullRange) { value, range, _ in
            let existing = value as? NSParagraphStyle
            let paragraph = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            paragraph.lineHeightMultiple = typography.lineSpacing
            #if os(macOS)
            if existing?.textBlocks.isEmpty != false { paragraph.paragraphSpacing = bodyFont.pointSize * 0.6 }
            #else
            paragraph.paragraphSpacing = bodyFont.pointSize * 0.6
            #endif
            normalized.addAttribute(.paragraphStyle, value: paragraph, range: range)
        }

        // Page markers: smaller than the body, whatever the body is.
        normalized.enumerateAttribute(pageMarkerAttribute, in: fullRange) { value, range, _ in
            guard value != nil else { return }
            normalized.addAttribute(.font, value: bodyFont.withSize(max(bodyFont.pointSize * 0.6, 8)), range: range)
            normalized.removeAttribute(pageMarkerAttribute, range: range)
        }

        if typography.kerning != 0 {
            normalized.addAttribute(.kern, value: typography.kerning, range: fullRange)
        }

        // Theme color — or the dynamic label color for the system theme, which the text view needs explicitly (see RichTextArchiver.applyingDisplayColor).
        #if os(macOS)
        let color = typography.theme.textColor ?? NSColor.labelColor
        #else
        let color = typography.theme.textColor ?? UIColor.label
        #endif
        normalized.addAttribute(.foregroundColor, value: color, range: fullRange)
        return normalized
    }

    /// Drops leading/trailing blank lines of a page so joins stay tight; interior line structure is untouched.
    static func trimmedEdges(_ text: NSAttributedString) -> NSAttributedString {
        let string = text.string as NSString
        var start = 0
        var end = string.length
        let whitespace = CharacterSet.whitespacesAndNewlines
        while start < end, let scalar = Unicode.Scalar(string.character(at: start)), whitespace.contains(scalar) { start += 1 }
        while end > start, let scalar = Unicode.Scalar(string.character(at: end - 1)), whitespace.contains(scalar) { end -= 1 }
        guard start > 0 || end < string.length else { return text }
        return text.attributedSubstring(from: NSRange(location: start, length: end - start))
    }
}

// MARK: - View

struct DigestView: View {
    let document: Document
    @Environment(\.dismiss) private var dismiss

    @State private var settings = DigestSettings()
    @State private var text = NSAttributedString()
    /// The size `text` is set in, which lags behind the settings while the slider moves.
    @State private var textBodySize: CGFloat?
    @State private var isComposing = false
    @State private var composeTask: Task<Void, Never>?
    @State private var showTypography = false
    @State private var shareItem: ExportShareItem?
    @State private var isPreparingShare = false

    /// The project's pages as they were when the Digest opened: read once (one cache read, or every page's text when the cache is stale), not at every change of the typography.
    @State private var snapshots: [TextExporter.PageSnapshot]?
    /// The joined, untypeset text and the two switches it was made with — see `DigestComposer.content`. Kept so a change of font, size, spacing, or theme only typesets again.
    @State private var content: (text: DigestText, showsChapterHeadings: Bool, showsPageMarkers: Bool)?
    /// The illustrations this Digest has `CaptureImageStore` hold, released when it closes.
    @State private var borrowedCaptures: Set<UUID> = []

    static let maximumColumnWidth: CGFloat = 720

    /// The "System" theme's background: the platform's text background, so it follows Dark Mode.
    private static var systemReadingBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }

    var body: some View {
        NavigationStack {
            reader
                .navigationTitle(document.name)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { toolbarContent }
        }
        .onAppear { recompose() }
        .task { await registerIllustrations() }
        .modifier(TypographyObserver(settings: settings) { old, new in
            // A slider reports every step of a drag. Size, kerning, and line spacing wait for it to rest; a theme, a font, or a switch is one deliberate choice and is applied at once.
            var settled = old
            settled.fontSize = new.fontSize
            settled.kerning = new.kerning
            settled.lineSpacing = new.lineSpacing
            recompose(after: settled == new ? .milliseconds(150) : nil)
        })
        .onDisappear {
            composeTask?.cancel()
            CaptureImageStore.shared.release(borrowedCaptures)
            borrowedCaptures = []
        }
        .preferredColorScheme(settings.theme.prefersDarkChrome ? .dark : nil)
        #if os(macOS)
        .frame(minWidth: 600, idealWidth: 900, minHeight: 500, idealHeight: 760)
        #endif
    }

    private var reader: some View {
        ZStack {
            (settings.theme.backgroundColor ?? Self.systemReadingBackground)
                .ignoresSafeArea()

            ThemedRichTextView(text: text, bodySize: textBodySize, horizontalInset: 28)
                .frame(maxWidth: Self.maximumColumnWidth)
                .accessibilityLabel("Digest text")

            if isComposing && text.length == 0 {
                ProgressView("Composing…")
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button { dismiss() } label: {
                Label("Done", systemImage: "xmark")
            }
            .keyboardShortcut(.cancelAction)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("Theme", selection: Bindable(settings).theme) {
                    ForEach(DigestTheme.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Theme", systemImage: "paintpalette")
            }

            Menu {
                Picker("Font", selection: Bindable(settings).font) {
                    ForEach(DigestFontChoice.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Font", systemImage: "textformat")
            }

            Button { showTypography.toggle() } label: {
                Label("Typography", systemImage: "textformat.size")
            }
            .popover(isPresented: $showTypography) {
                DigestTypographyControls(settings: settings)
                    .padding()
                    .frame(minWidth: 280)
                    .presentationCompactAdaptation(.popover)
            }

            Button {
                share()
            } label: {
                if isPreparingShare {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Preparing to share")
                } else {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
            .disabled(text.length == 0 || isPreparingShare)
            .exportShareSheet(item: $shareItem)
        }
    }

    /// The attachment views draw an illustration from `CaptureImageStore`, which otherwise only the editor fills — and only for the page it has open. The Digest shows every page, so it has the store hold them all for as long as it is open. The thumbnails are decoded off the main actor; each illustration appears when its own is ready.
    private func registerIllustrations() async {
        // Asked of the pages: they are in memory already (the Digest opens over the review view, whose page list holds them). A single fetch of `PageCapture` by `page.document` was tried and returned other projects' illustrations.
        let borrowed = await CaptureImageStore.shared.holdForReading(document.unwrappedPages.flatMap(\.unwrappedCaptures))
        // Closed in the meantime: `onDisappear` has already run and found nothing to give back.
        if Task.isCancelled {
            CaptureImageStore.shared.release(borrowed)
        } else {
            borrowedCaptures.formUnion(borrowed)
        }
    }

    /// Encodes the Digest for the share sheet — when asked for, not on every recompose, and not on the main actor: it is the whole book as RTF, plus every illustration when there are any.
    private func share() {
        // The pages have been held since the Digest was opened. An illustration that another device has deleted or captured again since can't be read without looking (ModelLiveness.swift).
        guard !isPreparingShare, document.existsInStore else { return }
        let captures = document.pagesInStore().flatMap { TextExporter.captures(of: $0) }
        let shown = DigestText(attributedText: text)
        let typography = settings.typography
        let name = document.name
        isPreparingShare = true
        Task {
            let richText = await DigestComposer.shareable(shown, captures: captures, typography: typography, suggestedName: name)
            isPreparingShare = false
            shareItem = ExportShareItem(richText)
        }
    }

    /// Brings the text up to date with the settings. `delay` lets a slider come to rest first; a later call cancels an earlier one that is still waiting or working.
    private func recompose(after delay: Duration? = nil) {
        composeTask?.cancel()
        let typography = settings.typography
        composeTask = Task {
            if let delay {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            isComposing = true
            defer { if !Task.isCancelled { isComposing = false } }

            let pages: [TextExporter.PageSnapshot]
            if let snapshots {
                pages = snapshots
            } else {
                pages = TextExporter.snapshots(for: document)
                snapshots = pages
            }

            let base: DigestText
            if let content, content.showsChapterHeadings == typography.showsChapterHeadings, content.showsPageMarkers == typography.showsPageMarkers {
                base = content.text
            } else {
                base = await DigestComposer.content(from: pages, showsChapterHeadings: typography.showsChapterHeadings, showsPageMarkers: typography.showsPageMarkers)
                guard !Task.isCancelled else { return }
                content = (base, typography.showsChapterHeadings, typography.showsPageMarkers)
            }

            let typeset = await DigestComposer.typeset(base, typography: typography)
            guard !Task.isCancelled else { return }
            text = typeset.attributedText
            textBodySize = typography.fontSize
        }
    }
}

/// Size, kerning, line spacing, markers — the popover body.
struct DigestTypographyControls: View {
    @Bindable var settings: DigestSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LabeledContent("Size") {
                HStack {
                    Button { settings.fontSize = max(12, settings.fontSize - 1) } label: { Image(systemName: "textformat.size.smaller") }
                        .accessibilityLabel("Smaller text")
                    Slider(value: $settings.fontSize, in: 12...32, step: 1)
                    Button { settings.fontSize = min(32, settings.fontSize + 1) } label: { Image(systemName: "textformat.size.larger") }
                        .accessibilityLabel("Larger text")
                }
            }
            LabeledContent("Kerning") {
                Slider(value: $settings.kerning, in: -0.5...2.0, step: 0.1)
            }
            LabeledContent("Line spacing") {
                Slider(value: $settings.lineSpacing, in: 1.0...2.0, step: 0.05)
            }
            Toggle("Chapter headings", isOn: $settings.showsChapterHeadings)
            Toggle("Page markers", isOn: $settings.showsPageMarkers)
            Button("Reset") {
                let base = DigestTypography.default
                settings.fontSize = base.fontSize
                settings.kerning = base.kerning
                settings.lineSpacing = base.lineSpacing
            }
            .controlSize(.small)
        }
    }
}

/// Owns the typography read so the reader's representable doesn't depend on every slider tick.
private struct TypographyObserver: ViewModifier {
    let settings: DigestSettings
    let onChange: (_ old: DigestTypography, _ new: DigestTypography) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: settings.typography) { old, new in onChange(old, new) }
    }
}

// MARK: - Themed read-only text view

/// Like `RichTextPreview`, but it does **not** stamp the label color (the composer already colored the text for the theme) and it leaves room at the sides for a reading margin.
struct ThemedRichTextView {
    let text: NSAttributedString
    /// The size of its body text, which a copy needs to know (`PageTextView.textBodySize`).
    let bodySize: CGFloat?
    var horizontalInset: CGFloat = 16

    final class Coordinator {
        var lastText: NSAttributedString?
    }
}

#if os(macOS)
extension ThemedRichTextView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let (scrollView, textView) = PageTextView.makeScrollable(editable: false)
        textView.textContainerInset = NSSize(width: horizontalInset, height: 32)
        textView.textBodySize = bodySize
        textView.contentStorage.setAttributedString(text)
        context.coordinator.lastText = text
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? PageTextView else { return }
        textView.textBodySize = bodySize
        if context.coordinator.lastText !== text {
            context.coordinator.lastText = text
            textView.contentStorage.setAttributedString(text)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}
#else
extension ThemedRichTextView: UIViewRepresentable {
    func makeUIView(context: Context) -> PageTextView {
        let textView = PageTextView.make(editable: false)
        textView.textContainerInset = UIEdgeInsets(top: 24, left: horizontalInset, bottom: 24, right: horizontalInset)
        textView.textBodySize = bodySize
        textView.contentStorage.setAttributedString(text)
        context.coordinator.lastText = text
        return textView
    }

    func updateUIView(_ uiView: PageTextView, context: Context) {
        uiView.textBodySize = bodySize
        if context.coordinator.lastText !== text {
            context.coordinator.lastText = text
            uiView.contentStorage.setAttributedString(text)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}
#endif

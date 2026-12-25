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
//  The size in the settings is the one at the system's default text size, and the text is shown larger or smaller with that setting, like everything around it (`DigestView.shownTypography`). Neither the settings nor a shared Digest ever get the scaled size.
//
//  ## Presentation
//  `ReviewView` presents it over its project, and `HomeView` for the one project selected there (View ▸ Read in Digest), as a sheet or full-screen cover (`DigestPresentation`). Over Home nothing has loaded the project's pages yet or kept them up to date, and nothing closes this view before the project is deleted, so it asks whether things still exist before it reads them. The text sits in a reading column capped at `DigestView.maximumColumnWidth`. Every change of the typography sets the whole text again; the words at the top of the window stay there (`ThemedRichTextView.Coordinator.show`).
//
//  ## VoiceOver
//  The whole book is one text view, in which a chapter title is only larger text. `DigestChapterRotor` lists the titles in the Headings rotor. It goes by an attribute the composer puts on them (`chapterTitleAttribute`), which doesn't leave the app: in what is shared, the titles are real headings (`ExportedHeadings`).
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

/// Font families offered in the Digest. Names resolve through `PlatformFont(name:size:)`; `.system`/`.serif` use the system designs, so the New York face comes for free. The fonts have the size they are asked for: it is `DigestView.shownTypography` that follows Dynamic Type.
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

    /// Marks a chapter title, without the line break after it, for `DigestChapterRotor` and `shareable`, which puts the level of the heading in its place.
    static let chapterTitleAttribute = NSAttributedString.Key("co.jservices.multiscan.digestChapterTitle")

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
                let titleFont = PageTextStyle.headingFont(level: 1, base: baseFont)
                output.append(NSAttributedString(string: title, attributes: [.font: titleFont, chapterTitleAttribute: true]))
                output.append(NSAttributedString(string: "\n", attributes: [.font: titleFont]))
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
    /// - Parameter typography: what `text` is set in, and the size it leaves with. Not the text on screen, which has the size the system's text size makes of it (`DigestView.share`).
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
        let shared = NSMutableAttributedString(attributedString: RichTextArchiver.normalizing(resolved, to: typography.font.exported.font(size: typography.fontSize), baseSizeOfExisting: typography.fontSize))
        // What the titles are marked with is for this app's VoiceOver support only. In the file they are headings, with the same levels as in an export.
        let fullRange = NSRange(location: 0, length: shared.length)
        shared.enumerateAttribute(chapterTitleAttribute, in: fullRange) { value, range, _ in
            if value != nil { shared.addAttribute(ExportedHeadings.levelAttribute, value: 2, range: range) }
        }
        ExportedHeadings.markPageHeadings(in: shared, bodySize: typography.fontSize)
        shared.removeAttribute(chapterTitleAttribute, range: fullRange)
        #if os(iOS)
        shared.removeAttribute(.accessibilityTextHeadingLevel, range: fullRange)
        #endif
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

        #if os(iOS)
        // VoiceOver says "heading" when it reads a title.
        normalized.enumerateAttribute(chapterTitleAttribute, in: fullRange) { value, range, _ in
            if value != nil { normalized.addAttribute(.accessibilityTextHeadingLevel, value: 1, range: range) }
        }
        #endif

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

    // MARK: Finding a place in the text

    /// A chapter title and where it stands.
    struct ChapterTitle: Equatable {
        let range: NSRange
        let text: String
    }

    /// The chapter titles of a typeset text, in order.
    static func chapterTitles(in text: NSAttributedString) -> [ChapterTitle] {
        var titles: [ChapterTitle] = []
        text.enumerateAttribute(chapterTitleAttribute, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value != nil { titles.append(ChapterTitle(range: range, text: text.attributedSubstring(from: range).string)) }
        }
        return titles
    }

    /// The title that follows `place`, or the one in front of it. From nowhere (`nil`) it is the first or the last.
    static func chapterTitle(from place: Int?, forward: Bool, in titles: [ChapterTitle]) -> ChapterTitle? {
        guard let place else { return forward ? titles.first : titles.last }
        return forward ? titles.first { $0.range.location > place } : titles.last { $0.range.location < place }
    }

    /// Where the character at `index` of `old` is in `new`, the same pages composed again. Exactly there when only the looks have changed. With chapter headings or page markers switched on or off it is as far through the text as before, which is close: they are spread over all of it.
    static func place(of index: Int, in old: NSAttributedString, after new: NSAttributedString) -> Int {
        guard old.length > 0, old.length != new.length || old.string != new.string else { return min(index, new.length) }
        return min(Int(Double(index) / Double(old.length) * Double(new.length)), new.length)
    }
}

// MARK: - View

/// Digest: full-screen on iPhone, a large sheet elsewhere.
struct DigestPresentation<Digest: View>: ViewModifier {
    @Binding var isPresented: Bool
    let isCompact: Bool
    let onDismiss: () -> Void
    @ViewBuilder let digest: () -> Digest

    func body(content: Content) -> some View {
        #if os(iOS)
        if isCompact {
            content.fullScreenCover(isPresented: $isPresented, onDismiss: onDismiss, content: digest)
        } else {
            content.sheet(isPresented: $isPresented, onDismiss: onDismiss) {
                digest().presentationSizing(.page)
            }
        }
        #else
        content.sheet(isPresented: $isPresented, onDismiss: onDismiss, content: digest)
        #endif
    }
}

struct DigestView: View {
    let document: Document
    @Environment(\.dismiss) private var dismiss

    /// What the system's text size makes of 100 points of body text. Always 100 on the Mac.
    @ScaledMetric(relativeTo: .body) private var textScale = 100.0

    @State private var settings = DigestSettings()
    @State private var text = NSAttributedString()
    /// The size `text` is set in: scaled (`shownTypography`), and behind the settings while the slider moves.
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
                // Drawn again while it closes because the project was deleted, whose name can't be read any more.
                .navigationTitle(document.isLive ? document.name : "")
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
        .onChange(of: textScale) { recompose() }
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

            if isComposing && text.length == 0 {
                ProgressView("Composing…")
            }
        }
    }

    /// Where the reading controls go. ⚠️ On the Mac not `.primaryAction`: a sheet's bar has room for one of those, shows the first and drops the others without a word (macOS 27.4). Font, Typography and Share weren't there. This puts them at the leading end, opposite Done.
    private static var controlsPlacement: ToolbarItemPlacement {
        #if os(macOS)
        .automatic
        #else
        .primaryAction
        #endif
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button { dismiss() } label: {
                Label("Done", systemImage: "xmark")
            }
            .keyboardShortcut(.cancelAction)
        }

        ToolbarItemGroup(placement: Self.controlsPlacement) {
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
                    .modifier(ScrollsAtLargeText())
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
        let borrowed = await CaptureImageStore.shared.holdForReading(Self.illustrations(of: document))
        // Closed in the meantime: `onDisappear` has already run and found nothing to give back.
        if Task.isCancelled {
            CaptureImageStore.shared.release(borrowed)
        } else {
            borrowedCaptures.formUnion(borrowed)
        }
    }

    /// The project's illustrations that the store still has, as they are there: those another device has deleted or captured again can't be read from the objects here (ModelLiveness.swift).
    ///
    /// Asked of the pages. A single fetch of `PageCapture` by `page.document` was tried and returned other projects' illustrations.
    static func illustrations(of document: Document) -> [PageCapture] {
        guard document.existsInStore else { return [] }
        return document.pagesInStore().flatMap(\.unwrappedCaptures).filter { capture in
            guard capture.existsInStore else { return false }
            capture.refetch()
            return true
        }
    }

    /// The settings with the size the text is shown in: the chosen one, as much larger or smaller as the system's text size makes everything else.
    private var shownTypography: DigestTypography {
        var typography = settings.typography
        typography.fontSize *= textScale / 100
        return typography
    }

    /// Encodes the Digest for the share sheet — when asked for, not on every recompose, and not on the main actor: it is the whole book as RTF, plus every illustration when there are any.
    ///
    /// Typeset once more for it, in the size that was chosen: the text on screen has this device's text size in its fonts and its spacing.
    private func share() {
        // The pages have been held since the Digest was opened. An illustration that another device has deleted or captured again since can't be read without looking (ModelLiveness.swift).
        guard !isPreparingShare, let joined = content?.text, document.existsInStore else { return }
        let captures = document.pagesInStore().flatMap { TextExporter.captures(of: $0) }
        let typography = settings.typography
        let name = document.name
        isPreparingShare = true
        Task {
            let typeset = await DigestComposer.typeset(joined, typography: typography)
            let richText = await DigestComposer.shareable(typeset, captures: captures, typography: typography, suggestedName: name)
            isPreparingShare = false
            shareItem = ExportShareItem(richText)
        }
    }

    /// Brings the text up to date with the settings. `delay` lets a slider come to rest first; a later call cancels an earlier one that is still waiting or working.
    private func recompose(after delay: Duration? = nil) {
        composeTask?.cancel()
        let typography = shownTypography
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
                // Deleted since the Digest was asked for. Whoever presents this view closes it.
                guard document.existsInStore else { return }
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

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// A control with its name beside it, or over it where the largest text sizes leave the name no room. The name is only to be seen: the control has it as its label, and iOS would say it twice.
    @ViewBuilder private func row(_ title: LocalizedStringKey, @ViewBuilder control: () -> some View) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).accessibilityHidden(true)
                control()
            }
        } else {
            LabeledContent {
                control()
            } label: {
                Text(title).accessibilityHidden(true)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            row("Size") {
                HStack {
                    Button { settings.fontSize = max(12, settings.fontSize - 1) } label: { Image(systemName: "textformat.size.smaller") }
                        .accessibilityLabel("Smaller text")
                    // Each slider has its label and value on itself: VoiceOver would name neither from the row around this one, and reads a bare slider as a place between its ends.
                    Slider(value: $settings.fontSize, in: 12...32, step: 1)
                        .accessibilityLabel("Size")
                        .accessibilityValue(Text(settings.fontSize, format: .number))
                    Button { settings.fontSize = min(32, settings.fontSize + 1) } label: { Image(systemName: "textformat.size.larger") }
                        .accessibilityLabel("Larger text")
                }
            }
            row("Kerning") {
                Slider(value: $settings.kerning, in: -0.5...2.0, step: 0.1)
                    .accessibilityLabel("Kerning")
                    .accessibilityValue(Text(settings.kerning, format: .number.precision(.fractionLength(0...2))))
            }
            row("Line spacing") {
                Slider(value: $settings.lineSpacing, in: 1.0...2.0, step: 0.05)
                    .accessibilityLabel("Line spacing")
                    .accessibilityValue(Text(settings.lineSpacing, format: .number.precision(.fractionLength(0...2))))
            }
            Toggle(isOn: $settings.showsChapterHeadings) { Text("Chapter headings").fixedSize(horizontal: false, vertical: true) }
            Toggle(isOn: $settings.showsPageMarkers) { Text("Page markers").fixedSize(horizontal: false, vertical: true) }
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

/// The controls don't fit in a popover at the largest text sizes.
private struct ScrollsAtLargeText: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            ScrollView { content }
        } else {
            content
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

    /// On the text view itself, where VoiceOver lands. A SwiftUI label goes to the scroll view around it on the Mac.
    private static var label: String { String(localized: "Digest text") }

    final class Coordinator {
        private(set) var lastText: NSAttributedString?
        private let chapters = DigestChapterRotor()

        /// Puts `text` into the view. When it takes the place of another, the words at the top of the window stay there: the offset is a number of points, and the same offset in larger text is many pages further back.
        func show(_ text: NSAttributedString, in textView: PageTextView) {
            let place = lastText.flatMap { old in
                old.length == 0 ? nil : textView.firstVisibleCharacter.map { DigestComposer.place(of: $0, in: old, after: text) }
            }
            lastText = text
            textView.contentStorage.setAttributedString(text)
            chapters.update(for: text, in: textView)

            guard let place else { return }
            // Twice: the heights of text that isn't laid out are estimates. This lays out the text around the place, and after that it can be put exactly at the top.
            textView.scrollRangeToVisible(NSRange(location: place, length: 0))
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, lastText === text else { return }
                textView.bringToTop(place)
            }
        }
    }
}

/// The chapter titles of the Digest in VoiceOver's Headings rotor. Also those far outside the window, which the system's own rotor can't know of.
///
/// It is given to the text view as one rotor and asked for one title at a time, by where the last one was.
private final class DigestChapterRotor: NSObject {
    private weak var textView: PageTextView?
    private var titles: [DigestComposer.ChapterTitle] = []
    #if os(iOS)
    /// What the view was made with: headings, tables, illustrations (`PageTextView.make`).
    private var ownRotors: [UIAccessibilityCustomRotor]?
    #endif

    /// Takes the titles from `text`, which the view was just given. Without any the view keeps its own Headings rotor, for the headings in the pages.
    func update(for text: NSAttributedString, in textView: PageTextView) {
        self.textView = textView
        titles = DigestComposer.chapterTitles(in: text)
        #if os(macOS)
        // (It takes the place of the view's own, see `PageTextView.accessibilityCustomRotors`. The rotor doesn't retain the delegate; the coordinator holds this.)
        textView.setAccessibilityCustomRotors(titles.isEmpty ? [] : [NSAccessibilityCustomRotor(rotorType: .heading, itemSearchDelegate: self)])
        #else
        let own = ownRotors ?? textView.accessibilityCustomRotors ?? []
        ownRotors = own
        let chapters = UIAccessibilityCustomRotor(systemType: .heading) { [weak self] in self?.result(for: $0) }
        textView.accessibilityCustomRotors = titles.isEmpty ? own : [chapters] + own.filter { $0.systemRotorType != .heading }
        #endif
    }

    #if os(iOS)
    private func result(for predicate: UIAccessibilityCustomRotorSearchPredicate) -> UIAccessibilityCustomRotorItemResult? {
        guard let textView else { return nil }
        let start = textView.beginningOfDocument
        // A range is only good in the view it is from.
        let current = predicate.currentItem.targetElement === textView ? predicate.currentItem.targetRange : nil
        guard let title = DigestComposer.chapterTitle(from: current.map { textView.offset(from: start, to: $0.start) }, forward: predicate.searchDirection == .next, in: titles),
              let first = textView.position(from: start, offset: title.range.location),
              let end = textView.position(from: first, offset: title.range.length) else { return nil }
        return UIAccessibilityCustomRotorItemResult(targetElement: textView, targetRange: textView.textRange(from: first, to: end))
    }
    #endif
}

#if os(macOS)
extension DigestChapterRotor: NSAccessibilityCustomRotorItemSearchDelegate {
    func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        guard let textView else { return nil }
        var place: Int?
        if let current = searchParameters.currentItem, current.targetElement === textView, current.targetRange.location != NSNotFound {
            place = current.targetRange.location
        }
        // What is typed in the rotor's menu.
        let filter = searchParameters.filterString
        let wanted = filter.isEmpty ? titles : titles.filter { $0.text.localizedCaseInsensitiveContains(filter) }
        guard let title = DigestComposer.chapterTitle(from: place, forward: searchParameters.searchDirection == .next, in: wanted) else { return nil }
        let result = NSAccessibilityCustomRotor.ItemResult(targetElement: textView)
        result.targetRange = title.range
        result.customLabel = title.text
        return result
    }
}
#endif

/// The reader's place, asked of the view and not of its viewport layout controller, whose range includes text above the window and may only be read while it lays out. (Tried with a text of 500 pages on macOS and iOS 27.)
private extension PageTextView {
    #if os(macOS)
    /// How much of the view's top is under the toolbar.
    private var hiddenTop: CGFloat { enclosingScrollView?.contentInsets.top ?? 0 }

    /// The first character of the line at the top of the window. `nil` at the very beginning, which stays the beginning, margin included.
    var firstVisibleCharacter: Int? {
        let top = visibleRect.minY + hiddenTop
        guard top > textContainerInset.height else { return nil }
        // A few points further down: a line of which that much is hidden counts as gone.
        return characterIndexForInsertion(at: NSPoint(x: textContainerOrigin.x + 1, y: top + 8))
    }

    /// Scrolls so that the line with the character at `index` is the first in the window, or as far as the text goes.
    func bringToTop(_ index: Int) {
        guard let window else { return }
        let onScreen = firstRect(forCharacterRange: NSRange(location: index, length: 0), actualRange: nil)
        scroll(NSPoint(x: 0, y: convert(window.convertFromScreen(onScreen), from: nil).minY - hiddenTop))
    }
    #else
    /// The first character of the line at the top of the screen. `nil` at the very beginning, which stays the beginning, margin included.
    var firstVisibleCharacter: Int? {
        let top = contentOffset.y + adjustedContentInset.top
        // A few points further down: a line of which that much is hidden counts as gone.
        guard top > textContainerInset.top, let position = closestPosition(to: CGPoint(x: textContainerInset.left + 1, y: top + 8)) else { return nil }
        return offset(from: beginningOfDocument, to: position)
    }

    /// Scrolls so that the line with the character at `index` is the first on screen, or as far as the text goes.
    func bringToTop(_ index: Int) {
        layoutIfNeeded()
        guard let position = position(from: beginningOfDocument, offset: index) else { return }
        let last = max(contentSize.height + adjustedContentInset.bottom - bounds.height, -adjustedContentInset.top)
        setContentOffset(CGPoint(x: contentOffset.x, y: min(caretRect(for: position).minY - adjustedContentInset.top, last)), animated: false)
    }
    #endif
}

#if os(macOS)
extension ThemedRichTextView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let (scrollView, textView) = PageTextView.makeScrollable(editable: false)
        textView.textContainerInset = NSSize(width: horizontalInset, height: 32)
        textView.setAccessibilityLabel(Self.label)
        textView.textBodySize = bodySize
        context.coordinator.show(text, in: textView)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? PageTextView else { return }
        textView.textBodySize = bodySize
        if context.coordinator.lastText !== text { context.coordinator.show(text, in: textView) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}
#else
extension ThemedRichTextView: UIViewRepresentable {
    func makeUIView(context: Context) -> PageTextView {
        let textView = PageTextView.make(editable: false)
        textView.textContainerInset = UIEdgeInsets(top: 24, left: horizontalInset, bottom: 24, right: horizontalInset)
        textView.accessibilityLabel = Self.label
        textView.textBodySize = bodySize
        context.coordinator.show(text, in: textView)
        return textView
    }

    func updateUIView(_ uiView: PageTextView, context: Context) {
        uiView.textBodySize = bodySize
        if context.coordinator.lastText !== text { context.coordinator.show(text, in: uiView) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}
#endif

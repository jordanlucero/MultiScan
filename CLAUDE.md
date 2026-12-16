# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

MultiScan is a multiplatform SwiftUI application (macOS, iOS, iPadOS) that uses SwiftData for persistence. It imports images/PDFs, runs OCR, and provides a review/edit/export workflow for the recognized text.

## Technology Stack

- **Platforms**: macOS 27.0+, iOS/iPadOS 27.0+ (single app target, `SUPPORTED_PLATFORMS = iphoneos iphonesimulator macosx`)
- **UI Framework**: SwiftUI
- **Persistence**: SwiftData
- **Language**: Swift 6.0+
- **IDE**: Xcode 27.0+

## Architecture

### Core Components

1. **MultiScanApp.swift**: Entry point — the `FocusedValues` entries, the scene tree (main window, macOS Settings window), and the post-load maintenance hook. Deliberately small; the menu bar lives in **MultiScanCommands.swift** (`struct MultiScanCommands: Commands`) and the settings panes in **Views/SettingsView.swift**
2. **HomeView.swift**: Document list with creation/import functionality
3. **Views/ReviewView.swift**: The project review screen on every platform and size class — owns the per-project session (`NavigationState`, `PageTextController`, `SmartCleanupModel`, presentation flags), picks the regular (split view + inspector) or compact (stack + bottom sheet) layout by horizontal size class, and declares the one toolbar (see "Multiplatform Architecture")
4. **Views/RichTextSidebar.swift / ThumbnailSidebar.swift / SlideGridView.swift / PageMenuControls.swift**: the text panel, the thumbnail column (macOS + iPad), the iPhone page grid, and the shared menu pieces (`pageContextMenu`, rotation/adjustment/review/scan items, the delete confirmation, and `PageActions` — the one value through which every page menu asks `ReviewView` to do something)
5. **Models.swift**: SwiftData models (`Document`, `Page`)
6. **Views/TextKit/**: The TextKit 2 text engine — platform text views, SwiftUI representables, and the page editing controller (see "TextKit 2 Text Engine")
7. **AppIntents/**: App Intents entities, queries, intents, and App Shortcuts (see "App Intents & Spotlight")
8. **Services/AppModelContainer.swift / ProjectStore.swift / SpotlightIndexer.swift / AppRouter.swift**: process-wide container (+ post-load maintenance), read-side model actor, Spotlight reconciler, deep-link router
9. **Services/ProjectImportPipeline.swift / DroppedFiles.swift / OCRService.swift / PDFImportService.swift / PlatformImage.swift / ImportScratch.swift**: the one import path (file/folder/Photos scanning lives in the pipeline, and so does Home's import queue — how many projects an input makes, one at a time, with notices for what couldn't be read), the drop loader (every item provider of a drop → file URLs), OCR and PDF rendering as stateless `nonisolated enum`s with `@concurrent` work, and the single image codec/orientation utility (HEIC/JPEG encoding, thumbnails, EXIF + rotation)
10. **Services/Preferences.swift**: `DefaultsKey` (the `@AppStorage` keys shared across files) plus the `@Observable` UserDefaults-backed `ExportSettings` (→ `ExportOptions` value) and `NavigationSettings`
11. **2.0 OCR layer** — `Services/OCREngine.swift` (`OCREngineKind`, `OCREngineConfiguration`, `ModelServerPreset`, `OCREngineSettings.shared`), `Services/VisionDocumentRecognizer.swift` (`RecognizeDocumentsRequest` → `VisionDocumentLayout`, whole-page pass + detail bands), `Services/AppleIntelligenceTranscriber.swift` (the **Quality** engine: the system's on-device model, reading the page image), `Services/PageImagePlanner.swift` (⏸ **on trial, marked for removal**: MultiScan preparing the pictures that model is sent — see "The Quality engine"), `Services/AppleIntelligenceOptions.swift` (`AppleIntelligence`: which system model the device has; `AppleIntelligenceOptions`: how a request is run; `AppleIntelligencePageOptions`: the switches for the page-reading code on trial), `Services/ModelTranscriber.swift` (Core AI / model-server transcribers, `GuardedTranscriber`), `Services/ModelServerCatalog.swift` (what a model server has loaded and with which context; LM Studio load/unload), `Services/MarkdownTranscriptConverter.swift` (model markdown → attributed text), `Services/PageSplitter.swift` (Smart Separate's decision), `SharedScan.swift` (`@Model`: the scan two separated pages share) + `Services/PageSeparationService.swift` (separate / rejoin after import, `PageRecognitionService` to read a page again) + `Views/SmartSeparateSheet.swift` (`SmartSeparateModel` + sheet) + `Views/OriginalScanView.swift` (the whole scan behind a separated page), `Services/NormalizedGeometry.swift`. See "OCR Engines & Smart Separate (2.0)".
12. **2.0 structure** — `PageCapture.swift` (artwork captures, `@Model`), `Services/InlineAttachments.swift` (capture/table reference attachments, `TextTableModel`), `Views/TextKit/AttachmentViewProviders.swift` (TextKit 2 view providers + `CaptureImageStore`), `Views/ArtworkCaptureView.swift` (crop overlay + `CaptureService`), `Services/ChapterSections.swift` (chapters as sections; reorder semantics), `Services/ChapterDetector.swift` (**on hold**), `Services/PageNumbering.swift` (+ `Views/PageNumberingSettingsView.swift`), `Services/ProjectTitleSuggester.swift` (Foundation Models), `Views/DigestView.swift` (reading mode), `Views/PageStatusFilterMenu.swift` (shared filter control)
13. **Import as it happens** — `Services/ImportActivity.swift` (`ImportActivity`: one project's import as views observe it; `EngineChoice`; `ImportJournal`), `Views/ImportStatusView.swift` (the status view, the sidebar row and grid button, the spinner beside a page label, the text panel's placeholders, the "which model?" alert), `Services/CloudSyncMonitor.swift` (is CloudKit downloading right now), `Views/ExportShareSheet.swift` (the one share sheet, both platforms). See "Importing while the project is open" and "Sharing".
14. **Apple Intelligence, feature by feature** — three things ask the system model: reading a page (`AppleIntelligenceTranscriber`), the automatic title, and the names while renaming (both `ProjectTitleSuggester`). Each has its own Debug section **beside the feature in Settings** — the first in the OCR Engine pane (`Views/EngineRuntimeOptions.swift`), the other two under "Automatically title projects" (`Views/IntelligenceDebugSections.swift`) — and its own tab in `Playgrounds/AppleIntelligencePlaygrounds.swift`. See "Apple Intelligence: Debug settings and playgrounds".

### Data Models
- **Document**: Container for pages with metadata (name, emoji, storage size). Uses optional `pages` relationship with `unwrappedPages` accessor for CloudKit compatibility.
- **⚠️ Walking a project's pages loads every page's whole row — use `Document.lightweightPages()` when only small columns are needed.** A `Page` row holds its thumbnail and both plain transcripts inline (only the scan, the rich text and the Vision layout are external files); measured on a 3,000-page library, reading one integer per page through `unwrappedPages` cost about 150 MB. `lightweightPages()` fetches the project's pages with `propertiesToFetch` (page number, review mark, `lastModified`, uuid, `plainTextUpdatedAt`, file name, split position, chapter title) and then returns the relationship's own array while those objects are held — SwiftData reuses them (about 6 MB for the same walk), and the result has the same pages, observation, and pending changes as `unwrappedPages`. Any other property read loads that one page. Everything that looks at *every project* goes through it: Home's cards (`DocumentCardMetadata`, `lastModifiedPage`, `completionPercentage`, the VoiceOver label), the launch-time integrity pass and backfill, `ProjectStore.fingerprints()` and `makeProjectEntity`, `isAwaitingCloudData`. It costs one query per call, so **never call it (or `lastModifiedDate`, which does) inside a sort's comparison** — `ProjectStore.modificationDates(of:)` reads the dates once. Inside an open project the pages are loaded anyway (the sidebar shows every thumbnail); `unwrappedPages` is right there. (The predicate is one relationship deep, `page.document`, and its result is only used to warm the objects — never as the answer. A fetch of `PageCapture` by `page?.document?` returned other projects' captures in testing; don't build on two-level relationship predicates without a test.)
- **Page**: Individual page with image, rich text, thumbnails, and display settings. All properties have default values for CloudKit sync.
- **PageCapture** (2.0): an artwork/illustration crop of a page image placed inline in that page's text — pixels (external storage), 400 px thumbnail, source rect (four scalars), `isDraft`, caption. `Page.captures` cascades. The page text carries only a tiny *reference* attachment; see "Inline Attachments (2.0)".
- **SharedScan** (2.0): the original image behind pages Smart Separate split apart — bytes (external storage) stored **once**, `pages` (the two halves), `document` (cascade from `Document.sharedScans`). A separated page has `imageData == nil`, `sharedScan` set, and `imageCrop` (four scalars) saying which region it shows. **Readers never touch `Page.imageData` directly — they use `Page.imageSource` / `sourceImageData`**, or separated pages show nothing. See "Smart Separate".
- **`Page.recognitionState`** (`recognitionStateRaw: Int`, additive): `recognized` (0, the default — every page from before this field), `pending` (the page is in the project, its text hasn't been read), `empty` (read, nothing found). It says *where the text stands*, not what is happening now: whether something is reading a pending page is `ImportActivity`'s runtime state. A pending page has `richTextData == nil`; the `attributedText` setter moves `empty` → `recognized` the first time non-empty text is written, and never back — a page the user empties by hand keeps its editor.
- **"Edited" means edited by hand.** `Page.hasBeenEditedOrReviewed` (what the "this replaces the page's text" confirmations key on) compares `lastModified` with `createdAt`; every path that *reads* a page — import, Recognize Text Again, Restore Apple Vision Text, Smart Separate, and Rejoin when neither half was edited — calls `Page.markTextAsRead()` after writing the text (and undoing a reading puts the page's earlier standing back: `PageRecognitionService.restore`). A new such path must too, or the page counts as edited forever.
- **2.x additive fields** (no schema-version bump): `Document.uuid`, `Document.lastModified`, `Page.uuid`, `Page.plainText` (stored mirror of the RTF, replaces the old computed decode), `Page.plainTextUpdatedAt`. See "Storage additions (2.x)".
- **2.0 (schema 3) additive fields**: `Page.visionLayoutData` / `visionTranscript` / `ocrEngine` / `sectionTitle` / `sectionTitleIsAutomatic` / `splitPosition` / `sharedScan` / `cropX…cropHeight` / `captures`; `Document.printedNumberingData` / `isAutoTitled` / `sharedScans`. See "Storage additions (2.x)".

### Data Flow
- SwiftData `@Model` classes for persistence
- `@Query` property wrapper for reactive data fetching
- `modelContext` from environment for CRUD operations
- `NavigationState` (`@Observable`, one per review view) for page navigation state; `AppRouter` (`@Observable`, one per process) for app-level navigation requests (deep links, search)
- **All observation is `@Observable`** — there is no `ObservableObject`/`@Published`/`@ObservedObject`/`@StateObject` anywhere in the project, and none should be reintroduced. Owners use `@State`, consumers take a plain `let`, and two-way access uses `@Bindable`/`Bindable(_:)`.
- `NavigationSettings.shared` is a **single** app-wide instance. It caches its values in stored properties and only writes through to UserDefaults, so separate instances would silently diverge until relaunch — `NavigationState` (its `init(settings:)` default) and the Settings UI both use `.shared`; only tests pass their own `NavigationSettings(defaults:)`.
- **`NavigationState.currentPageNumber` is the only copy of the current page — and it is `nil` while Import Status is showing** (`showsImportStatus`; the page it stands in for is kept privately and comes back with `hideImportStatus()` / `goToPage`). A view that needs "the page on screen" must cope with none. The thumbnail sidebar, page grid, rotors, and deep links all read it / call `goToPage`; there is no mirrored `selectedPageNumber` `@State` in the review views (there used to be, kept in sync by `onChange` handlers in both directions). Likewise `ReviewView`'s split-view `columnVisibility` is a `Binding` derived from `@AppStorage("showThumbnails")`, not a second piece of state. **⚠️ `@AppStorage` drops the transaction a change is made in** (measured on macOS 27: even `withAnimation { stored.toggle() }` arrives unanimated), so on the Mac the sidebar's slide is attached to the value instead — `.animation(.default, value: showThumbnails)` on the `NavigationSplitView`, `#if os(macOS)`. Without it the column snaps open and shut, from View ▸ Show Thumbnails (which only writes the default) and from the toolbar's own sidebar button alike. Keep it *inside* `.inspector`: the inspector animates by itself, as does the sidebar on iPadOS. (While the sidebar slides *in*, AppKit moves the detail column over and re-fits the picture when it has arrived — `toggleSidebar:` does the same; it is not ours to fix.)
- `ContentView` gives the review view `.id(document.persistentModelID)`, so a deep link that switches straight from one open project to another gets fresh `@State` (navigation, controllers) for the new document.
- **`FocusedValues` entries use `@Entry`** (`MultiScanApp.swift`) — the macro synthesizes the key type and accessors. Don't reintroduce hand-written `FocusedValueKey` conformances. Every entry must be `Optional` with no initializer, since a focused value always defaults to `nil`.

### Concurrency Model

Both targets build with **`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`** and **`SWIFT_APPROACHABLE_CONCURRENCY = YES`** (Swift 6 language mode). The rules that follow from that:

- **Don't write `@MainActor`** on views, controllers, `@Observable` classes, enums of helpers, or functions — it is the default. The few that remain are deliberate: `ProjectStore.shared` (a static on an actor whose initializer reads the main-actor container), the Spotlight trigger installer, the share extension's `openApp` closure type.
- **Mark `nonisolated` what must run off the main actor or satisfy framework protocols**: the `@Model` classes (`ProjectStore` reads them on its model actor), pure helpers (`RichTextArchiver`, `PageTextStyle`, `TextManipulationService`, `TextStatistics`, `PlatformImage`, `OCRService`, `PDFImportService`, `SharedImportInbox`, `SchemaVersioning`), and every `Sendable`/`Codable`/`Transferable` value type that crosses actors (`TextExportCache`, `PageCacheEntry`, `TextExportResult`, `ExportOptions`, `RichText`, the search hits, the query filters…). Actors (`ProjectStore`, `SpotlightIndexer`) keep their own isolation; their statics and nested types are marked `nonisolated` explicitly so the actor can use them synchronously.
- **App Intents types are the exception that stays main-actor isolated.** `nonisolated` on an intent/entity/query *type* is rejected by the compiler because it propagates onto the `@Parameter`/`@Property`/`@Dependency` storage ("'nonisolated' cannot be applied to mutable stored properties"). So those structs take the default. Members that witness the framework's nonisolated requirements are inferred `nonisolated` (the explicit `nonisolated` on `init()`, `title`, `supportedModes`, `parameterSummary`, `displayRepresentation`, `attributeSet`, `transferRepresentation` just makes that visible) — **which includes `perform()`**, so every `perform()` that touches `AppRouter`, the main context, or the pipeline must be written `@MainActor func perform()`; without it the body is nonisolated and those calls fail. A `nonisolated` member that needs a `@Property` value reads it through the backing storage (`_name.wrappedValue`), a plain Sendable stored property readable from any isolation (SE-0434). In a `nonisolated init`, assign the plain stored properties *before* the wrapped ones: a wrapped-property assignment counts as a use of `self`. `MultiScanShortcuts` has no wrappers and is simply `nonisolated`.
- **`nonisolated` on a type does not reach its extensions.** Members declared in `extension SomeNonisolatedType { … }` get the main-actor default, so an extension whose members run off the main actor must be written `nonisolated extension` (the filter/sort extensions in `EntityQueries.swift`, `PlatformFont`, `ProjectTextExport`, the `String` helpers in `ProjectStore`).
- **Background work is `@concurrent`**, never `Task.detached` (the one exception is the fire-and-forget donation cleanup in `ProjectMaintenance`): `OCRService.readLayout` / `primaryText` / `thumbnails` / `optimizedCopy`, `ThumbnailCache.decode`, `PDFImportService.renderPDF`, `ProjectImportPipeline.scan`, `TextExporter.buildResult`, `SmartCleanupModel.computeOptions`, `ImageViewer.decode`, `PlatformImage.heicReencodingInBackground`, `TextExportCacheService.decodeCacheInBackground`, `CreateProjectIntent.stageFiles`. Under approachable concurrency a plain `nonisolated async` function runs on its *caller's* actor, which is what `TextExporter.export` relies on: it takes a non-Sendable argument (a `Document`) and only hands `Sendable` snapshots to the `@concurrent` stage.
- **`@Model` objects never cross actors.** `ProjectStore` returns `Sendable` snapshots; the main actor passes `PersistentIdentifier`s or value snapshots the other way.

## Testing

`MultiScanTests` is a Swift Testing unit-test bundle hosted by the app (`TEST_HOST`), so tests `@testable import MultiScan` and exercise the real types — SwiftData models in in-memory containers (`Fixtures.makeProject`, `TestSupport.swift`), `NavigationState`, `PageTextController` without a text view, `SmartCleanupModel` edits, the export cache and exporter, `RichTextArchiver`, `TextManipulationService`, `PlatformImage`, `ProjectStore` (its own `ModelActor` over the test container), `SchemaValidationService`, `AppRouter`, the preference objects, and (2.0) `PageSplitter`, `PageNumbering` (page-anchored plans, reorder/insert/delete, the version-1 conversion), `ChapterSections` (container semantics, undo of marks, fold state), import planning (`ImportPlanTests`: how an input divides into projects, filename order through `prepare`, unreadable PDFs, generic-filename detection, notice text; `ImportQueueTests`: one import end to end into the hosted app's in-memory store), page separation (geometry, the crop-aware image pipeline, and **separate → rejoin → read again on a synthetic open-book image through the real Vision pipeline** — `Fixtures.spreadImage()`), recognition (the Vision band merge, small print under body text through real Vision, the model-server client's stream parsing — reasoning, cut-off answers, loops — LM Studio's model list and the use-or-load plan, the server options, the circuit breaker), the Quality engine (`AppleIntelligenceTests`: which engine a device ends up with, asking, what the sheet opens on, the answer remembered until the app quits (and forgotten by a change in Settings), the Debug runtime options, what the breaker counts, and — where Apple Intelligence is available — **a page read through the real system model**, from the picture alone and through the hybrid fallback), inline attachments + RTFD round trips + capture insertion, `MarkdownTranscriptConverter`, and the title suggester's dossier. (`ChapterDetector`'s tests are parked with the feature.) Undoing a replaced page text is covered in `NavigationStateTests` (undo/redo through the window's manager, a deleted page, the editor taking the window's entry along, illustrations that changed meanwhile) and `EditorViewLifetimeTests` (the editor's history starting with the reading). `PageTurnTests` covers the decisions behind the viewer's rotation animation (direction, which bitmap may replace the one on screen, turning about the picture's middle). `ImportSafetyTests` covers file names from outside (share sheet, Shortcuts), the partial-PDF notice, and `ImportScratch`. `HardeningTests` holds one case per defect found in the 2.0 review (a PDF page box too large for a bitmap, a folder attachment, the transcript-cleaning rules, the API key's origin, the import journal's "pages all in" flag, the cache after a separation, the editor's illustration bookkeeping, tables on the Mac, `lightweightPages` against an on-disk store, the Digest's heading and marker sizes, …) — add to it when a fix has no better home. `ImportProgressTests` covers the import as it happens: pages exist before they are read and are read in turn, a blank page ends `empty`, pages added mid-project land in place, a spread is separated while it is read, the project is prepared while the engine is still being chosen, deleting a project mid-import stops the import, plus `ImportActivity` statuses, the journal, and the cache's `reconcile`/`shiftEntries`. `PageImagePlannerTests` covers the picture planner (fitting to the model's tiles, whole page or parts, regions in reading order, cuts between lines, tables, the measured geometry where the model is there) and goes when it does. Tests that recognize text pass `configuration: .default` / `EngineChoice(configuration: .default)` — **never the default argument, which is this machine's OCR Engine setting** (Apple Intelligence wherever it is available). **The same goes for the title features**: a test that asks the model passes `request: .standard(for:)`, never the default (`Request.current`), which in a Debug build — and tests are one — is whatever this machine's Debug section has stored. `pipeline.makeEngineChoice()` — what `importProjects(from:)` uses — returns Apple Vision under tests for the same reason, and test instances of `OCREngineSettings` say whether Apple Intelligence is there (`appleIntelligenceAvailability:`). Run with ⌘U or:

```bash
xcodebuild -scheme MultiScan -destination 'platform=macOS' test
```

Rules: every suite builds its own container (parallel-safe); suites that touch `UserDefaults.standard` are `.serialized` and restore what they change; preference objects are constructed with a throwaway suite (`Fixtures.defaults(_:)`). The hosted app launches with an in-memory store and skips every outward side effect (see "Container Load Flow"). Add a test alongside any change to the text algorithms, the cache bookkeeping, or page navigation/reordering — those are the parts that silently corrupt data when wrong.

## Xcode Integration

- This is an SwiftUI project with a minimum deployment target of macOS 27 and iOS/iPadOS 27
- Use the Xcode MCP tools for building (`BuildProject`), testing (`RunAllTests`), and previewing (`RenderPreview`)
- Prefer `ExecuteSnippet` to verify unfamiliar Apple APIs before writing implementation code
- Run `DocumentationSearch` before suggesting deprecated APIs


### Build and Run directly when needed
```bash
# Open in Xcode
open MultiScan.xcodeproj

# Build from command line
xcodebuild -scheme MultiScan -configuration Debug build

# Run from command line
xcodebuild -scheme MultiScan -configuration Debug -destination 'platform=macOS' build
```

### Clean directly when needed
```bash
xcodebuild -scheme MultiScan clean
```

## Key Implementation Details

- **App Sandbox**: Enabled with read/write user-selected file access (`ENABLE_USER_SELECTED_FILES = readwrite` → `com.apple.security.files.user-selected.read-write`). Read/write is for the share sheet's **Save As…** only: with the read-only entitlement AppKit refuses to show a save panel at all ("needs User Selected File Read/Write"). MultiScan still never writes to a file it was given to import. **Outgoing network (`com.apple.security.network.client`) is granted to Debug builds only** (`ENABLE_OUTGOING_NETWORK_CONNECTIONS[config=Debug]`), for the Debug-only model-server OCR engine; Release keeps the tighter sandbox. `Info.plist` carries `NSAllowsLocalNetworking` (ATS exception for local `http://` only) and `NSLocalNetworkUsageDescription`.
- **Minimum Deployment**: macOS 27.0, iOS/iPadOS 27.0
- **CloudKit Sync**: Optional and off by default; when the user turns it on, the `.private("iCloud.co.jservices.MultiScan")` container

## Multiplatform Architecture (2.0)

One app target builds for macOS, iPadOS, and iPhone. **Guiding principle: the Mac experience stays as-is; iOS adapts around it.** Two kinds of difference, two mechanisms:

- **Per-OS differences are compile-time** (`#if os(iOS)` / `#if os(macOS)`): where the review toolbar's tools go (the Mac's window toolbar vs. the center of the iPad bar and the iOS overflow menu), the macOS Settings window vs. the iOS sheet, AppKit vs. UIKit hosting.
- **Per-size-class differences are runtime**, inside one view: `ReviewView` reads `\.horizontalSizeClass` (iOS only — size classes don't exist on macOS, so the read and the compact layout are wrapped in `#if os(iOS)` and `isCompact` is `false` on the Mac) and switches layouts; toolbar items that only make sense in one size class use `.hidden(_:)`.

### ReviewView: one view, two layouts, one toolbar

```
ReviewView (owns NavigationState, PageTextController, SmartCleanupModel, all sheet flags)
├─ regular (macOS, iPad, wide iPhone) ─► NavigationSplitView: ThumbnailSidebar | detail | .inspector { RichTextSidebar }
└─ compact (iPhone)                    ─► NavigationStack { detail } + persistent RichTextSidebar sheet + SlideGridView sheet
                                          detail = ImageViewer + navigationTitle (macOS only) + .toolbar(id:) { reviewToolbar } + rotors
```

- **The toolbar is declared once** (`reviewToolbar`, `toolbar(id: "review")`) and attached to the detail content in both layouts — and it is **customizable**: see "The review toolbar" below. Back + Previous/Next carry `.visibilityPriority(.high)` so they outlast everything else when a window narrows (iOS 27 / macOS 26.1 overflow); the page-grid button is `.hidden(!isCompact)`. What differs per OS is inside `#if os`: where the tools go and which start out in the toolbar (`standardTools` / `optionalTools`), the iOS-only overflow content, and the Mac-only inspector section.
- **Digest's entry points.** The menu bar's View ▸ Read in Digest (⌘⇧D; macOS and iPadOS), and the review toolbar's Digest tool: on iPad a button in the center of the bar (`.visibilityPriority(.low)`, so it is the first to move into the overflow menu), on iPhone an item of the overflow menu, on the Mac an optional button that starts out in the customization palette. There is no Digest button in the thumbnail sidebar; don't add one back.
- **The thumbnail sidebar has no project-action row** (the Digest button and the ellipsis menu were removed). It is the page list and the filter bar. Page Numbering and Smart Separate Pages live in the File menu and, on iOS, the overflow menu's Project section.
- **`body` is composed in five functions** (`focusedValues`, `presentations`, `dialogs`, `lifecycle`, `importFollowing`): as one modifier chain it exceeds what the type checker solves in a single expression. Add a modifier to the function it belongs to rather than growing one of them without bound.
- **Back button placement**: `.navigation` on macOS, `.topBarLeading` on iOS. `.navigation` is swallowed by the sidebar toggle in an iPadOS split-view detail column — that was the long-standing missing Back button on iPad and regular-width iPhones.
- **Session ownership**: `ReviewView` creates the `PageTextController` on every page switch (`loadTextController`, which detaches the outgoing controller first) and the `SmartCleanupModel` once. `RichTextSidebar` only displays them, so it serves as inspector and as bottom sheet unchanged, and the iPhone's overflow menu edits through the same controller (Remove Line Breaks and Smart Cleanup get undo on iPhone too). After a batch Smart Cleanup rewrites the current page behind the editor, `reloadTextController()` rebuilds it.
- **Compact sheet choreography**: the text sheet (`interactiveDismissDisabled`) steps aside while the page grid, export panel, Smart Separate sheet, or progress popover is up (`onChange` handlers clear `showTextSheet`, `onDismiss`/`onChange` restore it) — iOS allows one presented sheet per host. **The same goes for confirmation dialogs and alerts declared on `ReviewView`** (`isShowingDialog`: the pending page operation, its error alert, the chapter editor, the delete confirmation): with the text sheet up they simply never appear (checked in the simulator), so the sheet steps aside for them too. A new dialog on `ReviewView` must be added to `isShowingDialog`. **The text sheet does not come back from a dialog while the page grid is up** (`showTextSheet = !showing && !showPageGrid`): "which model?" is the one dialog that can end with the grid still open (the grid asks it itself), and the text sheet returning then took the grid's place — the grid closed after every addition's question (seen in the simulator). The grid's own dismissal restores the text sheet.
- `SlideGridView` (iOS-only file) is the iPhone's page grid sheet: navigate, add pages via its own pickers (presented from inside the sheet), reorder, and the shared `pageContextMenu`.

### The review toolbar (customizable)

Everything is in `ReviewView.swift` under "Toolbar". The toolbar is `toolbar(id: "review")` and **every item is a `ToolbarItem(id:)`**; the identifiers are `ReviewToolbarID`. The system files a person's arrangement under them (on the Mac `NSToolbar Configuration review` in the app's defaults), so they are a storage format — never rename one or reuse one for another control.

Three kinds of item:

| Kind | What | How |
|------|------|-----|
| Fixed | Back; on iOS also Previous / Next and the page grid | Back is `.customizationBehavior(.disabled)`. On iPadOS only secondary actions can be customized, so the `.primaryAction` items there are fixed by placement |
| Tools | The buttons a person may add, remove and rearrange | `toolPlacement` (`.primaryAction` on the Mac, `.secondaryAction` on iOS) + `.reviewTool(showsByDefault:isCompact:)` |
| Overflow content (iOS) | What is never a button: Smart Cleanup (iPhone), the **Page** section (page-number submenu — here without its Page Numbering… item, which this menu has under Project — Share Page Text…, Scan ▸, Adjust ▸, Remove Chapter Mark), **Project** (Page Numbering…, Smart Separate Pages…), the page's statistics | `ToolbarOverflowMenu { overflowMenuContent }` (iOS 27) — the system's "…" menu; there is no custom More menu any more |

| Tool | macOS | iPad | iPhone |
|------|-------|------|--------|
| Previous / Next | in the toolbar (removable) | fixed | fixed |
| Page Order, Review Status, Progress | in the toolbar | center of the bar | overflow menu |
| Read in Digest | palette | center of the bar (low priority) | overflow menu |
| Text Panel | the inspector's own section, fixed | center of the bar | — |
| Export Project Text, Capture Artwork, Chapter (Mark Chapter Start / Edit Chapter Title) | palette | palette + overflow menu | overflow menu |
| Add Pages (From Photos… / From Files…), Delete Page | palette | palette + overflow menu | hidden (`.hidden(isCompact)`: the page grid already has them) |
| Rotate Counterclockwise, Rotate Clockwise | palette | palette only — not listed in the overflow menu, whose Adjust submenu already has rotation (`isInOverflowContent`) | hidden (Adjust submenu) |

Customizing: on the Mac, View ▸ Customize Toolbar… or Control-click the toolbar; on iPad, View ▸ Customize Toolbar… in the menu bar (`ToolbarCommands()` in `MultiScanCommands`; the iPad's overflow menu has no such item). iPhone has no customization. Home's toolbar is not customizable — on the Mac the window's toolbar is replaced when a project opens, and Customize Toolbar… is unavailable on Home.

**⚠️ Rules, each of them found by running it (macOS / iOS 27):**
- **Every toolbar item in the window needs an identifier.** One item without one — a plain `.toolbar { }` anywhere, including inside the inspector — and the whole toolbar silently stops being customizable: `NSToolbar.allowsUserCustomization` is `false` and Customize Toolbar… is gone from the View menu and the toolbar's context menu.
- **The Mac's full-height inspector comes from the inspector declaring toolbar content of its own** (`textPanelToolbar`, attached inside `.inspector { }` with the *same* toolbar id: a flexible space and the Text Panel toggle, `.customizationBehavior(.disabled)`). That makes the window toolbar divide at the panel's edge and the panel's background run to the top of the window, with the toggle at its trailing end whether the panel is showing or not. Without it the toolbar spans the panel in the viewer's color. The price: the tools get the detail column's width, not the window's, so in a narrow window with both side columns open they fold into the » menu sooner.
- **`alwaysAvailable` (iOS) means always**: such a tool is listed in the overflow menu even while it is a button in the bar. So on iPad only the tools that start out in the palette are always available (the menu is where Export or Capture Artwork is found without customizing anything). On iPhone *every* tool is — a secondary action that isn't always available isn't shown anywhere in compact width, not in the bar and not in the menu (Review Status, Page Order, Progress and Digest were simply gone).
- **The overflow menu must not list a command twice.** An action is a tool or overflow content, not both. Rotation is the one that is both — a tool, and part of the shared Adjust submenu — so its tools are not always available (`reviewTool(isInOverflowContent: true)`): always available, Rotate Clockwise / Counterclockwise were in the iPad's menu at the top *and* under Adjust. A new tool whose command a submenu of the overflow content already offers needs the same flag. For the same reason the overflow menu's page-number submenu is built without `onOpenNumbering`: Page Numbering… is in that menu's Project section, on iPhone and iPad alike. The page context menu's submenu keeps the item — that menu has no Project section.
- **Toolbar buttons are plain `Label`s; nothing sets `.labelStyle(.iconOnly)`.** The toolbar shows the icon; the title is what the customization palette, the overflow menus, and the Mac's "Icon and Text" need. A Mac toolbar label doesn't end in an ellipsis even where the menu command does (`toolTitlesShowEllipsis`; the shared buttons take `showsEllipsis:`).
- **The progress popover hangs from the Progress tool itself**, so it follows the button wherever customization puts it; when the tool is an item of the overflow menu (iPhone) the system still presents it — as a sheet, for which the text sheet steps aside.
- `@ToolbarContentBuilder` takes at most ten items per block, which is one reason `reviewToolbar` is composed from `navigationToolbarItems`, `standardTools` and `optionalTools`.

### Platform Behavior Differences in Shared Views

| View | macOS | iOS/iPadOS |
|------|-------|------------|
| `ReviewView` toolbar (see "The review toolbar") | Back, title + page count, then Prev/Next + page order, review + progress — all but Back customizable, with more buttons in the palette. The text panel's toggle sits in the inspector's own section: the inspector is a full-height column in its own color | iPad: Back, a customizable group in the center (review, page order, progress, Digest, text panel), then Prev/Next and the system overflow menu (the tools that aren't in the bar + **Page**, **Project**, statistics). iPhone: Back, Prev/Next, page grid, overflow menu (every tool + Smart Cleanup + the same sections). The progress popover hangs from the Progress tool (a sheet on iPhone). No navigation title on iOS/iPadOS (macOS keeps title + page-count subtitle) |
| `pageContextMenu` (thumbnails + page grid) | Page-number submenu (its label is what the page is called), Share Page Text…, chapter, **Scan ▸**, **Adjust ▸**, move, delete — see "Page Context Menu" | Same, plus "Insert Pages Before/After" (insert-at-position is deliberately iOS-only; `ReviewView` passes the actions on both platforms, the menu shows them under `#if os(iOS)`) |
| Chapter headers (sidebar + page grid) | `ChapterDisclosureHeader`: native disclosure triangle, title, page count when folded | Same view; the `DisclosureGroup` is tinted `.primary` because iOS otherwise draws its label in the accent color |
| `SlideGridView` (iPhone page grid) | — | 2.0: status filter (shared `PageStatusFilterMenu`) beside the search field in the **bottom bar** (`DefaultToolbarItem(kind: .search, placement: .bottomBar)` + `ToolbarSpacer` + `ToolbarItem(.bottomBar)`), synced into `NavigationState` like the sidebar; collapsible chapter sections with the same reorder container as the sidebar; forwards review-view page actions after dismissing itself (`PageActions.deferred(by:)`) |
| `PageStatusFilterMenu` (two styles) | `.searchField`, at the leading end of the sidebar's glass search field: the filter glyph in a capsule (no dropdown arrow) — outlined, or filled with the system accent color (`.tint`; the AccentColor asset is empty on purpose) while a filter is applied. The capsule **fills the field's height with the same gap at top, bottom and leading end** (concentric with the field; 28 pt field, 4 pt gap). It is the menu's own label under `.buttonStyle(.plain)`, padded out to the field's insets, so the whole leading end of the field opens the menu. **With Differentiate Without Color on it also says ON / OFF** beside the glyph — legibility first, the capsule just gets wider (`showsStateLabel` overrides the setting for previews) | The same `.searchField` capsule, same proportions, in the sidebar (iPad, regular-width iPhone): 44 pt field (the touch target), 6 pt gap. It follows a field made taller by a large text size (`ThumbnailFilterBar` fixes its own height; the menu is fixed horizontally only); its contents stop growing at the xxxLarge text size (large content viewer instead). `.toolbarItem` in the iPhone page grid's bottom bar: filled symbol variant + accent tint when active (Mail/Files convention), no background of its own |
| Inline tables | Native `NSTextTable` in the editor, export preview, Digest, and RTF export (`TextTableRendering`) | Read-only `TableAttachmentView`; export flattens to tab-separated text |
| `RichTextSidebar` header | The page's label ("Page 7 of 180" / "Page vii" / "Import Page 7 of 180") + copy button; B/I/U/S + remove-line-breaks toolbar **only while an editor is showing** (not for a page waiting to be read, a "No Text" page, or no page) | The label + copy button only (see formatting note below); Remove Line Breaks moves into the Smart Cleanup pane (iPad) or the overflow menu (iPhone) |
| `ExportPanelView` | Two-pane HStack (preview left, options right), radio-group picker; Cancel + **Share…** (the only way out — the share sheet carries Save As… and Copy Text) | Vertical NavigationStack sheet (preview top, options below), segmented picker, one share button + dismiss in the nav bar |
| `HomeView` | Bare content in the window toolbar | Wrapped in NavigationStack, "MultiScan" title, gear (Settings) + plus toolbar; grid is fixed 2 columns on iPhone portrait, adaptive otherwise |
| Adding pages to an open project | Pickers close at once; `AddingPagesIndicator` is pinned to the bottom of the thumbnail sidebar only until the pages are in the project. From then on they are pages waiting to be read: spinner beside each label, **Import Status** pinned above the list | Same in the sidebar (iPad); on iPhone the indicator sits at the bottom of the `SlideGridView` sheet and Import Status is a button in its bottom bar |
| `DocumentCard` | Double-click opens — also while the project is importing; force click on the name starts a rename (`ForceClickDetector`, an `NSEvent` pressure monitor confined to the card) | Single tap opens — also while importing |
| Settings | Custom Settings `Window` scene (workaround) | `SettingsSheetView` sheet from the Home gear button → Import & Storage / Editor / OCR Engine panes. All in `Views/SettingsView.swift`; the panes are shared across platforms |

### ⚠️ Text Formatting on iOS — Do Not "Fix"

The iOS text panel header intentionally has **no Bold/Italic/Underline/Strikethrough buttons**. This is not apparent from the code: the editor's `UITextView` has `allowsEditingTextAttributes = true`, so the **system provides formatting controls in the edit menu / keyboard bar** (and the Format menu commands work for iPad hardware keyboards via `FocusedValues.pageTextController`). Do not add in-app formatting buttons on iOS.

### Importing while the project is open

A project exists — and can be opened — from the moment its import starts. Nothing about a project on screen may assume its page list is settled.

**The pipeline works page by page** (`ProjectImportPipeline`, one job at a time through `schedule`): it inserts the `Document` with its final `totalPages`, inserts every page as `pending` (image + thumbnail, in batches of 16 with a save and a yield between), then for each page runs **stage 1** `OCRService.readLayout` (Apple Vision: layout, transcript, the Smart Separate decision — a spread becomes two pending pages sharing a `SharedScan` right here) and **stage 2** `OCRService.primaryText` (the engine's text), saving after each page. `finish` reconciles the export cache once (`TextExportCacheService.reconcile`), adds the bytes it wrote to `cachedStorageBytes`, and removes the journal entry.

**`ImportActivity`** (`@Observable`, `pipeline.activity(for:)`, `nil` when nothing is importing into the project) is what every view reads: `phase` (`.adding` / `.reading`), `currentPageID`, `queuedPageIDs`, `completedCount` / `totalCount` / `fraction`, `engineName`, and `structureVersion` (bumped whenever the import inserts pages or separates a scan). Views read as little of it as they need — `DocumentGridItem` reads only whether there is one; the fraction is read inside the card's thumbnail — so a page being read doesn't re-evaluate lists.

**What `ReviewView` does about it:**
- A *new* project opens on **Import Status** (`NavigationState.showImportStatus()`): `ImportStatusView` takes the viewer's place and the text panel says "Choose a page" with no header. Choosing a page leaves it; `ImportStatusRow` (pinned above the thumbnail list with `safeAreaInset`, **never a row of the lazy reorderable stack**) or the page grid's `ImportStatusButton` returns to it. When the import ends it goes away by itself.
- `.onChange(of: activity?.structureVersion)` → `NavigationState.pagesDidChange()`: re-reads the page order and stays on the page that was showing (tracked by `PersistentIdentifier`, since its number may have moved).
- **A pending page has no `PageTextController`** (`makeTextController` returns `nil`): the import is about to write its text, and a controller holding the empty text could save it back over the new. `.onChange(of: currentPage?.recognitionState)` creates the controller the moment the page is read.
- The text panel shows, by `recognitionState`: `pending` → `PageTextStatusView` ("Processing…" / "In queue" with a spinner; "Not Recognized Yet" + **Recognize Text** when no import has the page — an interrupted import, or a project still importing on another device); `empty` → `EmptyPageTextView` ("No Text" + **Add…**, which only flips the state to `recognized`); `recognized` → the editor. **The header always shows the page's label; the formatting buttons appear only with an editor.** Statistics and Smart Cleanup panes stay if enabled.
- **Structure is locked while a project imports** (`NavigationState.isStructureLocked`): reorder, delete, separate/rejoin, and read-again are disabled. The pipeline owns page numbers until it finishes; rename, review marks, navigation, and editing pages that have been read all work. **The lock is enforced where the change is made, not only in the menus**: `PageSeparationService.separate` and `rejoin` throw `PageSeparationError.projectImporting` — checked again after their waits, in the same main-actor turn as the model changes — because a menu item is only disabled at the moment it is drawn (an addition that is still rendering its PDF has no activity yet). `ReviewView.beginSeparation` is the one place every Smart Separate entry point passes through and refuses there too. The pipeline, for its part, re-checks after `readLayout` that the page is still pending and still shows the same part of its scan before applying a layout to it.

**"Which model?"** (`EngineChoice`): with Settings ▸ OCR Engine ▸ *Always ask which model to use* on (`OCREngineSettings.asksEachImport` — **every build**, below the Fast / Quality picker), `pipeline.makeEngineChoice()` returns a choice that asks **at once — when the import is queued, not when its turn in the job queue comes** (`EngineChoice(asking:)` starts its question in `init`; there is no `begin()`). Several additions queued on an open project each ask as they are queued, one question at a time in that order (`askForEngine`), instead of each asking when the import ahead of it ends — which could be many minutes later, with nobody there to answer. So call `makeEngineChoice()` only once there is something to import (`importProjects` doesn't for a selection of nothing but unsupported files). `engineChoices()` offers Apple Vision, Apple Intelligence when it is available (in a Debug build the option names the model behind it — "Apple Intelligence (AFM 3 Core Advanced)", `appleIntelligenceOptionTitle`), and in Debug builds the Core AI model if one is set and **every** model of the server that can read a page (the configured one first). When Vision is all there is, nothing is asked. An import never waits for the answer to start: the project, its pages, and stage 1 all proceed while the question is up; only stage 2 waits (`session.engine.value()`). An import answered before its turn simply starts with its engine known. `engineChoicePrompt()` — attached to Home, `ReviewView` (inactive while the page grid is up), and `SlideGridView`, whichever is in front — shows it as **`EngineChoiceSheet`** (`Views/EngineChoiceSheet.swift`), **always: there is no alert form any more.** The two standard engines used to be asked about in a system alert; an alert can't hold the "Remember" checkbox, so the sheet is the one form on every platform (sized to its list when that is all it shows — a Release build; `isCompact`). Top to bottom: the **Remember until MultiScan quits** checkbox (below), the full list of models, opening on the remembered model or else on what Settings would use, and — Debug only — the **runtime options of the engine picked**, the same sections Settings shows. **Use Model** answers with `OCREngineSettings.configuration(choosing:)`, i.e. the settings as they stand at that moment (the options may have been edited in the sheet); picking a model there doesn't change the one in Settings. **Closing the sheet any other way — its close button, a swipe, Escape — is no answer** (`dismissEngineRequest`): the import goes on with what it would have used unasked — the remembered model, else the engine in Settings, and Apple Vision where it had to ask ("Always ask" on).

**A model server that isn't responding at all is asked about before the first page** (`ProjectImportPipeline.respondingEngine`, every import, whether or not "Always ask" is on): `ModelServerAPI.isResponding` — false only for a refused connection or a host that can't be found, **never for a timeout** (a slow or failing server is handled page by page, as before). The same sheet comes up with `EngineRequest.unresponsive` set: its heading says "<model> isn't responding. Choose a model for this import:" and it lists that model last as "<model> (try again)". Trying again answers with the unresponsive configuration itself, which is checked again — and asked about again if still nothing is there. The answer replaces the `EngineChoice` (`replace(with:)`), so every project of the same selection uses it without asking. Skipped under unit tests.

**Remembering the answer** — the checkbox at the top of the sheet, **Remember until MultiScan quits** (a checkbox on the Mac, a switch on iOS; **not a setting — don't move it to Settings**, the choice and whether to keep it are made in one place). Checked when **Use Model** is chosen, the model becomes `OCREngineSettings.rememberedEngineChoice` and stands in for the question **everywhere a model is needed** — imports on Home, pages added to a project, shared items, Recognize Text Again — and **whether or not "Always ask" is on** (it overrides the engine in Settings too: the question can be reached with that setting off, see Option below).
- **Kept in memory only, until the app quits.** That is the design, not an omission: quitting and reopening is the way to be asked again that works on an iPhone. (It was first a setting that kept the answer for two hours in UserDefaults; nothing reads those keys now.)
- It is read where the question would be put up (`standingAnswer`, after the questions ahead of it — so an import queued while the question is up for another is covered by that one's answer), used **as the settings stand then** (`rememberedConfiguration(among:)` → `configuration(choosing:)`), and only while its model is still among the options; otherwise the question is asked.
- **Forgotten** when the sheet is answered with the box unchecked, and when the engine or "Always ask" is changed in Settings (`kind` / `asksEachImport` — a later word than the remembered one). Closing the sheet changes nothing. There is no indicator of a remembered choice anywhere, by request.
- **Option asks anyway (Mac).** Held while an import is started — when its command is chosen *or* when the files are handed over (Open clicked, the drop let go, the photos chosen) — or while Recognize Text Again is chosen, the question is asked whatever would have settled it: a remembered answer, or "Always ask" being off. `ModelQuestionKey` (`ImportActivity.swift`) is the whole mechanism — `NSEvent.modifierFlags`, read by `HomeView` and `ReviewView` and passed down as `asksForModel:` (`makeEngineChoice`, `chooseEngine`, `importProjects`, `importProject(fromPhotos:)`). The sheet then opens with the box checked and the remembered model selected, so it is also where remembering is switched off. **Not on iPad or iPhone**: iOS has no way to ask what keys are down outside a key event (`onModifierKeysChanged` is unavailable there); the sheet's footer mentions Option on the Mac only. Share-sheet imports and the Shortcuts action never read the key; the Shortcuts action never asks and never reads the remembered answer.

Answering or dismissing always clears the request, so the question can't reappear on the next view. On iPhone the review view's text sheet steps aside for it (`isShowingDialog` counts `pipeline.engineRequest`).

**The question says what it is about only when it comes from the share sheet.** The model list has no footer — the question follows an import or "add pages" the person just started, on the view they started it from — except for `EngineRequest.subject`, which `SharedImportCoordinator` passes through `makeEngineChoice(subject:)`: "MultiScan will use this model to read “Lease” and “Receipts”." (`questionSubject(forProjectsNamed:)`; a project without a name yet is "the items you shared"). A share is the one import whose question appears somewhere other than where it was started, and several can be waiting. Don't add a message for the other callers.

**Runtime options are declared once** — `Views/EngineRuntimeOptions.swift` (`EngineRuntimeOptions(engines:serverModelID:catalog:showsPrompt:)` → `AppleIntelligenceOptionsSection`, `ModelServerOptionsSection` (macOS), `TranscriptionPromptSection`) — and shown by the Debug sections of Settings and by the sheet. Two pieces of that file are shared with the title features' Debug sections: `AppleIntelligenceModelRows` (the system model's name and context window) and `AppleIntelligenceRequestControls` (sampling, temperature, an answer limit, guardrails, thinking — one `AppleIntelligenceOptions` binding). **All of it is a Debug feature** (`#if DEBUG`, and named that way in code: `appleIntelligenceDebugOptions`, `usesDebugRuntimeOptions`); every control writes to `OCREngineSettings.shared`. Which engine and which model (the picker, the Debug engine dropdown, the server's address and model list, the Core AI folder) is *not* in that file — those stay in `SettingsView.swift`.

**Deleting a project stops its import.** Delete… on a `DocumentCard` is enabled while the project imports — it is the way to cancel one; there is no separate Stop control. `HomeView.deleteDocument` (and `ProjectMaintenance.deleteProjects`, for the Delete intent) first `await AppRouter.closeWindows(showing:)` — a window showing the project (another Mac window, or the very project on screen when the intent runs) goes back to Home, because a view left holding a deleted model traps; it returns at once when no window shows it — and then call `pipeline.cancelImport(of:)` and delete **in the same main-actor turn**. `cancelImport` cancels the job's reading task (`cancellable(for:)` wraps the insert-and-read part of every job — new project, added pages, a resumed import — and registers how to stop it), which drops the model server's request so the model stops generating (or stops loading), removes the journal entry, and clears the activity. The job then unwinds and finds the project gone: every place it comes back to after an `await` checks `isLive(page)` / the document before touching a model, `fail` and `discard` included — **keep it that way; reading a deleted model after the save traps in SwiftData.** A cancelled job never posts a failure notice (`SharedImportCoordinator` swallows the `CancellationError` too). A project that has no `Document` yet (its PDF is still rendering; Home shows a placeholder card) has no menu and can't be stopped this way.

**Failure and interruption:** a page whose recognition fails becomes an `empty` page (`ocrEngine = "vision(failed: …)"`) and the import goes on; one notice at the end says how many. An import that can't produce anything, or is cancelled, discards a *new* project — `AppRouter.closeWindows(showing:)` closes it first if it is open. **Interrupted imports resume**: `ImportJournal` (UserDefaults, project uuid → engine, Smart Separate, optimize; deliberately local, not synced, so a second device never picks up the same import) is read by `resumeInterruptedImports()` after post-load maintenance, and the pending pages are read where they were left. On another device those pages simply arrive `pending`. **An import that is running is never "resumed"**: every job writes its journal entry when it starts, so `resumeInterruptedImports` skips any project with a live activity — and the whole post-load pass runs once per process (`AppModelContainer.claimPostLoadMaintenance()`), not once per window; the root view's `.task` fires again for every window opened or reopened from the Dock. **An import is picked up again at most `maximumAutomaticResumes` (2) times** (`Entry.resumeCount`): if reading a page took the app down, resuming at every launch would take it down at every launch — the share inbox's "attempted at most once" rule, for the same reason. After that the pages stay "Not Recognized Yet" with their own Recognize Text button. A new project interrupted before any page went in (the scans were only in memory) is deleted at the next launch (through `discard`, so a window that opened the empty card meanwhile goes back to Home first). **An import cut off while its pages were still going in says so.** The journal entry records `expectedPageCount` and `pagesInserted` (set by `ImportJournal.markPagesInserted` once the last page is in); a resume that finds the flag unset and fewer pages than expected posts an "Import Interrupted" notice — the scans that hadn't been inserted are gone, and finishing a 96-page project out of 300 without a word is the mistake the partial-PDF notice exists to prevent.

**An import's scans don't sit in the app's memory** (`Services/ImportScratch.swift`). Every scan is held from the moment its file is read until the last page is in the project — gigabytes for a big folder or a long PDF, and as ordinary `Data` all of it counts against the app's memory limit (on iOS, exceeding it ends the app with no crash report). So they live in scratch files that are mapped and unlinked at once: `ImportScratch.contents(of:)` copies a picked/dropped/shared file into one (an APFS clone on the same volume — no time, no space) and `spilled` writes bytes made in memory (rendered PDF pages, a photo handed over as data). Mapped pages are backed by the file and can be dropped and re-read by the system; the mapping outlives the file's name, so the storage goes when the `Data` does. **The user's own file is never mapped** — a file truncated underneath a mapping takes the app down — and because the import holds its own copy, the share inbox and a drop's temporary copies can go while it runs. Both fall back to bytes in memory when a scratch file can't be made. **Nothing is downsampled or re-encoded** — recognition and the model see the pixels exactly as imported; don't "fix" memory by capping image size here.

**⚠️ Blocking image work on the cooperative pool is bounded.** `OCRService.thumbnails` decodes three scans at a time, and `ThumbnailCache.decode` goes through an actor (one at a time). A HEIC decode blocks its thread waiting on the video decoder's own workers; sixteen side by side parked every pool thread in `VTTileDecompressionSessionDecodeTile` and the import stopped at 0 % CPU (seen in the simulator, found with `sample`). Don't fan image decodes out across a whole batch.

**`DocumentCard`** opens, renames, changes emoji, and deletes (which stops the import) during an import (export and optimize wait). Its thumbnail area shows the existing spinner over `ImportProgressFill` — a `Color.primary.opacity(0.26)` level that rises from the bottom with the fraction (`.easeInOut`), contrasting with the card in light and dark, and fading into the thumbnail when the import ends. The page count is right from the first moment (`Document(totalPages:)`). The small spinner after the reviewed percentage means *this project* is still arriving from iCloud: `CloudSyncMonitor.shared.isDownloading` (an `NSPersistentCloudKitContainer` import event in flight) **and** `Document.isAwaitingCloudData` (fewer pages here than `totalPages`, or a separated page without its scan).

### Adding pages to an open project

`ReviewView.addPages(fileURLs:)` / `addPages(photos:)` return immediately. The files are read (and PDFs rendered) inside the pipeline's job queue, when the addition's turn comes (`ProjectImportPipeline.addPages(to:…input:)`) — `enqueueAddition` only keeps this view's additions in the order they were asked for and counts them for the pinned `AddingPagesIndicator`; once the pages are in the project they get **the same live treatment as a new import** — pending pages with spinners, the Import Status entry — and **the view stays on the page it was on** (it no longer jumps to the first new page). The pipeline queues the reading itself, so two additions never hand out the same page numbers. There is deliberately **no progress bar or percentage** for additions, and Add Pages from Photos… opens the system Photos picker directly — there is no sheet of MultiScan's own in front of it. New pages arrive in filename order (`prepare` sorts images and PDFs as one list); photos arrive in the order they were taken (below). A PDF that can't be opened is reported through `operationError` (on iPhone the page grid closes first — the alert can't appear over it) and the rest of the selection is still added. An open project is **not** a drop target; only Home accepts drops.

### Insert Pages at Position (iOS only)

`ReviewView.addPages(images:insertAfter:)` → `ProjectImportPipeline.addPages(to:images:insertAfter:in:)` supports inserting after a specific page number (appending is the only path reachable on macOS). The position is held as **the page to insert after, by identity** (`insertAfterPage:`; `ReviewView.insertionAnchor`), fixed when the files are chosen and resolved to a number when the job starts — the addition waits for its files to be read and for imports ahead of it, and a page number captured from the menu pointed at a different page by then. An anchor page that is gone means "append". Existing pages and cache entries at or beyond the insertion point are shifted *up front* (`TextExportCacheService.shiftEntries`), the new pages go in pending, and navigation follows through `pagesDidChange()` (not `setupNavigation`, which would reset to page 1) — the page on screen stays on screen.

### Save Protection beyond the debounce

`ReviewView` saves the controller and the context on `scenePhase == .background` (iOS apps are rarely quit explicitly) and on `willTerminateNotification` (`NSApplication`/`UIApplication` per platform — catches a quit mid-debounce). Both are in `ReviewView`, not the text panel, because the panel can be off screen while a controller still has pending edits.

### Menu Commands on iPadOS

The `.commands` block is shared across platforms — iPadOS renders them in its menu bar and hardware-keyboard shortcuts work. Only the Settings command/window is macOS-gated.

### Project Configuration Notes

- iPhone orientations: portrait + landscape (`INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone`); iPad supports all four
- Launch screen is generated (`INFOPLIST_KEY_UILaunchScreen_Generation = YES`) — there is no storyboard
- One shared entitlements file (iCloud + aps only); macOS sandbox comes from the `ENABLE_APP_SANDBOX` build setting, which iOS ignores
- The `MultiScan.icon` Icon Composer file provides the app icon for all platforms

## CloudKit Sync Architecture

The app uses SwiftData with CloudKit for automatic iCloud sync across devices.

### ModelContainer Configuration (`Services/AppModelContainer.swift`)
```swift
let modelConfiguration = ModelConfiguration(
    isStoredInMemoryOnly: false,
    groupContainer: .none,   // load-bearing — see "Share sheet"
    cloudKitDatabase: iCloudSyncEnabled
        ? .private("iCloud.co.jservices.MultiScan")
        : .none
)
```

### CloudKit Requirements
All SwiftData properties must have default values, and all relationships must be optional:

**Page model:**
```swift
var pageNumber: Int = 0
var createdAt: Date = Date()
var document: Document?  // Relationship must be optional
```

**Document model:**
```swift
var name: String = ""
var totalPages: Int = 0
var createdAt: Date = Date()
@Relationship(deleteRule: .cascade) var pages: [Page]? = []  // Optional with default
```

### Accessing the Optional Relationship
Use `unwrappedPages` computed property for convenient read access:
```swift
// On Document model
var unwrappedPages: [Page] {
    pages ?? []
}

// Usage in views/services
document.unwrappedPages.filter { $0.isDone }  // Read operations
document.pages?.append(page)                   // Write operations (optional chaining)
```

### Entitlements (`MultiScan.entitlements`)
- `com.apple.developer.icloud-container-identifiers`: `iCloud.co.jservices.MultiScan`
- `com.apple.developer.icloud-services`: `CloudKit`
- `aps-environment`: `development` — **iOS/iPadOS** push entitlement
- `com.apple.developer.aps-environment`: `development` — **macOS** push entitlement

Both push keys are present on purpose. They are different entitlements, not aliases, and one shared entitlements file serves all three platforms; each platform's signing step keeps its own key and drops the other (verified against `codesign -d --entitlements`). CloudKit's mirroring relies on silent pushes to a `CKDatabaseSubscription`, so dropping the iOS key downgrades iPhone/iPad to pull-on-launch sync. `Info.plist` carries the matching `UIBackgroundModes: remote-notification`.

**⚠️ The `AddEntitlement` MCP tool silently no-ops on `aps-environment`** — it treats the existing `com.apple.developer.aps-environment` as the same key and reports success without writing. Edit the file directly and verify with `codesign -d --entitlements - --xml <built app>`. A macOS build is not a valid check for the iOS key; build for `Any iOS Device (arm64)` (simulator builds carry no entitlements at all).

### Development Schema Initialization
CloudKit needs the data schema in its development environment before sync works, and initializing it also *validates* the model for CloudKit compatibility. SwiftData has no API for this, so `AppModelContainer.initializeCloudKitSchemaIfRequested(configuration:)` drops to Core Data per Apple's "Syncing model data across a person's devices": load the same store file through `NSPersistentCloudKitContainer` synchronously, call `initializeCloudKitSchema()`, then remove the store before SwiftData opens it (otherwise both frameworks sync the same store).

**It is opt-in**, gated on `#if DEBUG` + iCloud sync enabled + the `-initializeCloudKitSchema` launch argument. It uploads a representative record for every type and field then deletes them — slow, and it blocks other CloudKit operations, so Apple's guidance is not to run it on ordinary launches. Run it after changing the model, not habitually.

**First run setup:**
1. Enable iCloud sync in Settings > Import and Storage, relaunch
2. Run once with `-initializeCloudKitSchema` in the scheme's arguments
3. Verify in CloudKit Console that `CD_Document` and `CD_Page` record types exist

**Production deployment:**
1. In CloudKit Console, promote schema from Development to Production
2. This only needs to be done once before release
3. Schema changes require re-promotion

### Field Encryption
`Page.plainText` and `Page.visionTranscript` are `@Attribute(.allowsCloudEncryption)`. They are the two fields that need it — each is a complete, readable copy of a page's text in an ordinary record field. Every other text/image blob (`richTextData`, `imageData`, `visionLayoutData`, `textExportCache`) is `@Attribute(.externalStorage)`, which mirrors to a `CKAsset`, and **CloudKit encrypts assets automatically** — `encryptedValues` explicitly rejects `CKAsset` for that reason. A new field that holds a page's words as a plain `String` must be encrypted too, before the schema it arrives in is promoted.

Rules that constrain any future change here:
- **CloudKit only accepts encryption on fields new to the schema.** Existing fields (`Document.name`, `Page.thumbnailData`, `Page.originalFileName`, `boundingBoxesData`) can never be converted — that ship sailed when the 1.x schema was promoted. `plainText` was encryptable only because 2.x hadn't been promoted yet.
- **No `#Index` on an encrypted field** — CloudKit rejects indexes it can't read. Encryption is CloudKit-side only, so the local SQLite column is untouched and `#Predicate` search still works.
- If a development-environment schema already has a plain `CD_plainText` or `CD_visionTranscript` from an earlier build, reset the development environment before re-initializing. (`visionTranscript` was plain in schema-3 development builds until the 2.0 review; it could still be encrypted only because schema 3 had not been promoted.)

### Schema Migration Strategies

When making changes to SwiftData models after shipping to the App Store:

| Change Type | Safe? | Effect on Old App Versions |
|-------------|-------|---------------------------|
| Add property with default | ✅ Yes | Old versions ignore the new field |
| Add new @Model class | ✅ Yes | Old versions ignore new record type |
| Rename property | ⚠️ No | Old versions lose data in that field |
| Delete property | ⚠️ No | Old versions may crash or lose data |
| Change property type | ⚠️ No | Sync failures, potential data loss |

**Common strategies for handling version mismatches:**

1. **Additive-Only** (recommended): Only add new properties with defaults. Old apps just ignore fields they don't understand. (Apple Notes, Reminders use this)

2. **Version Gate**: Store a `schemaVersion: Int` in CloudKit. On launch, if cloud version > app version, show "Please update to continue syncing". (Notability does this)

3. **Graceful Degradation**: New features use new fields, core features use old fields. Old apps work but miss new features.

4. **Accept Breakage**: Make breaking changes, old versions stop working. Acceptable for personal tools or when you control all devices.

### iCloud Sync User Setting

Users can toggle iCloud sync in **Settings > Import and Storage**.

**Default: OFF** (users must opt-in)

Reasoning:
- Some users have limited iCloud storage
- Large projects (1000+ pages with images) can use significant space
- Users who want sync can enable it

**Implementation:**
- Setting stored in UserDefaults (`SchemaVersioning.iCloudSyncEnabledKey`)
- Checked at container creation time
- **Requires app restart to change** - SwiftData's `cloudKitDatabase` is configured once
- Toggle shows a confirmation alert; on macOS confirming quits the app (`NSApp.terminate`), on iOS the alert asks the user to relaunch

**What happens when toggled:**
- **ON → OFF**: Projects stay on device, stop syncing with other devices
- **OFF → ON**: Existing local projects begin syncing to iCloud

**If user isn't signed into iCloud:**
- Enabling sync has no visible effect - data stays local until they sign in
- No error or crash - SwiftData handles this gracefully

## Schema Versioning System

The app tracks schema versions to gracefully handle data incompatibilities and prevent crashes.

### Architecture

**Version Tracking (dual storage for resilience):**
- `UserDefaults`: Checked BEFORE container loads. Survives database corruption.
- `SchemaMetadata` model: Checked AFTER load. Detects CloudKit sync from newer app versions.

**⚠️ The UserDefaults gate must never be lowered.** `SchemaValidationService.recordSuccessfulLoad()` raises the stored version only, and `AppModelContainer` skips calling it entirely when the pre-load check returned `.newerThanApp`. Writing `currentVersion` unconditionally (the original behaviour) overwrote a stored `3` with a `2`, so the "Update Required" screen appeared exactly once and the next launch read "compatible" and let the older build write over newer data — defeating the one gate that's supposed to survive database corruption.

**Key Files:**
- `Services/SchemaVersioning.swift`: Version constants, `SchemaMetadata` model
- `Services/SchemaValidationService.swift`: Pre/post-load validation, integrity checks, self-healing
- `Views/SchemaRecoveryView.swift`: Recovery UI for failures/incompatibilities

### Container Load Flow (`AppModelContainer.swift`, driven from `MultiScanApp.swift`)

```
1. Pre-load check (UserDefaults)
   ├─ newerThanApp? → Show "Update Required" UI — the store is NOT opened (in-memory stand-in)
   └─ compatible → Continue

2. Create ModelContainer
   ├─ Success → Continue
   └─ Failure → Show Recovery UI (don't crash!)

3. Post-load validation (AppModelContainer.performPostLoadMaintenance, from the root view's .task — once per process, see claimPostLoadMaintenance)
   ├─ Check SchemaMetadata for CloudKit sync from newer version
   ├─ Run integrity validation (totalPages, pageNumbers, orphans) — page numbers only (`lightweightPages`), one project at a time with a yield between
   ├─ Self-heal minor issues automatically
   ├─ ProjectMaintenance.backfillIdentityAndPlainText (assign missing uuids, refresh stale plainText, rewrite version-1 printed-numbering plans)
   └─ SpotlightIndexer.scheduleReconcile (bring the Spotlight index up to date)
```

**`AppModelContainer.isStoreUsable`** is `false` when the load failed, when the pre-load gate fired, and once post-load validation finds a newer `SchemaMetadata` (which also raises the UserDefaults gate — `SchemaValidationService.recordNewerVersion` — so the next launch stops before the store is opened). The recovery screen only keeps the *interface* away from the store; everything that reaches it from outside the view tree checks this flag: `SpotlightIndexer.reconcile` (an empty stand-in container would read as "every project was deleted" and wipe the index) and the intents that write (`CreateProjectIntent`, `DeleteProjectIntent` throw `CreateProjectError.libraryUnavailable`). A new such path must check it too.

The schema is `Document`, `Page`, `PageCapture`, `SharedScan`, `SchemaMetadata` (every `ModelContainer`/`previewContainer`/`makeManagedObjectModel` call lists all five). The container itself lives in `AppModelContainer.shared` (a main-actor static) so App Intents, entity
queries, and the indexer reach it outside the SwiftUI environment; `MultiScanApp.init()` forces its
creation first, then registers `AppRouter.shared` / `ProjectStore.shared` with `AppDependencyManager`.

**Under unit tests and in Xcode's canvas the container is in-memory** (`AppModelContainer.isHostingTestsOrCanvas` = `isRunningTests`, from the XCTest environment variables, or `isRunningInCanvas`, from `XCODE_RUNNING_FOR_PREVIEWS` / `XCODE_RUNNING_FOR_PLAYGROUNDS`). Both run the app's own executable as a host, so the launch sequence runs. The post-load maintenance, Spotlight triggers/reconcile, share-inbox drain, import journal, and shortcut-parameter updates are all skipped, so neither can touch the user's real store, index, or pending shared imports. **A new side effect that reaches outside the process checks `isHostingTestsOrCanvas`**; `isRunningTests` alone is only for test determinism (`makeEngineChoice` → Apple Vision). The canvas host (previews and the Apple Intelligence `#Playground`s) has the Debug build's bundle id and path and stays up while the canvas is. It appears as a running MultiScan with no window and a menu bar without File or Edit, and opening one of its menus crashes inside AppKit (macOS 27.3; the report names `PreviewShellMac` and loads `libPlaygrounds.dylib`). That is Xcode's process, not a MultiScan bug: close the canvas, or quit that process.

### Integrity Validation & Self-Healing

Minor issues are auto-fixed without user intervention:

| Issue | Detection | Auto-Fix |
|-------|-----------|----------|
| `totalPages` mismatch | `document.totalPages != pages.count` | Recalculate from actual count |
| Page number gaps | Pages not numbered 1,2,3... | Renumber sequentially |
| Orphan pages | `page.document == nil` | Quarantine; with sync on, delete only under the stalled-download rule below (at once with sync off) |

**⚠️ With iCloud sync on, the first two repairs wait** (`SchemaValidationService.mayHeal`). A project that is still downloading has gaps in its page numbers and fewer pages than `totalPages` — exactly what a damaged one looks like — and renumbering it writes page numbers that sync back to the device holding the whole project, collide with the real ones, and scramble the order everywhere. So: a project that `isAwaitingCloudData` is not repaired while it could still be a download; a complete one only after it has stayed wrong for the quarantine window (24 h) **and a CloudKit import has finished on this device since it was first seen wrong** (or, failing any import, a week), since a reorder made on another device arrives as several record changes — and this pass runs at launch, *before* that session's download, so a day on the clock alone says nothing about whether the rest ever had the chance to arrive. The clock (a `QuarantineNote` per project in UserDefaults `multiScanDocumentIntegrityQuarantine`) starts over whenever a page arrives or the project becomes complete. A download that has *stopped* is taken for what is there after a week without a page **and** a CloudKit import that finished on this device at least a day into that week (`CloudSyncMonitor.lastSuccessfulImportKey`) — proof that sync was working; a device that was offline has none, and its project is left alone. With sync off, repairs are immediate as before.

Critical issues require user action:
- Data from newer schema version → "Update Required" prompt

**`IntegrityIssue` carries a `PersistentIdentifier`, not a name.** Self-healing resolves the document with a fetch by that identifier (not `context.model(for:)`, which hands back an object whether or not the row still exists — the validation pass yields between projects, so one can be deleted before it is repaired). Project names are not unique — two devices both creating "Untitled" is routine with sync on — and the old name lookup (`fetchLimit = 1`) could apply one document's `totalPages` rewrite or full renumber to a different, healthy document sharing its name. Never reintroduce a name-based lookup here.

**⚠️ Orphan pages are quarantined, never deleted on sight** (`deleteQuarantinedOrphanPages`). CloudKit mirrors `Page` and `Document` as separate record types and "the iCloud servers don't guarantee atomic processing of relationship changes" — a page whose record arrives before its document's, or before the link is applied, is indistinguishable from a real orphan at launch. Deleting it there is unrecoverable *and* propagates to every device. Instead, each orphan's uuid and first-seen date go in UserDefaults (`multiScanOrphanPageQuarantine`); with sync off it is deleted at once (no out-of-order delivery to wait for); **with sync on it is deleted only under the rule for a download that has stopped** (`mayHeal`: a week orphaned, and a CloudKit import that finished at least a day into that week), and never on a pass where any orphan is new — records are still coming in. Time alone used to be enough (24 h), which two short sessions a day apart satisfied for every page of a large project still on its way down. Entries for reattached pages are pruned each pass, so intermittent orphaning never accumulates toward the deadline. Orphans without a uuid get one assigned here, since the uuid backfill runs *after* this pass.

### Version History

| Version | App Version | Changes |
|---------|-------------|---------|
| 1 | 1.5.1+ | Initial tracked version. Document, Page, SchemaMetadata models. |
| 2 | 2.0 preview | `Page.richTextData` **format** changed from JSON-encoded `AttributedString` to RTF (TextKit 2 engine). Property name/type unchanged, so the SwiftData/CloudKit schema is identical — but v1 apps decode the blob as JSON and would see (and could save back) empty text, so they must be gated. Migration is lazy: reads accept both formats, writes produce RTF. `SchemaMetadata.recordSuccessfulLoad()` raises the stored version so other devices' gates fire via CloudKit. Additive fields — `Document.uuid`, `Document.lastModified`, `Page.uuid`, `Page.plainText`, `Page.plainTextUpdatedAt` — with lazy backfill at launch. CloudKit production schema must be re-promoted once for the new fields. |
| 3 | 2.0 | `Page.richTextData` may be **flattened RTFD** when the page has inline attachments (captures, tables); text-only pages stay RTF. A 2.0 **preview** build (schema 2) decodes RTFD as RTF → empty text → could save it back, so schema-2 builds are gated. New `PageCapture` and `SharedScan` models + the 2.0 additive fields (no gate needed for those). The schema-2 CloudKit schema was never promoted, so this is the first promotion: run `-initializeCloudKitSchema` (adds `CD_PageCapture`, `CD_SharedScan`) and promote once. **Schema 3 has never shipped**, which is why its own structures were still reworked in place without a bump: Smart Separate went from cropped copies to `SharedScan` + `Page.imageCrop`, and `Document.printedNumberingData` from position-based ranges (plan version 1) to page-anchored ones (plan version 2, read-compatible). Once schema 3 ships, changes like those need the usual care. |

### When to Bump Schema Version

**No bump needed (safe changes):**
- Adding new property with default value
- Adding new `@Model` class

**Bump required (breaking changes):**
- Removing a property
- Renaming a property
- Changing a property type
- Changing the **encoding format inside a `Data` blob** that older versions decode (this is what v2 did)

After bumping:
1. Increment `SchemaVersioning.currentVersion`
2. Update version history table above
3. Add handling in `SchemaValidationService` if migration logic needed

### Recovery UI

When container loading fails or data is incompatible, `SchemaRecoveryView` offers:
- **Open App Store** (incompatible data only): the way out is updating the app
- **Reset All Data**: Delete database and start fresh (with confirmation); the user relaunches afterwards. `AppModelContainer.resetStore()` goes by `AppModelContainer.storeURL` (recorded before the container is created) — **never** by `shared.configurations`, which after a failed load is the in-memory fallback at `/dev/null`. `SchemaValidationService.resetDatabase` destroys the store through Core Data and then removes everything it consists of (`storeFiles(for:)`): the database, `<store>-wal` / `<store>-shm` (a suffix on the name, not a path extension), and `.<name>_SUPPORT`, where every externally stored blob — every scan — lives. With iCloud sync on, the data in iCloud is not touched and comes back. `resetStore` also clears what was kept *about* the projects — the import journal, both quarantine notes, and the Spotlight index and manifest (every page's text) — and the screen then says "Data Reset" with a Quit button on the Mac
- **Report Issue**: Link to GitHub issues

There is no "Try Again": the container is a `static let` created once per process, so an in-process retry can't do anything.

## Adding New Features

When extending functionality:
1. New data models should be `@Model` classes in separate files
2. **CloudKit requirement**: All properties must have default values, all relationships must be optional
3. Use `@Query` for reactive data fetching in views
4. Access `modelContext` from environment for CRUD operations
5. Follow SwiftUI view composition patterns

## TextKit 2 Text Engine (2.0)

Text handling is built directly on **TextKit 2** with `NSAttributedString` as the canonical text model end-to-end. SwiftUI remains the app framework, but text editing/rendering is real AppKit/UIKit hosted via representables. SwiftUI `AttributedString` and `TextEditor` are gone from the pipeline (the only remaining `AttributedString` use is decoding the legacy storage format).

### File Map
| File | Role |
|------|------|
| `Services/RichTextArchiver.swift` | Persistence format (RTF), legacy migration, font normalization, `PageTextStyle` fonts |
| `Services/RichTextSupport.swift` | `RichText`: the Sendable share payload (pre-encoded RTF/RTFD + plain text + a name) — see "Sharing" |
| `Views/TextKit/PageTextView.swift` | `NSTextView`/`UITextView` subclasses on an explicit TextKit 2 stack |
| `Views/TextKit/PageTextEditor.swift` | `NSViewRepresentable`/`UIViewRepresentable` hosting the editor |
| `Views/TextKit/PageTextController.swift` | `@Observable` editing controller (load/save/format/cleanup/find/statistics); `TextStatistics` lives with the text algorithms in `Services/TextManipulationService.swift` |
| `Views/TextKit/RichTextPreview.swift` | Read-only TextKit 2 view for large-document preview |

### The TextKit 2 Stack
The macOS editor constructs the stack explicitly; iOS uses `UITextView(usingTextLayoutManager: true)`, which assembles the same layers:

```
NSTextContentStorage   (storage layer — attributed string → NSTextParagraphs)
        │
NSTextLayoutManager    (layout layer — produces NSTextLayoutFragments)
        │
NSTextContainer        (geometry the viewport lays out into)
        │
PageTextView           (view layer — NSTextView / UITextView subclass)
```

Viewport-based layout means only the fragments intersecting the visible viewport are laid out and rendered, so huge documents stay responsive (this is what allowed removing the export preview's 50k character cap).

**⚠️ Never touch `layoutManager` (macOS) on these views** — reading the TextKit 1 property silently downgrades the view to the compatibility text engine.

### 2.0 review findings (applied)
- **Smart quotes/dashes, autocorrection, and spell checking keep the system defaults (on).** MultiScan is designed around reading and hand-editing OCR output, from Vision or a transformer alike, so the editor behaves like every other text field. Don't turn the substitutions off "for OCR fidelity" — that was proposed and rejected.
- **Per-editor undo manager on macOS.** `PageTextEditor.Coordinator.undoManager(for:)` returns `PageTextController.editorUndoManager`, so clearing typing history on page switch no longer wipes the window's page-reorder undo. ⌘Z goes to the text view when it has focus and to the window otherwise. (One window-level action is offered in the editor's history as well — the reading that put the editor's text there; see "Undoing a replaced page text".)
- **No per-keystroke copy.** While a view is attached, `PageTextController.currentText` reads the live `NSTextStorage`; the stored snapshot is refreshed when the text is saved, when the view goes away, and on detach/view swap — never per keystroke. **⚠️ The snapshot must never be older than what has been saved**: a text view can be torn down without the page changing (the iPhone's text sheet steps aside for every other sheet and dialog; the inspector is hidden), and the next view to attach is loaded from the snapshot. `saveNow()` refreshes it and the representables' `dismantleNSView`/`dismantleUIView` call `editorViewWillGoAway(_:)`, which saves and hands the text over. Before that, a view that came back showed the page as it was first opened and the next keystroke saved that over everything typed since. Statistics still read `.string` per keystroke (O(n), unavoidable without TextKit-level counting).
- `PageTextView.contentStorage` is the `NSTextStorage` (the attributed string), **not** the TextKit 2 `NSTextContentStorage` — the name predates 2.0 and is documented rather than churned.
- `importsGraphics` stays `false` on the Mac, and on iOS `PageTextView` is its own `UITextPasteDelegate`: pasted and dropped content loses every attachment that isn't a MultiScan capture or table reference. Nothing downstream drops a pasted image — it would be stored inside the page's text and again in the export cache.
- **The editor remembers the body size its text was normalized to** (`PageTextController.displayBaseSize`) and converts back to the storage font relative to *that* (`RichTextArchiver.normalizedForStorage(_:displayBaseSize:)`). On iOS the display font follows Dynamic Type; measured against "the display font right now", text shown at 17 pt and saved after the user raised the text size to 23 pt was stored at 9.6 pt instead of 13.
- **`InlineAttachments.kind(of:)` reads a wrapper's contents only when it is a regular file.** `regularFileContents` on a folder or package wrapper (which RTFD can carry) raises an Objective-C exception.
- **A page whose blob can't be decoded opens on its plain-text mirror**, not on an empty editor (the first keystroke would save over that last copy), and the `attributedText` setter never writes `nil` over a blob when encoding fails.

### Inline Attachments (2.0)
Artwork captures and tables are `NSTextAttachment`s whose payload is a small file with a MultiScan UTType (declared in `Info.plist` → `UTExportedTypeDeclarations`): `co.jservices.multiscan.capture` (`.multiscancapture`, contents = `PageCapture.uuid`) and `co.jservices.multiscan.table` (`.multiscantable`, contents = `TextTableModel` JSON). RTFD restores attachments as plain `NSTextAttachment`s with a `fileWrapper`, so **identity lives in the file type + contents, never in a Swift subclass** (`InlineAttachments.kind(of:)`). Rendering: `NSTextAttachment.registerViewProviderClass(_:forFileType:)` at launch (`InlineAttachmentViewProviders.registerAll()` in `MultiScanApp.init`) → `CaptureAttachmentViewProvider` / `TableAttachmentViewProvider` (`NSTextAttachmentViewProvider`, `tracksTextAttachmentViewBounds = true`, bounds from `attachmentBounds(for:location:textContainer:proposedLineFragment:position:)`). Views draw from `CaptureImageStore.shared` (main-actor thumbnail cache keyed by uuid; `PageTextController` registers a page's captures on init) and refresh via `CaptureImageStore.didChangeNotification`. Clicking/tapping a capture shows a **native menu** (Mark as Draft / Recapture… / Remove) that dispatches to `CaptureImageStore.actionHandler` — the live controller — because anchoring a SwiftUI popover to a TextKit fragment is fragile. Why references and not pixels: `PageCapture.swift` header. **Plain-text mirrors**: `InlineAttachments.searchablePlainText(of:)` strips capture placeholders (U+FFFC) and flattens tables to tab-separated text; `TextStatistics` ignores U+FFFC. Export (`TextExporter.resolveAttachments`) swaps captures for real JPEG attachments (or `[Illustration]` notes). **Tables on the Mac are native `NSTextTable`s** (`TextTableRendering`, macOS only): `PageTextController` expands table attachments into `NSTextTable` paragraphs when a page loads — AppKit lays out the cells, the user edits cell text with normal undo — and `collapsingTables(in:)` turns them back into the attachment on save, so the stored page is the same cross-platform form; export/preview/Digest expand them too, so RTF carries real tables into Pages/Word/TextEdit. iOS/iPadOS have no text tables: there the attachment view shows the table read-only and export flattens it to tab-separated text. Cell contents are plain strings (in-cell formatting is dropped on save); adding/removing rows has no UI yet. Whole-text operations must respect the cell paragraphs: Remove Line Breaks works on the collapsed form and expands again, the expansion starts a new paragraph when text sits right in front of the attachment, and the Digest sets line height on each paragraph's own style (one style over everything dissolved the table). **REVIEW**: confirm TextKit 2 renders `NSTextTable` on macOS 27 without falling back to TextKit 1 (`textLayoutManager` must stay non-nil); if not, skip the expansion in `PageTextController`. All page share/copy paths go through `TextExporter.exportableText(for:liveText:)`.

**⚠️ Don't put geometry-changing transitions or effects (`.scale`, animated `scaleEffect`) on a view tree that contains the macOS editor.** `ContentView` switches Home ↔ review with `.transition(.opacity)` only. A scale transition lays the AppKit-hosted scroll view out at fractional per-frame sizes; the TextKit 2 text view re-fits its content size each pass, every re-fit invalidates SwiftUI's host layout mid-layout, and if it doesn't settle within one display cycle AppKit throws "more Update Constraints in Window passes than there are views in the window" (measured: 17 `-[NSTextView setFrameSize:]` calls during one project open with the old `.scale(0.98)` transition).

**Future extension points** (per the "Elevate your app's text experience" session): the framework text views conform to `NSTextViewportLayoutControllerDelegate`, so `PageTextView` subclass overrides can add line numbers, collapsible ranges, or attachment view-provider reuse. Inline table support will use `NSTextTableBlock`, which flows through the RTF storage format with no schema change.

## Rich Text Storage Architecture

Page text is persisted as **RTF `Data` with `@Attribute(.externalStorage)`** — or, since 2.0, **flattened RTFD** when the text carries inline attachments — exposed via a computed `attributedText: NSAttributedString` property. RTF is `NSAttributedString`'s native document format: encode/decode is one framework call, and it round-trips fonts, B/I/U/S, and paragraph styles. RTFD (`NSFileWrapper`'s serialized representation) adds the attachments as files inside the package; MultiScan's attachments are tiny *references* (see "Inline Attachments (2.0)"), so an RTFD page is barely larger than an RTF one. Either way it's still a plain `Data` blob, so CloudKit external storage (CKAsset) and the SwiftData schema are unchanged. `RichTextArchiver.richTextData(from:)` picks the format; `attributedString(from:)` sniffs `{\rtf`, `rtfd`, then legacy JSON, and finally tries the RTFD decoder as a last resort. Writing RTFD is the format change behind schema version 3.

### Page Model (`Models.swift`)
```swift
@Model
final class Page {
    /// RTF (text only), flattened RTFD (text + inline attachments), or legacy JSON-encoded AttributedString (pre-2.0)
    @Attribute(.externalStorage)
    var richTextData: Data?

    /// Stored plain-text mirror of `richTextData` — search, filters, statistics, Spotlight
    @Attribute(.allowsCloudEncryption)
    var plainText: String = ""

    var attributedText: NSAttributedString {
        get { RichTextArchiver.attributedString(from: richTextData) }
        set {
            richTextData = RichTextArchiver.richTextData(from: newValue)   // RTF, or RTFD with attachments
            plainText = InlineAttachments.searchablePlainText(of: newValue)
            if recognitionState == .empty, newValue.length > 0 { recognitionState = .recognized }
            let now = Date()
            lastModified = now
            plainTextUpdatedAt = now
            document?.lastModified = now
        }
    }
}
```

**Key points:**
- Stored property is still `richTextData: Data?` — same name/type as 1.x, so the SwiftData/CloudKit schema did not change. The **format** inside the blob changed twice: JSON → RTF was schema version 2, RTFD for pages with attachments is version 3 (`SchemaVersioning.currentVersion`).
- `plainText` is a **stored** column, not a decode of the RTF — see "Storage additions (2.x)". The setter is the single funnel that keeps it, `plainTextUpdatedAt`, and `Document.lastModified` in step.
- `lastModified` updates in the `attributedText` setter, so it only fires on local writes — remote CloudKit sync writes directly to `richTextData` and won't bump the timestamp. `init` encodes directly into `richTextData` for the same reason.
- Callers snapshot `attributedText` once per page (`PageTextController` does this) rather than reading it repeatedly — decode happens on every get.

### RichTextArchiver (`Services/RichTextArchiver.swift`)
The single owner of the persistence format:
- `richTextData(from:)` — what writes call: `rtfData(from:)` (encode via `NSAttributedString.data(from:documentAttributes:)`) for text-only pages, `rtfdData(from:)` when the text has attachments
- `attributedString(from:)` — **format-sniffing decode**: RTF data always starts with `{\rtf`; anything else goes through the legacy JSON path
- `decodeLegacyJSON(_:)` — decodes pre-2.0 Codable `AttributedString` and maps old SwiftUI attributes (`inlinePresentationIntent`, SwiftUI `Font` bold/italic, underline/strikethrough) onto platform fonts/attributes
- `normalizedForStorage(_:)` / `normalizedForDisplay(_:)` — font normalization (below)

### Legacy Migration (pre-2.0 JSON → RTF)
Migration is **lazy**: reads accept both formats forever; every write produces RTF. No migration pass runs at startup. Because old app builds decode `richTextData` as JSON and would see empty text (and could overwrite it), the schema version gate (v2) blocks old builds from using new data — see Schema Versioning System.

### Font Normalization
Fonts are normalized at the pipeline boundaries so content is portable and each platform's editor feels native:
- **Storage/export font**: Helvetica Neue 13pt (`PageTextStyle.storageFont`) — resolvable by every word processor; system fonts would encode as private names (".SFNS") other apps can't resolve.
- **Display font**: platform body font (`PageTextStyle.displayFont`), applied when loading text into the editor.
- `RichTextArchiver.normalizing(_:to:baseSizeOfExisting:)` swaps each run's font for the base font carrying that run's bold/italic traits **and relative size** (headings from markdown engines / chapter titles are `PageTextStyle.headingFont(level:base:)`: bold + 1.6×/1.35×/1.15×, which survives both directions), strips display-only colors (pasted content!), and passes every other attribute — attachments included — through untouched.

## Sharing (`Views/ExportShareSheet.swift`, `Services/RichTextSupport.swift`)

**One share sheet, and it is the only way text leaves the app.** There are no separate Copy / Save As… / Share buttons anywhere: the export panel, "Share Page Text…" (page context menu, iOS overflow menu), and the Digest all present the same sheet for a `RichText`.

`RichText` is a plain **Sendable value** — RTF (and RTFD, when the content has attachments) encoded eagerly at init, plus plain text and a `suggestedName`. It is **not `Transferable`** and nothing uses `ShareLink`: Transferable hands a destination the *first* representation it accepts, so it cannot give Messages text and Files a file from one item, and it named files after a UUID.

**What each destination gets** — text where text is what you'd paste, the file everywhere else:

| Destination | Receives |
|-------------|----------|
| Messages, Notes, Reminders, Copy (iOS), social posts | The text (attributed where the destination takes it) |
| Mail, Files / Save to Files, AirDrop, other apps | A file named after the project (`<name>.rtf`, or `.rtfd` when illustrations are embedded) |

- **iOS/iPadOS**: `UIActivityViewController` with an `UIActivityItemSource` (`ExportItemSource`) that answers per `activityType`; `LPLinkMetadata` gives the sheet's header the project's name.
- **macOS**: `NSSharingServicePicker` on the file URL. Its delegate swaps the text destinations (matched by title — a proposed `NSSharingService` identifies itself no other way) for stand-ins that perform the real service with the attributed string, and appends **Save As…** (an `NSSavePanel` named after the project — this is why the sandbox entitlement is read/write) and **Copy Text** (RTFD + RTF + plain text; the picker's own "Copy" below the divider copies the *file*).
- The file is written by `ExportFile` into a temp folder (`MultiScan Export <uuid>/`, so the file itself carries the project's name); folders older than an hour are removed the next time something is shared **and at launch** (`ExportFile.removeStaleInBackground`); the file an App Intents entity hands to Shortcuts is written into the same kind of folder (`ExportFile.makeFolder`). A flattened RTFD is un-flattened into a real package (`FileWrapper(serializedRepresentation:)`).
- **`ExportItemSource` is `nonisolated`**: the share sheet asks it for the item on a background queue, and a main-actor-isolated `@objc` method there traps in Swift's executor check (it crashed every iOS share until this was marked).
- Callers: `ExportShareButton(richText:label:)` (export panel), or a `Binding<ExportShareItem?>` + `.exportShareSheet(item:)` when the payload is built on demand — `PageMenuRequests.share(_:in:)` encodes a page's text **only when Share is chosen**. Never build a `RichText` in a view body or a menu's content: that is what made the thumbnail sidebar hang (see "Page Context Menu").
- `RichText.copyToPasteboard()` remains for the text panel's copy button and ⌘⇧C. On iOS the flattened RTFD goes on the pasteboard as `UTType.flatRTFD` (`UTType.rtfd` is the package on disk; under that name receivers fell back to RTF and illustrations never pasted).
- Text shared from the Digest loses the theme's colors first (Night's near-white text was invisible in any other app).

### Error Handling
```swift
enum RichTextExportError: LocalizedError {
    case rtfConversionFailed  // NSAttributedString → RTF failed
    case emptyContent         // Nothing to export
}
```
`rtfDataOrThrow()` throws if encoding failed; the plain text is still shared.

## Rich Text Editing Architecture

The app uses an always-editable text model with debounced auto-save. The editor is a TextKit 2 `PageTextView` hosted by `PageTextEditor`, driven by a `PageTextController`.

### PageTextController (`Views/TextKit/PageTextController.swift`)
`@Observable` controller (main-actor by default), one per selected page, created on page switch by `ReviewView` and handed to `RichTextSidebar`. Programmatic edits work without an attached text view (the controller keeps the authoritative snapshot), which is what lets the iPhone's overflow menu and Smart Cleanup edit through it:
- `init(page:)` decodes the page text once and normalizes it to the display font
- `attach(_:)` loads content into the platform text view (called by the representable; the view instance is reused across page switches, only the controller changes)
- `textDidChange()` (from the view delegate) refreshes the authoritative snapshot + live `wordCount`/`charCount`, schedules the debounced save
- `detach()` saves and severs the view link — **a late debounce can never read another page's storage**
- Formatting (`toggleBold/Italic/Underline/Strikethrough`): empty selection flips `typingAttributes`; otherwise applies platform font traits over the selected range
- `saveNow()` normalizes to the storage font, writes `page.attributedText`, and syncs the export cache entry
- `presentFindNavigator()` — find bar (macOS `performTextFinderAction`) / find navigator (iOS `UIFindInteraction`); the Edit ▸ Find… command reaches it through the `showFindNavigator` focused binding
- Exposed to menu commands via `FocusedValues.pageTextController`

### Undo
Typing undo is **native** to NSTextView/UITextView on both platforms (`allowsUndo` on macOS; automatic on iOS including shake-to-undo and three-finger swipe). Programmatic edits (formatting, Remove Line Breaks, Smart Cleanup, inserting/removing captures) register snapshot-based undo via `performEdit(actionName:_:)`, so they join the same stack. **An illustration of this editor's exists as a model exactly when the saved text refers to it** (`reconcileCaptures(with:)`, run by every save): "Remove Illustration" is not the only way one leaves the text — it can be selected and deleted, go with a cut paragraph, or vanish when its insertion is undone — and a capture left behind kept its pixels, kept being reported as a draft with nothing on screen to clear it, and came back at the end of the page on Recognize Text Again. The removed capture's contents are kept for the session, so undo/redo (which restore a snapshot of the *text*) bring the model back under the same uuid. Only captures that were in the editor's text at load or inserted since (`editorCaptureIDs`) are ever deleted this way. On macOS the stack is the controller's own `editorUndoManager` (2.0), so clearing it on page load leaves page-reorder undo intact. Undo history is cleared when a page loads (`attach`). macOS gained full undo in 2.0 (it had none before).

### Debounced Auto-Save (1 second)
Text changes trigger a debounced save via `scheduleDebouncedSave()`:
- Each keystroke cancels the previous pending save and schedules a new one
- After 1 second of idle, `saveNow()` persists changes
- Prevents disk writes on every character while saving promptly after typing stops

### Save Protection Layers
Changes are saved in these scenarios:
| Event | Trigger |
|-------|---------|
| User stops typing | Debounce timer (1s) |
| User switches pages | `ReviewView.loadTextController` → `detach()` |
| User closes the project | `ReviewView.onDisappear` → `detach()` |
| User opens export panel | `pageTextController?.saveNow()` before panel opens (menu command) |
| App backgrounded / quit (⌘Q) | `scenePhase == .background` / `willTerminateNotification` → `saveNow()` + `modelContext.save()` |

All save calls check `hasUnsavedChanges` first — no-op if no edits were made.

Every save also updates `Page.plainText`/`plainTextUpdatedAt` and `Document.lastModified` (via the `attributedText` setter) and, through `ModelContext.didSave`, schedules a Spotlight reconcile.

### Persistence Flow (Simplified)
1. `saveNow()` normalizes the snapshot to the storage font (strips display colors) and assigns to `page.attributedText`
2. The setter RTF-encodes to `richTextData` and updates `lastModified`
3. SwiftData persists `richTextData` to external storage (and CKAsset, if iCloud sync is enabled)
4. `TextExportCacheService.updateEntry(pageNumber:attributedText:pageLastModified:in:)` keeps the export cache in sync

### Important Notes
- No separate "view mode" vs "edit mode" — always editable
- **Colors are display-only, never stored.** Platform text views render runs *without* a `.foregroundColor` attribute in default black regardless of appearance (view-level `textColor` only covers text present when it's set, plus typing attributes). So every display path stamps the dynamic label color via `RichTextArchiver.applyingDisplayColor(_:)` — `normalizedForDisplay` does it for the editor, `RichTextPreview` does it for the export preview — and `normalizedForStorage` strips it on save
- Formatting toolbar shows in the header whenever an editor is showing — not for a page waiting to be read or a "No Text" page (macOS only — iOS uses the system-provided controls; see Multiplatform Architecture)
- `modelContext.save()` on app quit ensures synchronous disk write before termination (`NSApplication`/`UIApplication` `willTerminateNotification` per platform; `scenePhase == .background` saves too)

## Storage additions (2.x, additive)

| Field | Purpose |
|-------|---------|
| `Document.uuid: UUID?`, `Page.uuid: UUID?` | Stable, device-independent identity for App Intents entities, Spotlight, and deep links. **This is a public contract** — saved shortcuts and the Spotlight manifest store it, so its serialized form must not change. **Optional on purpose**: a non-optional `UUID()` default can stamp the same value on every existing row during lightweight migration. Backfilled by `ProjectMaintenance.backfillIdentityAndPlainText` (main context) after schema self-healing. `#Index` on both. |
| `Page.plainText: String` | Stored mirror of the RTF, set by the `attributedText` setter and `init`. Replaces the old computed property (which decoded RTF on every call), so the per-document page filters, `#Predicate` full-text search (`localizedStandardContains`), and Spotlight `textContent` never touch external storage. **`@Attribute(.allowsCloudEncryption)`** — see "Field Encryption". Never add `#Index` to it. |
| `Page.plainTextUpdatedAt: Date?` | Staleness guard: if `nil` or older than `lastModified` (a build without the column wrote the RTF), the backfill re-derives `plainText` — from the export cache when it matches, otherwise one RTF decode. |
| `Document.lastModified: Date?` | Bumped on rename/emoji (`DocumentCard`) and by every page text write (`Page.attributedText` setter). `lastModifiedDate` is the max of this, page dates, and `createdAt`. |
| `Page.recognitionStateRaw: Int` (2.0) | Where the page's text stands — see `Page.recognitionState` under "Data Models". Default 0 (`recognized`), so every existing page and every build without the column reads correctly. |
| `Page.visionLayoutData: Data?` (2.0, external) | Binary-plist `VisionDocumentLayout`: paragraphs → lines, tables (cells with row/column ranges), lists, Vision's title, languages, all with **upper-left-origin normalized boxes** (Vision's lower-left origin is flipped once, in the recognizer). Written by **every** import regardless of the primary OCR engine. Derived data: regenerable by re-running Vision. |
| `Page.visionTranscript: String?` (2.0) | Vision's plain transcript, kept even when a transformer engine wrote `richTextData`, so both reads survive side by side. **`@Attribute(.allowsCloudEncryption)`**, like `plainText` — see "Field Encryption". Never add `#Index` to it. |
| `Page.ocrEngine: String?` (2.0) | Provenance of `richTextData`: `vision`, `coreai:<model>`, `server:<model>` (`lmstudio:<model>` on pages read while the engine was called LM Studio), `vision(fallback: <reason>)`, or `vision(failed: <reason>)` — `OCREngineKind.provenanceIdentifier`. Shown in the page context menu header when not Vision. |
| `Page.sectionTitle: String?` + `sectionTitleIsAutomatic` (2.0) | Chapter/section start marker and heading. Manual titles (`isAutomatic == false`) are never touched by `ChapterDetector`. |
| `Page.splitPosition: Int` (2.0) | Smart Separate: 0 whole scan, 1/2 first/second page of a separated scan. |
| `Page.sharedScan: SharedScan?` + `cropX/cropY/cropWidth/cropHeight: Double` (2.0) | A separated page's image: the scan it shares with its facing page, and the region of it this page shows — normalized, upper-left origin, on the **EXIF-upright image before the user's `rotation`** (defaults 0,0,1,1 = whole image; use `Page.imageCrop`). Four scalars, like `PageCapture`'s rectangle. |
| `Document.sharedScans: [SharedScan]?` (2.0) | Cascade owner of the shared scans, so deleting a project removes them. |
| `Document.printedNumberingData: Data?` (2.0) | JSON `PrintedNumberingPlan` (plan version 2; also `unnumbered`: the `Page.uuid`s marked "Unnumbered Page", an optional key older plans simply lack): `PrintedNumberingRange`s (anchor `startPageID` = the `Page.uuid` the range starts on, or absent = "the first page of the project"; style arabic/roman/none; start value), each in force until the next begins. One blob so a CloudKit merge can't mix two devices' half-plans. Plan version 1 (position-based, development builds only) is read and converted. See "Printed page numbers". |
| `Document.isAutoTitled: Bool` (2.0) | The name came from `ProjectTitleSuggester`; cleared by a manual rename so the model never overwrites a user's title. |

Backfill runs per document, decoding `textExportCache` once (no per-page external reads), saving per document with `Task.yield()` between. Two 2.x devices may assign different UUIDs to the same pre-existing row when iCloud sync is on; CloudKit converges (last writer wins) and the Spotlight reconcile self-heals.

## App Intents & Spotlight

Everything lives in `MultiScan/AppIntents/` plus the services listed below. There is no App Intents extension. Intents that touch `AppRouter`, the main `ModelContext`, or the main-actor import pipeline declare `allowedExecutionTargets = .main`; `GetProjectTextIntent` only reads through `ProjectStore`, so it deliberately leaves the default (`.default`) — don't "fix" that asymmetry.

`GetProjectTextIntent` and `DeleteProjectIntent` declare `authenticationPolicy = .requiresAuthentication`: the default lets an intent run on a locked device, and a scan's whole text (or a deletion) is not for whoever is holding the phone.

Where an intent runs is declared with `supportedModes` (`IntentModes`). The boolean `openAppWhenRun` is **deprecated** — don't reintroduce it.

### Entities (`AppIntents/Entities/`)
- **`ProjectEntity`** (`IndexedEntity, Transferable`): `id` = `Document.uuid`; `@Property`s with Spotlight `indexingKey`s (`name → displayName`, `createdAt`, `lastModified`, `summary → contentDescription`); 200 px JPEG cover for the display representation; `attributeSet` adds keywords + `domainIdentifier = "project.<uuid>"`. Transferable exports RTF file / RTF data / UTF-8 text, fetched lazily via `ProjectStore.projectText` (the entity carries only metadata).
- **`PageEntity`** (same conformances): `id` = `Page.uuid`; `text → textContent` (from the stored column), 128 px thumbnail; Transferable exports RTF, plain text, and a JPEG of the page (rotation/adjustments applied via `PlatformImage.processedCGImage`).
- **`RecognitionModelEntity`** (`AppEntity`, no Spotlight, no properties) — a model that can read pages, for the Model parameter of "Start New Project". **The Model parameter**: its menu in Shortcuts is `RecognitionModelQuery.suggestedEntities()`, i.e. `OCREngineSettings.engineOptions()` asked when the menu opens — Apple Vision, Apple Intelligence when it is available, and in Debug builds the Core AI model and every model the configured server reports that can read a page (the same list the app's own question offers). `id` is a **storage format** saved shortcuts hold: `vision`, `appleIntelligence`, `coreAI`, `modelServer:<model id>`. `entities(for:)` only *parses* the identifier, so a shortcut set to a model that isn't there at the moment still shows it (an unresolved parameter would be empty, and empty means "what Settings says"). Whether it can be used is decided in `perform()` (`option(among:)` against the options on offer then): **a model the shortcut names is used or the action fails before importing anything** (`CreateProjectError.modelUnavailable`, naming it) — never a project quietly read by another engine. Once the import runs, a model that stops answering is handled as in any import (those pages keep Vision's text and say why). Both types are plain `nonisolated` (no property wrappers); `suggestedEntities()` is `@MainActor`.
- **`SyncableEntity` is declarative only.** It adds no requirements beyond `AppEntity`; its real purpose is to pair the entity with a `SyncableEntityIdentifier<LocalID, StableID>`. Both entities keep a bare `UUID` id on purpose — the uuids are CloudKit-synced so they're already stable across devices, and adopting the paired identifier would change the id's serialized form and break saved shortcuts + the Spotlight manifest. The conformance is kept to **document** that these ids cross devices. Don't "complete" it by switching to `SyncableEntityIdentifier`.
- **Queries** (`EntityQueries.swift`): `EntityQuery + EntityStringQuery + IndexedEntityQuery + EntityPropertyQuery` for both; `@Dependency var store: ProjectStore`. Reindex callbacks route to `SpotlightIndexer.reindex(...)` / `reindexAll()`.
  - `entities(for:)` is a **batch** resolve — `ProjectStore.projectEntities(uuids:)` / `pageEntities(uuids:)` issue one fetch for all identifiers. Never reintroduce a per-id loop.
  - `EntityPropertyQuery` powers the Shortcuts **Find Projects/Pages where…** action. The framework only *parses* the filter into `ProjectQueryFilter` / `PageQueryFilter`; `ProjectStore` executes it, honoring `mode`, `sortedBy`, and `limit`. A full-text page term is pushed down into the `FetchDescriptor` (the unbounded case); the rest are field checks in memory. `EnumerableEntityQuery` is deliberately **not** used — it would materialize every page. Every match is returned, but only the first `thumbnailedResultLimit` (60) page entities carry a thumbnail — a Find with no limit can match the whole library, and each thumbnail is a decode and a JPEG encode.
  - `properties` / `sortingOptions` must be `nonisolated(unsafe) static let … = QueryProperties { … }`. The metadata extractor requires that literal declaration shape (a computed getter fails extraction), and the builder types aren't `Sendable`.
- Entities are Sendable value snapshots built inside `ProjectStore` (a `@ModelActor`); `@Model` objects never leave it.

### Errors
Every error type that can escape into an intent — `CreateProjectIntent.CreateProjectError`, `ProjectStoreError`, `RichTextExportError`, `PDFImportError`, `ProjectImportPipeline.ImportError` — conforms to **`CustomLocalizedStringResourceConvertible`**. The framework routes thrown errors by *type* and keys on that protocol; `LocalizedError` alone shows the user a generic "something went wrong".

### Intents (`AppIntents/Intents/`)
| Intent | Schema / protocol | Notes |
|--------|-------------------|-------|
| `SearchProjectsIntent` | `@AppIntent(schema: .system.searchInApp)`, `ShowInAppSearchResultsIntent` | `router.showSearch(term)` → Home with the search field presented. (`.system.search` is deprecated in 27.) |
| `OpenProjectIntent` | `@AppIntent(schema: .system.open)`, `OpenIntent` | Spotlight uses it to open project results. |
| `OpenPageIntent` | `OpenIntent` | Opens the project at a page; Spotlight uses it for page results. Passes the page's uuid (`OpenRequest.pageID`) as well as its number: `fulfillOpenRequest` goes to where the page is *now*, since a Spotlight result or saved shortcut can be older than a reorder. |
| `CreateProjectIntent` | `LongRunningIntent, CancellableIntent` | "Scan New Project": `[IntentFile]` (images/PDF) → `ProjectImportPipeline.importQueuedProject` (the files are read when the project's turn in the import queue comes; Home shows a placeholder card meanwhile) → returns `ProjectEntity`; reports per-page `progress`. Staging the incoming files runs through the nonisolated `stageFiles(_:in:)` so the copy/write loop doesn't block the main actor. **Model** (`RecognitionModelEntity?`) says which model reads the pages — see "The Model parameter" below; empty = the engine in Settings. Nothing is ever asked here. |
| `GetProjectTextIntent` | `AppIntent` | Plain text via `ProjectStore.projectText` (RTF comes from Transferable). |
| `DeleteProjectIntent` | `DeleteIntent` | `requestConfirmation` then `ProjectMaintenance.deleteProjects` on the main context. |

`MultiScanShortcuts` (`AppShortcutsProvider`) exposes Search / Open / Scan phrases; phrases are localized in `AppShortcuts.xcstrings`. Call `MultiScanShortcuts.updateAppShortcutParameters()` after creating, renaming, or deleting projects (already done in the pipeline, `DocumentCard`, `HomeView`, `DeleteProjectIntent`). Keep the phrase set small and distinct — near-duplicate wordings *degrade* Siri's match accuracy, since the system already does flexible matching.

### Donation
App Intents does **not** auto-donate actions taken in the app's own UI — the system only donates intents it ran itself. `DocumentCard.openProject()` donates `OpenProjectIntent` after an open so Siri Suggestions and Spotlight prediction learn the pattern. `ProjectMaintenance.deleteDonations(forProjects:)` prunes donations when a project is deleted (called from both `deleteProjects` and `HomeView.deleteDocument`) — the system never prunes them itself, and stale donations degrade prediction. In-app *creation* is deliberately not donated: a `CreateProjectIntent` carries `[IntentFile]`, which a file-picker import can't reproduce, so the donation would be unreplayable.

The `.system` domain has **no entity schemas**, so the entities are plain `AppEntity` types. `@AssistantIntent`/`@AssistantEntity` are deprecated — use `@AppIntent(schema:)` / `@AppEntity(schema:)`.

### Onscreen awareness
`DocumentCard` annotates itself with `.appEntityIdentifier(ProjectEntity)`, and both review views annotate the viewer with the current `PageEntity`, so Siri / Apple Intelligence can resolve "this project" / "this page".

### Deep links: `AppRouter` (`Services/AppRouter.swift`)
Also where a deletion asks windows to let go of a project first: each `ContentView` reports what it shows (`window(_:isShowing:)`), and `closeWindows(showing:)` publishes `closingProjects` for a moment — see "Deleting a project stops its import".
`@Observable`, one per process, injected via `.environment(AppRouter.shared)` and registered with `AppDependencyManager`. `open(project:page:)` sets an `OpenRequest`; `ContentView` switches `selectedDocument` by uuid; `ReviewView` consumes the page number (`goToPage`) once it shows that project. `showSearch(term)` sets `wantsHome` + `searchText` + `isSearchPresented`. macOS multi-window: every window observes the router; the one showing the target navigates, and when none shows it exactly one window switches (`AppRouter.claim`). `ContentView` also watches the project list (`@Query`) and goes back to Home when the project on screen is gone from the store — a deletion that arrives over iCloud asks no window first. `closeWindows(showing:)` waits until the windows *report* they have let go (up to 2 s), not a fixed moment.

### Spotlight indexing: `SpotlightIndexer` (`Services/SpotlightIndexer.swift`)
- Named index `CSSearchableIndex(name: "MultiScan")`; entities donated with `indexAppEntities`, removed with `deleteAppEntities(identifiedBy:ofType:)`.
- **Reconcile, don't hook**: no write site calls the indexer. A local manifest (`Application Support/MultiScan/spotlight-manifest.plist`, uuid → fingerprint string) is diffed against `ProjectStore.fingerprints()`; changed rows are re-donated (projects in one batch, pages in batches of 200, manifest saved after each batch), missing rows deleted first. Page fingerprints include the project name (page results show it as subtitle).
- Triggers: `ModelContext.didSave`, `.NSPersistentStoreRemoteChange`, `scenePhase == .active`, and post-launch backfill — all debounced 2 s; one pass at a time with a "run again" flag. The remote-change observer is the indexer's only Core Data API (SwiftData has no public equivalent) — intentional, keep it.
- A reconcile pass works on its own copy of the manifest across suspensions. The reindex requests bump `manifestGeneration`; a pass that finds it changed stops without writing its copy back (it would undo the request) and the next pass starts over. `ProjectStore.fingerprints()` returns `nil` when the fetch fails — never an empty result, which the reconcile would read as "everything was deleted".
- No in-app on/off setting: users control MultiScan in Spotlight through the system's own Settings (Siri & Search / Spotlight). Don't add one.
- `ProjectStore` builds entities off the main actor; page thumbnails are downscaled to 128 px JPEG at index time (project cover 200 px) to keep the index small.
- `fingerprints()` runs after every save (the 2 s debounce) and reads the whole library, so it reads small columns only (`Document.lightweightPages()`); a project entity loads two pages whole (the newest for its cover, the first for its summary).

### App-wide search UI (`HomeView` + `Views/SearchResultsView.swift`)
- `.searchable(text:isPresented:)` bound to the router. Placement via `DefaultToolbarItem(kind: .search, placement:)`: `.primaryAction` declared *before* the `+` item on macOS and iPad (search sits to its left); `.bottomBar` on iPhone (compact width).
- While a query is present, `SearchResultsView` replaces the grid: `ProjectStore.search(term:)` (debounced 250 ms; `#Predicate` on `Document.name` and `Page.plainText`) returns Sendable hits with ±60-char snippets; matches are bolded; tapping routes through `AppRouter.open(project:page:)`.
- The per-document filters in `ThumbnailSidebar`, `SlideGridView`, and `NavigationState` still use `page.plainText` — now the stored column, so they no longer decode RTF per keystroke.

### Import pipeline (`Services/ProjectImportPipeline.swift`)
`@Observable` singleton (main actor) owning the in-flight state (`activities` — one `ImportActivity` per project being imported into — `progress`, `pendingProjects`, `notices`, `engineRequest`) and the whole input path: `prepare(urls:toleratingFailures:onEstimate:)` holds security-scoped access to the picked items, scans files/folders on the cooperative pool (`@concurrent scan` — reads images, notes PDFs and their page counts, sorts **everything by filename as one list** so a PDF's pages sit where its name puts it among the images, names the project after a single picked folder), then renders PDFs via `PDFImportService` (a PDF that can't be read throws by default; with `toleratingFailures` it is left out and listed in `PreparedImport.failures`); `loadPhotos(_:)` loads Photos picker items; `createProject(named:images:allowsAutomaticTitle:engine:onPageProgress:)` and `addPages(to:images:insertAfter:in:engine:)` put the pages into the project *pending* and read them one at a time — see "Importing while the project is open" for the stages, the activity, the engine choice, and resuming. Both return when the last page has been read (`createProject` returns the project `uuid`, discarding the project if nothing could be read). `HomeView`, `ReviewView`, `SharedImportCoordinator`, and `CreateProjectIntent` all use it, so every import shows the same progress card.

**Home's import queue** (`importProjects(from:)`, `importProject(fromPhotos:)`) — what the file picker, a drop, or the Photos picker hands Home:
- **How many projects** (`ImportPlan`, built by the `@concurrent` `plan(for:)` from file metadata only): every PDF picked or dropped *directly* is its own project, in filename order; all images and folders in the selection go into one project together. **A folder stays whole** — PDFs inside it are pages of the folder's project, not projects of their own. Photos picker selections are always one project.
- **Photos go in the order they were taken, oldest first** (`photoPageOrder`) — a document is photographed page by page, and the Mac's picker hands its selection back newest first. Every Photos entry point uses `photoPagesPicker` (the private picker: no library permission, `preferredItemEncoding: .current` so HEIC isn't transcoded). The picker grants no asset access, so the date comes from the file itself (`PlatformImage.captureDate`: EXIF `DateTimeOriginal` + sub-seconds + offset); if any photo has none, file names order them all.
- **Names**: a PDF's project is named after its file. When that name is generic (`isGenericFileName`: "Scan 0001", "IMG_2231", "Document (3)", a bare timestamp) `allowsAutomaticTitle` is still passed, so the on-device model may replace it. The combined project keeps the old rule (single folder → its name; otherwise the date placeholder + auto title).
- **One at a time** (`queueTail`): recognition reports through the single `progress`, and a PDF render is sized to the memory there is. Each project without a `Document` yet is a `PendingProject`; Home shows one `NewProjectPlaceholderCard` per entry (named, for a PDF), newest first so a real card appears where its placeholder was. The "+" menu stays enabled while the queue runs — a second import just joins it.
- **Notices never hold the queue up.** An unsupported file (only ones picked or dropped directly — stray files inside a folder are skipped silently) or a PDF that won't open becomes an `ImportNotice`; `HomeView` shows them one at a time (the oldest of `notices` → its own `presentedNotice` state; `acknowledge(_:)` on dismissal) and presents the next only ~0.4 s after the previous alert was dismissed; the remaining files keep importing behind the alert. **Don't bind the alert straight to `notices.first`** — that showed the first notice and silently dropped the second (seen in the simulator). A notice posted while a project is open waits until Home is back on screen.
- **Drops** go through `DroppedFiles.load(from:)`, which reads *every* item provider (the old handler took the first). A provider with a file URL is used in place — the only shape that can carry an unsupported file; one that carries contents only (Files/Photos on iPadOS) is copied into a temporary directory that `cleanUp()` removes after the import. The iPadOS content-only path is **not yet verified on a device**.
- **Nothing reads its files outside the queue.** `SharedImportCoordinator` and `CreateProjectIntent` (one project by definition) go through `importQueuedProject(…input:)`, and an open project's additions through `addPages(to:…input:)`: the `input` closure — `prepare`, or `loadPhotos` — runs when the job's turn comes. A PDF is rendered with the memory there is, so two renders side by side (a Shortcut's PDF arriving during an import, a PDF added to an open project while another is being read) is exactly what the queue exists to prevent. `createProject(named:images:)` and `addPages(to:images:)` remain for callers that already hold their scans (tests).

### Share sheet (`MultiScanShare/` + `Shared/`)
The system share sheet has **no App Intents entry point** (checked against the 27 SDK — the Share Extension template is still `com.apple.share-services` with a view-controller principal class). So `MultiScanShare` is one multiplatform app-extension target (iOS, iPadOS, macOS), embedded in the app:
- **Flow: flash, then the app takes over.** There is nothing to confirm. `ShareView` shows a progress bar while `ShareModel` stages the files, then the extension opens MultiScan and completes the request. The activation rule in `MultiScanShare/Info.plist` accepts items with at least one image or PDF attachment.
- **The extension only stages files; it never runs OCR or opens the store** (extension memory limit; the store lives in the app's container). Each attachment is received as a file via `Transferable` (`FileRepresentation`, so large PDFs are copied, not loaded) and written to `SharedImportInbox` — `Shared/SharedImportInbox.swift`, compiled into both targets — inside the App Group container `group.co.jservices.MultiScan`. Batches are written as `<uuid>.staging` and renamed on commit.
- **Opening the app** (`ShareViewController`, the only AppKit/UIKit in the target): macOS uses `NSWorkspace.openApplication(at:)` on the containing bundle. iOS has no supported API, so it walks the responder chain to the extension's `UIApplication` and calls the public `open(_:options:completionHandler:)` with `jservicesmultiscan://shared-import` (scheme declared in the app's `Info.plist`, handled by `ContentView.onOpenURL`). That is deliberate dirty work — the same thing other apps' share extensions do — and it degrades to an "Open MultiScan to start scanning" message if it ever returns `false`.
- `SharedImportCoordinator` (app) drains the inbox through `ProjectImportPipeline`, the same path as Home and `CreateProjectIntent`. Triggers: `ContentView`'s `.task` (launch), `scenePhase == .active`, `onOpenURL`, and a Darwin notification the extension posts (app already active).
- **A batch is announced the moment it is found; the pipeline's queue does the waiting.** `drain()` hands every batch it hasn't handed over yet (`queuedBatchIDs`, by `Batch.id`) to `importQueuedProject`, each in its own task, and returns: Home comes forward, the placeholder card appears, and — with "Always ask which model to use" on — the question is asked, **once for the batches found together** (one `EngineChoice` for the pass, as one selection on Home gets one) and naming their projects. The coordinator used to import one batch at a time itself and looked at the next only when the last page of the one before had been read: something shared during another share's import showed nothing at all on Home, then pulled the person out of whatever project they were reading, back to Home and into the question, whenever that import ended (seen in the simulator). Don't put a queue of the coordinator's own back in front of the pipeline's. An answer isn't kept across a quit: a batch still waiting at the next launch is asked about again. **Nothing about this is asked in the share extension** — it stays "flash, then the app takes over".
- **File names come from outside and are treated that way.** A staged file is named after the item provider's `suggestedName` (the sharing app's choice): `SharedImportInbox.safeFileName` turns it into one path component (separators → hyphens, no `.`/`..`, bounded length, extension kept) and `uniqueFileName` keeps same-named files apart, case-insensitively; the app only reads manifest entries that are plain file names (`isSingleFileName`). `CreateProjectIntent.stageFiles` uses the same two helpers for `IntentFile.filename`.
- **A batch is claimed when its turn in the import queue comes** (`ProjectImportPipeline.importQueuedProject`, which shows a placeholder card on Home meanwhile), not when it is found. Claimed and prepared up front, a batch that then waited behind a long import was already gone from the inbox with no project and no journal entry — a quit in that time lost what was shared without a word. A file in the batch that can't be read is left out and reported (`toleratingFailures`), like on Home.
- **⚠️ A batch is attempted at most once.** `claim` renames it to `<uuid>.importing` before the import starts; the batch is removed as soon as `prepare` has its scans (the journal takes over from there — a quit mid-reading must not look like a failed import); a batch still claimed at the next launch means the previous run died *preparing* it, and it is discarded with an alert. Never go back to retrying — an import that kills the app (it happened: a PDF exhausting memory) would then crash every launch.
- **⚠️ `ModelConfiguration(groupContainer: .none)` in `AppModelContainer` is load-bearing.** The default `.automatic` moves the SwiftData store into the App Group container the moment the app gains an app-group entitlement, away from the user's existing data.
- `PDFImportService` bounds its memory for this reason too: pages are capped at 18 MP (large-format pages render below 300 DPI), drawn into an opaque context, and concurrency is limited by physical memory. iOS memory kills leave **no crash report** — attach lldb to see `EXC_RESOURCE`.
- Both targets carry the App Group entitlement; the extension has its own entitlements file and string catalog. Its `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` must match the app's.

## Accessibility & Search

### Accessibility Integration
- The TextKit 2 editor is a real NSTextView/UITextView, so system text accessibility (VoiceOver text navigation, macOS Edit ▸ Speech, dictation, Voice Control) works natively
- **Dynamic Type (iOS)**: attributed strings carry explicit fonts, so they don't rescale automatically. `PageTextView` registers for `UITraitPreferredContentSizeCategory` changes and `PageTextController.dynamicTypeDidChange()` re-normalizes the live content to the new body size (display-only — storage strips sizes, so this never dirties the document)
- **⚠️ Pending on-device verification**: the SwiftUI accessibility custom actions on `PageTextEditor` ("Exit text editor", next/previous page) haven't been VoiceOver-tested since the TextKit 2 migration — actions attached to a representable may not surface on the wrapped text view's accessibility element. Fallback if missing: `accessibilityCustomActions` on `PageTextView`

### Search
App-wide search is implemented (see "App-wide search UI"): `ProjectStore.search(term:)` queries the stored `Page.plainText` column with `#Predicate`. In-page find is native: `PageTextController.presentFindNavigator()`.

## Image Display & Transformation Architecture

Images are stored as `Data` with `@Attribute(.externalStorage)` in the Page model. All transformations are **non-destructive** - stored as Page properties and applied at display time.

### Page Image Properties
```swift
var rotation: Int = 0              // Degrees: 0, 90, 180, 270
var increaseContrast: Bool = false // CIColorControls contrast 1.3 (viewer) / .contrast(1.3) (thumbnails)
var increaseBlackPoint: Bool = false // CIColorControls brightness -0.1 (viewer) / .brightness(-0.1) (thumbnails)
```

### PlatformImage Helper (`Services/PlatformImage.swift`)
Cross-platform image loading that combines EXIF orientation with user rotation:
- `from(data:userRotation:)` - Creates SwiftUI Image with combined orientation (thumbnails)
- `processedCGImage(from:userRotation:increaseContrast:increaseBlackPoint:)` - CGImage with rotation + adjustments baked in via CIFilter (main viewer)
- `combinedOrientation(exif:userRotation:)` - Lookup table merging EXIF + user rotation

### Main Viewer Pipeline (`ImageViewer` → `ZoomableImageView`)
1. `ImageViewer` builds an `ImageRequest` (page persistentModelID + rotation + adjustments) from `navigationState.currentPage`; `.task(id: imageRequest)` decodes off the main actor via `PlatformImage.processedCGImage` and auto-cancels stale loads
2. The result is a `ProcessedPageImage` (CGImage + `ContentID`). The `ContentID` (pageID + rotation) tells the platform view when to reset zoom: page switch/rotation → re-fit; contrast/black point tweak → swap pixels in place, zoom and scroll preserved
3. A page with no image to show — it synced ahead of its scan, or the bytes can't be decoded — gets "No Image" (`imageIsUnavailable`), not the loading spinner forever; the viewer looks again when an iCloud download ends
4. Thumbnails (`ThumbnailSidebar`, `SlideGridView`) are `PageThumbnailImage`: the stored thumbnail is decoded **off the main actor** (`ThumbnailCache.decode`) and kept in `ThumbnailCache.shared` (an `NSCache` keyed by page + byte count), then shown with the page's rotation as an image orientation and SwiftUI `.contrast()`/`.brightness()`. Don't go back to decoding in `body` — every scroll step decoded a JPEG/HEIC on the main thread

## Zoomable Image Viewer (`Views/ZoomableImageView.swift`)

Platform-native zoom/pan built on scroll-view **subclasses** (`MacZoomableScrollView: NSScrollView`, `IOSZoomableScrollView: UIScrollView`), hosted by thin representables. Design rules:

- **All fit-to-window logic runs synchronously in the platform layout pass** (`setFrameSize`/`layout` on macOS, `layoutSubviews` on iOS). Sidebar/inspector/window resizes re-fit frame-by-frame during the animation — no NotificationCenter frame observers, no async races. The fit invariant: at fit → stay at fit through resizes; zoomed in → preserve absolute zoom, re-clamp to new limits. Nothing ever touches magnification mid-gesture (gestures don't change the viewport).
- **Zoom commands flow through `ImageZoomController`** (`@Observable`, one per `ImageViewer`): the scroll view registers as its `ImageZoomTarget`; on-screen buttons and accessibility actions call it directly; menu bar/⌘+/⌘−/⌘0 reach it via `FocusedValues.imageZoomController` (scene-scoped, so multiple windows don't cross-zoom). The old global zoom notifications are gone.
- **Zoom level reporting** goes controller-ward (`reportZoomLevel`, relative to fit, 1.0 = fit) — never through a SwiftUI `Binding`, which previously re-entered `updateNSView` and caused zoom resets.
- **Bounce/elasticity**: iOS `bouncesZoom` + `alwaysBounceVertical/Horizontal`; macOS scroll elasticity `.allowed`, `usesPredominantAxisScrolling = false` (free 2D pan), native pinch rubber-banding (no mid-gesture clamps).
- **Conventions**: double-tap (iOS) / double-click (macOS) toggles fit ↔ 2.5× fit at the pointer; ⌘+scroll wheel zooms at the cursor (macOS); smart magnify is native NSScrollView behavior. `maximumZoomScale = max(fit × 10, 1.0)`.
- **Safe-area insets** from SwiftUI (`GeometryReader` + `.ignoresSafeArea()`) are applied as content insets so the image renders behind the glass toolbar panels but fits/centers within the visible area. macOS `CenteringClipView` converts point-space insets into document space (divide by magnification) before centering — don't "simplify" that division away.
- **Rotating the page turns the picture** (`PageTurnAnimator`, the "Rotation Animation" section of the file). The bitmap on screen has its page's rotation baked in and the one for a new rotation takes a moment to decode, so `ImageViewer` also passes what the page looks like *now* (`turningToward:`, a `ContentID`). While that is the same picture in another orientation (`ContentID.isSamePicture`), the scroll view shows the difference as a keyframe animation on the image view's **layer** — the bitmap turns the way it was asked to (Rotate Counterclockwise adds 270°, which is a quarter turn back: `shortestTurn`) and scales to where the next bitmap will sit — and holds it there; the decoded bitmap then replaces it with nothing to see (checked frame by frame on both platforms). A bitmap that arrives mid-turn waits for the turn to end (`admits` / `takeWaiting`); a second rotation takes over from wherever the picture is. **The scroll views' own state is never touched** — no zoom, frame, or transform changes, only an explicit animation that `reset()` removes when the bitmap is swapped — so the feature comes out by deleting that class, the `turningToward` parameter, and the lines marked "Rotation animation" in the two scroll views. Three things that look odd and aren't: the animation is 30 exact keyframes, not two transforms (an AppKit layer is anchored at its corner, and Core Animation's own blend swings the picture about that corner); `clockwise` is `-1` on the Mac and `1` on iOS (y runs up in AppKit's layers); and the rest scale is read from the layer (`UIScrollView` zooms through the image view's transform, `NSScrollView` through its clip view). With Reduce Motion on, `ImageViewer` passes `nil` and the bitmap is simply replaced, as before. Tested in `PageTurnTests` (the decisions; the motion was checked in a harness around this file).
- **HDR is fully system-managed**: `PlatformImage.processedCGImage` decodes with `kCGImageSourceDecodeToHDR` (gain-map iPhone photos would otherwise decode SDR-only; the CI adjustment path renders `.RGBAh` into the source color space when the decode came back >8 bits per component to keep the headroom). Display is toggled purely via `preferredImageDynamicRange` (`.high` ↔ `.standard`, the system does the tone mapping) on the platform image views — `@AppStorage("viewerShowsHDR")`, Image ▸ Show HDR. Toggling never re-decodes. No custom HDR pipeline — keep it that way.

## Page Reordering

Pages are ordered by their `pageNumber: Int` property (NOT array indices). All views sort dynamically by pageNumber.

### Reordering Mechanism
All order changes flow through one private core, `NavigationState.setPageOrder(_:chapterMarks:actionName:)`, which renumbers pages 1…N to match a given array, puts each chapter mark on the page it now belongs to, syncs the export cache in a single write (`TextExportCacheService.renumberEntries`, raw-field copies — no decode/encode), remaps the shuffled visit history, refreshes navigation, and registers undo:
- **Move Up/Down** (context menus, Edit menu ⌘⌥↑/⌘⌥↓): `movePage(_:by:)` moves one *visual* slot — kept as the accessible non-drag path
- **Drag & drop**: the documented SwiftUI shape for a sectioned list — every chapter section's `ForEach` is `.reorderable(collectionID: section.id)` inside one `.reorderContainer(for: Page.self, in: PersistentIdentifier.self, isEnabled:move:)`, in `ThumbnailPageList` (macOS + iPad) and `SlideGridView` (iPhone). The `ReorderDifference` carries the destination **collection** (the chapter) as well as the before/end position; `applyReorder(of:toChapter:before:)` applies it. Don't go back to the single-collection `.reorderable()` — with sections it can't tell "end of this chapter" from "top of the next".
- Reordering is disabled while a filter or search is active (`isEnabled:`); Move Up/Down remain filter-safe (operate on actual document order)
- **Selection follows the page, not the slot**: after any reorder the current page keeps showing at its new number. This also keeps `currentPage` identity stable so the text editor never re-attaches (which would clear the undo stack)

### Chapters are containers when pages move (`Services/ChapterSections.swift`)
Stored, a chapter is a mark on its first page (`Page.sectionTitle`). Moved, it behaves like the section the user sees:
- a page dropped into a chapter joins it, **including at its very top** (the mark moves to the dropped page);
- dragging a chapter's first page elsewhere moves *that page*; the chapter stays put and its next page takes the mark;
- Move Page Up on a chapter's first page hops it over the header into the end of the previous chapter (flat order unchanged, the mark moves down one); Move Page Down is the mirror image;
- a chapter whose last page is moved out has no page left to carry the mark and disappears (undo restores it); deleting a chapter's first page hands the mark to its successor.

Why not "the mark travels with the page": dragging a chapter's opening page would drag the whole boundary along and re-home every page in between, and a page dropped just past a **collapsed** chapter would land inside it, out of sight. `ChapterSections.applyingMove` / `applyingStep` compute the arrangement (pure, tested); `NavigationState` applies it.

**Fold state** (`NavigationState.collapsedChapters`, keyed by the section's first page) is session UI state shared by the sidebar and the grid. It follows a chapter whose first page changes, `revealCurrentPage()` unfolds the chapter holding the current page, and a page moved into a folded chapter unfolds it. The lists ask `ChapterSection.isFolded(in:)`, never the set itself: only a section with a header can be folded, so a first page that lost its chapter mark while folded doesn't hide the untitled group behind nothing. Headers are `ChapterDisclosureHeader` — a `DisclosureGroup` used **for its label only**; the pages stay direct children of the lazy stack's `Section` so they remain lazy and reorderable. Headers scroll with the list (not pinned).

### Undo (⌘Z / ⇧⌘Z)
- ReviewView wires the environment `\.undoManager` into `NavigationState.undoManager` (weak)
- `setPageOrder` registers an inverse action capturing only Sendable values — the page order as `PersistentIdentifier`s and the chapter marks before and after the change — so undo restores **both**; undo/redo resolve pages by ID at fire time and no-op if pages were added/deleted since. **Only the marks the change itself moved are put back, and only where they still are as it left them**: chapter edits register no undo of their own, and restoring the whole earlier mark set threw away every chapter marked or retitled since
- **The window's undo manager outlives the review view and holds its targets unowned.** `ReviewView` calls `NavigationState.forgetUndo()` when it disappears (and when the environment's manager changes) — otherwise "Undo Move Page Up" chosen from Home reached a navigation state that was gone
- Action names: "Move Page Up/Down", "Reorder Pages" (localized)
- Reorder undo lives on the window's undo manager; the macOS text editor has its own (`PageTextController.editorUndoManager`), so clearing typing history when a page loads leaves reorder history intact — it survives both reorders and page navigation

### Undoing a replaced page text (Recognize Text Again, Restore Apple Vision Text)
Both replace a page's text wholesale, and Recognize Text Again does it without asking — so the replacement is undoable, and has to be reachable wherever undo is routed.
- **What is kept**: `PageRecognitionService.recognizeAgain` / `restoreVisionText` return a `PageReading` — the page's text blob and plain mirror, Vision layout and transcript, `ocrEngine`, recognition state, review mark, and whether the text counted as edited by hand. `PageRecognitionService.restore(_:to:)` puts one back **and returns what it replaced**, so undo and redo are the same swap; what is typed after the reading is what the next redo brings back. A page that was `pending` (the "Recognize Text" button) registers nothing — there was no text.
- **Illustrations are not part of a reading.** `restore` brings the text back referring to the captures the page has *now* (`reconcilingCaptureReferences`: a reference to one deleted since is removed, one captured since is appended) — the "exists exactly when the text refers to it" rule. With nothing to reconcile the bytes go back as they were.
- **Where it is registered**: on the **window's** undo manager, by `NavigationState.registerTextReplacement(of:replacing:actionName:)` (target: a `PageTextReplacement`, which `NavigationState` keeps alive and `forgetUndo()` removes) — the page can be any page, not the one in the editor. Undo there calls `pageTextWillBeSwapped` (the editor saves) and `pageTextWasSwapped` (`ReviewView` rebuilds the editor).
- **And in the editor's history**: ⌘Z goes to the editor's own undo manager while it has focus (the Mac), or the text view's while the keyboard is up (iOS, checked in the simulator: it has one before it is in a window) — and both are empty right after the rebuild. So the controller built after a replacement gets `PageTextController.historyOrigin`: `attach` registers it as the **first entry** of the history it has just cleared, typing stacks on top, and undoing past the first edit swaps the page (`NavigationState.toggleFromEditor`) and reloads the editor *in place* (`reloadFromPage`, history kept, so Redo is right there). Chosen in the editor, the swap **removes the window's entry** for the same replacement (it would offer to undo what was just undone) and puts it back when the replacement is in effect again. An origin that has been undone isn't registered again by a later `attach`.
- Not covered, on purpose: Redo from the *other* place than where Undo was chosen (undone in the editor → redo in the editor; a page switch clears that history, as it clears all of it).

### NavigationState Methods
```swift
var canMoveCurrentPageUp: Bool
var canMoveCurrentPageDown: Bool
func moveCurrentPageUp()                 // -> movePage(currentPage, by: -1)
func moveCurrentPageDown()               // -> movePage(currentPage, by: 1)
func movePage(_ page: Page, by offset: Int)
func applyReorder(of pageIDs: [PersistentIdentifier], toChapter chapterID: PersistentIdentifier?, before targetID: PersistentIdentifier?)
func refreshPageOrder()  // Call after any reorder to update internal arrays
func reselectPage(withID:)  // After pages were inserted/removed around the current one (separate, rejoin): the current page is tracked by number
```

### Animation
- `NavigationState.pageOrderVersion` increments on reorder
- `ThumbnailSidebar` uses `.animation(.easeInOut, value: pageOrderVersion)`
- Pages use `persistentModelID` for stable identity (enables smooth position animation)

## Page Deletion

### Delete Flow
1. Decrement `pageNumber` for all pages after deleted page
2. Remove from `document.pages` array
3. Update `document.totalPages`
4. Call `modelContext.delete(page)`
5. Refresh navigation state
6. Navigate to adjacent page if deleted page was current; otherwise **stay on the page that was showing** (`reselectPage(withID:)` — deleting an earlier page moves the current one up a number, and navigation goes by number)

The shuffled visit history is kept in page numbers too; `refreshPageOrder()` rewrites it from the page identities recorded for it (`remapVisitHistory`), so "Previous" still means the pages that were visited after a delete, insert, separate, or rejoin.

**The storage figure is adjusted, never recounted**: `deletePage` subtracts `Page.storageBytes` (+ the scan, + the cache's shrinkage) with `Document.adjustStorageSize(by:)`. `Document.recalculateStorageSize()` reads *every page's full-size image* from external storage on the calling actor — it used to run after every deletion, separation, rejoin, and capture change, which froze large projects. It is now only for operations that touch every image anyway (Optimize Images). Deletion is refused while the project is importing (`isStructureLocked`).

`NavigationState.deletePage` also keeps three things intact: a printed-numbering range anchored to the page moves to its successor (`PageNumbering.pageWillBeDeleted`), a chapter mark on it moves to its successor, and a `SharedScan` is deleted once its last reader is.

### Safeguards
- Confirmation dialog required before deletion
- `deletePage` does nothing for a page that is no longer one of the project's (a second call for the same page used to take one more off `totalPages`, drop a live page's cache entry, and move the later pages up a number)
- Cannot delete if document has only one page
- Warning that deletion is permanent (not moved to trash)

### NavigationState Methods
```swift
func deletePage(_ page: Page, modelContext: ModelContext)   // the single owner of page deletion (menus, grid, commands)
func deleteCurrentPage(modelContext: ModelContext)          // -> deletePage(currentPage, …)
```

## Page Context Menu

`pageContextMenu(for:in:navigationState:actions:requests:)` (`PageMenuControls.swift`) is the one per-page menu, attached to thumbnails in `ThumbnailSidebar` and to cells in the iPhone `SlideGridView`. `actions` is a `PageActions` — optional closures for everything the review view performs on a page's behalf; an item appears only where its closure is set.

| Item | Contents |
|------|----------|
| **Page-number submenu** (`PageNumberMenu`) | Its *label* is what the page is called: "Page 7 of 180" with no numbering, the printed label ("Page vii") with it. Inside: "Import Page 7 of 180" (when numbered), Start Numbers Here (1, 2, 3), Start Roman Numerals Here (i, ii, iii), Set Printed Page Number…, Unnumbered Page (toggle), Page Numbering… |
| **Share Page Text…** | The share sheet for this page (see "Sharing") |
| **Chapter** | Mark Chapter Start… / Edit Chapter Title… / Remove |
| **Scan ▸** (`PageScanMenu`) | File name and "Recognized by …" (labels), Separate into Two Pages… / Rejoin Separated Pages…, View Original Scan…, Recognize Text Again (no confirmation — undoable; "…" only while it leads to the model question), Restore Apple Vision Text… |
| **Adjust ▸** (`PageAdjustMenu`) | Rotate Clockwise / Counterclockwise (`NavigationState.rotatePage(_:by:)` — undoable on the window's undo manager — which calls `Page.rotateDisplay(by:)`, which also turns the page's capture rectangles, since those are in the page as displayed; don't assign `rotation` directly), Increase Contrast, Increase Black Point |
| **Reordering** | Move Page Up, Move Page Down |
| **Insert** (iOS only) | Insert Pages Before / After → From Photos… / From Files… |
| **Delete** | Delete Page… (with confirmation) |

"Adjust" has no ellipsis: a submenu title opens nothing that needs more input (HIG). **Capture Artwork… is not in this menu** — it is in Edit (⌘⇧A), the viewer's own context menu, and the review toolbar's Capture Artwork tool (which on iOS is in the overflow menu). The menu bar's Edit/Image menus are unchanged and identical on macOS and iPadOS; the iOS overflow menu's **Page** section uses the same `PageNumberMenu` / `PageScanMenu` / `PageAdjustMenu` (the page-number submenu there without Page Numbering…, which that menu lists under Project).

**⚠️ Two rules that keep the page lists fast — both were measured hangs:**
- **The menu's content is a `View` type (`PageContextMenuItems`), not inline builder code.** `contextMenu { … }` evaluates its builder for every cell as the cell is created; a view's `body` runs only when the menu opens. The old inline menu built a `ShareLink(item: RichText(TextExporter.exportableText(for: page)))` per cell — decoding and re-encoding each visible page's RTF from external storage on the main thread while scrolling (measured: 11 exports and ~300 label resolutions just opening a 180-page project; now 0).
- **Dialogs live at list level, not per cell.** A cell's menu only records a request in `PageMenuRequests` (`pageToDelete`, `chapterPage`, `printedNumberPage`, `shareItem`); the list applies `.pageMenuDialogs(_:navigationState:)` once. Hundreds of cells each carrying four alert modifiers was the other half of the scrolling cost.

**⚠️ The delete confirmation's action clears `requests.pageToDelete` itself, before it deletes** — it doesn't leave that to the dialog's binding. On the Mac the action runs first and the binding is set to `false` right after; with the deletion's animated update still pending, SwiftUI re-evaluated `PageMenuDialogs` *during* that write (an `@Observable` notifies before the value changes), read the request as still there, and was never told again. The dialog came back holding the deleted page, and answering it ran `deletePage` a second time. It needed a page ahead of the one on screen to be deleted (the current page's number moves); deleting the current page or the last one didn't show it. Found by tracing the real app — a minimal copy of the views doesn't reproduce it.

**What a page is called** (`PageDisplayLabel`, from `Document.pageLabels()` — resolve it **once per list/export**, never per cell; `Page.displayLabel` is for a single page such as the text panel header): `.plain` → "Page 7" / "Page 7 of 180"; `.printed` → "Page vii"; `.unnumbered` (a page the numbering leaves out) → "Import Page 7 of 180", worded so it can't be taken for a printed number. The sidebar and grid show `short`, the text panel header and export separators `full`. "of N" is `max(totalPages, pages here)`, so it is right while an import or a sync is still delivering pages.

## Menu Bar Commands

### Image Menu (new)
| Command | Shortcut |
|---------|----------|
| Rotate Clockwise | ⌘R |
| Rotate Counterclockwise | ⌘⇧R |
| Increase Contrast | (toggle) |
| Increase Black Point | (toggle) |
| Show HDR | (toggle, app-wide viewer preference — not a page edit; macOS + iPadOS menu bar only, iPhone always uses the stored value, default ON) |

**Image is display options for the picture only** (rotation, adjustments, HDR). Commands that change a page's content or structure live under Edit, even though that makes Edit long — don't move them back.

The per-page Smart Separate commands are a submenu of Edit; the page context menu and the iOS overflow menu list the same items inline (`PageScanMenuItems` = both item groups, flat). File has **Smart Separate Pages…** (whole project), on its own next to Page Numbering…; View has **Read in Digest** (⌘⇧D) — the Digest's entry point on the Mac unless someone adds its toolbar button — and, from `ToolbarCommands()`, Hide Toolbar and **Customize Toolbar…**.

### Edit Menu (page operations)
| Command | Shortcut |
|---------|----------|
| Mark Chapter Start… / Edit Chapter Title… | ⌘⌥B |
| Capture Artwork… | ⌘⇧A |
| **Smart Separate ▸** Separate into Two Pages… / Rejoin Separated Pages…, View Original Scan… | (current page; a submenu — `SmartSeparateMenuItems`) |
| Recognize Text Again / Restore Apple Vision Text… | (current page; `PageRecognitionMenuItems`) |
| Move Page Up | ⌘⌥↑ |
| Move Page Down | ⌘⌥↓ |
| Delete Page… | ⌘⌫ |

### FocusedValues for Menu Bar
All commands live in `MultiScanCommands` (`MultiScanCommands.swift`) and read the focused window through these entries (declared in `MultiScanApp.swift`):
- `navigationState: NavigationState?` — the focused review view's model. The current project and page are *derived* from it (`selectedDocument`, `currentPage`); don't add separate `document`/`currentPage` entries.
- `pageTextController: PageTextController?` — set by RichTextSidebar with `focusedValue` (focus-scoped, not scene-scoped, so Format/Find act on the editor only while the panel has focus); Format menu (B/I/U/S) and save-before-export go through it
- `imageZoomController: ImageZoomController?` — from ImageViewer; View ▸ Fit/Zoom
- `pageActions: PageActions?` — the focused review view's page actions (Smart Separate for a page or the project, rejoin, read again). The same value the sidebar and grid menus get.
- `Binding<Bool>?` toggles: `showExportPanel`, `showAddFromPhotos`, `showAddFromFiles`, `showFindNavigator`, `showDeletePageConfirmation` — a command flips the binding, the owning view presents the sheet/dialog. ReviewView provides all of them in both layouts (⌘⌫ deletes on an iPhone hardware keyboard too). The "Delete Page N?" dialog itself is the shared `deletePageConfirmation(isPresented:pageNumber:onDelete:)` modifier in `PageMenuControls.swift`, also used by `pageContextMenu`.

## Text Export Architecture

The export system combines all page text into a single document with configurable separators.

### Performance: Text Export Cache

**Problem**: SwiftData's `@Attribute(.externalStorage)` stores each page's text in a separate external file. Loading N pages for export means N sequential disk reads on the main thread, freezing the UI for large documents (500+ pages can take minutes).

**Solution**: A pre-computed cache stores all pages' text data in a single file. Export loads one file instead of N.

### TextExportCacheService (`Services/TextExportCacheService.swift`)

Manages a cached copy of all page text data on the Document model.

#### Cache Structure (version 2)
```swift
// Stored on Document.textExportCache as binary-plist-encoded Data
struct TextExportCache: Codable, Sendable {
    var version: Int  // currentVersion = 2
    var pages: [PageCacheEntry]
}

struct PageCacheEntry: Codable, Sendable {
    let pageNumber: Int
    let fileName: String?
    let rtfData: Data     // Same RTF format as Page.richTextData — for export
    let plainText: String // Pre-extracted — Smart Cleanup analyzes this, no decoding
    let wordCount: Int    // Pre-computed for separator metadata
    let charCount: Int
    let pageLastModified: Date? // Freshness fingerprint (see below)
}
```

Each entry stores the text **twice on purpose**: export needs formatting (`rtfData`), Smart Cleanup analysis needs only plain text (`plainText`) — so analysis never decodes an attributed string at all. Version 1 caches (JSON AttributedString entries) fail plist decoding → `decodeCache` returns nil → rebuilt from source pages once.

#### ⚠️ Freshness fingerprints — read this before touching the cache

The cache is one blob on `Document`, but the text it mirrors lives on the `Page` records. Under CloudKit those are separate record types with independent last-writer-wins resolution: **if two devices edit different pages of the same project, both page edits merge correctly but only one device's cache blob survives** — leaving a cache that is well-formed, the right length, and wrong. The old `cache.pages.count == pages.count` check can't see this.

So each entry records its source page's `lastModified` at write time, and `isFresh(_:against:)` compares every entry against the live pages.

- **Read-side consumers must use `loadFreshCache(from:)`**, never `loadCache(from:)`. Consumers with a cheap fallback (`TextExporter`) pass `rebuildIfStale: false` and take the slow path; Smart Cleanup's edit paths pass `rebuildIfStale: true` because there is no alternative source. Off-main consumers (`SmartCleanupModel.analyze`, `ProjectStore`) build `fingerprints(of:)` on their own actor and call the `nonisolated isFresh(_:against:)` after decoding.
- **The mutation helpers deliberately keep using the raw `loadCache`.** They run while pages and cache are intentionally out of step (pages already renumbered, cache not yet); a freshness check there would reject a cache that's about to be corrected and force a needless full rebuild.
- **`pageLastModified` is optional, and `nil` means "unverifiable", not "stale".** Caches written before fingerprinting exist on disk and sync; rejecting them would force an N-external-read rebuild of every document on upgrade. Entries gain fingerprints as pages are written, so the gap closes on its own. Don't "tighten" this into a required field without accepting that cost.
- Any new `PageCacheEntry` built from a page write must pass the page's `lastModified` **after** the `attributedText` assignment (the setter bumps it). `renumbered(to:)` carries the fingerprint over unchanged — reordering doesn't touch text.

#### Sync Points
The cache is updated whenever page data changes:

| Event | Cache Action | Location |
|-------|--------------|----------|
| Import finished (new project or added pages) | `reconcile()` — one write: keeps entries that still match their page, uses the entries the import built as it went, builds the rest; leaves out pages still `pending` | `ProjectImportPipeline.finish` |
| Pages inserted mid-project | `shiftEntries(from:by:)` up front, then `reconcile()` | `ProjectImportPipeline.importAdditionalPages` |
| Page text saved | `updateEntry()` — which **does not rebuild a missing cache while the project is importing** (the cache is written once, at the end) | `PageTextController.saveNow()` |
| Page deleted | `removeEntry()` | `NavigationState.deletePage(_:modelContext:)` |
| Scan separated into two pages | `recordSeparation(of:into:)` — one step; a missing cache is rebuilt from the pages as they are (replace-then-insert added the second page twice) | `PageSeparationService` |
| Page reordered | `renumberEntries()` | `NavigationState.setPageOrder()` (Move Up/Down, drag reorder, undo) |

#### Key Methods
```swift
// Build the whole cache from pages (behind rebuildCache and the test fixtures; imports use reconcile)
static func buildInitialCache(for document: Document, from pages: [Page])

// Update single page entry (call after page text edit).
// pageLastModified is the freshness fingerprint — read it off the page AFTER the write.
static func updateEntry(pageNumber: Int, attributedText: NSAttributedString, pageLastModified: Date?, in document: Document)

// Append entries for new pages (imports no longer call this — they reconcile once at the end)
static func addEntries(for pages: [Page], to document: Document)

// Remove page entry (call after page deletion)
static func removeEntry(pageNumber: Int, from document: Document)

// Renumber entries after a reorder (old → new page number mapping, one write)
static func renumberEntries(_ newNumbers: [Int: Int], in document: Document)

// Raw load — mutation helpers only (see freshness note above)
static func loadCache(from document: Document) -> TextExportCache?

// Load for READING page content: nil unless the cache still matches the pages
static func loadFreshCache(from document: Document, rebuildIfStale: Bool = false) -> TextExportCache?

// Freshness primitives for off-main consumers
nonisolated static func fingerprints(of document: Document) -> [Int: Date]
nonisolated static func isFresh(_ cache: TextExportCache, against fingerprints: [Int: Date]) -> Bool
```

Renumbering operations (`insertEntries`, `removeEntry`, `renumberEntries`) use `PageCacheEntry.renumbered(to:)`, which copies raw fields — no decode/encode. `PageCacheEntry.decodedText()` decodes an entry's RTF for removal operations.

#### Cache Resilience
- **Version checking**: Cache includes version number; mismatches (including v1 caches) trigger automatic rebuild
- **Freshness checking**: entry fingerprints vs. page `lastModified` catch a cache that diverged from the pages (CloudKit merge) — see above
- **Fallback**: If cache is invalid, stale, or missing, TextExporter falls back to direct page loading
- **Recovery**: `rebuildCache(for:)` regenerates cache from source data (triggers N loads, use sparingly)

### ExportSettings / ExportOptions (`Services/Preferences.swift`)
`ExportSettings` is the `@Observable` class with UserDefaults persistence (manual `didSet` write-through, not `@AppStorage`, so `@Observable` tracking works; `init(defaults:)` takes a suite for tests). `ExportOptions` is the `Equatable, Sendable` value of the same five fields:
```swift
var createVisualSeparation: Bool  // false = inline (pages flow together)
var separatorStyle: SeparatorStyle  // .lineBreak or .hyphenatedDivider
var includePageNumber: Bool
var includeFilename: Bool
var includeStatistics: Bool
```
`settings.options` is what the exporter takes and what `ExportPanelView` observes (one `onChange(of: settings.options)`); `ExportSettings.currentOptions` serves App Intents / Transferable exports off the main actor; `ExportOptions.simple(separatePages:)` is the Get Project Text intent's shape.

### TextExporter (`Services/TextExporter.swift`)
`nonisolated enum`. `export(_ document:options:)` runs on its caller (the export panel on the main actor, `ProjectStore` on its model actor — the `Document` never crosses actors): `snapshots(for:)` reads the export cache when it is fresh (one file) and falls back to the pages' raw `richTextData` otherwise (N external-storage reads), then the `@concurrent` `buildResult(from:options:)` decodes and combines into a `TextExportResult` (`attributedText` for preview + pre-encoded `rtfData`/`plainText` for sharing, exposed as `.richText`).

### Export Pipeline (with cache)
```
1. Load document.textExportCache (single file read — fast!)
   → Sendable PageSnapshots (raw RTF bytes + pre-computed stats)

2. Build off the main actor (`@concurrent static buildResult`)
   → Decode each page's RTF, append into NSMutableAttributedString — O(n),
     the old SwiftUI AttributedString.append() O(n²) issue is gone
   → RTF-encode the combined result there too

3. Return TextExportResult to main actor for display/sharing
```

In the fallback mode only the raw `richTextData` bytes are read on the main actor; decoding still happens on the background thread (and handles legacy-format pages via `RichTextArchiver`).

### Performance Comparison

| Document Size | Without Cache | With Cache |
|---------------|---------------|------------|
| Small (< 50 pages) | Instant | Instant |
| Medium (50-200 pages) | 2-5 seconds | < 1 second |
| Large (500+ pages) | 2-5 minutes (UI freeze) | 1-3 seconds |

### ExportPanelView (`Views/ExportPanelView.swift`)
Print-panel-style sheet with live preview:
- Accepts `Document` (not pages array) to enable cache-based export
- Preview pane: **`RichTextPreview`** — a read-only TextKit 2 view. Viewport-based layout means the **full document displays without truncation** (the old 50,000-character SwiftUI Text cap is gone)
- Options pane: visual separation toggle, separator style, mods
- Shows spinner during async export
- Debounces setting changes by 300ms
- One `ExportShareButton` with the pre-encoded `TextExportResult.richText` (no re-encoding at share time) — see "Sharing"

### Content options (2.0)
`ExportOptions.includeChapterHeadings` (a `Page.sectionTitle` becomes a level-2 heading before that page's text), `includeCaptures` (embed capture images → RTFD; off → `[Illustration]` notes), `includeDraftReminders` (inline `[Draft — rescan this illustration]` markers plus an "Illustrations to rescan" list at the end; `TextExportResult.draftReminders` feeds the panel's orange notice). `PageSnapshot` carries `sectionTitle`, `printedLabel`, and `captures` (image bytes read only when `includeCaptures`).

### Separator Logic
- **Inline** (createVisualSeparation = false): Single space between pages
- **Line Break**: Double newline + optional `[Page X of Y | filename | stats]`
- **Hyphenated Divider**: 40 hyphens + metadata below

First page special case: Line break style with no mods returns empty separator (no leading whitespace).

**The page number in a separator is the page's on-screen label** (`PageSnapshot.displayLabel` = `PageDisplayLabel.full`): `[Page 7 of 180]` without numbering, `[Page vii]` with it, `[Import Page 9 of 180]` for an unnumbered page. `snapshots(for:)` resolves `document.pageLabels()` once for the whole export.

### Localization
Exported text respects user's system language via `String(localized:)`:
```swift
// Automatically uses Spanish for es-419 users:
// "Page 1 of 5" → "Página 1 de 5"
// "245 words, 1234 characters" → "245 palabras, 1234 caracteres"
String(localized: "Page \(pageNumber) of \(totalPages)")
String(localized: "\(words) words, \(chars) characters")
```

Translations stored in `Localizable.xcstrings` (Xcode String Catalog format).

## PDF Import Architecture

PDFs can be imported alongside images via the unified file picker. Each PDF page is rendered to an image and processed through the existing OCR pipeline.

### Import Flow
```
PDF File → PDFImportService → [HEIC images per page] → OCRService → Page objects
```

1. User selects PDF via file picker (accepts `.image`, `.pdf`, `.folder`)
2. `ProjectImportPipeline.scan` (`@concurrent`) notes the PDF URL and its page count (`PDFImportService.pageCount(for:)`) alongside the image files
3. `prepare` reports the estimated page count (`onEstimate`) for the VoiceOver announcement before any rendering
4. `PDFImportService.renderPDF(at:)` (`@concurrent`) renders pages to images in parallel, while `prepare` still holds security-scoped access to the picked items (so PDFs inside a picked folder stay readable)
5. Rendered images go into the project as pending pages and are read one at a time (`ProjectImportPipeline`)
6. Each PDF page becomes a `Page` with thumbnails and OCR text

### PDFImportService (`Services/PDFImportService.swift`)

Stateless `nonisolated enum`:
```swift
static func pageCount(for url: URL) -> Int    // Quick page count without rendering
@concurrent static func renderPDF(at url: URL, dpi: CGFloat = 300) async throws -> RenderedPDF   // .pages + .failedPages
```
HEIC encoding goes through `PlatformImage.encode(_:as:quality:)`, like every other encode in the app.

### Rendering Details
- **Resolution**: 300 DPI (letter-size page ≈ 2550×3300 pixels)
- **Output Format**: Always HEIC at 0.8 quality (regardless of "optimize images" setting)
- **Parallel Processing**: Uses `TaskGroup` with concurrency limited to CPU core count (max 6)
- **Memory Management**: `autoreleasepool` around each page render; each finished page is moved out of memory (`ImportScratch.spilled`) while the rest render
- **Pages that fail are reported, not dropped**: `RenderedPDF.failedPages` → `ProjectImportPipeline.skippedPagesFailure` → an `ImportFailure` with `isPartial` (the rest of the PDF is imported; the notice names the file and the page numbers)
- **Thread Safety**: `PDFDocument` stays on the task that opened it — every page is looked up serially first, and the render tasks get only the `CGPDFPage` and rotation (`RenderablePage`); Core Graphics page drawing is thread-safe, PDFKit's `page(at:)` makes no such promise

### Error Handling
```swift
enum PDFImportError: LocalizedError {
    case cannotLoad           // PDF file couldn't be opened
    case passwordProtected    // Encrypted PDFs not supported
    case noPages              // PDF has zero pages
    case renderingFailed(page: Int)  // Specific page failed to render
}
```

### UI Feedback
- **Spinner**: a placeholder card with a spinner for each project still waiting or being read — "New Project", or the PDF's own name
- **VoiceOver**: Announces "Processing X pages" immediately after file picker closes (uses quick page count)
- **Progress**: Once OCR starts, document card shows standard progress indicator

### HomeView Integration
`HomeView` hands picked or dropped URLs to `pipeline.importProjects(from:)` and Photos selections to `pipeline.importProject(fromPhotos:)`; the pipeline's queue does the rest (`prepare`, then `createProject`, per project — see "Home's import queue"). **Several PDFs picked or dropped together become several projects.** `prepare` also backs `ReviewView`'s append/insert (where PDFs become pages of the open project), the share-sheet drain, and `CreateProjectIntent` — each from inside its queued job (see "Home's import queue").

### Image Compression Notes
- **Imported images**: Re-encoded as HEIC only if "Optimize images on import" is enabled — **after recognition**, in `OCRService` (so OCR always reads the pixels as imported), and only when the result is smaller. `PlatformImage.heicReencoding` re-encodes *from the image source* (`CGImageDestinationAddImageFromSource`), which carries the metadata along; encoding the decoded bitmap dropped the EXIF orientation tag and turned every optimized phone photo sideways.
- **PDF pages**: Always rendered to HEIC (since we're creating new images, not preserving originals)
- **Thumbnails**: Always HEIC at 400px max dimension, 0.7 quality (`PlatformImage.thumbnail` + `encode`, in `OCRService`)
- **"Optimize Images…" on an existing project** (`HomeView.optimizeImages`): re-encodes each page image — and each `SharedScan` — on the cooperative pool and keeps the smaller result — never on the main actor

## OCR Engines & Smart Separate (2.0)

### Vision always runs — and reads every page more than once
`OCRService.readLayout` (`@concurrent`; stage 1 of every page's import) decodes the bitmap, turns it upright (EXIF), and runs `VisionDocumentRecognizer.recognize` — the Swift Vision API's `RecognizeDocumentsRequest` (26+). The result is a `VisionDocumentLayout` (paragraphs/lines/tables/lists/title, upper-left-origin normalized boxes) stored on `Page.visionLayoutData`, plus `visionTranscript`. This happens for every page whatever the primary engine, because Smart Separate, inline tables, and the title suggester all read the geometry/transcript.

**⚠️ Vision silently drops small text, and the recognizer works around it. Don't "simplify" this back to one request.** Vision reads at a fixed working resolution, so what it sees depends on text size *relative to the image*. Measured on macOS 27 (synthetic 2550×3300 page): text at 1/90 of the image height reads completely; at 1/110 about 14 % of the words are missing; at 1/140 the request returns **nothing, with no error**; footnotes under normal body text vanish the same way (260 of 420 words). Upscaling changes nothing; cropping reads the same text perfectly. So `recognize` runs the whole image (for structure) **plus two or three overlapping horizontal bands** concurrently and `merging(whole:bands:)` adds every band line the whole pass has no counterpart for — it only ever adds, so a page that read completely comes back unchanged. On a Mac the three passes together took about the wall-clock time of one. Bands are horizontal only (a vertical cut would slice every line). `minimumTextHeightFraction` is 0, and `recognitionLanguages` lists the user's languages before English (language detection stays on). Tested with real Vision in `RecognitionTests.smallPrintUnderBodyTextIsRead`.

Recognition always reads the pixels as imported; "Optimize images on import" re-encodes only the *stored* copy, afterwards.

`VisionDocumentLayout.recognizedAtRotation` records the user rotation that was already applied to the bitmap (nil at import). A page read again after the user turned it has display-space geometry; consumers compare it with `Page.rotation` and re-run Vision when they differ (`PageSeparationService.candidate`).

### Engines (`OCREngine.swift`)
`OCREngineKind`: `.vision` (**Fast**), `.appleIntelligence` (**Quality** — see "The Quality engine" below; these two are the engines every build has), and, **in Debug builds only**, `.coreAI` (an exported `.aimodel` folder loaded via `CoreAILanguageModel(resourcesAt:)` into a Foundation Models `LanguageModelSession`, prompted with `Attachment(image, orientation:)` — compiled only under `#if canImport(CoreAILanguageModels)`, i.e. once the `apple/coreai-models` package is added; otherwise `CoreAIUnavailableTranscriber` throws and the page falls back to Vision), `.modelServer` (macOS only: any server speaking the OpenAI chat-completions dialect — `ModelServerPreset` fills in LM Studio's or Ollama's default address, "Other" takes any URL; optional API key kept in the keychain via `ModelServerCredentialStore`). Transformer engines return **markdown**; `MarkdownTranscriptConverter` (Foundation's `AttributedString(markdown:)` with `.full` syntax → runs grouped by `presentationIntent`) produces the stored attributed string: headings → `PageTextStyle.headingFont`, lists → `• ` / `1. ` prefixes (one per *item*: an item's second paragraph continues it on its own line, without the marker again), tables → `TextTableModel` attachments. Failures/timeouts (`ModelTranscriber.withTimeout`) fall back to Vision's transcript and record `vision(fallback: …)` in `Page.ocrEngine`. The engine is decided **once per import** (`EngineChoice`: the configured engine, or the user's answer when "Always ask which model to use" is on) and recorded in the import's journal entry so a resumed import reads with the same one (an import Apple Intelligence was reading goes on with Vision if Apple Intelligence has gone since). Downloadable models (Background Assets) are out of scope.

**Settings ▸ OCR Engine** (`OCREngineSettingsView`, every build, every platform): `OCREngineChoicePicker` — two equal rounded rectangles side by side, **Fast** (`hare`, Apple Vision) and **Quality** (`apple.intelligence`, Apple Intelligence), the one in use in the accent color — then **Always ask which model to use** (dimmed where there could be nothing to ask: `canAskEachImport`; whether an answer is remembered is decided in the question itself — see "Remembering the answer" under "Importing while the project is open"), and, below that in Debug builds, `OCREngineDebugSections` (Apple Intelligence's runtime options, the Engine dropdown with Core AI and the model server, the server's address and models, the chosen engine's runtime options, the prompt). The Mac app is meant to ship local models eventually; that is not part of the pane shown everywhere.
- **Quality is the default where Apple Intelligence is available** — and only there. `OCREngineSettings.kind` is the *preference* (nothing stored = Quality, `defaultKind`); `effectiveKind` / `configuration.kind` is what an import uses: Vision whenever `isAppleIntelligenceAvailable` is false (device not eligible, Apple Intelligence off, model not downloaded yet) and for any engine the build doesn't have (`availableOnThisPlatform`: Release has the two standard engines whatever is stored). The preference is never rewritten, so Quality applies again the moment Apple Intelligence is back.
- **Unavailable → the picker is dimmed** (`.disabled`), shows Fast (what imports use), and the footer is the same string the "Automatically title projects" toggle shows: "Apple Intelligence isn't available on this device." Availability is `AppleIntelligenceTranscriber.isAvailable` = `ProjectTitleSuggester.isModelAvailable` (the check the titles always used) and the system model's `.vision` capability. It is read in the view's `body`, so the pane follows a change while it is open (`SystemLanguageModel` is observable). Don't cache it.
- `Page.ocrEngine` is `appleintelligence` for a page it wrote; the Scan submenu shows engine names through `OCREngineKind.displayName(forProvenance:)` ("Recognized by Apple Intelligence", "Recognized by Apple Vision (<why the model's text wasn't used>)").

**The Quality engine (`AppleIntelligenceTranscriber`)** — the system model (`SystemLanguageModel`, Foundation Models; image input is new in 27) **reads each page from the picture alone** and writes markdown: its own reading of the characters, with the structure (headings, paragraphs, lists, tables). Vision's transcript is not shown to it.
- **The picture: the documented way, and a workaround on trial.** The API's way is one `Attachment` of the scan ("the framework performs the necessary scaling"), and with the Debug switch **Prepare page pictures** off (`AppleIntelligencePageOptions.plansPictures`) that is all `AppleIntelligenceTranscriber` does. Measured on macOS 27.3 with **AFM 3 Core Advanced**, that reads badly: a 270-word page came back with 70 words wrong, a 575-word page at 8 pt with 500 wrong and a loop. The cause is how the framework scales a large image — the model takes a picture in as tiles of 168 × 168 px (16 tokens each, at most 12), and one that needs more is put on a *coarser* grid — not the model: the same pages scaled and cut up by MultiScan came back with 4, 6, and (two columns) 2 words wrong. This was the "Mac misreads, iPhone doesn't" these notes used to record without an explanation.
- **⏸ The picture planner is that workaround — on by default, behind the Debug switch, and marked for removal** (`Services/PageImagePlanner.swift`, which holds *all* of it and opens with the list of what to delete). On: the page goes whole (scaled to fit the tiles) when Vision's line boxes say its print is legible that way, otherwise as regions in Vision's reading order — one column one region, two columns two, a table one block — each in strips cut between lines; the tile geometry is measured once per process (~3.5 s), and the pictures are counted against the context window. **It second-guesses the framework with numbers measured from outside, on one model; it is not how the API is meant to be used.** It stays only until one `Attachment` reads as well: **measure again before 2.0 ships** — on the release OS, and on a device with AFM 3 Core, which has never been measured — and delete it if it does. Everything of it outside that file is a line marked `PICTURE PLANNER`. Don't build on it, and don't add options to it: one switch is the point.
- **A page Vision found no text on is not sent to the model** (`PageTranscribing.skipsPagesWithoutVisionText`, checked in `OCRService.recognize`): shown a blank page the model answers `[Illustration]`, and every blank back of a sheet would import as text instead of "No Text". That is the one thing Vision still decides for this engine.
- **What stops a bad answer** — each throws, and the page keeps Vision's text with the reason in `Page.ocrEngine`: a loop (`endsInRepetitionLoop` on the stream — stopped where it stands), an answer longer than any page (`maximumAnswerBytes`), a cut-off answer (the Debug answer limit; the context window → `pageTooLong`), a refusal (`declined`), a language the model doesn't support (`unsupportedLanguage`), and **an answer far shorter than the page** (`incompleteTranscript`, `isPlausiblyComplete`: under 40 % of the letters and digits Vision read, on a page of 200 or more). That last one exists because the session uses `Guardrails.permissiveContentTransformations` (transcribing the user's own scan is a content transformation), and in that mode **a refusal doesn't throw — it arrives as the answer** ("Sorry, I can't help with that."); it also catches a page abandoned after a paragraph. **There is no check of the words**: read from the picture alone, nothing says what the page should have said.
- **Failures about one page don't count against the model** (`ModelTranscriptionError.isAboutThePage`: empty, declined, too long, unfaithful, incomplete, unsupported language) — `GuardedTranscriber` gives up after three failures *of the model* (Apple Intelligence gone, a deadline, a loop, a runaway).
- The transcription prompt and the per-page timeout are the ones the Debug sections edit; everyone else has the defaults.
- **Its runtime options (Debug only — a Release build always reads with the standards)** are two values (`Services/AppleIntelligenceOptions.swift`). `AppleIntelligenceOptions` is what the system lets an app say about a request, and is the type every Apple Intelligence feature uses: sampling (greedy — the standard — / the system's default / random top-K / random probability threshold), temperature, an answer limit, guardrails (permissive content transformations / the system's default), and "Thinking" (shown only when the system model reports the reasoning capability; it didn't on macOS 27.3, so that path has never run). `AppleIntelligencePageOptions` is nothing but the two switches for the code on trial — **Prepare page pictures** (the planner, on) and **Also provide Apple Vision text** (the hybrid, off) — and goes when both do. The model's name and context window are the system's and are only displayed. Stored options decode leniently, so a build with other options keeps what it has in common.
- **⏸ The hybrid is kept as a fallback — consider removing it.** The first version gave the model Vision's transcript beside the picture (Vision's words, the model's layout) and dropped an answer that strayed from that text (`isFaithful`: bags of adjacent-character pairs, 15 % tolerance). It was built because of the misreadings above, before their cause — the picture — was known, and it inherits Vision's own misreadings. It no longer runs: the Debug option **Also provide Apple Vision text** (`AppleIntelligencePageOptions.usesVisionText`, off) turns it on. Everything that exists only for it is in the marked extension at the bottom of `AppleIntelligenceTranscriber.swift` and the branches marked "HYBRID FALLBACK" in `read`; the file says what to delete. Don't build on it.

**The model-server client (`ModelServerTranscriber`, one per import)** — what makes it work and keep working:
- **Sandbox + ATS.** It needs App Sandbox ▸ Outgoing Connections (Debug-only build setting, see "Key Implementation Details" — the model server is still a Debug engine) and `NSAllowsLocalNetworking`. Without the first, every request failed inside the sandbox — that was the state before.
- **⚠️ MultiScan finds or loads the model itself; it never leaves that to the request** (`ModelServerCatalog.swift`). The OpenAI dialect has no notion of loading: ask LM Studio for a model that isn't in memory and it loads it with *LM Studio's* default context (8,192 tokens), whatever the person last picked in its load dialog, and unloads it after an idle hour. That was the "MultiScan sets a low context limit" report — MultiScan never sent a context size at all. Now, before the first page, `ModelServerAPI.catalog` asks LM Studio's own API (`GET /api/v1/models`: loaded instances with their context, vision, reasoning options) and `ModelServerCatalog.plan(for:)` decides: **a loaded model is used as it is, with the context it was loaded with; one that isn't is loaded by MultiScan** (`POST /api/v1/models/load`) with Settings ▸ Context length (default 16,384; empty = the server's default). Requests name the loaded *instance*. **Loading a model that is already loaded makes a second copy in memory ("model:2") — only load from a plan that found none.** The import never unloads or reloads; only the Model options buttons (Load Model Now / Reload with This Context Length / Unload — in Settings and in the model sheet) do. Servers without that API (Ollama, llama.cpp…) get the plain `/v1/models` list and set their own context.
- **Reasoning is off unless Settings turns it on** (`reasoning_effort: "none"` — the form LM Studio honors; `reasoning: "off"` is ignored there). Measured with Gemma 4 on one page: default reasoning spent 2,498 of 2,500 tokens thinking and returned no text, and a real import ran six minutes a page; with it off, 31 s. Not sent to a model LM Studio says can't switch it off. `reasoning_content` / `reasoning` deltas are counted, never kept.
- **Streaming** (`stream: true`, server-sent events assembled by `collect` into a `Completion`: text, reasoning length, `finish_reason`, token usage). A buffered response leaves the connection silent while the model works and trips `URLSession`'s idle timeout long before the per-page deadline. A server that ignores `stream` and returns one JSON document is handled.
- **One deadline**: `withTimeout` (the "timeout per page" setting) bounds the exchange, a first-page model load included; the request's idle timeout sits just above it.
- **A cut-off answer is never stored.** `max_tokens` is Settings ▸ Output limit (default 8,192; empty = none). `finish_reason: "length"` — the limit or the context window — throws `outputLimitReached`, so the page keeps Vision's complete text and `Page.ocrEngine` says why. Don't "keep what there is": half a page that looks whole is the worse result.
- **Loops are stopped when they start**: `ModelTranscriber.endsInRepetitionLoop` (the last 2,000 bytes are one unit of ≤ 400 bytes repeated) abandons the stream, which stops the model, instead of letting it write to its limit. Deliberately hard to trigger; tested against prose, tables, dot leaders, and a paragraph that honestly repeats.
- **`reasoning_effort` and `stream_options` are optional extras**: a server that answers 400 — or 422, which is what servers built on a validating framework (vLLM, LiteLLM) say — gets the request again without them, and the rest of the import uses that form (`refusesOptionalFields(status:)`).
- **A server's error is read in both shapes**: `"error": {"message": …}` (OpenAI) and `"error": "…"` (Ollama, and others mid-stream). The string form used to be skipped, and the page was reported as "the model returned no text" instead of with the server's reason.
- **`ModelTranscriber.cleanedTranscript`** drops a reasoning model's `<think>…</think>` **when it opens the answer** (the tag further in is the page's own text) and a code fence around the *whole* answer (fences inside the page are content; so is a page that is one listing — only an unlabeled or `markdown`/`md`/`text` fence is unwrapped). `MarkdownTranscriptConverter` uses the same rule (`strippingOuterCodeFence`).
- **An API key belongs to the server it was entered for.** `ModelServerCredentialStore` keeps one keychain item per origin (scheme, host, port); changing the address loads that server's key or none, and a resumed import gets the key of the server in its journal entry (`OCREngineSettings.apiKey(forServerAt:)`). With one item for "the server", editing the address sent the old server's key to the new host with the next request. The Address field accepts only http(s) URLs with a host, and messages / `Page.ocrEngine` show the address without any credentials in it (`displayAddress(of:)`).
- **Nothing from the server is read without a ceiling**: `boundedData(for:)` for the model list and load requests, `maximumAnswerBytes` for a streamed answer. The per-page timeout is clamped to 5…3600 s in `OCREngineSettings.configuration` (0 failed every page at once; a figure too large for `Duration` trapped).
- **Errors people can act on** ("Couldn't reach the model server at … Is it running?", the server's own error message, "The model spent its whole output limit thinking…").
- **`GuardedTranscriber`** (circuit breaker, one per import): after three consecutive failures the rest of the import skips the model and keeps Vision's text, instead of timing out on every remaining page. A page that runs into the per-page deadline counts as a failure too — reported from outside through `PageTranscribing.deadlineExpired(after:)` (`OCRService.recognize`), because the deadline *cancels* the call and a cancellation is deliberately not counted (it is also what a deleted project looks like). Without that, a server that accepted connections and never answered cost the full timeout on every page.
- **Model options** (`ModelServerOptionsSection`, in Settings and in the model sheet): the model's status ("Loaded with a context of 16,384 tokens" / "Not loaded"), context length, the load buttons (LM Studio only), output limit, page image size (longest side sent to the model, default 2,048 px), and "Let the model think before answering". The model picker and the "which model?" sheet list only models that can read a page (`transcriptionModels`: no embedding models, none LM Studio says are text-only), loaded ones first.
- **Checking it for real**: the client logs each page under `co.jservices.MultiScan` / `ModelTranscriber` (seconds, finish reason, prompt/answer/reasoning tokens); LM Studio logs every request in `~/.lmstudio/server-logs/`.

**Reading a page again** (`PageRecognitionService`, page context menu / Edit menu / iOS overflow menu): **Recognize Text Again** re-reads the page the way it is displayed (its region of the scan, turned by its rotation) — also the fix for a scan that was imported sideways; **Restore Apple Vision Text…** (shown only when a model wrote the text) puts `visionTranscript` back. Both replace the page's text, keep the page's captures (their references are re-appended), and make `ReviewView` rebuild the editor with `reloadTextController(discardingEdits: true)` — `detach()` would save the editor's old text back over the new.
- **Recognize Text Again asks nothing about the text it replaces — the replacement can be undone** (see "Undoing a replaced page text" under "Page Reordering"). Don't put the confirmation back. Restore Apple Vision Text… still confirms, and is undoable the same way.
- **Its model is the one an import would use**: the engine in Settings, the remembered answer, or the answer to the same question — asked with *Always ask which model to use* on, or with Option held as the command is chosen (`ProjectImportPipeline.chooseEngine(asksForModel:)`). Here closing the sheet turns the whole thing down (`EngineRequest.allowsCancel`): nothing has been read yet, so no answer means nothing happens — where an import, already under way, goes on.
- The menu title follows the HIG's ellipsis rule: "Recognize Text Again" when it acts at once, "Recognize Text Again…" while choosing it leads to the question (`OCREngineSettings.asksForModelNow`).

### Smart Separate
**Deciding** (`PageSplitter.swift`, pure): from the layout's line boxes, a 200-bin horizontal coverage histogram → widest empty run centered in 30–70 % of the width → accepted as a gutter when ≥ 4 % wide (≥ 8 % overrides the landscape requirement `w/h ≥ 1.05`) and both sides carry ≥ 3 lines, ≥ 25 % of the lines, spanning ≥ 30 % of the height. Each page's region is its side's line-union grown by a 5 % buffer, clamped to the gutter center. Tested in `PageSplitterTests`.

**Storing: two pages, one scan, nothing cropped on disk.** A separated scan's bytes live once, on a `SharedScan`; both `Page`s point at it (`Page.sharedScan`, `imageData == nil`) and each records the region it shows (`Page.imageCrop`, on the EXIF-upright image before the user's rotation). Each page has its own text, review status, thumbnail (of its region), Vision layout (Vision runs again per region — a half's paragraph grouping is not a sub-rectangle of the spread's), and name ("<file> (1 of 2)"). `PlatformImage.processedCGImage(from:crop:userRotation:…)` applies EXIF → crop → rotation → adjustments; **every reader of a page image goes through `Page.imageSource`** (viewer, capture overlay, `ProjectStore.pageJPEG`, recognition). The viewer's `ImageRequest`/`ContentID` include the crop, so separating or rejoining the page on screen re-decodes and re-fits.

Why not cropped copies (the first implementation): a wrong split couldn't be undone, separating after import would have destroyed the original, and each half was a lossy re-encode.

**When it runs:**
- *At import* — Settings ▸ Import ▸ Smart Separate (default off). `OCRService.readLayout` returns one region per page it found; for two, `ProjectImportPipeline.apply` moves the image to a `SharedScan`, turns the pending page into the first half and inserts a second pending page after it (later pages move down; `structureVersion` is bumped so an open project follows).
- *After import* (`PageSeparationService` + `SmartSeparateModel`/`SmartSeparateSheet`) — **Separate into Two Pages…** for a page, **Smart Separate Pages…** for the project (scans every whole-scan page — using the stored layout when it still matches what is displayed, re-reading otherwise — reports what it found, and separates on confirmation; a single page the layout doesn't flag can be split down the middle). The existing page becomes the first half and keeps its identity (uuid, chapter mark, numbering anchor); the second is inserted after it. **Each half is recognized again and its text replaced** — the sheet warns about pages that were edited or reviewed. Captures go with the half they were cut from, re-expressed in its coordinates (`NormalizedGeometry`) and re-appended to its text. The cut is found on the image *as displayed* and converted to upright space for storage.
- *View Original Scan…* (`Views/OriginalScanView.swift`) — a sheet with the whole scan a separated page was cut from, turned the way the page is displayed, in the same zoomable viewer as the main image. The page's region is highlighted (the rest dimmed, both pages outlined); a toolbar toggle shows the bare scan. The marking is drawn into the bitmap (`PlatformImage.markingRegions`) so it zooms with the picture. Read-only. Disabled for a page that was never separated — its viewer already shows the whole scan. On iPhone the text sheet steps aside for it like for the other sheets.
- *Rejoin Separated Pages…* — the first page of the pair takes the scan back (`imageData`), the other is deleted; **texts are joined in order, nothing is re-recognized**, so edits survive. The stored layout is dropped (it described a half).

**Lifetime rules:** a `SharedScan` is deleted with its project (cascade) and when its last reading page is deleted (`NavigationState.deletePage`). **Scans are never swept up at launch for having no pages** — CloudKit delivers `SharedScan` and `Page` records in no guaranteed order, so an unreferenced scan may just be ahead of its pages; deleting it would lose the image on every device (same reasoning as the orphan-page quarantine).

## Apple Intelligence: Debug settings and playgrounds

Three features ask the system model (`SystemLanguageModel`): **reading a page** (the Quality engine), **the automatic title** of a new import, and **the names offered while renaming**. A device has exactly one system model and an app can't choose it — **AFM 3 Core Advanced** (≈20 B parameters, 8K context; per Apple's table: Macs with M3 or later, iPads with M4 or later, iPhone Air, iPhone 17 Pro, iPhone 18 Pro, iPhone Duo) or **AFM 3 Core** (3 B, 4–8K; the rest — iPhone 15 Pro, every iPhone 16, iPhone 17, M1/M2 Macs and iPads). `AppleIntelligence.modelName` (`SystemLanguageModel.default.variant.displayName`) says which; the same prompt can do well on one and badly on the other, so **every measurement in these notes names the model it was made with**, and a report of "it reads badly on device X" starts with which model X has.

**Each feature's Debug settings sit beside the feature in Settings** (`#if DEBUG`; a Release build runs every feature with its standard, whatever is stored):

| Feature | Debug section | What it edits | Stored in |
|---------|---------------|---------------|-----------|
| Reading a page | Settings ▸ OCR Engine ▸ "Apple Intelligence options (Debug)" + "Prompt" (`EngineRuntimeOptions.swift`; also in the model sheet) | `AppleIntelligenceOptions`, the transcription prompt, and the two on-trial switches (`AppleIntelligencePageOptions`) | `OCREngineSettings.shared` |
| Automatic title | Settings ▸ Import and Storage, under "Automatically title projects" (`IntelligenceDebugSections.swift`) | a `ProjectTitleSuggester.Request` | UserDefaults `titleSuggesterDebugRequest.automaticTitle` |
| Names while renaming | the section after it | its own `Request` | `titleSuggesterDebugRequest.renameSuggestions` |

Every section shows the **model's name** and context window (`AppleIntelligenceModelRows`), the feature's **prompt** — instructions and, for the titles, the request that closes the prompt — and the same request controls (`AppleIntelligenceRequestControls`). A change takes effect with the next request; nothing is applied and nothing needs a relaunch. In Debug builds the "which model?" question names the model too. A new Apple Intelligence feature gets its own section beside its own setting, built from those two shared views — not a row in someone else's.

Things the controls can't say for themselves (Apple's documentation, checked against the 27 SDK):
- **Permissive guardrails apply to text answers only.** Both title features generate a `@Generable` type, which runs the default guardrails whichever is chosen — hence `AppleIntelligenceOptions.guidedStandard`, and the footer under those sections.
- **An output limit is for runaways, not for shaping.** It cuts an answer off mid-word, and a `@Generable` answer mid-structure (the request then fails). All three standards have none.
- **Greedy sampling is the standard everywhere**: the same input gives the same answer. Any other choice is where run-to-run differences come from.
- `LanguageModelSession.prewarm` wants a second or more before the request: the title features have it (the dossier is finished meanwhile); reading a page doesn't, and doesn't prewarm.

**Playgrounds** (`MultiScan/Playgrounds/AppleIntelligencePlaygrounds.swift`, `#if DEBUG && canImport(Playgrounds)`): open the file, Editor ▸ Canvas, pick a tab — System model (name, context, capabilities, what each prompt costs), Automatic title, Name suggestions, Read a page (the Quality engine end to end, with the words wrong counted; one line switches the picture planner off), Free prompt, and — going with the planner — Page pictures (Vision layout → regions → pictures → tokens). They run the app's own code with the options a Debug build would use right now. **The pages are drawn with Core Text** (`IntelligenceSamples.page(pointSize:columns:)`) — a playground has no scan to open, and a drawn page's words are known, which is what lets a reading be marked. Every tab ends in `IntelligenceSamples.shown(…)`, a no-op that keeps the compiler from warning about each value on every build; don't remove it.


## Chapters, Printed Page Numbers, Auto Titles, Digest (2.0)

- **Chapters** — `Page.sectionTitle` marks a chapter start; `ChapterSections.sections(for:)` turns the (filtered) page list into sections for `ThumbnailSidebar` and `SlideGridView` (collapsible `ChapterDisclosureHeader`s — see "Page Reordering" for the container semantics and fold state), `TextExporter` emits headings, `DigestComposer` too, and a "Chapters" accessibility rotor exists. Editing is **by hand**: `ChapterMenuItems` + the shared `chapterTitleEditor` alert (page context menu, the review toolbar's Chapter tool, Edit ▸ Mark Chapter Start… ⌘⌥B).
  **⏸ Automatic chapter detection is on hold.** `ChapterDetector`'s heuristic implementation (explicit chapter lines, running-header runs from Smart Cleanup's analysis, Vision titles) is commented out in `ChapterDetector.swift`, with its tests, and nothing calls it: no post-import pass, no "Detect chapters" setting (`DefaultsKey.autoDetectChapters` is commented out), no "Detect Chapters" command. The feature is meant to return built on the on-device foundation model. `Page.sectionTitleIsAutomatic` stays in the schema for that; `ChapterDetector.cleanedTitle` stays live because `ProjectTitleSuggester` uses it. Don't re-enable the heuristics piecemeal.
- **Printed page numbers** — (start values are clamped to 1…`PageNumbering.maximumStartValue` wherever a range is made, stored plans included: labels count up from the start value, and one near `Int.max` trapped.) The plan is stored on `Document.printedNumberingData` as `PrintedNumberingPlan`: ranges **anchored to the page they start on** (`Page.uuid`), because "this page is printed 1" is a fact about the page. Position-based anchors (the first implementation) shifted every label whenever a page was inserted, deleted, reordered, or separated. A range may instead have no anchor = "from the first page of the project, whichever it is" (front matter; a range on page 1 counting from 1). Labels are computed from the plan *resolved* against the current order (`ResolvedPrintedNumbering` — also the form `PageNumberingSettingsView` edits, since the sheet talks in project page numbers; Save re-anchors with `anchored(to:)`). A range whose anchor page is missing (not synced yet) is skipped, not deleted. Deleting an anchor page hands the range to its successor (`PageNumbering.pageWillBeDeleted`). `Page.printedPageLabel` resolves the whole plan per call — lists ask `Document.printedPageLabels()` once per body instead. **Unnumbered pages** (`PrintedNumberingPlan.unnumberedPageIDs`, by `Page.uuid`): a plate or blank the count steps over — 12, [unnumbered], 13 — which keeps its place in the sidebar and goes by "Import Page N of M". Quick edits from a page's menu go through `PageNumbering.startNumbering(at:style:)`, `setPrintedLabel(_:for:)` (digits → Arabic, a Roman numeral → Roman), and `setUnnumbered(_:page:)` (which turns numbering on from the first page if the project has none); the sheet carries unnumbered pages through Save and can clear them. A page's label **replaces** its project number wherever the page is named (sidebar, grid, text panel header, menus, export separators — see `PageDisplayLabel` under "Page Context Menu"); capture reminders keep both. The sheet (File ▸ Page Numbering…, iPhone/iPad overflow menu) shows the two-range common case — front matter style + "project page N is printed page M" — and hides **Additional numbering ranges** (appendix restarting at 1, unnumbered plates) behind a collapsed `DisclosureGroup`, deliberately, because restarting numbering is a confusing idea for most physical documents. A plan made from the page menus can be something those controls can't say (Roman numerals starting on page 3; front matter that begins at "iii"); **Save with the range controls untouched keeps the stored ranges as they are** (`planToSave`) instead of writing the sheet's approximation back.
- **Auto titles** — `ProjectTitleSuggester`: builds a compact dossier (first/second/last page leading lines, Vision titles, repeated headers, chapter titles as negatives, filename) → `SystemLanguageModel` guided generation (`@Generable TitleSuggestion { title, confidence }`, greedy) → renames when confidence ≥ 55 and the name is still the placeholder. **How the model is asked is a `ProjectTitleSuggester.Request`** — the session's instructions, what closes the prompt after the evidence, an `AppleIntelligenceOptions`, whether the schema goes into the prompt, the confidence bar. `Request.standard(for:)` is what ships; in Debug builds `Request.current(for:)` is what the feature's Debug section has stored (read straight from UserDefaults, so any isolation can ask). The session is made and **prewarmed before the dossier is finished** (`warmedSession`) — that gap is the head start `prewarm` wants. The evidence goes in the prompt, never the instructions (it is text from a scan). `titleAnswer(from:request:)` returns the model's raw answer, confidence and token counts — for tests and playgrounds. Only on **new imports whose name was the date placeholder** (`createProject(..., allowsAutomaticTitle:)` — Home/Photos: true; picked folder, share-sheet title, intent name: false). Gated by `DefaultsKey.autoTitleProjects` (default on) and `SystemLanguageModel.default.availability`. Sets `Document.isAutoTitled`; a manual rename clears it. **It never holds up the app:** the project is usable under its date name as soon as the import ends, and `suggestAndApply` runs in a `.utility` task. Only `evidence(for:)` (stored columns + one blob read) and the final three-field write touch the main actor; the cache decode, the running-header analysis, the session, and generation are `@concurrent`. Only the project's `uuid` is held across the wait — afterwards the project is re-fetched (it may be gone). There is a 180 s deadline. **Why this is spelled out:** the header analysis used to run synchronously on the main actor (a `nonisolated async` function runs on its caller's actor here) and its grouping step was quadratic with a full edit-distance per pair — a long project froze the app for tens of minutes. The grouping now uses `TextManipulationService.BoundedEditDistance` (same result, stops early), which also makes Smart Cleanup's own analysis practical on book-length projects.
- **Name suggestions while renaming** (`Views/RenameSuggestions.swift`, `DocumentCardName`) — while a project's name field is open on Home, the same dossier is put to the model for **one to three names**, best first (`ProjectTitleSuggester.titleSuggestions(excluding:request:evidence:)` → `AsyncStream<String>`; `@Generable TitleCandidates { titles }`, streamed with `streamResponse`; its own `Request`, like the automatic title's. `DocumentCardName` passes the evidence as a closure, so the session is made and the model told to load *before* the project's pages are looked at), and each is offered as a small glass capsule beside the field; choosing one renames the project as if it had been typed (so `isAutoTitled` stays false). Same gates as the automatic title — the setting and the model's availability — plus: not while the project imports. There is no menu command and **no text of MultiScan's own** — the capsules carry only the names. What makes it work:
  - **A name is offered once the model has finished writing it** (`suggestions(in:isComplete:excluding:)`: every title of a partial answer but the last; tidied, never repeated, never the current name, at most three). Measured on a Mac the model hands over its whole answer within ~50 ms, about a second after it is asked, so `DocumentCardName` puts 140 ms between names for each capsule to arrive on its own.
  - **The model's capitalization isn't relied on**: with the same evidence it answered in the title page's capitals and — told not to — all in lower case. `cleanTitle` puts a name written in one case throughout into title case (`titleCased`; mixed case, a short acronym, and words with digits are left alone). That applies to the automatic title too.
  - **The capsules are drawn above the grid, not in the card**: the field publishes them with its bounds as a preference (`RenameSuggestionsKey`, an `Anchor<CGRect>` + the names + what to do with a choice), and `renameSuggestionsOverlay()` on `DocumentsGrid`'s scroll view draws them. A card is a cell of a lazy grid — capsules hanging out of it would be covered by the next row and cut off at the scroll view's edge. The overlay's `GeometryReader` is laid out inside the safe area, **which ends at the keyboard** (checked in the simulator), so "is there room under the field" already accounts for it.
  - **Under the field, or above it** (`RenameSuggestionPlacement`, a `Layout`; `origin(for:reserving:beside:in:)` is the decision, tested): under when a *full* column fits there — the hidden `fullColumnSizer` says how tall three capsules are, so a column that starts with one name doesn't jump sides when the third arrives — otherwise above, sitting on the field and growing upward. Never past the sides.
  - **The placement view exists only while there are names**, and the capsules animate themselves in (`RenameSuggestionChips` takes `titles` over inside `withAnimation`). Kept in the hierarchy with nothing to show, the column slid in from the corner it was parked in.
  - **The evidence for a rename is gathered off the main actor** (`ProjectStore(modelContainer:).titleEvidence(uuid:)`, a store over the project's own container, so previews and tests work): the freshness check reads every page's date, and on Home the pages aren't loaded.
- **Digest** — `DigestView` (sheet / full-screen cover) composes the whole project into one continuous text off the main actor, **in two halves that the view keeps apart**: `DigestComposer.content` (from `TextExporter.snapshots`, read once when the Digest opens) decodes and joins the pages on the storage font, and `DigestComposer.typeset` sets that in the reader's typography. A change of font, size, spacing, or theme only typesets again — the three sliders after they have rested for 150 ms; composed in one piece, every step of a drag re-read the cache and decoded every page. (Building on the storage font also fixed the scaling: headings, markers, and joining spaces used to be scaled twice — a chapter title was 40 pt at an 18 pt body and 126 pt at 32.) Sharing encodes off the main actor too (`DigestComposer.shareable`; the button shows a spinner meanwhile). Pages are joined with a single space only when neither side supplies whitespace (compile-time only, never written back), chapter headings, optional page markers, captures rendered by the same view providers (`resolveAttachments(…, keepingCaptureReferences: true)`; `DigestView` *lends* `CaptureImageStore` every capture it doesn't know when it opens — `registerForReading`, thumbnails decoded off the main actor — and takes them back when it closes (`endReading`), since only the editor registers captures and only for its own page; an entry the editor has registered meanwhile stays. Sharing from the Digest resolves the references to real images first), tables flattened. A capture view offers its menu (Mark as Draft / Recapture… / Remove) **only inside an editable text view** — the menu acts on the page open in the editor, so in the read-only Digest it must not exist. `DigestSettings` (UserDefaults JSON) holds theme (`DigestTheme`: system/paper/sepia/night/high contrast), font (`DigestFontChoice`), size, kerning, line-height multiple. `ThemedRichTextView` is a `RichTextPreview` variant that does not stamp the label color. Entry points: View ▸ Read in Digest (⌘⇧D) in the menu bar and the review toolbar's Digest tool (see "ReviewView: one view, two layouts, one toolbar").
- **Artwork capture** — `ArtworkCaptureSession` (Identifiable, `@Observable`) → `ArtworkCaptureView` (fitted page image + draggable/resizable rectangle in normalized upper-left coordinates, draft toggle) → `CaptureService.crop` (`@concurrent`) + `CaptureService.store` → `PageTextController.insertCapture` (live editor, undoable) or `CaptureService.appendAttachmentToStoredText` (other pages). Entry points: viewer right-click / long-press "Capture Artwork Here…" (`ZoomableImageView.onCaptureArtwork`, point normalized in the platform scroll view), Edit ▸ Capture Artwork… (⌘⇧A), the review toolbar's Capture Artwork tool, and "Recapture…" from an existing capture's menu (`PageTextController.onRecaptureRequested`). `ReviewView` owns the session and presents it as a sheet (regular) or full-screen cover (compact). A capture's rectangle is relative to the page *as displayed* — for a separated page, its half.

## Smart Cleanup

Detects repeated OCR artifacts (physical page numbers and section/chapter headers) across document pages and offers one-click removal.

### How It Works

Smart Cleanup analyzes all pages via the `TextExportCache` (single file read, no N disk loads). Analysis operates purely on the cache entries' pre-extracted `plainText` — no attributed string is ever decoded during analysis. It detects three types of artifacts:

1. **Page numbers (first/last line)**: Numerals at the first or last non-empty line of each page. Matches standalone numbers (`42`), `Page X`, `p. X`, `- X -` patterns, and comma-formatted numbers (`1,234`). Also detects page numbers embedded in mixed lines (e.g., `"Chapter 1    42"`) via `decomposeHeaderLine()`. Numbers must be ≤ 5 characters (digits + commas). No adjacent-page verification required.
2. **Section headers**: Any non-empty line (anywhere in the page text) that repeats across 2+ near-contiguous pages. Lines must be at least 3 characters after normalization to avoid false positives on short OCR artifacts. Strips trailing/leading page numbers before comparing. Allows gaps of up to 5 pages between occurrences. Uses **OCR-aware fuzzy matching**: applies `ocrNormalize()` (maps `1`→`l`, `0`→`o`) then merges groups within Levenshtein edit distance ≤ 2 (≤ 1 for strings < 5 chars). Displays the most common text variant in the UI, so OCR errors like "Rile in the Rain" merge with "Rite in the Rain" and the correct spelling is shown. Removal also uses fuzzy matching so the correct line is found regardless of per-page OCR variation. Full-text scanning enables detection of headers from two-page book spreads scanned as a single image, where headers appear in the middle of the OCR text.
3. **Consecutive numbers (anywhere in text)**: Numbers found anywhere in the interior text (not first/last line) that form consecutive integer series across adjacent project pages. Requires cross-page adjacency verification: each number must have at least one adjacent project page (±1) with a number from the same consecutive run.

All matching uses **normalized comparison** (case-insensitive, whitespace-collapsed, OCR-variant dashes/quotes normalized). Number parsing uses `parseNumericToken()` which handles digits and thousands-separator commas with a 5-character limit.

### Key Files
- `Services/TextManipulationService.swift`: Analysis algorithms, data types, removal logic (plus `TextStatistics`)
- `Services/SmartCleanupModel.swift`: `@Observable` per-project model — debounced off-main analysis, the options, and the edits (`apply(_:currentPageNumber:liveController:)`, which uses the private `applyEdit(toPage:)` / `applyBatchEdit(toPages:)` for non-current pages); owned by `ReviewView`
- `Views/RichTextSidebar.swift`: the Smart Cleanup pane (macOS/iPad); `ReviewView.overflowMenuContent` shows the same options on iPhone
- `Views/TextKit/PageTextController.swift`: Current-page removal with undo (`removePageNumberTokens`, `removeLine`)

### Data Types (in `TextManipulationService`)
- **`PageNumberDetection`**: Detected page number with page, detected numeral, `numberText` (exact text for token removal), line text, position (first/last line)
- **`SectionHeaderDetection`**: Detected header with normalized text, display text, page range, and `affectedPages` (actual pages with the header — may be a subset of the range for alternating headers)
- **`ConsecutiveNumberGroup`**: Group of consecutive integers found across adjacent pages, with `pageMapping` (project page → number texts), sorted `numbers`, and `pageRange`
- **`LineComponents`**: Result of `decomposeHeaderLine()` — splits a line into core text and optional trailing/leading page number
- **`SmartCleanupResult`**: All detections from a document analysis (page numbers, section headers, consecutive numbers)
- **`CleanupOption`**: Actionable cleanup options (per-page, per-range, or document-wide removal)

### Analysis Pipeline
```
TextExportCache → analyzeForSmartCleanup() → SmartCleanupResult
SmartCleanupResult + currentPageNumber → buildOptions() → [CleanupOption]
```

### UI Location
Bottom of `RichTextSidebar` inspector, below the Statistics pane (macOS + iPad). Toggled via:
- `@AppStorage("showSmartCleanup")` (default: OFF)
- View menu: "Show Smart Cleanup" (⌘⇧K)

On iPhone, the sidebar's panes are hidden (`hideBottomPanels`); Smart Cleanup instead lives in the review toolbar's overflow menu and is always active there.

### UI States
| State | Menu Appearance |
|-------|-----------------|
| Analyzing (3s linger + analysis) | `ProgressView` + "Checking..." (disabled) |
| No suggestions | "No suggestions" (disabled) |
| Suggestions available | "\(count) suggestions" with chevron (enabled dropdown) |

### Cleanup Options (per current page)
1. "Remove page number (42) from this page" — single page, first/last line
2. "Remove "Chapter 1" from this page" — single page, section header
3. "Remove "Chapter 1" from pages 50–65" — range, section header
4. "Remove 349, 350 from this page" — single page, consecutive numbers
5. "Remove consecutive page numbers from pages 5–7" — range, consecutive numbers
6. "Remove detected page numbers from the entire document" — all pages (includes both first/last line AND consecutive)

Note: Document-wide section header removal was removed (too many false positives). Only per-page and per-range options are offered for section headers.

### Timing
- Analysis runs after user lingers on a page for **3 seconds** (debounces rapid page flips)
- Suggestions name pages by number, so they are dropped and recomputed whenever the page order changes (`ReviewView` watches `pageOrderVersion`) — not only when the page on screen does
- Only runs when the Smart Cleanup pane is visible (macOS/iPad); always runs on iPhone (overflow menu)
- After a cleanup action, re-analyzes immediately (no 3s delay)
- A project with no usable cache (none yet, an older version, or one a CloudKit merge left out of step) has it rebuilt **once per open project** before analysis, and not during an import — nothing else ever repaired it, and the pane said "No suggestions" for good.
- Analysis runs **off the MainActor**: the raw cache `Data` and page fingerprints go to the `@concurrent` `SmartCleanupModel.computeOptions`, which decodes via the nonisolated `TextExportCacheService.decodeCache(from:)`; only the resulting options come back to the main actor.

### Removal Behavior

**Page numbers** (first/last line and consecutive): removal via `removePageNumberToken(_:in:scope:)`. **A number is removed from the part of the page it was detected on** (`PageNumberScope`: `.firstLine`, `.lastLine`, `.interior`; `PageNumberToken` carries text + scope) — the same digits are often in the body too, and "first match on the page" deleted the body's number and left the page number. In a document-wide pass a page's interior numbers go first, since removing a top or bottom line moves what "interior" is. A line that *is* a page number in one of the detector's forms (`42`, `Page 42`, `p. 42`, `- 42 -`) goes whole; only a number sharing its line with other text is removed as a token.
- Removes only the number text (≤ 5 chars) + adjacent whitespace, NOT the entire line
- Prefers removing preceding whitespace; falls back to following whitespace
- If the remaining line content is empty, collapses the entire line (including newline)
- Example: `"Chapter 1    42"` → removes `"    42"` → leaves `"Chapter 1"`
- Example: standalone `"42"` → line empty → collapses line

**Section headers**: Full line removal via `removeLine()`.
- Removes the entire line containing the header text (including newline)
- Supports `stripNumbers: true` for matching mixed header+number lines

Both compute an `NSRange` on `NSString` line ranges (`removalRange(forPageNumberToken:in:scope:)` / `lineRemovalRange(matching:in:stripNumbers:)`; lines from `enumerateSubstrings(.byLines)`, so `\r\n` counts the same everywhere — mixing `Character` counts with a split on `\n` deleted the wrong range in CRLF text) and delete it from an `NSMutableAttributedString` — formatting on surrounding text is preserved automatically (`removePageNumberToken(_:in:)` / `removeLine(matching:in:stripNumbers:)`, both in place).

- **Current page**: Goes through `PageTextController.performEdit` — applied in the live editor **with undo**, then saved
- **Other single page**: `SmartCleanupModel.applyEdit(toPage:)` decodes the cache entry (no page external-storage load), writes page + cache entry
- **Batch (range/document-wide)**: `SmartCleanupModel.applyBatchEdit(toPages:)` loads the cache once, modifies all entries in memory, writes each page's `attributedText`, saves the cache once
- After batch modification of the current page, `ReviewView.reloadTextController()` rebuilds the `PageTextController` to refresh the editor

### Number Parsing (`parseNumericToken`)
Handles digits and thousands-separator commas with a 5-character limit:
- `"42"` → 42, `"1,234"` → 1234, `"9,999"` → 9999
- Rejects: `"100000"` (6 chars), `"1,23,4"` (invalid commas), `"abc"` (non-numeric)
- Used by `extractPageNumber()`, `decomposeHeaderLine()`, and `extractStandaloneNumbers()`

### Consecutive Number Detection (`detectConsecutiveNumbers`)
Finds physical page numbers embedded anywhere in OCR text by detecting cross-page consecutive series:
1. `extractStandaloneNumbers()` scans each page's interior text (excluding first/last non-empty lines) for standalone numeric tokens ≤ 5 chars
2. Builds value-to-pages mapping across all pages
3. Finds maximal consecutive integer runs
4. Verifies cross-page adjacency: each (value, page) pair must have at least one adjacent project page (±1) with a number from the same run
5. Groups surviving pairs into `ConsecutiveNumberGroup` objects

Per-page options are deduplicated against first/last line detections to avoid duplicate suggestions.

### Mixed Header+Number Lines (`decomposeHeaderLine`)
Handles lines like `"Chapter 1    42"` that combine a section header with a page number:
- Splits normalized text by spaces, checks if first/last token is numeric via `parseNumericToken()`
- Returns `LineComponents(coreText:, pageNumber:, fullNormalized:)`
- Only strips edge numbers — `"chapter 1 of 3 42"` → core: `"chapter 1 of 3"`, number: `42`
- Used by both page number detection (to find embedded numbers) and section header detection (to group lines ignoring varying page numbers)

### Alternating Left/Right Page Headers
Books commonly alternate headers: left pages show the chapter number, right pages show the chapter title. Detection uses a gap tolerance of 5 pages when finding contiguous runs, so headers appearing on every other page, or even with a few missing pages, still form detectable sections. `SectionHeaderDetection.affectedPages` stores only the pages that actually have the header (not every page in the range), preventing false modifications during batch removal.

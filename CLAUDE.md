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
9. **Services/ProjectImportPipeline.swift / DroppedFiles.swift / OCRService.swift / PDFImportService.swift / PlatformImage.swift**: the one import path (file/folder/Photos scanning lives in the pipeline, and so does Home's import queue — how many projects an input makes, one at a time, with notices for what couldn't be read), the drop loader (every item provider of a drop → file URLs), OCR and PDF rendering as stateless `nonisolated enum`s with `@concurrent` work, and the single image codec/orientation utility (HEIC/JPEG encoding, thumbnails, EXIF + rotation)
10. **Services/Preferences.swift**: `DefaultsKey` (the `@AppStorage` keys shared across files) plus the `@Observable` UserDefaults-backed `ExportSettings` (→ `ExportOptions` value) and `NavigationSettings`
11. **2.0 OCR layer** — `Services/OCREngine.swift` (`OCREngineKind`, `OCREngineConfiguration`, `ModelServerPreset`, `OCREngineSettings.shared`), `Services/VisionDocumentRecognizer.swift` (`RecognizeDocumentsRequest` → `VisionDocumentLayout`, whole-page pass + detail bands), `Services/ModelTranscriber.swift` (Core AI / model-server transcribers, `GuardedTranscriber`), `Services/ModelServerCatalog.swift` (what a model server has loaded and with which context; LM Studio load/unload), `Services/MarkdownTranscriptConverter.swift` (model markdown → attributed text), `Services/PageSplitter.swift` (Smart Separate's decision), `SharedScan.swift` (`@Model`: the scan two separated pages share) + `Services/PageSeparationService.swift` (separate / rejoin after import, `PageRecognitionService` to read a page again) + `Views/SmartSeparateSheet.swift` (`SmartSeparateModel` + sheet) + `Views/OriginalScanView.swift` (the whole scan behind a separated page), `Services/NormalizedGeometry.swift`. See "OCR Engines & Smart Separate (2.0)".
12. **2.0 structure** — `PageCapture.swift` (artwork captures, `@Model`), `Services/InlineAttachments.swift` (capture/table reference attachments, `TextTableModel`), `Views/TextKit/AttachmentViewProviders.swift` (TextKit 2 view providers + `CaptureImageStore`), `Views/ArtworkCaptureView.swift` (crop overlay + `CaptureService`), `Services/ChapterSections.swift` (chapters as sections; reorder semantics), `Services/ChapterDetector.swift` (**on hold**), `Services/PageNumbering.swift` (+ `Views/PageNumberingSettingsView.swift`), `Services/ProjectTitleSuggester.swift` (Foundation Models), `Views/DigestView.swift` (reading mode), `Views/PageStatusFilterMenu.swift` (shared filter control)
13. **Import as it happens** — `Services/ImportActivity.swift` (`ImportActivity`: one project's import as views observe it; `EngineChoice`; `ImportJournal`), `Views/ImportStatusView.swift` (the status view, the sidebar row and grid button, the spinner beside a page label, the text panel's placeholders, the "which model?" alert), `Services/CloudSyncMonitor.swift` (is CloudKit downloading right now), `Views/ExportShareSheet.swift` (the one share sheet, both platforms). See "Importing while the project is open" and "Sharing".

### Data Models
- **Document**: Container for pages with metadata (name, emoji, storage size). Uses optional `pages` relationship with `unwrappedPages` accessor for CloudKit compatibility.
- **Page**: Individual page with image, rich text, thumbnails, and display settings. All properties have default values for CloudKit sync.
- **PageCapture** (2.0): an artwork/illustration crop of a page image placed inline in that page's text — pixels (external storage), 400 px thumbnail, source rect (four scalars), `isDraft`, caption. `Page.captures` cascades. The page text carries only a tiny *reference* attachment; see "Inline Attachments (2.0)".
- **SharedScan** (2.0): the original image behind pages Smart Separate split apart — bytes (external storage) stored **once**, `pages` (the two halves), `document` (cascade from `Document.sharedScans`). A separated page has `imageData == nil`, `sharedScan` set, and `imageCrop` (four scalars) saying which region it shows. **Readers never touch `Page.imageData` directly — they use `Page.imageSource` / `sourceImageData`**, or separated pages show nothing. See "Smart Separate".
- **`Page.recognitionState`** (`recognitionStateRaw: Int`, additive): `recognized` (0, the default — every page from before this field), `pending` (the page is in the project, its text hasn't been read), `empty` (read, nothing found). It says *where the text stands*, not what is happening now: whether something is reading a pending page is `ImportActivity`'s runtime state. A pending page has `richTextData == nil`; the `attributedText` setter moves `empty` → `recognized` the first time non-empty text is written, and never back — a page the user empties by hand keeps its editor.
- **2.x additive fields** (no schema-version bump): `Document.uuid`, `Document.lastModified`, `Page.uuid`, `Page.plainText` (stored mirror of the RTF, replaces the old computed decode), `Page.plainTextUpdatedAt`. See "Storage additions (2.x)".
- **2.0 (schema 3) additive fields**: `Page.visionLayoutData` / `visionTranscript` / `ocrEngine` / `sectionTitle` / `sectionTitleIsAutomatic` / `splitPosition` / `sharedScan` / `cropX…cropHeight` / `captures`; `Document.printedNumberingData` / `isAutoTitled` / `sharedScans`. See "Storage additions (2.x)".

### Data Flow
- SwiftData `@Model` classes for persistence
- `@Query` property wrapper for reactive data fetching
- `modelContext` from environment for CRUD operations
- `NavigationState` (`@Observable`, one per review view) for page navigation state; `AppRouter` (`@Observable`, one per process) for app-level navigation requests (deep links, search)
- **All observation is `@Observable`** — there is no `ObservableObject`/`@Published`/`@ObservedObject`/`@StateObject` anywhere in the project, and none should be reintroduced. Owners use `@State`, consumers take a plain `let`, and two-way access uses `@Bindable`/`Bindable(_:)`.
- `NavigationSettings.shared` is a **single** app-wide instance. It caches its values in stored properties and only writes through to UserDefaults, so separate instances would silently diverge until relaunch — `NavigationState` (its `init(settings:)` default) and the Settings UI both use `.shared`; only tests pass their own `NavigationSettings(defaults:)`.
- **`NavigationState.currentPageNumber` is the only copy of the current page — and it is `nil` while Import Status is showing** (`showsImportStatus`; the page it stands in for is kept privately and comes back with `hideImportStatus()` / `goToPage`). A view that needs "the page on screen" must cope with none. The thumbnail sidebar, page grid, rotors, and deep links all read it / call `goToPage`; there is no mirrored `selectedPageNumber` `@State` in the review views (there used to be, kept in sync by `onChange` handlers in both directions). Likewise `ReviewView`'s split-view `columnVisibility` is a `Binding` derived from `@AppStorage("showThumbnails")`, not a second piece of state.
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

`MultiScanTests` is a Swift Testing unit-test bundle hosted by the app (`TEST_HOST`), so tests `@testable import MultiScan` and exercise the real types — SwiftData models in in-memory containers (`Fixtures.makeProject`, `TestSupport.swift`), `NavigationState`, `PageTextController` without a text view, `SmartCleanupModel` edits, the export cache and exporter, `RichTextArchiver`, `TextManipulationService`, `PlatformImage`, `ProjectStore` (its own `ModelActor` over the test container), `SchemaValidationService`, `AppRouter`, the preference objects, and (2.0) `PageSplitter`, `PageNumbering` (page-anchored plans, reorder/insert/delete, the version-1 conversion), `ChapterSections` (container semantics, undo of marks, fold state), import planning (`ImportPlanTests`: how an input divides into projects, filename order through `prepare`, unreadable PDFs, generic-filename detection, notice text; `ImportQueueTests`: one import end to end into the hosted app's in-memory store), page separation (geometry, the crop-aware image pipeline, and **separate → rejoin → read again on a synthetic open-book image through the real Vision pipeline** — `Fixtures.spreadImage()`), recognition (the Vision band merge, small print under body text through real Vision, the model-server client's stream parsing — reasoning, cut-off answers, loops — LM Studio's model list and the use-or-load plan, the server options, the circuit breaker), inline attachments + RTFD round trips + capture insertion, `MarkdownTranscriptConverter`, and the title suggester's dossier. (`ChapterDetector`'s tests are parked with the feature.) `ImportProgressTests` covers the import as it happens: pages exist before they are read and are read in turn, a blank page ends `empty`, pages added mid-project land in place, a spread is separated while it is read, the project is prepared while the engine is still being chosen, deleting a project mid-import stops the import, plus `ImportActivity` statuses, the journal, and the cache's `reconcile`/`shiftEntries`. Tests that recognize text pass `configuration: .default` / `EngineChoice(configuration: .default)` — **never the default argument, which is the developer's own Debug OCR Engine setting**. Run with ⌘U or:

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

- **Per-OS differences are compile-time** (`#if os(iOS)` / `#if os(macOS)`): discrete Mac toolbar buttons vs. the iOS "More" menu, the macOS Settings window vs. the iOS sheet, AppKit vs. UIKit hosting.
- **Per-size-class differences are runtime**, inside one view: `ReviewView` reads `\.horizontalSizeClass` (iOS only — size classes don't exist on macOS, so the read and the compact layout are wrapped in `#if os(iOS)` and `isCompact` is `false` on the Mac) and switches layouts; toolbar items that only make sense in one size class use `.hidden(_:)`.

### ReviewView: one view, two layouts, one toolbar

```
ReviewView (owns NavigationState, PageTextController, SmartCleanupModel, all sheet flags)
├─ regular (macOS, iPad, wide iPhone) ─► NavigationSplitView: ThumbnailSidebar | detail | .inspector { RichTextSidebar }
└─ compact (iPhone)                    ─► NavigationStack { detail } + persistent RichTextSidebar sheet + SlideGridView sheet
                                          detail = ImageViewer + navigationTitle (macOS only) + .toolbar { reviewToolbar } + rotors
```

- **The toolbar is declared once** (`reviewToolbar`) and attached to the detail content in both layouts. Back + Previous/Next carry `.visibilityPriority(.high)` so they outlast everything else when a window narrows (iOS 27 / macOS 26.1 overflow); the page-grid button is `.hidden(!isCompact)`; only the per-OS item sets (`macToolbarItems` vs. `moreMenu`) are split with `#if os`. Inside `moreMenu`, Smart Cleanup appears only on compact (iPad has the inspector pane) and the text-panel toggle only on regular.
- **Digest has exactly two entry points.** The menu bar's View ▸ Read in Digest (⌘⇧D; macOS and iPadOS) — on the Mac that is the *only* one — and, on iOS/iPadOS in every size class, a toolbar button carrying `.visibilityPriority(.low)` so it is the first item to fold into the toolbar's overflow menu. There is no Digest button in the thumbnail sidebar or the More menu; don't add one back.
- **The thumbnail sidebar has no project-action row** (the Digest button and the ellipsis menu were removed). It is the page list and the filter bar. Page Numbering and Smart Separate Pages live in the File menu and, on iOS, the More menu's Project section.
- **`body` is composed in five functions** (`focusedValues`, `presentations`, `dialogs`, `lifecycle`, `importFollowing`): as one modifier chain it exceeds what the type checker solves in a single expression. Add a modifier to the function it belongs to rather than growing one of them without bound.
- **Back button placement**: `.navigation` on macOS, `.topBarLeading` on iOS. `.navigation` is swallowed by the sidebar toggle in an iPadOS split-view detail column — that was the long-standing missing Back button on iPad and regular-width iPhones.
- **Session ownership**: `ReviewView` creates the `PageTextController` on every page switch (`loadTextController`, which detaches the outgoing controller first) and the `SmartCleanupModel` once. `RichTextSidebar` only displays them, so it serves as inspector and as bottom sheet unchanged, and the compact "More" menu edits through the same controller (Remove Line Breaks and Smart Cleanup get undo on iPhone too). After a batch Smart Cleanup rewrites the current page behind the editor, `reloadTextController()` rebuilds it.
- **Compact sheet choreography**: the text sheet (`interactiveDismissDisabled`) steps aside while the page grid, export panel, Smart Separate sheet, or progress popover is up (`onChange` handlers clear `showTextSheet`, `onDismiss`/`onChange` restore it) — iOS allows one presented sheet per host. **The same goes for confirmation dialogs and alerts declared on `ReviewView`** (`isShowingDialog`: the pending page operation, its error alert, the chapter editor, the delete confirmation): with the text sheet up they simply never appear (checked in the simulator), so the sheet steps aside for them too. A new dialog on `ReviewView` must be added to `isShowingDialog`.
- `SlideGridView` (iOS-only file) is the iPhone's page grid sheet: navigate, add pages via its own pickers (presented from inside the sheet), reorder, and the shared `pageContextMenu`.

### Platform Behavior Differences in Shared Views

| View | macOS | iOS/iPadOS |
|------|-------|------------|
| `ReviewView` toolbar | Back + Prev/Next, then discrete icon buttons (order / review / progress / inspector). No Digest button — View ▸ Read in Digest only | Back + Prev/Next + page grid (compact only) + "More" (ellipsis) menu containing Smart Cleanup (compact only), review, **Page** (the same page-number / Share Page Text… / Scan ▸ / Adjust ▸ items as the page context menu, plus Capture Artwork…, which the context menu no longer has), chapter, project (Page Numbering, Smart Separate Pages), panel (regular only), export actions, statistics + a low-priority **Read in Digest** button (all size classes; overflows first); progress popover attaches to the "More" menu button (can't anchor to a menu item), so it opens below it on iPad and as a sheet on iPhone; no navigation title on iOS/iPadOS (macOS keeps title + page-count subtitle) |
| `pageContextMenu` (thumbnails + page grid) | Page-number submenu (its label is what the page is called), Share Page Text…, chapter, **Scan ▸**, **Adjust ▸**, move, delete — see "Page Context Menu" | Same, plus "Insert Pages Before/After" (insert-at-position is deliberately iOS-only; `ReviewView` passes the actions on both platforms, the menu shows them under `#if os(iOS)`) |
| Chapter headers (sidebar + page grid) | `ChapterDisclosureHeader`: native disclosure triangle, title, page count when folded | Same view; the `DisclosureGroup` is tinted `.primary` because iOS otherwise draws its label in the accent color |
| `SlideGridView` (iPhone page grid) | — | 2.0: status filter (shared `PageStatusFilterMenu`) beside the search field in the **bottom bar** (`DefaultToolbarItem(kind: .search, placement: .bottomBar)` + `ToolbarSpacer` + `ToolbarItem(.bottomBar)`), synced into `NavigationState` like the sidebar; collapsible chapter sections with the same reorder container as the sidebar; forwards review-view page actions after dismissing itself (`PageActions.deferred(by:)`) |
| `PageStatusFilterMenu` | Borderless menu button in the glass filter bar | Bottom-bar item. Active state = filled symbol variant + accent tint (Mail/Files convention); no custom capsule background (2.0 fix) |
| Inline tables | Native `NSTextTable` in the editor, export preview, Digest, and RTF export (`TextTableRendering`) | Read-only `TableAttachmentView`; export flattens to tab-separated text |
| `RichTextSidebar` header | The page's label ("Page 7 of 180" / "Page vii" / "Import Page 7 of 180") + copy button; B/I/U/S + remove-line-breaks toolbar **only while an editor is showing** (not for a page waiting to be read, a "No Text" page, or no page) | The label + copy button only (see formatting note below); Remove Line Breaks moves into the Smart Cleanup pane (iPad) or the More menu (iPhone) |
| `ExportPanelView` | Two-pane HStack (preview left, options right), radio-group picker; Cancel + **Share…** (the only way out — the share sheet carries Save As… and Copy Text) | Vertical NavigationStack sheet (preview top, options below), segmented picker, one share button + dismiss in the nav bar |
| `HomeView` | Bare content in the window toolbar | Wrapped in NavigationStack, "MultiScan" title, gear (Settings) + plus toolbar; grid is fixed 2 columns on iPhone portrait, adaptive otherwise |
| Adding pages to an open project | Pickers close at once; `AddingPagesIndicator` is pinned to the bottom of the thumbnail sidebar only until the pages are in the project. From then on they are pages waiting to be read: spinner beside each label, **Import Status** pinned above the list | Same in the sidebar (iPad); on iPhone the indicator sits at the bottom of the `SlideGridView` sheet and Import Status is a button in its bottom bar |
| `DocumentCard` | Double-click opens — also while the project is importing; force click on the name starts a rename (`ForceClickDetector`, an `NSEvent` pressure monitor confined to the card) | Single tap opens — also while importing |
| Settings | Custom Settings `Window` scene (workaround) | `SettingsSheetView` sheet from the Home gear button → Import & Storage / Viewer panes. All in `Views/SettingsView.swift`; the two panes are shared across platforms |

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
- **Structure is locked while a project imports** (`NavigationState.isStructureLocked`): reorder, delete, separate/rejoin, and read-again are disabled. The pipeline owns page numbers until it finishes; rename, review marks, navigation, and editing pages that have been read all work.

**"Which model?"** (`EngineChoice`): with Settings ▸ OCR Engine ▸ *Always ask which model to use* on (`OCREngineSettings.asksEachImport`; **Debug builds only**, like the rest of that pane — Release has Apple Vision alone), `pipeline.makeEngineChoice()` returns a choice that asks when the import starts. `engineOptions()` offers Apple Vision, the Core AI model if one is set, and **at most three** of the server's models (`maximumServerModels`, the configured one first — there is a TODO to revisit the cap). When Vision is all there is, nothing is asked. The project, its pages, and stage 1 all proceed while the alert is up; only stage 2 waits (`session.engine.value()`). The alert is `engineChoiceAlert()`, attached to Home, `ReviewView` (inactive while the page grid is up), and `SlideGridView` — whichever is in front. `answerEngineRequest` always clears the request, so the alert can't reappear on the next view.

**Deleting a project stops its import.** Delete… on a `DocumentCard` is enabled while the project imports — it is the way to cancel one; there is no separate Stop control. `HomeView.deleteDocument` (and `ProjectMaintenance.deleteProjects`, for the Delete intent) call `pipeline.cancelImport(of:)` and then delete **in the same main-actor turn**. `cancelImport` cancels the job's reading task (`cancellable(for:)` wraps the insert-and-read part of every job — new project, added pages, a resumed import — and registers how to stop it), which drops the model server's request so the model stops generating (or stops loading), removes the journal entry, and clears the activity. The job then unwinds and finds the project gone: every place it comes back to after an `await` checks `isLive(page)` / the document before touching a model, `fail` and `discard` included — **keep it that way; reading a deleted model after the save traps in SwiftData.** A cancelled job never posts a failure notice (`SharedImportCoordinator` swallows the `CancellationError` too). A project that has no `Document` yet (its PDF is still rendering; Home shows a placeholder card) has no menu and can't be stopped this way.

**Failure and interruption:** a page whose recognition fails becomes an `empty` page (`ocrEngine = "vision(failed: …)"`) and the import goes on; one notice at the end says how many. An import that can't produce anything, or is cancelled, discards a *new* project — `AppRouter.closeRequest` closes it first if it is open. **Interrupted imports resume**: `ImportJournal` (UserDefaults, project uuid → engine, Smart Separate, optimize; deliberately local, not synced, so a second device never picks up the same import) is read by `resumeInterruptedImports()` after post-load maintenance, and the pending pages are read where they were left. On another device those pages simply arrive `pending`. **An import is picked up again at most `maximumAutomaticResumes` (2) times** (`Entry.resumeCount`): if reading a page took the app down, resuming at every launch would take it down at every launch — the share inbox's "attempted at most once" rule, for the same reason. After that the pages stay "Not Recognized Yet" with their own Recognize Text button. A new project interrupted before any page went in (the scans were only in memory) is deleted at the next launch.

**⚠️ Blocking image work on the cooperative pool is bounded.** `OCRService.thumbnails` decodes three scans at a time, and `ThumbnailCache.decode` goes through an actor (one at a time). A HEIC decode blocks its thread waiting on the video decoder's own workers; sixteen side by side parked every pool thread in `VTTileDecompressionSessionDecodeTile` and the import stopped at 0 % CPU (seen in the simulator, found with `sample`). Don't fan image decodes out across a whole batch.

**`DocumentCard`** opens, renames, changes emoji, and deletes (which stops the import) during an import (export and optimize wait). Its thumbnail area shows the existing spinner over `ImportProgressFill` — a `Color.primary.opacity(0.26)` level that rises from the bottom with the fraction (`.easeInOut`), contrasting with the card in light and dark, and fading into the thumbnail when the import ends. The page count is right from the first moment (`Document(totalPages:)`). The small spinner after the reviewed percentage means *this project* is still arriving from iCloud: `CloudSyncMonitor.shared.isDownloading` (an `NSPersistentCloudKitContainer` import event in flight) **and** `Document.isAwaitingCloudData` (fewer pages here than `totalPages`, or a separated page without its scan).

### Adding pages to an open project

`ReviewView.addPages(fileURLs:)` / `addPages(photos:)` return immediately. Preparing the files (reading, PDF rendering) is queued per view (`enqueueAddition`) and shows the pinned `AddingPagesIndicator`; once the pages are in the project they get **the same live treatment as a new import** — pending pages with spinners, the Import Status entry — and **the view stays on the page it was on** (it no longer jumps to the first new page). The pipeline queues the reading itself, so two additions never hand out the same page numbers. There is deliberately **no progress bar or percentage** for additions, and the Photos sheet closes as soon as photos are chosen. New pages arrive in filename order (`prepare` sorts images and PDFs as one list). A PDF that can't be opened is reported through `operationError` (on iPhone the page grid closes first — the alert can't appear over it) and the rest of the selection is still added. An open project is **not** a drop target; only Home accepts drops.

### Insert Pages at Position (iOS only)

`ReviewView.addPages(images:insertAfter:)` → `ProjectImportPipeline.addPages(to:images:insertAfter:in:)` supports inserting after a specific page number (appending is the only path reachable on macOS). Existing pages and cache entries at or beyond the insertion point are shifted *up front* (`TextExportCacheService.shiftEntries`), the new pages go in pending, and navigation follows through `pagesDidChange()` (not `setupNavigation`, which would reset to page 1) — the page on screen stays on screen.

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
`Page.plainText` is `@Attribute(.allowsCloudEncryption)`. It is the *only* field that needs it: every other text/image blob (`richTextData`, `imageData`, `textExportCache`) is `@Attribute(.externalStorage)`, which mirrors to a `CKAsset`, and **CloudKit encrypts assets automatically** — `encryptedValues` explicitly rejects `CKAsset` for that reason. `plainText` is the one readable plaintext copy of a page's OCR output in a CloudKit field.

Rules that constrain any future change here:
- **CloudKit only accepts encryption on fields new to the schema.** Existing fields (`Document.name`, `Page.thumbnailData`, `Page.originalFileName`, `boundingBoxesData`) can never be converted — that ship sailed when the 1.x schema was promoted. `plainText` was encryptable only because 2.x hadn't been promoted yet.
- **No `#Index` on an encrypted field** — CloudKit rejects indexes it can't read. Encryption is CloudKit-side only, so the local SQLite column is untouched and `#Predicate` search still works.
- If a development-environment schema already has a plain `CD_plainText` from an earlier 2.x build, reset the development environment before re-initializing.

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
   ├─ newerThanApp? → Show "Update Required" UI
   └─ compatible → Continue

2. Create ModelContainer
   ├─ Success → Continue
   └─ Failure → Show Recovery UI (don't crash!)

3. Post-load validation (AppModelContainer.performPostLoadMaintenance, from the root view's .task)
   ├─ Check SchemaMetadata for CloudKit sync from newer version
   ├─ Run integrity validation (totalPages, pageNumbers, orphans)
   ├─ Self-heal minor issues automatically
   ├─ ProjectMaintenance.backfillIdentityAndPlainText (assign missing uuids, refresh stale plainText, rewrite version-1 printed-numbering plans)
   └─ SpotlightIndexer.scheduleReconcile (bring the Spotlight index up to date)
```

The schema is `Document`, `Page`, `PageCapture`, `SharedScan`, `SchemaMetadata` (every `ModelContainer`/`previewContainer`/`makeManagedObjectModel` call lists all five). The container itself lives in `AppModelContainer.shared` (a main-actor static) so App Intents, entity
queries, and the indexer reach it outside the SwiftUI environment; `MultiScanApp.init()` forces its
creation first, then registers `AppRouter.shared` / `ProjectStore.shared` with `AppDependencyManager`.

**Under unit tests the container is in-memory** (`AppModelContainer.isRunningTests`, detected from the XCTest environment variables): the test bundle is hosted by the app, so the launch sequence runs — and the post-load maintenance, Spotlight triggers/reconcile, and the share-inbox drain are all skipped so a test run can never touch the user's real store, index, or pending shared imports.

### Integrity Validation & Self-Healing

Minor issues are auto-fixed without user intervention:

| Issue | Detection | Auto-Fix |
|-------|-----------|----------|
| `totalPages` mismatch | `document.totalPages != pages.count` | Recalculate from actual count |
| Page number gaps | Pages not numbered 1,2,3... | Renumber sequentially |
| Orphan pages | `page.document == nil` | Quarantine; delete only after 24 h still orphaned |

Critical issues require user action:
- Data from newer schema version → "Update Required" prompt

**`IntegrityIssue` carries a `PersistentIdentifier`, not a name.** Self-healing resolves the document with `context.model(for:)`. Project names are not unique — two devices both creating "Untitled" is routine with sync on — and the old name lookup (`fetchLimit = 1`) could apply one document's `totalPages` rewrite or full renumber to a different, healthy document sharing its name. Never reintroduce a name-based lookup here.

**⚠️ Orphan pages are quarantined, never deleted on sight** (`deleteQuarantinedOrphanPages`). CloudKit mirrors `Page` and `Document` as separate record types and "the iCloud servers don't guarantee atomic processing of relationship changes" — a page whose record arrives before its document's, or before the link is applied, is indistinguishable from a real orphan at launch. Deleting it there is unrecoverable *and* propagates to every device. Instead, each orphan's uuid and first-seen date go in UserDefaults (`multiScanOrphanPageQuarantine`); it's deleted only once it has stayed orphaned past `orphanQuarantineWindow` (24 h, or 0 when sync is off — no out-of-order delivery to wait for). Entries for reattached pages are pruned each pass, so intermittent orphaning never accumulates toward the deadline. Orphans without a uuid get one assigned here, since the uuid backfill runs *after* this pass.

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
- **Reset All Data**: Delete database and start fresh (with confirmation); the user relaunches afterwards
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
- **Per-editor undo manager on macOS.** `PageTextEditor.Coordinator.undoManager(for:)` returns `PageTextController.editorUndoManager`, so clearing typing history on page switch no longer wipes the window's page-reorder undo. ⌘Z goes to the text view when it has focus and to the window otherwise.
- **No per-keystroke copy.** While a view is attached, `PageTextController.currentText` reads the live `NSTextStorage`; the stored snapshot is refreshed only on detach/view swap. Statistics still read `.string` per keystroke (O(n), unavoidable without TextKit-level counting).
- `PageTextView.contentStorage` is the `NSTextStorage` (the attributed string), **not** the TextKit 2 `NSTextContentStorage` — the name predates 2.0 and is documented rather than churned.
- `importsGraphics` stays `false` / no image paste on iOS: arbitrary pasted images are not a supported attachment kind and would be dropped at save time.

### Inline Attachments (2.0)
Artwork captures and tables are `NSTextAttachment`s whose payload is a small file with a MultiScan UTType (declared in `Info.plist` → `UTExportedTypeDeclarations`): `co.jservices.multiscan.capture` (`.multiscancapture`, contents = `PageCapture.uuid`) and `co.jservices.multiscan.table` (`.multiscantable`, contents = `TextTableModel` JSON). RTFD restores attachments as plain `NSTextAttachment`s with a `fileWrapper`, so **identity lives in the file type + contents, never in a Swift subclass** (`InlineAttachments.kind(of:)`). Rendering: `NSTextAttachment.registerViewProviderClass(_:forFileType:)` at launch (`InlineAttachmentViewProviders.registerAll()` in `MultiScanApp.init`) → `CaptureAttachmentViewProvider` / `TableAttachmentViewProvider` (`NSTextAttachmentViewProvider`, `tracksTextAttachmentViewBounds = true`, bounds from `attachmentBounds(for:location:textContainer:proposedLineFragment:position:)`). Views draw from `CaptureImageStore.shared` (main-actor thumbnail cache keyed by uuid; `PageTextController` registers a page's captures on init) and refresh via `CaptureImageStore.didChangeNotification`. Clicking/tapping a capture shows a **native menu** (Mark as Draft / Recapture… / Remove) that dispatches to `CaptureImageStore.actionHandler` — the live controller — because anchoring a SwiftUI popover to a TextKit fragment is fragile. Why references and not pixels: `PageCapture.swift` header. **Plain-text mirrors**: `InlineAttachments.searchablePlainText(of:)` strips capture placeholders (U+FFFC) and flattens tables to tab-separated text; `TextStatistics` ignores U+FFFC. Export (`TextExporter.resolveAttachments`) swaps captures for real JPEG attachments (or `[Illustration]` notes). **Tables on the Mac are native `NSTextTable`s** (`TextTableRendering`, macOS only): `PageTextController` expands table attachments into `NSTextTable` paragraphs when a page loads — AppKit lays out the cells, the user edits cell text with normal undo — and `collapsingTables(in:)` turns them back into the attachment on save, so the stored page is the same cross-platform form; export/preview/Digest expand them too, so RTF carries real tables into Pages/Word/TextEdit. iOS/iPadOS have no text tables: there the attachment view shows the table read-only and export flattens it to tab-separated text. Cell contents are plain strings (in-cell formatting is dropped on save); adding/removing rows has no UI yet. **REVIEW**: confirm TextKit 2 renders `NSTextTable` on macOS 27 without falling back to TextKit 1 (`textLayoutManager` must stay non-nil); if not, skip the expansion in `PageTextController`. All page share/copy paths go through `TextExporter.exportableText(for:liveText:)`.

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

**One share sheet, and it is the only way text leaves the app.** There are no separate Copy / Save As… / Share buttons anywhere: the export panel, "Share Page Text…" (page context menu, iOS More menu), and the Digest all present the same sheet for a `RichText`.

`RichText` is a plain **Sendable value** — RTF (and RTFD, when the content has attachments) encoded eagerly at init, plus plain text and a `suggestedName`. It is **not `Transferable`** and nothing uses `ShareLink`: Transferable hands a destination the *first* representation it accepts, so it cannot give Messages text and Files a file from one item, and it named files after a UUID.

**What each destination gets** — text where text is what you'd paste, the file everywhere else:

| Destination | Receives |
|-------------|----------|
| Messages, Notes, Reminders, Copy (iOS), social posts | The text (attributed where the destination takes it) |
| Mail, Files / Save to Files, AirDrop, other apps | A file named after the project (`<name>.rtf`, or `.rtfd` when illustrations are embedded) |

- **iOS/iPadOS**: `UIActivityViewController` with an `UIActivityItemSource` (`ExportItemSource`) that answers per `activityType`; `LPLinkMetadata` gives the sheet's header the project's name.
- **macOS**: `NSSharingServicePicker` on the file URL. Its delegate swaps the text destinations (matched by title — a proposed `NSSharingService` identifies itself no other way) for stand-ins that perform the real service with the attributed string, and appends **Save As…** (an `NSSavePanel` named after the project — this is why the sandbox entitlement is read/write) and **Copy Text** (RTFD + RTF + plain text; the picker's own "Copy" below the divider copies the *file*).
- The file is written by `ExportFile` into a temp folder (`MultiScan Export <uuid>/`, so the file itself carries the project's name); folders older than an hour are removed. A flattened RTFD is un-flattened into a real package (`FileWrapper(serializedRepresentation:)`).
- **`ExportItemSource` is `nonisolated`**: the share sheet asks it for the item on a background queue, and a main-actor-isolated `@objc` method there traps in Swift's executor check (it crashed every iOS share until this was marked).
- Callers: `ExportShareButton(richText:label:)` (export panel), or a `Binding<ExportShareItem?>` + `.exportShareSheet(item:)` when the payload is built on demand — `PageMenuRequests.share(_:in:)` encodes a page's text **only when Share is chosen**. Never build a `RichText` in a view body or a menu's content: that is what made the thumbnail sidebar hang (see "Page Context Menu").
- `RichText.copyToPasteboard()` remains for the text panel's copy button and ⌘⇧C.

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
`@Observable` controller (main-actor by default), one per selected page, created on page switch by `ReviewView` and handed to `RichTextSidebar`. Programmatic edits work without an attached text view (the controller keeps the authoritative snapshot), which is what lets the compact "More" menu and Smart Cleanup edit through it:
- `init(page:)` decodes the page text once and normalizes it to the display font
- `attach(_:)` loads content into the platform text view (called by the representable; the view instance is reused across page switches, only the controller changes)
- `textDidChange()` (from the view delegate) refreshes the authoritative snapshot + live `wordCount`/`charCount`, schedules the debounced save
- `detach()` saves and severs the view link — **a late debounce can never read another page's storage**
- Formatting (`toggleBold/Italic/Underline/Strikethrough`): empty selection flips `typingAttributes`; otherwise applies platform font traits over the selected range
- `saveNow()` normalizes to the storage font, writes `page.attributedText`, and syncs the export cache entry
- `presentFindNavigator()` — find bar (macOS `performTextFinderAction`) / find navigator (iOS `UIFindInteraction`); the Edit ▸ Find… command reaches it through the `showFindNavigator` focused binding
- Exposed to menu commands via `FocusedValues.pageTextController`

### Undo
Typing undo is **native** to NSTextView/UITextView on both platforms (`allowsUndo` on macOS; automatic on iOS including shake-to-undo and three-finger swipe). Programmatic edits (formatting, Remove Line Breaks, Smart Cleanup, inserting/removing captures) register snapshot-based undo via `performEdit(actionName:_:)`, so they join the same stack. On macOS the stack is the controller's own `editorUndoManager` (2.0), so clearing it on page load leaves page-reorder undo intact. Undo history is cleared when a page loads (`attach`). macOS gained full undo in 2.0 (it had none before).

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
| `Page.visionTranscript: String?` (2.0) | Vision's plain transcript, kept even when a transformer engine wrote `richTextData`, so both reads survive side by side. |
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

Where an intent runs is declared with `supportedModes` (`IntentModes`). The boolean `openAppWhenRun` is **deprecated** — don't reintroduce it.

### Entities (`AppIntents/Entities/`)
- **`ProjectEntity`** (`IndexedEntity, Transferable`): `id` = `Document.uuid`; `@Property`s with Spotlight `indexingKey`s (`name → displayName`, `createdAt`, `lastModified`, `summary → contentDescription`); 200 px JPEG cover for the display representation; `attributeSet` adds keywords + `domainIdentifier = "project.<uuid>"`. Transferable exports RTF file / RTF data / UTF-8 text, fetched lazily via `ProjectStore.projectText` (the entity carries only metadata).
- **`PageEntity`** (same conformances): `id` = `Page.uuid`; `text → textContent` (from the stored column), 128 px thumbnail; Transferable exports RTF, plain text, and a JPEG of the page (rotation/adjustments applied via `PlatformImage.processedCGImage`).
- **`SyncableEntity` is declarative only.** It adds no requirements beyond `AppEntity`; its real purpose is to pair the entity with a `SyncableEntityIdentifier<LocalID, StableID>`. Both entities keep a bare `UUID` id on purpose — the uuids are CloudKit-synced so they're already stable across devices, and adopting the paired identifier would change the id's serialized form and break saved shortcuts + the Spotlight manifest. The conformance is kept to **document** that these ids cross devices. Don't "complete" it by switching to `SyncableEntityIdentifier`.
- **Queries** (`EntityQueries.swift`): `EntityQuery + EntityStringQuery + IndexedEntityQuery + EntityPropertyQuery` for both; `@Dependency var store: ProjectStore`. Reindex callbacks route to `SpotlightIndexer.reindex(...)` / `reindexAll()`.
  - `entities(for:)` is a **batch** resolve — `ProjectStore.projectEntities(uuids:)` / `pageEntities(uuids:)` issue one fetch for all identifiers. Never reintroduce a per-id loop.
  - `EntityPropertyQuery` powers the Shortcuts **Find Projects/Pages where…** action. The framework only *parses* the filter into `ProjectQueryFilter` / `PageQueryFilter`; `ProjectStore` executes it, honoring `mode`, `sortedBy`, and `limit`. A full-text page term is pushed down into the `FetchDescriptor` (the unbounded case); the rest are field checks in memory. `EnumerableEntityQuery` is deliberately **not** used — it would materialize every page.
  - `properties` / `sortingOptions` must be `nonisolated(unsafe) static let … = QueryProperties { … }`. The metadata extractor requires that literal declaration shape (a computed getter fails extraction), and the builder types aren't `Sendable`.
- Entities are Sendable value snapshots built inside `ProjectStore` (a `@ModelActor`); `@Model` objects never leave it.

### Errors
Every error type that can escape into an intent — `CreateProjectIntent.CreateProjectError`, `ProjectStoreError`, `RichTextExportError` — conforms to **`CustomLocalizedStringResourceConvertible`**. The framework routes thrown errors by *type* and keys on that protocol; `LocalizedError` alone shows the user a generic "something went wrong".

### Intents (`AppIntents/Intents/`)
| Intent | Schema / protocol | Notes |
|--------|-------------------|-------|
| `SearchProjectsIntent` | `@AppIntent(schema: .system.searchInApp)`, `ShowInAppSearchResultsIntent` | `router.showSearch(term)` → Home with the search field presented. (`.system.search` is deprecated in 27.) |
| `OpenProjectIntent` | `@AppIntent(schema: .system.open)`, `OpenIntent` | Spotlight uses it to open project results. |
| `OpenPageIntent` | `OpenIntent` | Opens the project at a page; Spotlight uses it for page results. |
| `CreateProjectIntent` | `LongRunningIntent, CancellableIntent` | "Scan New Project": `[IntentFile]` (images/PDF) → `ProjectImportPipeline` → returns `ProjectEntity`; reports per-page `progress`. Staging the incoming files runs through the nonisolated `stageFiles(_:in:)` so the copy/write loop doesn't block the main actor. |
| `GetProjectTextIntent` | `AppIntent` | Plain text via `ProjectStore.projectText` (RTF comes from Transferable). |
| `DeleteProjectIntent` | `DeleteIntent` | `requestConfirmation` then `ProjectMaintenance.deleteProjects` on the main context. |

`MultiScanShortcuts` (`AppShortcutsProvider`) exposes Search / Open / Scan phrases; phrases are localized in `AppShortcuts.xcstrings`. Call `MultiScanShortcuts.updateAppShortcutParameters()` after creating, renaming, or deleting projects (already done in the pipeline, `DocumentCard`, `HomeView`, `DeleteProjectIntent`). Keep the phrase set small and distinct — near-duplicate wordings *degrade* Siri's match accuracy, since the system already does flexible matching.

### Donation
App Intents does **not** auto-donate actions taken in the app's own UI — the system only donates intents it ran itself. `DocumentCard.openProject()` donates `OpenProjectIntent` after an open so Siri Suggestions and Spotlight prediction learn the pattern. `ProjectMaintenance.deleteDonations(forProjects:)` prunes donations when a project is deleted (called from both `deleteProjects` and `HomeView.deleteDocument`) — the system never prunes them itself, and stale donations degrade prediction. In-app *creation* is deliberately not donated: a `CreateProjectIntent` carries `[IntentFile]`, which a file-picker import can't reproduce, so the donation would be unreplayable.

The `.system` domain has **no entity schemas**, so the entities are plain `AppEntity` types. `@AssistantIntent`/`@AssistantEntity` are deprecated — use `@AppIntent(schema:)` / `@AppEntity(schema:)`.

### Onscreen awareness
`DocumentCard` annotates itself with `.appEntityIdentifier(ProjectEntity)`, and both review views annotate the viewer with the current `PageEntity`, so Siri / Apple Intelligence can resolve "this project" / "this page".

### Deep links: `AppRouter` (`Services/AppRouter.swift`)
`@Observable`, one per process, injected via `.environment(AppRouter.shared)` and registered with `AppDependencyManager`. `open(project:page:)` sets an `OpenRequest`; `ContentView` switches `selectedDocument` by uuid; `ReviewView` consumes the page number (`goToPage`) once it shows that project. `showSearch(term)` sets `wantsHome` + `searchText` + `isSearchPresented`. macOS multi-window: every window observes the router; the one showing the target navigates (accepted limitation).

### Spotlight indexing: `SpotlightIndexer` (`Services/SpotlightIndexer.swift`)
- Named index `CSSearchableIndex(name: "MultiScan")`; entities donated with `indexAppEntities`, removed with `deleteAppEntities(identifiedBy:ofType:)`.
- **Reconcile, don't hook**: no write site calls the indexer. A local manifest (`Application Support/MultiScan/spotlight-manifest.plist`, uuid → fingerprint string) is diffed against `ProjectStore.fingerprints()`; changed rows are re-donated (projects in one batch, pages in batches of 200, manifest saved after each batch), missing rows deleted first. Page fingerprints include the project name (page results show it as subtitle).
- Triggers: `ModelContext.didSave`, `.NSPersistentStoreRemoteChange`, `scenePhase == .active`, and post-launch backfill — all debounced 2 s; one pass at a time with a "run again" flag. The remote-change observer is the indexer's only Core Data API (SwiftData has no public equivalent) — intentional, keep it.
- No in-app on/off setting: users control MultiScan in Spotlight through the system's own Settings (Siri & Search / Spotlight). Don't add one.
- `ProjectStore` builds entities off the main actor; page thumbnails are downscaled to 128 px JPEG at index time (project cover 200 px) to keep the index small.

### App-wide search UI (`HomeView` + `Views/SearchResultsView.swift`)
- `.searchable(text:isPresented:)` bound to the router. Placement via `DefaultToolbarItem(kind: .search, placement:)`: `.primaryAction` declared *before* the `+` item on macOS and iPad (search sits to its left); `.bottomBar` on iPhone (compact width).
- While a query is present, `SearchResultsView` replaces the grid: `ProjectStore.search(term:)` (debounced 250 ms; `#Predicate` on `Document.name` and `Page.plainText`) returns Sendable hits with ±60-char snippets; matches are bolded; tapping routes through `AppRouter.open(project:page:)`.
- The per-document filters in `ThumbnailSidebar`, `SlideGridView`, and `NavigationState` still use `page.plainText` — now the stored column, so they no longer decode RTF per keystroke.

### Import pipeline (`Services/ProjectImportPipeline.swift`)
`@Observable` singleton (main actor) owning the in-flight state (`activities` — one `ImportActivity` per project being imported into — `progress`, `pendingProjects`, `notices`, `engineRequest`) and the whole input path: `prepare(urls:toleratingFailures:onEstimate:)` holds security-scoped access to the picked items, scans files/folders on the cooperative pool (`@concurrent scan` — reads images, notes PDFs and their page counts, sorts **everything by filename as one list** so a PDF's pages sit where its name puts it among the images, names the project after a single picked folder), then renders PDFs via `PDFImportService` (a PDF that can't be read throws by default; with `toleratingFailures` it is left out and listed in `PreparedImport.failures`); `loadPhotos(_:)` loads Photos picker items; `createProject(named:images:allowsAutomaticTitle:engine:onPageProgress:)` and `addPages(to:images:insertAfter:in:engine:)` put the pages into the project *pending* and read them one at a time — see "Importing while the project is open" for the stages, the activity, the engine choice, and resuming. Both return when the last page has been read (`createProject` returns the project `uuid`, discarding the project if nothing could be read). `HomeView`, `ReviewView`, `SharedImportCoordinator`, and `CreateProjectIntent` all use it, so every import shows the same progress card.

**Home's import queue** (`importProjects(from:)`, `importProject(fromPhotos:)`) — what the file picker, a drop, or the Photos picker hands Home:
- **How many projects** (`ImportPlan`, built by the `@concurrent` `plan(for:)` from file metadata only): every PDF picked or dropped *directly* is its own project, in filename order; all images and folders in the selection go into one project together. **A folder stays whole** — PDFs inside it are pages of the folder's project, not projects of their own. Photos picker selections are always one project.
- **Names**: a PDF's project is named after its file. When that name is generic (`isGenericFileName`: "Scan 0001", "IMG_2231", "Document (3)", a bare timestamp) `allowsAutomaticTitle` is still passed, so the on-device model may replace it. The combined project keeps the old rule (single folder → its name; otherwise the date placeholder + auto title).
- **One at a time** (`queueTail`): recognition reports through the single `progress`, and a PDF render is sized to the memory there is. Each project without a `Document` yet is a `PendingProject`; Home shows one `NewProjectPlaceholderCard` per entry (named, for a PDF), newest first so a real card appears where its placeholder was. The "+" menu stays enabled while the queue runs — a second import just joins it.
- **Notices never hold the queue up.** An unsupported file (only ones picked or dropped directly — stray files inside a folder are skipped silently) or a PDF that won't open becomes an `ImportNotice`; `HomeView` shows them one at a time (the oldest of `notices` → its own `presentedNotice` state; `acknowledge(_:)` on dismissal) and presents the next only ~0.4 s after the previous alert was dismissed; the remaining files keep importing behind the alert. **Don't bind the alert straight to `notices.first`** — that showed the first notice and silently dropped the second (seen in the simulator). A notice posted while a project is open waits until Home is back on screen.
- **Drops** go through `DroppedFiles.load(from:)`, which reads *every* item provider (the old handler took the first). A provider with a file URL is used in place — the only shape that can carry an unsupported file; one that carries contents only (Files/Photos on iPadOS) is copied into a temporary directory that `cleanUp()` removes after the import. The iPadOS content-only path is **not yet verified on a device**.
- `SharedImportCoordinator` and `CreateProjectIntent` still call `prepare` + `createProject` directly: a share-sheet batch or an intent run is one project by definition.

### Share sheet (`MultiScanShare/` + `Shared/`)
The system share sheet has **no App Intents entry point** (checked against the 27 SDK — the Share Extension template is still `com.apple.share-services` with a view-controller principal class). So `MultiScanShare` is one multiplatform app-extension target (iOS, iPadOS, macOS), embedded in the app:
- **Flow: flash, then the app takes over.** There is nothing to confirm. `ShareView` shows a progress bar while `ShareModel` stages the files, then the extension opens MultiScan and completes the request. The activation rule in `MultiScanShare/Info.plist` accepts items with at least one image or PDF attachment.
- **The extension only stages files; it never runs OCR or opens the store** (extension memory limit; the store lives in the app's container). Each attachment is received as a file via `Transferable` (`FileRepresentation`, so large PDFs are copied, not loaded) and written to `SharedImportInbox` — `Shared/SharedImportInbox.swift`, compiled into both targets — inside the App Group container `group.co.jservices.MultiScan`. Batches are written as `<uuid>.staging` and renamed on commit.
- **Opening the app** (`ShareViewController`, the only AppKit/UIKit in the target): macOS uses `NSWorkspace.openApplication(at:)` on the containing bundle. iOS has no supported API, so it walks the responder chain to the extension's `UIApplication` and calls the public `open(_:options:completionHandler:)` with `jservicesmultiscan://shared-import` (scheme declared in the app's `Info.plist`, handled by `ContentView.onOpenURL`). That is deliberate dirty work — the same thing other apps' share extensions do — and it degrades to an "Open MultiScan to start scanning" message if it ever returns `false`.
- `SharedImportCoordinator` (app) drains the inbox through `ProjectImportPipeline`, the same path as Home and `CreateProjectIntent`. Triggers: `ContentView`'s `.task` (launch), `scenePhase == .active`, `onOpenURL`, and a Darwin notification the extension posts (app already active).
- **⚠️ A batch is attempted at most once.** `claim` renames it to `<uuid>.importing` before the import starts; a batch still claimed at the next launch means the previous run died importing it, and it is discarded with an alert. Never go back to retrying — an import that kills the app (it happened: a PDF exhausting memory) would then crash every launch.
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
3. Thumbnails (`ThumbnailSidebar`, `SlideGridView`) are `PageThumbnailImage`: the stored thumbnail is decoded **off the main actor** (`ThumbnailCache.decode`) and kept in `ThumbnailCache.shared` (an `NSCache` keyed by page + byte count), then shown with the page's rotation as an image orientation and SwiftUI `.contrast()`/`.brightness()`. Don't go back to decoding in `body` — every scroll step decoded a JPEG/HEIC on the main thread

## Zoomable Image Viewer (`Views/ZoomableImageView.swift`)

Platform-native zoom/pan built on scroll-view **subclasses** (`MacZoomableScrollView: NSScrollView`, `IOSZoomableScrollView: UIScrollView`), hosted by thin representables. Design rules:

- **All fit-to-window logic runs synchronously in the platform layout pass** (`setFrameSize`/`layout` on macOS, `layoutSubviews` on iOS). Sidebar/inspector/window resizes re-fit frame-by-frame during the animation — no NotificationCenter frame observers, no async races. The fit invariant: at fit → stay at fit through resizes; zoomed in → preserve absolute zoom, re-clamp to new limits. Nothing ever touches magnification mid-gesture (gestures don't change the viewport).
- **Zoom commands flow through `ImageZoomController`** (`@Observable`, one per `ImageViewer`): the scroll view registers as its `ImageZoomTarget`; on-screen buttons and accessibility actions call it directly; menu bar/⌘+/⌘−/⌘0 reach it via `FocusedValues.imageZoomController` (scene-scoped, so multiple windows don't cross-zoom). The old global zoom notifications are gone.
- **Zoom level reporting** goes controller-ward (`reportZoomLevel`, relative to fit, 1.0 = fit) — never through a SwiftUI `Binding`, which previously re-entered `updateNSView` and caused zoom resets.
- **Bounce/elasticity**: iOS `bouncesZoom` + `alwaysBounceVertical/Horizontal`; macOS scroll elasticity `.allowed`, `usesPredominantAxisScrolling = false` (free 2D pan), native pinch rubber-banding (no mid-gesture clamps).
- **Conventions**: double-tap (iOS) / double-click (macOS) toggles fit ↔ 2.5× fit at the pointer; ⌘+scroll wheel zooms at the cursor (macOS); smart magnify is native NSScrollView behavior. `maximumZoomScale = max(fit × 10, 1.0)`.
- **Safe-area insets** from SwiftUI (`GeometryReader` + `.ignoresSafeArea()`) are applied as content insets so the image renders behind the glass toolbar panels but fits/centers within the visible area. macOS `CenteringClipView` converts point-space insets into document space (divide by magnification) before centering — don't "simplify" that division away.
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

**Fold state** (`NavigationState.collapsedChapters`, keyed by the section's first page) is session UI state shared by the sidebar and the grid. It follows a chapter whose first page changes, `revealCurrentPage()` unfolds the chapter holding the current page, and a page moved into a folded chapter unfolds it. Headers are `ChapterDisclosureHeader` — a `DisclosureGroup` used **for its label only**; the pages stay direct children of the lazy stack's `Section` so they remain lazy and reorderable. Headers scroll with the list (not pinned).

### Undo (⌘Z / ⇧⌘Z)
- ReviewView wires the environment `\.undoManager` into `NavigationState.undoManager` (weak)
- `setPageOrder` registers an inverse action capturing only Sendable values — the page order as `PersistentIdentifier`s and the chapter marks as `[PersistentIdentifier: ChapterMark]` — so undo restores **both**; undo/redo resolve pages by ID at fire time and no-op if pages were added/deleted since
- Action names: "Move Page Up/Down", "Reorder Pages" (localized)
- Reorder undo lives on the window's undo manager; the macOS text editor has its own (`PageTextController.editorUndoManager`), so clearing typing history when a page loads leaves reorder history intact — it survives both reorders and page navigation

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
6. Navigate to adjacent page if deleted page was current

**The storage figure is adjusted, never recounted**: `deletePage` subtracts `Page.storageBytes` (+ the scan, + the cache's shrinkage) with `Document.adjustStorageSize(by:)`. `Document.recalculateStorageSize()` reads *every page's full-size image* from external storage on the calling actor — it used to run after every deletion, separation, rejoin, and capture change, which froze large projects. It is now only for operations that touch every image anyway (Optimize Images). Deletion is refused while the project is importing (`isStructureLocked`).

`NavigationState.deletePage` also keeps three things intact: a printed-numbering range anchored to the page moves to its successor (`PageNumbering.pageWillBeDeleted`), a chapter mark on it moves to its successor, and a `SharedScan` is deleted once its last reader is.

### Safeguards
- Confirmation dialog required before deletion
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
| **Scan ▸** (`PageScanMenu`) | File name and "Recognized by …" (labels), Separate into Two Pages… / Rejoin Separated Pages…, View Original Scan…, Recognize Text Again…, Restore Apple Vision Text… |
| **Adjust ▸** (`PageAdjustMenu`) | Rotate Clockwise / Counterclockwise, Increase Contrast, Increase Black Point |
| **Reordering** | Move Page Up, Move Page Down |
| **Insert** (iOS only) | Insert Pages Before / After → From Photos… / From Files… |
| **Delete** | Delete Page… (with confirmation) |

"Adjust" has no ellipsis: a submenu title opens nothing that needs more input (HIG). **Capture Artwork… is not in this menu** — it is in Edit (⌘⇧A), the viewer's own context menu, and the iOS More menu. The menu bar's Edit/Image menus are unchanged and identical on macOS and iPadOS; the iOS More menu's **Page** section uses the same `PageNumberMenu` / `PageScanMenu` / `PageAdjustMenu`.

**⚠️ Two rules that keep the page lists fast — both were measured hangs:**
- **The menu's content is a `View` type (`PageContextMenuItems`), not inline builder code.** `contextMenu { … }` evaluates its builder for every cell as the cell is created; a view's `body` runs only when the menu opens. The old inline menu built a `ShareLink(item: RichText(TextExporter.exportableText(for: page)))` per cell — decoding and re-encoding each visible page's RTF from external storage on the main thread while scrolling (measured: 11 exports and ~300 label resolutions just opening a 180-page project; now 0).
- **Dialogs live at list level, not per cell.** A cell's menu only records a request in `PageMenuRequests` (`pageToDelete`, `chapterPage`, `printedNumberPage`, `shareItem`); the list applies `.pageMenuDialogs(_:navigationState:)` once. Hundreds of cells each carrying four alert modifiers was the other half of the scrolling cost.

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

The per-page Smart Separate commands are a submenu of Edit; the page context menu and the iOS More menu list the same items inline (`PageScanMenuItems` = both item groups, flat). File has **Smart Separate Pages…** (whole project), on its own next to Page Numbering…; View has **Read in Digest** (⌘⇧D), the Digest's only entry point on the Mac.

### Edit Menu (page operations)
| Command | Shortcut |
|---------|----------|
| Mark Chapter Start… / Edit Chapter Title… | ⌘⌥B |
| Capture Artwork… | ⌘⇧A |
| **Smart Separate ▸** Separate into Two Pages… / Rejoin Separated Pages…, View Original Scan… | (current page; a submenu — `SmartSeparateMenuItems`) |
| Recognize Text Again… / Restore Apple Vision Text… | (current page; `PageRecognitionMenuItems`) |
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
| Scan separated into two pages | `insertEntries()` | `PageSeparationService` |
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
@concurrent static func renderPDF(at url: URL, dpi: CGFloat = 300) async throws -> [(data: Data, fileName: String)]
```
HEIC encoding goes through `PlatformImage.encode(_:as:quality:)`, like every other encode in the app.

### Rendering Details
- **Resolution**: 300 DPI (letter-size page ≈ 2550×3300 pixels)
- **Output Format**: Always HEIC at 0.8 quality (regardless of "optimize images" setting)
- **Parallel Processing**: Uses `TaskGroup` with concurrency limited to CPU core count (max 6)
- **Memory Management**: `autoreleasepool` around each page render
- **Thread Safety**: `SendablePDFDocument` wrapper for Swift 6 concurrency compliance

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
`HomeView` hands picked or dropped URLs to `pipeline.importProjects(from:)` and Photos selections to `pipeline.importProject(fromPhotos:)`; the pipeline's queue does the rest (`prepare`, then `createProject`, per project — see "Home's import queue"). **Several PDFs picked or dropped together become several projects.** `prepare` + `createProject`/`addPages` also back `ReviewView`'s append/insert (where PDFs become pages of the open project), the share-sheet drain, and `CreateProjectIntent`.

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
`OCREngineKind`: `.vision` (default; the only option in Release builds), `.coreAI` (an exported `.aimodel` folder loaded via `CoreAILanguageModel(resourcesAt:)` into a Foundation Models `LanguageModelSession`, prompted with `Attachment(image, orientation:)` — compiled only under `#if canImport(CoreAILanguageModels)`, i.e. once the `apple/coreai-models` package is added; otherwise `CoreAIUnavailableTranscriber` throws and the page falls back to Vision), `.modelServer` (macOS only: any server speaking the OpenAI chat-completions dialect — `ModelServerPreset` fills in LM Studio's or Ollama's default address, "Other" takes any URL; optional API key kept in the keychain via `ModelServerCredentialStore`). Transformer engines return **markdown**; `MarkdownTranscriptConverter` (Foundation's `AttributedString(markdown:)` with `.full` syntax → runs grouped by `presentationIntent`) produces the stored attributed string: headings → `PageTextStyle.headingFont`, lists → `• ` / `1. ` prefixes, tables → `TextTableModel` attachments. Failures/timeouts (`ModelTranscriber.withTimeout`) fall back to Vision's transcript and record `vision(fallback: …)` in `Page.ocrEngine`. The engine is decided **once per import** (`EngineChoice`: the configured engine, or the user's answer when "Always ask which model to use" is on) and recorded in the import's journal entry so a resumed import reads with the same one. The picker lives in Settings ▸ **OCR Engine (DEBUG only)**; downloadable models (Background Assets) are out of scope.

**The model-server client (`ModelServerTranscriber`, one per import)** — what makes it work and keep working:
- **Sandbox + ATS.** It needs App Sandbox ▸ Outgoing Connections (Debug-only build setting, see "Key Implementation Details") and `NSAllowsLocalNetworking`. Without the first, every request failed inside the sandbox — that was the state before.
- **⚠️ MultiScan finds or loads the model itself; it never leaves that to the request** (`ModelServerCatalog.swift`). The OpenAI dialect has no notion of loading: ask LM Studio for a model that isn't in memory and it loads it with *LM Studio's* default context (8,192 tokens), whatever the person last picked in its load dialog, and unloads it after an idle hour. That was the "MultiScan sets a low context limit" report — MultiScan never sent a context size at all. Now, before the first page, `ModelServerAPI.catalog` asks LM Studio's own API (`GET /api/v1/models`: loaded instances with their context, vision, reasoning options) and `ModelServerCatalog.plan(for:)` decides: **a loaded model is used as it is, with the context it was loaded with; one that isn't is loaded by MultiScan** (`POST /api/v1/models/load`) with Settings ▸ Context length (default 16,384; empty = the server's default). Requests name the loaded *instance*. **Loading a model that is already loaded makes a second copy in memory ("model:2") — only load from a plan that found none.** The import never unloads or reloads; only the Settings buttons (Load Model Now / Reload with This Context Length / Unload) do. Servers without that API (Ollama, llama.cpp…) get the plain `/v1/models` list and set their own context.
- **Reasoning is off unless Settings turns it on** (`reasoning_effort: "none"` — the form LM Studio honors; `reasoning: "off"` is ignored there). Measured with Gemma 4 on one page: default reasoning spent 2,498 of 2,500 tokens thinking and returned no text, and a real import ran six minutes a page; with it off, 31 s. Not sent to a model LM Studio says can't switch it off. `reasoning_content` / `reasoning` deltas are counted, never kept.
- **Streaming** (`stream: true`, server-sent events assembled by `collect` into a `Completion`: text, reasoning length, `finish_reason`, token usage). A buffered response leaves the connection silent while the model works and trips `URLSession`'s idle timeout long before the per-page deadline. A server that ignores `stream` and returns one JSON document is handled.
- **One deadline**: `withTimeout` (the "timeout per page" setting) bounds the exchange, a first-page model load included; the request's idle timeout sits just above it.
- **A cut-off answer is never stored.** `max_tokens` is Settings ▸ Output limit (default 8,192; empty = none). `finish_reason: "length"` — the limit or the context window — throws `outputLimitReached`, so the page keeps Vision's complete text and `Page.ocrEngine` says why. Don't "keep what there is": half a page that looks whole is the worse result.
- **Loops are stopped when they start**: `ModelTranscriber.endsInRepetitionLoop` (the last 2,000 bytes are one unit of ≤ 400 bytes repeated) abandons the stream, which stops the model, instead of letting it write to its limit. Deliberately hard to trigger; tested against prose, tables, dot leaders, and a paragraph that honestly repeats.
- **`reasoning_effort` and `stream_options` are optional extras**: a server that answers 400 gets the request again without them, and the rest of the import uses that form.
- **`ModelTranscriber.cleanedTranscript`** drops a reasoning model's `<think>…</think>` and a code fence around the *whole* answer (fences inside the page are content).
- **Errors people can act on** ("Couldn't reach the model server at … Is it running?", the server's own error message, "The model spent its whole output limit thinking…").
- **`GuardedTranscriber`** (circuit breaker, one per import): after three consecutive failures the rest of the import skips the model and keeps Vision's text, instead of timing out on every remaining page.
- **Settings ▸ OCR Engine ▸ Model options**: the selected model's status ("Loaded with a context of 16,384 tokens" / "Not loaded"), context length, the load buttons (LM Studio only), output limit, page image size (longest side sent to the model, default 2,048 px), and "Let the model think before answering". The model picker and the "which model?" alert list only models that can read a page (`transcriptionModels`: no embedding models, none LM Studio says are text-only), loaded ones first.
- **Checking it for real**: the client logs each page under `co.jservices.MultiScan` / `ModelTranscriber` (seconds, finish reason, prompt/answer/reasoning tokens); LM Studio logs every request in `~/.lmstudio/server-logs/`.

**Reading a page again** (`PageRecognitionService`, page context menu / Edit menu / More menu): **Recognize Text Again…** re-reads the page the way it is displayed (its region of the scan, turned by its rotation) with the configured engine — also the fix for a scan that was imported sideways; **Restore Apple Vision Text…** (shown only when a model wrote the text) puts `visionTranscript` back. Both replace the page's text after a confirmation, keep the page's captures (their references are re-appended), and make `ReviewView` rebuild the editor with `reloadTextController(discardingEdits: true)` — `detach()` would save the editor's old text back over the new.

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

## Chapters, Printed Page Numbers, Auto Titles, Digest (2.0)

- **Chapters** — `Page.sectionTitle` marks a chapter start; `ChapterSections.sections(for:)` turns the (filtered) page list into sections for `ThumbnailSidebar` and `SlideGridView` (collapsible `ChapterDisclosureHeader`s — see "Page Reordering" for the container semantics and fold state), `TextExporter` emits headings, `DigestComposer` too, and a "Chapters" accessibility rotor exists. Editing is **by hand**: `ChapterMenuItems` + the shared `chapterTitleEditor` alert (page context menu, iPhone More menu, Edit ▸ Mark Chapter Start… ⌘⌥B).
  **⏸ Automatic chapter detection is on hold.** `ChapterDetector`'s heuristic implementation (explicit chapter lines, running-header runs from Smart Cleanup's analysis, Vision titles) is commented out in `ChapterDetector.swift`, with its tests, and nothing calls it: no post-import pass, no "Detect chapters" setting (`DefaultsKey.autoDetectChapters` is commented out), no "Detect Chapters" command. The feature is meant to return built on the on-device foundation model. `Page.sectionTitleIsAutomatic` stays in the schema for that; `ChapterDetector.cleanedTitle` stays live because `ProjectTitleSuggester` uses it. Don't re-enable the heuristics piecemeal.
- **Printed page numbers** — the plan is stored on `Document.printedNumberingData` as `PrintedNumberingPlan`: ranges **anchored to the page they start on** (`Page.uuid`), because "this page is printed 1" is a fact about the page. Position-based anchors (the first implementation) shifted every label whenever a page was inserted, deleted, reordered, or separated. A range may instead have no anchor = "from the first page of the project, whichever it is" (front matter; a range on page 1 counting from 1). Labels are computed from the plan *resolved* against the current order (`ResolvedPrintedNumbering` — also the form `PageNumberingSettingsView` edits, since the sheet talks in project page numbers; Save re-anchors with `anchored(to:)`). A range whose anchor page is missing (not synced yet) is skipped, not deleted. Deleting an anchor page hands the range to its successor (`PageNumbering.pageWillBeDeleted`). `Page.printedPageLabel` resolves the whole plan per call — lists ask `Document.printedPageLabels()` once per body instead. **Unnumbered pages** (`PrintedNumberingPlan.unnumberedPageIDs`, by `Page.uuid`): a plate or blank the count steps over — 12, [unnumbered], 13 — which keeps its place in the sidebar and goes by "Import Page N of M". Quick edits from a page's menu go through `PageNumbering.startNumbering(at:style:)`, `setPrintedLabel(_:for:)` (digits → Arabic, a Roman numeral → Roman), and `setUnnumbered(_:page:)` (which turns numbering on from the first page if the project has none); the sheet carries unnumbered pages through Save and can clear them. A page's label **replaces** its project number wherever the page is named (sidebar, grid, text panel header, menus, export separators — see `PageDisplayLabel` under "Page Context Menu"); capture reminders keep both. The sheet (File ▸ Page Numbering…, iPhone/iPad More menu) shows the two-range common case — front matter style + "project page N is printed page M" — and hides **Additional numbering ranges** (appendix restarting at 1, unnumbered plates) behind a collapsed `DisclosureGroup`, deliberately, because restarting numbering is a confusing idea for most physical documents.
- **Auto titles** — `ProjectTitleSuggester`: builds a compact dossier (first/second/last page leading lines, Vision titles, repeated headers, chapter titles as negatives, filename) → `SystemLanguageModel` guided generation (`@Generable TitleSuggestion { title, confidence }`, greedy) → renames when confidence ≥ 55 and the name is still the placeholder. Only on **new imports whose name was the date placeholder** (`createProject(..., allowsAutomaticTitle:)` — Home/Photos: true; picked folder, share-sheet title, intent name: false). Gated by `DefaultsKey.autoTitleProjects` (default on) and `SystemLanguageModel.default.availability`. Sets `Document.isAutoTitled`; a manual rename clears it. **It never holds up the app:** the project is usable under its date name as soon as the import ends, and `suggestAndApply` runs in a `.utility` task. Only `evidence(for:)` (stored columns + one blob read) and the final three-field write touch the main actor; the cache decode, the running-header analysis, the session, and generation are `@concurrent`. Only the project's `uuid` is held across the wait — afterwards the project is re-fetched (it may be gone). There is a 180 s deadline. **Why this is spelled out:** the header analysis used to run synchronously on the main actor (a `nonisolated async` function runs on its caller's actor here) and its grouping step was quadratic with a full edit-distance per pair — a long project froze the app for tens of minutes. The grouping now uses `TextManipulationService.BoundedEditDistance` (same result, stops early), which also makes Smart Cleanup's own analysis practical on book-length projects.
- **Digest** — `DigestView` (sheet / full-screen cover) composes the whole project into one continuous text off the main actor (`DigestComposer.compose`, from `TextExporter.snapshots`): pages joined with a single space only when neither side supplies whitespace (compile-time only, never written back), chapter headings, optional page markers, captures rendered by the same view providers, tables flattened. `DigestSettings` (UserDefaults JSON) holds theme (`DigestTheme`: system/paper/sepia/night/high contrast), font (`DigestFontChoice`), size, kerning, line-height multiple. `ThemedRichTextView` is a `RichTextPreview` variant that does not stamp the label color. Entry points: View ▸ Read in Digest (⌘⇧D) in the menu bar — the only one on the Mac — and the low-priority toolbar button on iOS/iPadOS (see "ReviewView: one view, two layouts, one toolbar").
- **Artwork capture** — `ArtworkCaptureSession` (Identifiable, `@Observable`) → `ArtworkCaptureView` (fitted page image + draggable/resizable rectangle in normalized upper-left coordinates, draft toggle) → `CaptureService.crop` (`@concurrent`) + `CaptureService.store` → `PageTextController.insertCapture` (live editor, undoable) or `CaptureService.appendAttachmentToStoredText` (other pages). Entry points: viewer right-click / long-press "Capture Artwork Here…" (`ZoomableImageView.onCaptureArtwork`, point normalized in the platform scroll view), Edit ▸ Capture Artwork… (⌘⇧A), page context menus, iPhone More menu, and "Recapture…" from an existing capture's menu (`PageTextController.onRecaptureRequested`). `ReviewView` owns the session and presents it as a sheet (regular) or full-screen cover (compact). A capture's rectangle is relative to the page *as displayed* — for a separated page, its half.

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
- `Views/RichTextSidebar.swift`: the Smart Cleanup pane (macOS/iPad); `ReviewView.moreMenu` shows the same options on iPhone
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

On iPhone, the sidebar's panes are hidden (`hideBottomPanels`); Smart Cleanup instead lives in `ReviewView`'s "More" menu and is always active there.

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
- Only runs when the Smart Cleanup pane is visible (macOS/iPad); always runs on iPhone (More menu)
- After a cleanup action, re-analyzes immediately (no 3s delay)
- Analysis runs **off the MainActor**: the raw cache `Data` and page fingerprints go to the `@concurrent` `SmartCleanupModel.computeOptions`, which decodes via the nonisolated `TextExportCacheService.decodeCache(from:)`; only the resulting options come back to the main actor.

### Removal Behavior

**Page numbers** (first/last line and consecutive): Token-level removal via `removePageNumberToken()`.
- Removes only the number text (≤ 5 chars) + adjacent whitespace, NOT the entire line
- Prefers removing preceding whitespace; falls back to following whitespace
- If the remaining line content is empty, collapses the entire line (including newline)
- Example: `"Chapter 1    42"` → removes `"    42"` → leaves `"Chapter 1"`
- Example: standalone `"42"` → line empty → collapses line

**Section headers**: Full line removal via `removeLine()`.
- Removes the entire line containing the header text (including newline)
- Supports `stripNumbers: true` for matching mixed header+number lines

Both compute a removal range on plain text (`removalRange(forPageNumberToken:in:)` / `lineRemovalRange(matching:in:stripNumbers:)`) and delete it from an `NSMutableAttributedString` — formatting on surrounding text is preserved automatically (`removePageNumberToken(_:in:)` / `removeLine(matching:in:stripNumbers:)`, both in place).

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

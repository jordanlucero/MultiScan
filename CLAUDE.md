# MultiScan

A SwiftUI and SwiftData app for macOS, iOS and iPadOS that imports scans and PDFs, reads their text, and lets people review, edit and export it.

## Where the explanations are

In the code. Most files open with a comment that says how the feature works, why it is built that way and what was tried before, so read that comment before changing a file. When you learn something the next change will need, write it there, beside the code it is about, and not in this file.

## Working here

- This is a one-person project with one working tree, worked on directly in `main`, usually with a lot of uncommitted work in it. Don't make branches, worktrees or pull requests unless asked, and don't stash, reset or check out files over changes: git has no copy of them.
- The app requires version 27 of each system and uses what is new there. Look those APIs up with `DocumentationSearch`, and try an unfamiliar one with `RunCodeSnippet`, before building on them.
- `MultiScan`, `MultiScanShare`, `MultiScanTests` and `Shared` are synced folders: any file put in them becomes part of a target. Notes and scripts go elsewhere.
- The Mac app's behavior is the reference and iOS adapts around it. Differences between systems are `#if os(…)`; differences between size classes are decided at runtime inside one view.

## Building and testing

Use the Xcode MCP server: `BuildProject`, `RunSomeTests` or `RunAllTests`, and `RenderPreview`. Build for iOS as well as the Mac when a change touches an `#if os(…)`. If the server isn't connected:

```bash
xcodebuild -scheme MultiScan -destination 'platform=macOS' test
```

The tests run inside the app, which then opens an in-memory store. Add a test with any change to the text algorithms, the export cache, or page order and navigation, because mistakes there corrupt a project without anyone noticing.

## Rules the compiler won't catch

These concern code anywhere in the app, so you may not have opened the file that explains them.

- A stored property needs a default value and a relationship must be optional, or CloudKit refuses the model. Only add properties: other devices and older builds go on using the ones that exist. `SchemaVersioning.swift` says when the version goes up.
- A new property that holds a page's words, as a `String` or inside `Data` (a layout, a picture of the page), is marked `.allowsCloudEncryption` from the start and never indexed. CloudKit can't encrypt a field later, and rejects an index on an encrypted one. `.externalStorage` doesn't make up for it: in iCloud, small values are ordinary readable fields.
- Read a page's picture through `Page.imageSource`. A page made by Smart Separate has no `imageData` of its own and would show nothing, or, cut at a slant, has one that `imageCrop` must not be applied to (`Page.isCutOut`).
- To find out something about many pages (dates, numbers, how many), ask for `PageRow`s or a count, not for `Page` objects: those load each page's thumbnail and transcripts, and so does `Document.lightweightPages()` on macOS 27.4. It is for doing something with one project's pages, and runs a query on every call.
- A project's pages are fetched with `Page.isPage(ofProject:)`. The obvious predicate, `$0.document?.persistentModelID == id`, reads every page in the library.
- No `@Query` over `Document`. A view that reads one has every view of every project drawn again after every save. Use `@ProjectsInStore`; `ProjectLibrary.swift` says what a query does that has to be kept.
- After an `await`, check that the page or project still exists before touching it. It may have been deleted meanwhile, and reading a deleted model crashes the app.
- Code that reads a page's text from its picture calls `Page.markTextAsRead()` after writing it. Otherwise the page counts as edited by hand from then on.
- Read page text out of the export cache with `loadFreshCache`, or with `broughtUpToDate`, which also mends the entries of pages that are being typed on. `loadCache` can return text that is out of date.
- Don't touch `layoutManager` on the text views. Reading it once switches the view to the old text engine for good.
- Anything that reaches outside the process (Spotlight, the share inbox, the user's store) checks `AppModelContainer.isHostingTestsOrCanvas` first, because tests and Xcode previews run the real app. Anything that writes to the store from outside the views also checks `isStoreUsable`.

## Concurrency

Everything is on the main actor unless it says otherwise; that is a build setting, so the code doesn't show it.

- `@MainActor` is rarely needed. The place that is easy to miss is an App Intent's `perform()`: Swift infers it as nonisolated, so one that touches the app's state has to say `@MainActor`.
- `nonisolated` on a type doesn't carry over to its extensions. Write `nonisolated extension` when the members run off the main actor.
- A `nonisolated async` function runs on whichever actor called it, so it doesn't get work off the main actor. `@concurrent` does; use that and not `Task.detached`.
- Model objects stay on their own actor. Pass a `PersistentIdentifier` or a snapshot of the values.

## Signing and releases

- The entitlements file has two push keys on purpose: `aps-environment` is for iOS and `com.apple.developer.aps-environment` for macOS. Without the iOS one, iPhones and iPads only sync when the app is opened. Xcode's `AddEntitlement` tool takes them for the same key and reports success without writing, so edit the file by hand, then check a build for "Any iOS Device" with `codesign -d --entitlements - --xml`. Simulator and Mac builds don't show the iOS key.
- The share extension's `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` have to match the app's.
- Before 2.0 ships:
  - Promote the CloudKit schema. Schema 2 never was, so this is the first promotion since 1.x. Run a Debug build once with sync on and the `-initializeCloudKitSchema` argument, check in the CloudKit Console that `CD_PageCapture` and `CD_SharedScan` are there, then promote Development to Production. Reset Development before all of this: fields it may already have were since marked as encrypted (`CD_visionLayoutData`, `CD_sectionTitle`, the pictures of `CD_PageCapture` and `CD_SharedScan`) or removed (`CD_caption`, `CD_isAutoTitled`). Then check in the Console that these fields, `CD_plainText`, `CD_visionTranscript` and `CD_printedNumber` show as encrypted.
  - Measure whether `PageImagePlanner.swift` is still needed. The file says how, and what to delete if it isn't.

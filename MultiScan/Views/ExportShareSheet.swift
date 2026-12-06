//
//  ExportShareSheet.swift
//  MultiScan
//
//  The one way text leaves MultiScan: a share sheet that gives each destination what suits it.
//
//  ## Why not `ShareLink`
//  `ShareLink` shares a `Transferable`, and a destination takes the *first* representation it accepts. Offer a file first and Messages and Notes get a file attachment; offer text first and Files, AirDrop, and Mail get loose text with no name — and there is no order that is right for both. Both orders shipped; both drew complaints. The platform share APIs let the sender decide *per destination*, so that is what this uses:
//
//  | Destination | Gets |
//  |---|---|
//  | Messages, Notes, Reminders, Copy | the text |
//  | Mail | the file, as an attachment |
//  | Files ("Save to Files"), AirDrop, every other app | the file |
//
//  The file is `<Project Name>.rtf` — or `.rtfd` when illustrations are embedded — written to a temporary folder under its real name, so that is the name the recipient sees.
//
//  - **iOS / iPadOS**: `UIActivityViewController` with a `UIActivityItemSource`, which is asked for the item once the user has picked an activity. Saving is the system's own "Save to Files".
//  - **macOS**: `NSSharingServicePicker`. Its delegate may replace the services the system proposes, so each text destination is swapped for a stand-in that performs the real service with the text instead of the file. macOS has no "Save to Files", so the picker also gets **Save As…** (a save panel) and **Copy Text** (RTF + plain text on the pasteboard — the picker's own "Copy", below the divider, copies the *file*).
//
//  `exportShareSheet(item:)` is the whole interface: set the binding to an `ExportShareItem` and the sheet appears, anchored to the view the modifier is on.
//

import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
import LinkPresentation
#endif

/// Text on its way out: the payload, already encoded (`RichText`), and an identity so each request presents once.
struct ExportShareItem: Identifiable {
    let id = UUID()
    let richText: RichText

    init(_ richText: RichText) {
        self.richText = richText
    }
}

extension View {
    /// Presents the share sheet for `item` when it is set, anchored to this view, and clears it again.
    func exportShareSheet(item: Binding<ExportShareItem?>) -> some View {
        background(ShareSheetAnchor(item: item))
    }
}

// MARK: - The file

/// The file a share hands to destinations that take one.
nonisolated enum ExportFile {
    private static let folderPrefix = "MultiScan Export "

    /// A folder for one exported file, under a name the sweep recognizes. Everything that writes a project's text to a temporary file goes through here (the share sheet, and the file the App Intents entities hand to Shortcuts), so nothing is left in the container for good.
    static func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: folderPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The launch-time sweep: without it, the Mac kept a full copy of the last project shared — text and illustrations — until something else was shared, however long that took.
    @concurrent
    static func removeStaleInBackground() async {
        removeStale()
    }

    /// Writes `richText` under its own name into a fresh temporary folder: RTFD (a package) when it has images, RTF otherwise.
    static func write(_ richText: RichText) -> URL? {
        removeStale()
        let folder = FileManager.default.temporaryDirectory.appending(path: folderPrefix + UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let type = richText.preferredFileType
            let url = folder.appending(path: richText.fileBaseName).appendingPathExtension(for: type)
            try write(richText, as: type, to: url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    /// Writes `richText` to `url` as `type` — also what Save As… uses, with the location the user chose.
    static func write(_ richText: RichText, as type: UTType, to url: URL) throws {
        if type == .rtfd, let rtfd = richText.rtfdData, let package = FileWrapper(serializedRepresentation: rtfd) {
            // A flattened RTFD *is* a serialized package; write it back out as the real thing.
            try package.write(to: url, options: .atomic, originalContentsURL: nil)
        } else {
            try richText.rtfDataOrThrow().write(to: url, options: .atomic)
        }
    }

    /// Removes the folder a shared file was written into.
    static func remove(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// A destination may read the file well after the sheet has closed (AirDrop, a Mail draft), so files aren't removed the moment a share ends. Anything older than an hour goes the next time something is shared.
    private static func removeStale() {
        let temporary = FileManager.default.temporaryDirectory
        guard let contents = try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for url in contents where url.lastPathComponent.hasPrefix(folderPrefix) {
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }
}

#if os(macOS)

// MARK: - macOS

/// An invisible view the picker is shown relative to. Presents when the binding is set.
private struct ShareSheetAnchor: NSViewRepresentable {
    @Binding var item: ExportShareItem?

    func makeCoordinator() -> ShareCoordinator {
        ShareCoordinator()
    }

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let item, context.coordinator.presentedID != item.id else { return }
        context.coordinator.presentedID = item.id
        let coordinator = context.coordinator
        let binding = $item
        // Not during the view update: showing the picker runs its own event loop turn, and the binding is cleared.
        DispatchQueue.main.async {
            coordinator.present(item.richText, from: view)
            binding.wrappedValue = nil
        }
    }
}

private final class ShareCoordinator: NSObject, NSSharingServicePickerDelegate {
    var presentedID: UUID?

    private var richText: RichText?
    private weak var anchor: NSView?
    /// Kept alive while it is on screen (the picker doesn't retain its delegate, and nothing else retains the picker).
    private var picker: NSSharingServicePicker?

    func present(_ richText: RichText, from view: NSView) {
        guard view.window != nil, let fileURL = ExportFile.write(richText) else { return }
        self.richText = richText
        anchor = view

        // The file is what the picker is given, so the system proposes everything that can take a file; the text destinations are swapped out below.
        let picker = NSSharingServicePicker(items: [fileURL])
        picker.delegate = self
        self.picker = picker
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    /// Services that should receive the text. Matched by title against the system's own instances — a proposed `NSSharingService` doesn't say which service it is any other way.
    private static let textServiceTitles: Set<String> = {
        let names: [NSSharingService.Name] = [
            .composeMessage,
            NSSharingService.Name("com.apple.Notes.SharingExtension"),
            NSSharingService.Name("com.apple.reminders.sharingextension"),
        ]
        return Set(names.compactMap { NSSharingService(named: $0)?.title })
    }()

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, sharingServicesForItems items: [Any], proposedSharingServices proposedServices: [NSSharingService]) -> [NSSharingService] {
        guard let richText else { return proposedServices }
        let text = Self.attributedString(for: richText)

        var services = proposedServices.map { service -> NSSharingService in
            guard Self.textServiceTitles.contains(service.title), service.canPerform(withItems: [text]) else { return service }
            // Same name and icon; performs the real service with the text instead of the file.
            return NSSharingService(title: service.title, image: service.image, alternateImage: service.alternateImage) {
                service.perform(withItems: [text])
            }
        }

        services.append(NSSharingService(
            title: String(localized: "Save As…"),
            image: NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil) ?? NSImage(),
            alternateImage: nil
        ) { [weak self] in
            self?.save(richText)
        })
        services.append(NSSharingService(
            // Not "Copy": the picker lists its own Copy (of the file) right below.
            title: String(localized: "Copy Text"),
            image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) ?? NSImage(),
            alternateImage: nil
        ) {
            richText.copyToPasteboard()
        })
        return services
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        picker = nil
    }

    /// The text as destinations that take text want it: the RTF decoded back into an attributed string (plain text if that fails).
    private static func attributedString(for richText: RichText) -> NSAttributedString {
        if let data = richText.rtfData, let decoded = NSAttributedString(rtf: data, documentAttributes: nil) {
            return decoded
        }
        return NSAttributedString(string: richText.plainText)
    }

    /// Save As…: the system save panel, named after the project.
    private func save(_ richText: RichText) {
        let type = richText.preferredFileType
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = richText.fileBaseName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try ExportFile.write(richText, as: type, to: url)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
        if let window = anchor?.window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}

#else

// MARK: - iOS / iPadOS

/// An invisible view the share sheet is presented from (and, on iPad, points at). Presents when the binding is set.
private struct ShareSheetAnchor: UIViewRepresentable {
    @Binding var item: ExportShareItem?

    func makeCoordinator() -> ShareCoordinator {
        ShareCoordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        guard let item, context.coordinator.presentedID != item.id else { return }
        context.coordinator.presentedID = item.id
        let coordinator = context.coordinator
        let binding = $item
        // Not during the view update.
        DispatchQueue.main.async {
            coordinator.present(item.richText, from: view)
            binding.wrappedValue = nil
        }
    }
}

private final class ShareCoordinator {
    var presentedID: UUID?

    func present(_ richText: RichText, from view: UIView) {
        guard let presenter = Self.presenter(for: view), let fileURL = ExportFile.write(richText) else { return }

        let source = ExportItemSource(richText: richText, fileURL: fileURL)
        let controller = UIActivityViewController(activityItems: [source], applicationActivities: nil)
        controller.completionWithItemsHandler = { activityType, completed, _, _ in
            // Copy is handed plain text (an item source returns one item); put the rich forms on the pasteboard as well.
            if completed, activityType == .copyToPasteboard {
                richText.copyToPasteboard()
            }
            ExportFile.remove(fileURL)
        }
        // iPad presents the sheet as a popover and needs to know where from.
        controller.popoverPresentationController?.sourceView = view
        controller.popoverPresentationController?.sourceRect = view.bounds
        presenter.present(controller, animated: true)
    }

    /// The view controller that can present right now: the frontmost one in the anchor's window (a sheet, if one is up).
    private static func presenter(for view: UIView) -> UIViewController? {
        var controller = view.window?.rootViewController
        while let presented = controller?.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        return controller
    }
}

/// Answers the share sheet's "what are you sharing?" once the user has chosen where to.
///
/// **`nonisolated`, and it must stay that way.** The share sheet asks for the item from an item provider's load handler, on a background queue. Under the project's main-actor default this class's methods would be main-actor isolated, and Swift's executor check in the `@objc` thunk then stops the app the moment a destination is chosen (it did, in the simulator). Everything here is immutable and `Sendable`.
private nonisolated final class ExportItemSource: NSObject, UIActivityItemSource, @unchecked Sendable {
    let richText: RichText
    let fileURL: URL

    init(richText: RichText, fileURL: URL) {
        self.richText = richText
        self.fileURL = fileURL
    }

    /// Destinations that get the text rather than the file.
    private static let textActivities: Set<UIActivity.ActivityType> = [
        .message,
        .copyToPasteboard,
        .postToTwitter,
        .postToFacebook,
        .postToWeibo,
        .postToTencentWeibo,
        UIActivity.ActivityType("com.apple.mobilenotes.SharingExtension"),
        UIActivity.ActivityType("com.apple.reminders.sharingextension"),
    ]

    /// A file: that is what decides which activities are offered, and a file brings "Save to Files" and AirDrop with it.
    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        fileURL
    }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        if let activityType, Self.textActivities.contains(activityType) {
            return richText.plainText
        }
        return fileURL
    }

    func activityViewController(_ activityViewController: UIActivityViewController, subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        richText.suggestedName
    }

    func activityViewController(_ activityViewController: UIActivityViewController, dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?) -> String {
        if let activityType, Self.textActivities.contains(activityType) {
            return UTType.plainText.identifier
        }
        return richText.preferredFileType.identifier
    }

    /// The header of the share sheet: the project's name rather than a file path.
    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = richText.suggestedName
        metadata.originalURL = fileURL
        return metadata
    }
}

#endif

// MARK: - Share button

/// "Share…" for an export: one button, one sheet. Disabled while there is nothing to share.
struct ExportShareButton<Label: View>: View {
    let richText: RichText
    @ViewBuilder let label: () -> Label

    @State private var shareItem: ExportShareItem?

    var body: some View {
        Button {
            shareItem = ExportShareItem(richText)
        } label: {
            label()
        }
        .disabled(richText.plainText.isEmpty)
        .exportShareSheet(item: $shareItem)
    }
}

#Preview("Share button") {
    let text = NSAttributedString(string: "Here's to the crazy ones.", attributes: [.font: PageTextStyle.storageFont])

    return VStack(spacing: 16) {
        ExportShareButton(richText: RichText(text, suggestedName: "Sample Project")) {
            Label("Share…", systemImage: "square.and.arrow.up")
        }
        // Nothing to share yet.
        ExportShareButton(richText: RichText(rtfData: nil, plainText: "", suggestedName: "Empty")) {
            Label("Share…", systemImage: "square.and.arrow.up")
        }
    }
    .padding(40)
}

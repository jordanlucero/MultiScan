//
//  ShareModel.swift
//  MultiScanShare
//
//  State for the share sheet UI: collects the shared images/PDFs, stages them in `SharedImportInbox`, and hands off to the app. No OCR and no SwiftData here — see SharedImportInbox.swift for why.
//
//  One item that can't be used doesn't cost the rest: what loaded is sent, and what is missing goes into the batch's manifest for the app to tell the user (`SharedImportInbox.Omission`). Only when nothing loaded does the sheet stay up and say why.
//

import Foundation
import Observation
import UniformTypeIdentifiers
import notify

@Observable
final class ShareModel {
    enum Phase: Equatable {
        case sending(completed: Int)
        /// Staged, and the app is being brought forward. It may have taken the batch already, so there is nothing left to cancel.
        case opening
        /// Staged, but the app couldn't be brought forward — the user has to open it.
        case finished
        /// Nothing was sent. The reason is the system's, in words for the user; `nil` when there was nothing to send.
        case failed(reason: String?)
    }

    private(set) var phase: Phase = .sending(completed: 0)

    var itemCount: Int { providers.count }

    /// Project name; `nil` means the app picks its default.
    private let name: String?

    private let extensionContext: NSExtensionContext?
    private let providers: [NSItemProvider]
    /// Files that came along and are neither images nor PDFs: the sheet is offered as soon as one attachment is.
    private let unsupported: [SharedImportInbox.Omission]
    private let openApp: @MainActor (URL) async -> Bool
    private var hasStarted = false

    private var staging: SharedImportInbox.StagingBatch?
    private var isCancelled = false
    /// The item being loaded: what waits for it, and what stops it.
    private var pendingLoad: CheckedContinuation<SharedFile, any Error>?
    private var loadProgress: Progress?

    /// - Parameter openApp: Brings MultiScan forward; platform-specific, so the view controller supplies it.
    init(extensionContext: NSExtensionContext?, openApp: @escaping @MainActor (URL) async -> Bool) {
        self.extensionContext = extensionContext
        self.openApp = openApp

        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        let attachments = items.flatMap { $0.attachments ?? [] }
        func isUsable(_ provider: NSItemProvider) -> Bool {
            SharedFile.contentTypes.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        }
        providers = attachments.filter(isUsable)
        unsupported = attachments.filter { !isUsable($0) && Self.isFile($0) }.map { .init(name: Self.displayName(of: $0)) }

        // A single shared file names the project, like a single folder does for an in-app import.
        if providers.count == 1, let suggested = providers[0].suggestedName, !suggested.isEmpty {
            // A title, not a path: "A/B Test.pdf" names the project "A/B Test", not "B Test".
            name = SharedImportInbox.title(forFileNamed: suggested)
        } else {
            name = nil
        }

        if providers.isEmpty { phase = .failed(reason: nil) }
    }

    /// Whether an attachment is a file someone chose, and not one of the things apps add to what they share: the page's address, a line of text.
    private static func isFile(_ provider: NSItemProvider) -> Bool {
        provider.registeredContentTypes.contains { type in
            type.conforms(to: .fileURL) || ((type.conforms(to: .content) || type.conforms(to: .archive)) && !type.conforms(to: .text))
        }
    }

    /// What to call an attachment when talking about it: its name, or what kind of thing it is.
    private static func displayName(of provider: NSItemProvider) -> String {
        if let name = provider.suggestedName, !name.isEmpty { return name }
        return provider.registeredContentTypes.lazy.compactMap(\.localizedDescription).first ?? String(localized: "File", comment: "Stands for the name of a shared file that has none")
    }

    /// Stages the shared files and hands off to the app. There is nothing to confirm, so this starts as soon as the sheet appears and the sheet only stays up as long as the copy takes.
    func send() async {
        guard !hasStarted, !providers.isEmpty else { return }
        hasStarted = true

        do {
            var batch = try SharedImportInbox.beginBatch()
            staging = batch
            var omissions = unsupported
            var firstError: (any Error)?
            var stagedCount = 0
            for (index, provider) in providers.enumerated() {
                do {
                    let file = try await loadFile(from: provider)
                    defer { file.discard() }
                    try checkCancellation()
                    try batch.add(fileAt: file.url, preferredName: Self.fileName(for: file, suggestedName: provider.suggestedName))
                    stagedCount += 1
                } catch {
                    try checkCancellation()
                    firstError = firstError ?? error
                    omissions.append(.init(name: Self.displayName(of: provider), reason: Self.reason(for: error)))
                }
                phase = .sending(completed: index + 1)
            }
            if stagedCount == 0, let firstError { throw firstError }
            try batch.commit(name: name, omissions: omissions)
            phase = .opening
        } catch {
            staging?.discard()
            // Stopped by the user: the sheet is on its way out, and nothing failed.
            if !(error is CancellationError) { phase = .failed(reason: Self.reason(for: error)) }
            return
        }

        // Wakes the app's inbox drain if it is already active.
        notify_post(SharedImportInbox.didChangeNotificationName)

        if await openApp(SharedImportInbox.openAppURL) {
            finish()
        } else {
            phase = .finished
        }
    }

    func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    func cancel() {
        isCancelled = true
        stopLoading()
        // Not left to `send()`: the extension may be ended before that gets another turn. (Before anything is staged, and after a failure, there is nothing to remove.)
        staging?.discard()
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    /// The Cancel button, or the sheet being swiped away, which ends the view's task.
    private func checkCancellation() throws {
        if isCancelled || Task.isCancelled { throw CancellationError() }
    }

    // MARK: Loading one item

    private func loadFile(from provider: NSItemProvider) async throws -> SharedFile {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingLoad = continuation
                let type = SharedFile.contentTypes.first { provider.hasItemConformingToTypeIdentifier($0.identifier) } ?? .image
                // Not `loadTransferable`: its errors say only that the type "doesn't support import", whatever happened.
                loadProgress = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                    // Copied here: the file is gone when this returns.
                    let result = Result {
                        guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                        return try SharedFile(copying: url)
                    }
                    Task { @MainActor in self.finishLoading(with: result) }
                }
                if Task.isCancelled { stopLoading() }
            }
        } onCancel: {
            Task { @MainActor in self.stopLoading() }
        }
    }

    /// Ends the wait at once, whenever the provider gets around to answering: how soon it reacts to its progress being cancelled is up to the sharing app.
    private func stopLoading() {
        loadProgress?.cancel()
        finishLoading(with: .failure(CancellationError()))
    }

    private func finishLoading(with result: Result<SharedFile, any Error>) {
        guard let waiting = pendingLoad else {
            // Stopped meanwhile. Nobody wants the file any more.
            if case .success(let file) = result { file.discard() }
            return
        }
        pendingLoad = nil
        loadProgress = nil
        waiting.resume(with: result)
    }

    /// Why something couldn't be sent. An item provider's own errors name a type identifier and keep the cause to themselves.
    private static func reason(for error: any Error) -> String {
        let error = error as NSError
        guard error.domain == NSItemProvider.errorDomain else { return error.localizedDescription }
        return error.underlyingErrors.first?.localizedDescription
            ?? String(localized: "The app it was shared from didn’t provide the file.", comment: "Why a shared item couldn’t be added, when no other reason is known")
    }

    /// Prefers the provider's display name (data-backed items arrive as generically named temp files), keeping the real file's extension so the app can identify its type.
    private static func fileName(for file: SharedFile, suggestedName: String?) -> String {
        let actualName = file.url.lastPathComponent
        guard let suggestedName, !suggestedName.isEmpty else { return actualName }
        let fileExtension = file.url.pathExtension
        if fileExtension.isEmpty || URL(fileURLWithPath: suggestedName).pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame {
            return suggestedName
        }
        return "\(suggestedName).\(fileExtension)"
    }
}

/// A shared image or PDF, received as a file so large PDFs are copied rather than loaded into the extension's limited memory.
private nonisolated struct SharedFile: Sendable {
    static let contentTypes: [UTType] = [.pdf, .image]

    let url: URL

    /// The received file only lives for the duration of the provider's completion handler.
    init(copying source: URL) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent(source.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: source, to: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// Removes the copy, or the empty folder it was in once it has been moved into the batch.
    func discard() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

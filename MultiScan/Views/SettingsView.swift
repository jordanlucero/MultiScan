//
//  SettingsView.swift
//  MultiScan
//
//  The settings surface on every platform. macOS presents `SettingsView` in a custom `Window` scene (see the workaround note below); iOS/iPadOS present `SettingsSheetView` from the Home screen's gear button. Both host the same panes.
//
//  Panes: Import & Storage (import options, intelligence toggles, iCloud), Editor, and OCR Engine — Fast (Apple Vision) or Quality (Apple Intelligence) for everyone, and below that, in DEBUG builds only, the other engines (an on-device Core AI model, a model server).
//
//  DEBUG builds also show, beside each Apple Intelligence feature, that feature's Debug section — the model in use, its prompt, and how the request is run: reading a page in the OCR Engine pane (`EngineRuntimeOptions.swift`), the automatic title and the name suggestions while renaming under the "Automatically title projects" toggle, and the names for a chapter under "Suggest chapter titles" in the Editor pane (all three `IntelligenceDebugSections.swift`).
//

import SwiftUI
import SwiftData
#if DEBUG
import CloudKit
#if os(iOS)
import UIKit // `UIDevice`, for `DeviceCategory`
#endif
#endif

// MARK: - Panes (shared)

struct ImportAndStorageSettingsView: View {
    @AppStorage(DefaultsKey.optimizeImagesOnImport) private var optimizeImagesOnImport = false
    @AppStorage(DefaultsKey.detectPageNumbers) private var detectPageNumbers = true
    @AppStorage(DefaultsKey.autoTitleProjects) private var autoTitleProjects = true

    private let ocrSettings = OCREngineSettings.shared

    // iCloud sync is read straight from UserDefaults because changing it requires a relaunch: the container is configured once per process.
    @State private var iCloudSyncEnabled = SchemaVersioning.isICloudSyncEnabled
    @State private var showRestartAlert = false
    @State private var pendingSyncValue: Bool?

    var body: some View {
        Form {
            Section {
                Toggle("Optimize images on import", isOn: $optimizeImagesOnImport)
            } header: {
                Text("Import")
            } footer: {
                Text("MultiScan can optimize project images to save storage.")
            }

            Section {
                Toggle("Smart Separate", isOn: Bindable(ocrSettings).smartSeparateEnabled)
            } footer: {
                Text("MultiScan can contextually separate and crop scans that contain several pages.")
            }

            Section {
                Toggle("Detect page numbers", isOn: $detectPageNumbers)
            } footer: {
                Text("MultiScan can use the page numbers printed on scanned pages, including Roman numerals.")
            }

            Section {
                Toggle("Automatically title projects", isOn: $autoTitleProjects)
            } header: {
                Text("Intelligence")
            } footer: {
                Text(ProjectTitleSuggester.isModelAvailable
                     ? "Apple Intelligence can automatically title new projects based on detected titles or content."
                     : DeviceCategory.current.appleIntelligenceUnavailableNote)
            }

            #if DEBUG
            // Each Apple Intelligence feature's Debug settings sit beside the feature (IntelligenceDebugSections.swift): the toggle above governs both of these. (The names for a chapter are in the Editor pane, beside their own toggle.)
            TitleRequestDebugSection(feature: .automaticTitle)
            TitleRequestDebugSection(feature: .renameSuggestions)
            #endif

            // "Detect chapters" lived in the Intelligence section. Automatic chapter detection is on hold (see ChapterDetector.swift); chapters are marked by hand from a page's context menu.

            Section {
                Toggle("Sync projects with iCloud", isOn: $iCloudSyncEnabled)
                    .onChange(of: iCloudSyncEnabled) { oldValue, newValue in
                        // Not a request when the toggle is only being brought in line with what is stored: put back until the user confirms, or set after they did.
                        guard oldValue != newValue, !showRestartAlert, newValue != SchemaVersioning.isICloudSyncEnabled else { return }
                        pendingSyncValue = newValue
                        showRestartAlert = true
                        // Revert the toggle until user confirms
                        iCloudSyncEnabled = oldValue
                    }
            } header: {
                Text("iCloud")
            } footer: {
                Text("Image data in larger projects may use significant iCloud storage.")
            }

            #if DEBUG
            CloudKitDebugSection(iCloudSyncEnabled: iCloudSyncEnabled)
            #endif
        }
        .formStyle(.grouped)
        .alert("Restart Required", isPresented: $showRestartAlert) {
            Button("Cancel", role: .cancel) {
                pendingSyncValue = nil
            }
            #if os(macOS)
            Button(pendingSyncValue == true ? "Enable and Quit" : "Disable and Quit") {
                applyPendingSyncValue()
                NSApp.terminate(nil)
            }
            #else
            Button(pendingSyncValue == true ? "Enable" : "Disable") {
                // iOS apps can't quit themselves; the message tells the user to relaunch.
                applyPendingSyncValue()
            }
            #endif
        } message: {
            #if os(macOS)
            if pendingSyncValue == true {
                Text("Your projects will begin syncing after you quit and reopen MultiScan.")
            } else {
                Text("Quit and reopen MultiScan to disable iCloud sync.")
            }
            #else
            if pendingSyncValue == true {
                Text("Your projects will begin syncing after you close and reopen MultiScan.")
            } else {
                Text("Close and reopen MultiScan to disable iCloud sync.")
            }
            #endif
        }
    }

    private func applyPendingSyncValue() {
        guard let newValue = pendingSyncValue else { return }
        UserDefaults.standard.set(newValue, forKey: SchemaVersioning.iCloudSyncEnabledKey)
        // The toggle shows what is stored. On the Mac the app quits here; on iOS it stays up, and the toggle went on saying the old value — with no way to take the change back before relaunching.
        pendingSyncValue = nil
        iCloudSyncEnabled = newValue
    }
}

struct EditorSettingsView: View {
    @AppStorage(DefaultsKey.viewerBackground) private var viewerBackground = ViewerBackground.system.rawValue
    @AppStorage(DefaultsKey.suggestChapterTitles) private var suggestChapterTitles = true
    private let navigationSettings = NavigationSettings.shared

    var body: some View {
        Form {
            Section("Editor") {
                Picker("Background", selection: $viewerBackground) {
                    ForEach(ViewerBackground.allCases, id: \.rawValue) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                }
            }

            Section {
                Toggle("Navigate only between filtered pages", isOn: Bindable(navigationSettings).usesFilteredNavigation)
            } header: {
                Text("Project Navigation")
            } footer: {
                Text("When a filter is active, the previous and next page buttons will skip pages that don’t match the filter.")
            }

            Section {
                Toggle("Go to next page after marking as reviewed", isOn: Bindable(navigationSettings).advancesAfterReview)
            } footer: {
                Text("When you mark the current page as reviewed, MultiScan will show the next page in sequential or shuffled order.")
            }

            Section {
                Toggle("Suggest chapter titles", isOn: $suggestChapterTitles)
            } header: {
                Text("Intelligence")
            } footer: {
                Text(ProjectTitleSuggester.isModelAvailable
                     ? "Apple Intelligence can suggest titles for chapters."
                     : DeviceCategory.current.appleIntelligenceUnavailableNote)
            }

            #if DEBUG
            // The feature's Debug settings sit beside the feature (IntelligenceDebugSections.swift): the request the toggle above governs.
            TitleRequestDebugSection(feature: .chapterSuggestions)
            #endif
        }
        .formStyle(.grouped)
    }
}

// MARK: - OCR Engine

/// Chooses what produces page text on import: Fast (Apple Vision) or Quality (Apple Intelligence). Vision always runs for layout; this picks what *also* runs and wins. See `OCREngine.swift`.
struct OCREngineSettingsView: View {
    private let settings = OCREngineSettings.shared

    var body: some View {
        // Read here, in `body`: the system model is observable, so the pane follows Apple Intelligence being switched on or off, and its model arriving, while it is open.
        let isAvailable = settings.isAppleIntelligenceAvailable

        Form {
            Section {
                OCREngineChoicePicker(
                    // What an import would use, not what is stored: with Apple Intelligence unavailable that is Fast, and the dimmed picker says so.
                    selection: settings.effectiveKind,
                    select: { settings.kind = $0 }
                )
                .disabled(!isAvailable)
            } header: {
                Text("Text Recognition")
            } footer: {
                Text(isAvailable
                     ? DeviceCategory.current.qualityModeWarmthNote
                     : DeviceCategory.current.appleIntelligenceUnavailableNote)
            }

            Section {
                Toggle("Always ask which model to use", isOn: Bindable(settings).asksEachImport)
                    // Nothing to ask about where Apple Vision is the only model available.
                    .disabled(!settings.canAskEachImport)
            }

            #if DEBUG
            OCREngineDebugSections()
            #endif
        }
        .formStyle(.grouped)
    }
}

/// What kind of device this is, for sentences that name it ("your iPad").
///
/// Decided by the hardware, never the size class: an iPad in Split View or Slide Over is compact like an iPhone, and still an iPad. Each sentence is written out whole per device so translators get complete sentences, not a noun to slot in.
private enum DeviceCategory {
    case mac, iPad, iPhone

    static let current: DeviceCategory = {
        #if os(macOS)
        return .mac
        #else
        // An iPad/iPhone build running on a Mac is on a Mac.
        if ProcessInfo.processInfo.isiOSAppOnMac { return .mac }
        // The idiom describes the device, not the window, so it doesn't change when the size class does.
        return UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
        #endif
    }()

    var qualityModeWarmthNote: LocalizedStringKey {
        switch self {
        case .mac: "Quality mode uses an advanced model that may make your Mac warm during long imports."
        case .iPad: "Quality mode uses an advanced model that may make your iPad warm during long imports."
        case .iPhone: "Quality mode uses an advanced model that may make your iPhone warm during long imports."
        }
    }

    var appleIntelligenceUnavailableNote: LocalizedStringKey {
        switch self {
        case .mac: "Apple Intelligence isn’t available on your Mac."
        case .iPad: "Apple Intelligence isn’t available on your iPad."
        case .iPhone: "Apple Intelligence isn’t available on your iPhone."
        }
    }
}

/// The two engines every build has, as two large buttons side by side — the layout of Safari's tab-style setting. The one in use carries the accent color. At the accessibility text sizes they stand one above the other: half an iPhone's width is too narrow for their names, which broke in the middle of a word.
struct OCREngineChoicePicker: View {
    /// The engine in use. Neither button is marked when it is one of the Debug engines.
    let selection: OCREngineKind
    let select: (OCREngineKind) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        layout {
            choice(.vision, title: "Fast", symbol: "hare")
            choice(.appleIntelligence, title: "Quality", symbol: "apple.intelligence")
        }
        .padding(.vertical, 6)
    }

    private func choice(_ kind: OCREngineKind, title: LocalizedStringKey, symbol: String) -> some View {
        let isSelected = selection == kind
        return Button {
            select(kind)
        } label: {
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? AnyShapeStyle(.tint.opacity(0.14)) : AnyShapeStyle(.fill.tertiary))
                    .frame(height: 92)
                    .overlay {
                        Image(systemName: symbol)
                            .font(.system(size: 34, weight: .regular))
                            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            // Would be read out as part of the button's name.
                            .accessibilityHidden(true)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.tint, lineWidth: isSelected ? 3 : 0)
                    }

                VStack(spacing: 1) {
                    Text(title)
                        .fontWeight(isSelected ? .semibold : .regular)
                    Text(kind.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        // Plain, so two buttons in one form row are two buttons (a row otherwise takes the tap for itself on iOS).
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

// MARK: - OCR Engine: other engines (DEBUG builds only)

#if DEBUG
/// The engines that aren't for everyone yet — a Core AI model on the device, a model server — and every engine's runtime options (declared in `EngineRuntimeOptions.swift`, which the model sheet shows too). Sections of the OCR Engine pane's form, below the Fast / Quality picker and the "Always ask" toggle. The Mac app is meant to ship local models eventually; until then this is Debug only, and a Release build never uses these engines whatever is stored.
private struct OCREngineDebugSections: View {
    private let settings = OCREngineSettings.shared

    /// What the model server has, as last asked (opening the pane, changing the address, Test Connection, and after loading or unloading).
    @State private var catalog: ModelServerCatalog?
    @State private var connectionStatus: String?
    @State private var isTestingConnection = false
    @State private var showModelFolderPicker = false
    /// Why the folder chosen last isn't the model's.
    @State private var modelFolderProblem: String?
    /// The address in the field has a user name or password in it, and wasn't taken.
    @State private var addressHasCredentials = false
    #if os(macOS)
    /// The server's address while it is being typed. It is saved when editing ends and not at every key: "http://user:1234", on the way to "http://user:1234@host", is an address with a port, and would leave the password in the preferences.
    @State private var addressDraft: String?
    @FocusState private var isAddressFocused: Bool
    @Environment(\.appearsActive) private var appearsActive
    #endif

    var body: some View {
        @Bindable var settings = settings

        Group {
            // Apple Intelligence's runtime options: always here, whichever engine is chosen — with "Always ask" on it can be picked for any import.
            EngineRuntimeOptions(engines: [.appleIntelligence], catalog: $catalog, showsPrompt: false)

            Section {
                Picker("Engine", selection: $settings.kind) {
                    ForEach(OCREngineKind.availableOnThisPlatform, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
            } header: {
                Text("Other Engines (Debug)")
            }

            if settings.kind == .coreAI {
                Section {
                    LabeledContent("Model folder") {
                        Text(settings.coreAIModelURL?.lastPathComponent ?? String(localized: "None"))
                            .foregroundStyle(settings.coreAIModelURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                    }
                    Button("Choose Exported Model Folder…") { showModelFolderPicker = true }
                        // On this one row: a modifier on the group would be handed to every section.
                        .fileImporter(isPresented: $showModelFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                            if case .success(let urls) = result, let url = urls.first {
                                installModelFolder(url)
                            }
                        }
                } header: {
                    Text("On-device model")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("An export from the coreai-models tooling: a folder with the .aimodel and its tokenizer. The model must accept an image and produce text. Loading happens on the first page of an import and can take a while unless the model was compiled ahead of time.")
                        #if !canImport(CoreAILanguageModels)
                        Label("The CoreAILanguageModels module isn't linked yet; imports will fall back to Vision. Add the apple/coreai-models package to the MultiScan target.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        #endif
                        if let modelFolderProblem {
                            Label { Text(verbatim: modelFolderProblem) } icon: { Image(systemName: "exclamationmark.triangle") }
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }

            #if os(macOS)
            if settings.kind == .modelServer {
                modelServerSection
            }
            #endif

            // The chosen engine's runtime options (Apple Intelligence's are above), then the prompt and deadline all models share.
            EngineRuntimeOptions(
                engines: Set([settings.kind]).subtracting([.appleIntelligence]),
                serverModelID: settings.serverModelID,
                catalog: $catalog,
                showsPrompt: false
            )
            TranscriptionPromptSection()
        }
    }

    #if os(macOS)
    // MARK: Model server

    private var modelServerSection: some View {
        @Bindable var settings = settings
        return Section {
            Picker("Server", selection: $settings.serverPreset) {
                ForEach(ModelServerPreset.allCases, id: \.self) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            TextField("Address", text: Binding(
                get: { addressDraft ?? settings.serverBaseURL.absoluteString },
                set: {
                    addressDraft = $0
                    addressHasCredentials = serverAddress(from: $0).map(ModelServerCredentialStore.hasCredentials) ?? false
                    if !isAddressFocused { saveAddress() }
                }
            ))
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .focused($isAddressFocused)
            .onSubmit { submitAddress() }
            .onChange(of: isAddressFocused) { if !isAddressFocused { saveAddress() } }
            // The field keeps the focus when another window comes to the front, where an import could be started.
            .onChange(of: appearsActive) { if !appearsActive { saveAddress() } }
            .onDisappear { saveAddress() }
            // Another server chosen in the picker replaces what was being typed.
            .onChange(of: settings.serverBaseURL) { addressDraft = nil }

            if let models = catalog?.transcriptionModels, !models.isEmpty {
                Picker("Model", selection: $settings.serverModelID) {
                    Text("Server default").tag("")
                    // Keep a typed identifier selectable even if the server didn't list it.
                    if !settings.serverModelID.isEmpty, !models.contains(where: { $0.id == settings.serverModelID }) {
                        Text(settings.serverModelID).tag(settings.serverModelID)
                    }
                    ForEach(models) { model in
                        Text(model.isLoaded ? String(localized: "\(model.id) (loaded)", comment: "Model picker: a model the server has in memory") : model.id)
                            .tag(model.id)
                    }
                }
            } else {
                TextField("Model identifier (optional)", text: $settings.serverModelID)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }

            SecureField("API key (optional)", text: $settings.serverAPIKey)
                .textFieldStyle(.roundedBorder)

            Button(isTestingConnection ? "Testing…" : "Test Connection") { testConnection() }
                .disabled(isTestingConnection)
                // On one row, not on the Section: a Section hands its modifiers to every row, which would ask the server once per row.
                .task(id: settings.serverBaseURL) {
                    // A different server has different models. The pause is for someone going through the presets.
                    catalog = nil
                    connectionStatus = nil
                    addressHasCredentials = false
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled else { return }
                    await refreshCatalog(announcing: false)
                }
        } header: {
            Text("Model server")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Any server with an OpenAI-style chat API works. Make sure you are using a vision-capable model.")
                if addressHasCredentials {
                    Label("The address can't contain a user name or password. If the server needs a key, enter it as the API key.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if let connectionStatus {
                    Text(connectionStatus)
                        .lineLimit(3)
                }
            }
        }
    }

    /// The server address `text` is, or `nil`. An http(s) address with a host, nothing else: "localhost:1234" parses as a URL whose *scheme* is "localhost", and a file: URL is not a server.
    private func serverAddress(from text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty else { return nil }
        return url
    }

    /// Takes the typed address, when it is one and has no user name or password in it; those would be stored in plain text. Otherwise the field goes back to the address there was. Returns whether what was typed is now the address.
    @discardableResult
    private func saveAddress() -> Bool {
        guard let draft = addressDraft else { return true }
        addressDraft = nil
        guard let url = serverAddress(from: draft), !ModelServerCredentialStore.hasCredentials(url) else { return false }
        if url != settings.serverBaseURL { settings.serverBaseURL = url }
        return true
    }

    /// Takes the typed address when the user has said that it is complete, with Return or Test Connection, and says so when it can't be used. "localhost:1234" becomes an http address here, and only here: put in front of what is saved when the field merely loses the focus, "http://" would make an address of anything half typed.
    @discardableResult
    private func submitAddress() -> Bool {
        if let draft = addressDraft?.trimmingCharacters(in: .whitespaces), !draft.isEmpty, !draft.contains("://"), serverAddress(from: draft) == nil {
            addressDraft = "http://" + draft
            addressHasCredentials = serverAddress(from: "http://" + draft).map(ModelServerCredentialStore.hasCredentials) ?? false
        }
        if saveAddress() { return true }
        // About the address the field has gone back to.
        connectionStatus = nil
        if !addressHasCredentials { report(String(localized: "The address isn't valid.")) }
        return false
    }

    /// Puts an outcome under the Test Connection button, and has VoiceOver say it: the footer is a long way from the button.
    private func report(_ status: String) {
        connectionStatus = status
        AccessibilityNotification.Announcement(status).post()
    }

    private func testConnection() {
        // A click on the button leaves the focus, and the typed address, in the field.
        guard submitAddress() else { return }
        isTestingConnection = true
        connectionStatus = nil
        Task {
            defer { isTestingConnection = false }
            await refreshCatalog(announcing: true)
        }
    }

    /// Asks the server what it has. `announcing` reports the outcome (`report`); the quiet form is for keeping the pane current.
    private func refreshCatalog(announcing: Bool) async {
        let base = settings.serverBaseURL
        do {
            let fetched = try await ModelServerAPI.catalog(baseURL: base, apiKey: settings.serverAPIKey, timeout: announcing ? 10 : 3)
            guard base == settings.serverBaseURL else { return }
            catalog = fetched
            guard announcing else { return }
            let usable = fetched.transcriptionModels
            if usable.isEmpty {
                report(String(localized: "Connected, but the server isn't offering any vision-capable models."))
            } else if fetched.managesModels {
                report(String(localized: "Connected: \(usable.count) models available, \(usable.filter(\.isLoaded).count) loaded."))
            } else {
                report(String(localized: "Connected: \(usable.count) models available."))
            }
        } catch is CancellationError {
        } catch {
            guard base == settings.serverBaseURL else { return }
            catalog = nil
            if announcing { report(error.localizedDescription) }
        }
    }

    #endif

    /// The folder is copied into Application Support so the app keeps access without a security-scoped bookmark. When that fails, the model that was set stays set.
    private func installModelFolder(_ url: URL) {
        modelFolderProblem = nil
        Task {
            do {
                settings.coreAIModelURL = try await ModelFolder.install(from: url, into: .applicationSupportDirectory.appending(path: "MultiScan/Models", directoryHint: .isDirectory))
            } catch {
                modelFolderProblem = error.localizedDescription
            }
        }
    }
}

nonisolated enum ModelFolder {
    /// Copies an exported model folder into `models`, in place of one with the same name, and returns the copy. A folder that is already there is left as it is: the one to replace and the one to copy are then the same.
    ///
    /// The old copy goes only once the new one is complete.
    @concurrent
    static func install(from url: URL, into models: URL) async throws -> URL {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let destination = models.appending(path: url.lastPathComponent, directoryHint: .isDirectory)
        guard url.resolvingSymlinksInPath().standardizedFileURL.path != destination.resolvingSymlinksInPath().standardizedFileURL.path else { return destination }

        let files = FileManager.default
        try files.createDirectory(at: models, withIntermediateDirectories: true)
        let copy = models.appending(path: ".\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try files.copyItem(at: url, to: copy)
            _ = try files.replaceItemAt(destination, withItemAt: copy)
        } catch {
            try? files.removeItem(at: copy)
            throw error
        }
        return destination
    }
}
#endif

// MARK: - CloudKit debug tools (DEBUG builds only)

#if DEBUG
/// Direct CloudKit status and access checks that bypass SwiftData, for diagnosing sync setup.
private struct CloudKitDebugSection: View {
    let iCloudSyncEnabled: Bool

    @State private var iCloudAccountStatus: String = "Checking..."
    @State private var lastSyncAttempt: Date?
    @State private var syncStatusMessage: String = ""

    private static let containerIdentifier = "iCloud.co.jservices.MultiScan"

    var body: some View {
        Section {
            LabeledContent("Setting Enabled") {
                Text(iCloudSyncEnabled ? "Yes" : "No")
                    .foregroundStyle(iCloudSyncEnabled ? .green : .secondary)
            }

            // What this process opened the store with. The setting above only counts from the next launch on.
            LabeledContent("Container Active") {
                let needsRestart = AppModelContainer.isSyncing != iCloudSyncEnabled
                Group {
                    if AppModelContainer.isSyncing {
                        Text(needsRestart ? "Yes (restart required)" : "Yes")
                    } else {
                        Text(needsRestart ? "No (restart required)" : "No")
                    }
                }
                .foregroundStyle(needsRestart ? .orange : AppModelContainer.isSyncing ? .green : .secondary)
            }

            LabeledContent("iCloud Services") {
                Text(iCloudAccountStatus)
                    .foregroundStyle(iCloudAccountStatus == "Available" ? .green : .orange)
            }

            LabeledContent("Device ID") {
                Text(SchemaMetadata.currentDeviceID.prefix(8) + "...")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }

            if let lastSyncAttempt {
                LabeledContent("Last Sync Attempt") {
                    Text(lastSyncAttempt, style: .relative)
                }
            }

            Button("Attempt Force Sync") {
                forceSyncNow()
            }
            .disabled(!AppModelContainer.isSyncing)

            Button("Test CloudKit Access") {
                Task { await testCloudKitAccess() }
            }

            Button("Refresh Status") {
                Task { await checkICloudStatus() }
            }
        } header: {
            Text("Debug: CloudKit Status")
        } footer: {
            if !syncStatusMessage.isEmpty {
                Text(syncStatusMessage)
            }
        }
        .task {
            await checkICloudStatus()
        }
    }

    private func checkICloudStatus() async {
        do {
            let status = try await CKContainer(identifier: Self.containerIdentifier).accountStatus()
            switch status {
            case .available: iCloudAccountStatus = "Available"
            case .noAccount: iCloudAccountStatus = "No Account"
            case .restricted: iCloudAccountStatus = "Restricted"
            case .couldNotDetermine: iCloudAccountStatus = "Could Not Determine"
            case .temporarilyUnavailable: iCloudAccountStatus = "Temporarily Unavailable"
            @unknown default: iCloudAccountStatus = "Unknown"
            }
        } catch {
            iCloudAccountStatus = "Error: \(error.localizedDescription)"
        }
    }

    private func forceSyncNow() {
        lastSyncAttempt = Date()
        syncStatusMessage = "Saving context to trigger sync..."

        do {
            // The app's own context: the Mac's Settings window has no model container of its own, so the one in its environment is not the library's.
            try AppModelContainer.shared.mainContext.save()
            syncStatusMessage = "Context saved. CloudKit should sync automatically."
        } catch {
            syncStatusMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    /// Saves (and then deletes) a throwaway record in the private database to verify the container is reachable.
    private func testCloudKitAccess() async {
        syncStatusMessage = "Testing CloudKit access..."

        let privateDB = CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase
        let testRecord = CKRecord(recordType: "TestRecord")
        testRecord["testValue"] = "Test from MultiScan at \(Date())" as CKRecordValue

        do {
            let savedRecord = try await privateDB.save(testRecord)
            syncStatusMessage = "CloudKit access OK! Saved record: \(savedRecord.recordID.recordName)"
            _ = try? await privateDB.deleteRecord(withID: savedRecord.recordID)
        } catch let error as CKError {
            syncStatusMessage = "CloudKit error: \(error.code.rawValue) - \(error.localizedDescription)"
            print("CloudKit Test Error: \(error)")
            if let partialErrors = error.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
                for (key, partialError) in partialErrors {
                    print("Partial error for \(key): \(partialError)")
                }
            }
        } catch {
            syncStatusMessage = "Error: \(error.localizedDescription)"
        }
    }
}
#endif

#Preview("Editor") {
    EditorSettingsView()
    #if os(macOS)
        .frame(width: 520, height: 900)
    #endif
}

#Preview("OCR Engine") {
    OCREngineSettingsView()
        #if os(macOS)
        .frame(width: 520, height: 420)
        #endif
}

#Preview("Engine picker — Quality") {
    Form {
        Section {
            OCREngineChoicePicker(selection: .appleIntelligence, select: { _ in })
        } footer: {
            Text(DeviceCategory.current.qualityModeWarmthNote)
        }
    }
    .formStyle(.grouped)
    #if os(macOS)
    .frame(width: 520, height: 280)
    #endif
}

#Preview("Engine picker — Fast, unavailable") {
    Form {
        Section {
            OCREngineChoicePicker(selection: .vision, select: { _ in })
                .disabled(true)
        } footer: {
            Text(DeviceCategory.current.appleIntelligenceUnavailableNote)
        }
    }
    .formStyle(.grouped)
    #if os(macOS)
    .frame(width: 520, height: 260)
    #endif
}

#if os(macOS)
// MARK: - macOS Settings window
//
// ⚠️ WORKAROUND: a custom `Window` scene stands in for SwiftUI's `Settings` scene, which is made for tabs along the top and not for a sidebar. The window follows the HIG for settings windows: opened with ⌘, via `OpenSettingsCommand`, non-resizable (`.windowResizability(.contentSize)` in `MultiScanApp`), minimize/zoom disabled below, title tracks the pane.
//
// Tried again on macOS 27.4, in a small app of its own. The native scene gives the window the toolbar style of a preferences window whatever the content (`.windowToolbarStyle(.unified)` changes nothing), so a sidebar's title bar is 88 points high instead of 52. That is so with `NavigationSplitView` and with a `TabView` in the `.sidebarAdaptable` style; with the tab view the title doesn't follow the pane either.
// If a future release fixes it: replace the `Window` in `MultiScanApp` with `Settings { SettingsView() }`, delete `OpenSettingsCommand` and its `CommandGroup(replacing: .appSettings)`, and drop the two window behaviors below.

enum SettingsPane: String, CaseIterable, Identifiable {
    case importAndStorage
    case editor
    case ocrEngine

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .importAndStorage: String(localized: "Import and Storage")
        case .editor: String(localized: "Editor")
        case .ocrEngine: String(localized: "OCR Engine")
        }
    }

    var icon: String {
        switch self {
        case .importAndStorage: "square.and.arrow.down"
        case .editor: "eye"
        case .ocrEngine: "text.viewfinder"
        }
    }
}

struct SettingsView: View {
    @AppStorage("settingsSelectedPane") private var selectedPaneRawValue: String = SettingsPane.importAndStorage.rawValue

    private var selectedPane: Binding<SettingsPane> {
        Binding(
            get: { SettingsPane(rawValue: selectedPaneRawValue) ?? .importAndStorage },
            set: { selectedPaneRawValue = $0.rawValue }
        )
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: selectedPane) { pane in
                Label(pane.displayName, systemImage: pane.icon)
                    .tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 220)
        } detail: {
            switch selectedPane.wrappedValue {
            case .importAndStorage:
                ImportAndStorageSettingsView()
            case .editor:
                EditorSettingsView()
            case .ocrEngine:
                OCREngineSettingsView()
            }
        }
        .navigationTitle(selectedPane.wrappedValue.displayName)
        // ⚠️ WORKAROUND: the native Settings scene does this itself.
        .windowMinimizeBehavior(.disabled)
        .windowResizeBehavior(.disabled)
    }
}

/// App menu ▸ Settings… (⌘,). Part of the custom-window workaround above.
struct OpenSettingsCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…", systemImage: "gear") {
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

#Preview("Settings Pane (English)") {
    SettingsView()
        .environment(\.locale, Locale(identifier: "en"))
}

#Preview("Settings Pane (es-419)") {
    SettingsView()
        .environment(\.locale, Locale(identifier: "es-419"))
}

#else
// MARK: - iOS / iPadOS Settings sheet

struct SettingsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    ImportAndStorageSettingsView()
                        .navigationTitle("Import and Storage")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label("Import and Storage", systemImage: "square.and.arrow.down")
                }

                NavigationLink {
                    EditorSettingsView()
                        .navigationTitle("Editor")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label("Editor", systemImage: "eye")
                }

                NavigationLink {
                    OCREngineSettingsView()
                        .navigationTitle("OCR Engine")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label("OCR Engine", systemImage: "text.viewfinder")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label("Done", systemImage: "checkmark")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glassProminent)
                }
            }
        }
    }
}
#endif

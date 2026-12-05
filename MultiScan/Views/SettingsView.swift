//
//  SettingsView.swift
//  MultiScan
//
//  The settings surface on every platform. macOS presents `SettingsView` in a custom `Window` scene (see the workaround note below); iOS/iPadOS present `SettingsSheetView` from the Home screen's gear button. Both host the same panes.
//
//  Panes: Import & Storage (import options, intelligence toggles, iCloud), Viewer, and — DEBUG builds only — OCR Engine (Vision vs. an on-device Core AI model vs. an LM Studio server).
//

import SwiftUI
import SwiftData
#if DEBUG
import CloudKit
#endif

// MARK: - Panes (shared)

struct ImportAndStorageSettingsView: View {
    @AppStorage(DefaultsKey.optimizeImagesOnImport) private var optimizeImagesOnImport = false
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
                Toggle("Automatically title projects", isOn: $autoTitleProjects)
            } header: {
                Text("Intelligence")
            } footer: {
                Text(ProjectTitleSuggester.isModelAvailable
                     ? "Apple Intelligence can automatically title new projects based on detected titles or content."
                     : "Apple Intelligence isn't available on this device.")
            }

            // "Detect chapters" lived in the Intelligence section. Automatic chapter detection is on hold (see ChapterDetector.swift); chapters are marked by hand from a page's context menu.

            Section {
                Toggle("Sync projects with iCloud", isOn: $iCloudSyncEnabled)
                    .onChange(of: iCloudSyncEnabled) { oldValue, newValue in
                        // Don't process if alert is already showing (means we're reverting the toggle)
                        guard oldValue != newValue, !showRestartAlert else { return }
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
    }
}

struct ViewerSettingsView: View {
    @AppStorage(DefaultsKey.viewerBackground) private var viewerBackground = ViewerBackground.system.rawValue
    private let navigationSettings = NavigationSettings.shared

    var body: some View {
        Form {
            Section("Viewer") {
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
                Text("When a filter is active, the previous and next page buttons will skip pages that don't match the filter.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - OCR Engine (DEBUG builds only)

#if DEBUG
/// Chooses what produces page text on import. Vision always runs for layout; this picks what *also* runs and wins. Debug-only until a downloadable model ships — see `OCREngine.swift`.
struct OCREngineSettingsView: View {
    private let settings = OCREngineSettings.shared

    /// What the model server has, as last asked (opening the pane, changing the address, Test Connection, and after loading or unloading).
    @State private var catalog: ModelServerCatalog?
    @State private var connectionStatus: String?
    @State private var isTestingConnection = false
    /// "Loading…" / "Unloading…" while Settings is changing what the server has in memory.
    @State private var modelOperation: String?
    @State private var showModelFolderPicker = false

    var body: some View {
        @Bindable var settings = settings

        Form {
            Section {
                Picker("Engine", selection: $settings.kind) {
                    ForEach(OCREngineKind.availableOnThisPlatform, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                Toggle("Always ask which model to use", isOn: $settings.asksEachImport)
            } header: {
                Text("OCR Engine (Debug)")
            }

            if settings.kind == .coreAI {
                Section {
                    LabeledContent("Model folder") {
                        Text(settings.coreAIModelURL?.lastPathComponent ?? String(localized: "None"))
                            .foregroundStyle(settings.coreAIModelURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                    }
                    Button("Choose Exported Model Folder…") { showModelFolderPicker = true }
                } header: {
                    Text("On-device model")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("An export from the coreai-models tooling: a folder with the .aimodel and its tokenizer. The model must accept an image and produce text. Loading happens on the first page of an import and can take a while unless the model was compiled ahead of time.")
                        #if !canImport(CoreAILanguageModels)
                        Label("The CoreAILanguageModels module isn't linked yet; imports will fall back to Vision. Add the apple/coreai-models package to the MultiScan target.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        #endif
                    }
                }
            }

            #if os(macOS)
            if settings.kind == .modelServer {
                modelServerSection
                modelOptionsSection
            }
            #endif

            if settings.kind != .vision {
                Section("Prompt") {
                    TextEditor(text: $settings.transcriptionPrompt)
                        .font(.caption.monospaced())
                        .frame(minHeight: 120)
                    HStack {
                        Button("Reset to Default") { settings.resetPrompt() }
                        Spacer()
                        LabeledContent("Timeout per page") {
                            TextField("", value: $settings.transformerTimeout, format: .number)
                                .frame(width: 60)
                                .multilineTextAlignment(.trailing)
                            Text("s")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $showModelFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                // The folder is copied into Application Support so the app keeps access without a security-scoped bookmark.
                settings.coreAIModelURL = Self.installModelFolder(from: url) ?? url
            }
        }
    }

    #if os(macOS)
    // MARK: Model server

    /// The model the settings point at, as the server describes it.
    private var selectedModel: ServerModel? {
        catalog?.model(for: settings.serverModelID)
    }

    private var modelServerSection: some View {
        @Bindable var settings = settings
        return Section {
            Picker("Server", selection: $settings.serverPreset) {
                ForEach(ModelServerPreset.allCases, id: \.self) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            TextField("Address", text: Binding(
                get: { settings.serverBaseURL.absoluteString },
                set: { if let url = URL(string: $0.trimmingCharacters(in: .whitespaces)), url.scheme != nil { settings.serverBaseURL = url } }
            ))
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()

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
                    // A different server has different models. Wait out the typing of an address before asking.
                    catalog = nil
                    connectionStatus = nil
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled else { return }
                    await refreshCatalog(announcing: false)
                }
        } header: {
            Text("Model server")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Any server with an OpenAI-style chat API works. Make sure you are using a vision-capable model.")
                if let connectionStatus {
                    Text(connectionStatus)
                        .lineLimit(3)
                }
            }
        }
    }

    private var modelOptionsSection: some View {
        @Bindable var settings = settings
        let managesModels = catalog?.managesModels == true
        return Section {
            if managesModels {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        if modelOperation != nil { ProgressView().controlSize(.small) }
                        Text(modelOperation ?? modelStatus)
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Context length") {
                    TextField("", value: Binding(
                        get: { settings.serverContextLength > 0 ? settings.serverContextLength : nil },
                        set: { settings.serverContextLength = max(0, $0 ?? 0) }
                    ), format: .number, prompt: Text("Default"))
                    .frame(width: 90)
                    .multilineTextAlignment(.trailing)
                    Text("tokens")
                }
                HStack {
                    if selectedModel?.isLoaded == true {
                        Button("Reload with This Context Length") { loadSelectedModel() }
                        Button("Unload") { unloadSelectedModel() }
                    } else {
                        Button("Load Model Now") { loadSelectedModel() }
                    }
                }
                .disabled(selectedModel == nil || modelOperation != nil)
            }

            LabeledContent("Output limit") {
                TextField("", value: Binding(
                    get: { settings.serverMaxOutputTokens > 0 ? settings.serverMaxOutputTokens : nil },
                    set: { settings.serverMaxOutputTokens = max(0, $0 ?? 0) }
                ), format: .number, prompt: Text("None"))
                .frame(width: 90)
                .multilineTextAlignment(.trailing)
                Text("tokens")
            }
            Picker("Page image size", selection: $settings.serverImageMaxPixelSize) {
                ForEach(imageSizeChoices, id: \.self) { size in
                    Text("\(size) px", comment: "Longest side of the page image sent to the model").tag(size)
                }
            }
            Toggle("Let the model think before answering", isOn: $settings.serverAllowsReasoning)
        } header: {
            Text("Model options")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if managesModels {
                    Text("Leave this empty for the server's default.")
                } else if catalog != nil {
                    Text("This server sets the context length itself.")
                }
                ForEach(modelWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    /// The offered image sizes, plus the stored one if it isn't among them.
    private var imageSizeChoices: [Int] {
        let choices = OCREngineSettings.imageSizeChoices
        return choices.contains(settings.serverImageMaxPixelSize) ? choices : (choices + [settings.serverImageMaxPixelSize]).sorted()
    }

    /// What the server says about the selected model: loaded (and with which context) or not.
    private var modelStatus: String {
        guard let model = selectedModel else {
            return settings.serverModelID.isEmpty
                ? String(localized: "No model is loaded")
                : String(localized: "The server doesn't list this model")
        }
        guard let instance = model.preferredInstance else { return String(localized: "Not loaded") }
        guard let context = instance.contextLength else { return String(localized: "Loaded") }
        return String(localized: "Loaded with a context of \(context) tokens")
    }

    private var modelWarnings: [String] {
        guard let model = selectedModel else { return [] }
        var warnings: [String] = []
        if model.supportsVision == false {
            warnings.append(String(localized: "This model can't read images."))
        }
        if let loaded = model.preferredInstance?.contextLength, settings.serverContextLength > loaded {
            warnings.append(String(localized: "The model is loaded with a smaller context than the one set here. MultiScan uses it as it is; reload it to change that."))
        }
        if let maximum = model.maxContextLength, settings.serverContextLength > maximum {
            warnings.append(String(localized: "This model's context can be at most \(maximum) tokens."))
        }
        if model.reasonsByDefault, model.canTurnReasoningOff == false, !settings.serverAllowsReasoning {
            warnings.append(String(localized: "This model's thinking can't be turned off."))
        }
        return warnings
    }

    private func testConnection() {
        isTestingConnection = true
        connectionStatus = nil
        Task {
            defer { isTestingConnection = false }
            await refreshCatalog(announcing: true)
        }
    }

    /// Asks the server what it has. `announcing` puts the outcome under the Test Connection button; the quiet form is for keeping the pane current.
    private func refreshCatalog(announcing: Bool) async {
        let base = settings.serverBaseURL
        do {
            let fetched = try await ModelServerAPI.catalog(baseURL: base, apiKey: settings.serverAPIKey, timeout: announcing ? 10 : 3)
            guard base == settings.serverBaseURL else { return }
            catalog = fetched
            guard announcing else { return }
            let usable = fetched.transcriptionModels
            if usable.isEmpty {
                connectionStatus = String(localized: "Connected, but the server has no models that can read a page.")
            } else if fetched.managesModels {
                connectionStatus = String(localized: "Connected: \(usable.count) models available, \(usable.filter(\.isLoaded).count) loaded.")
            } else {
                connectionStatus = String(localized: "Connected: \(usable.count) models available.")
            }
        } catch is CancellationError {
        } catch {
            guard base == settings.serverBaseURL else { return }
            catalog = nil
            if announcing { connectionStatus = error.localizedDescription }
        }
    }

    /// Loads the selected model with the context length set here — after unloading the copies already in memory, so "reload" never leaves two.
    private func loadSelectedModel() {
        guard let model = selectedModel else { return }
        let base = settings.serverBaseURL
        let apiKey = settings.serverAPIKey
        let requested = settings.serverContextLength > 0 ? min(settings.serverContextLength, model.maxContextLength ?? settings.serverContextLength) : nil
        modelOperation = String(localized: "Loading…")
        connectionStatus = nil
        Task {
            do {
                for instance in model.loadedInstances {
                    try await ModelServerAPI.unload(instanceID: instance.id, baseURL: base, apiKey: apiKey)
                }
                _ = try await ModelServerAPI.load(model: model.id, contextLength: requested, baseURL: base, apiKey: apiKey)
            } catch {
                connectionStatus = error.localizedDescription
            }
            modelOperation = nil
            await refreshCatalog(announcing: false)
        }
    }

    private func unloadSelectedModel() {
        guard let model = selectedModel else { return }
        let base = settings.serverBaseURL
        let apiKey = settings.serverAPIKey
        modelOperation = String(localized: "Unloading…")
        connectionStatus = nil
        Task {
            do {
                for instance in model.loadedInstances {
                    try await ModelServerAPI.unload(instanceID: instance.id, baseURL: base, apiKey: apiKey)
                }
            } catch {
                connectionStatus = error.localizedDescription
            }
            modelOperation = nil
            await refreshCatalog(announcing: false)
        }
    }
    #endif

    /// Copies an exported model folder into `Application Support/MultiScan/Models/<name>` and returns the new location.
    private static func installModelFolder(from url: URL) -> URL? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let destination = support.appending(path: "MultiScan/Models/\(url.lastPathComponent)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: url, to: destination)
            return destination
        } catch {
            print("Model install failed: \(error)")
            return nil
        }
    }
}
#endif

// MARK: - CloudKit debug tools (DEBUG builds only)

#if DEBUG
/// Direct CloudKit status and access checks that bypass SwiftData, for diagnosing sync setup.
private struct CloudKitDebugSection: View {
    let iCloudSyncEnabled: Bool

    @Environment(\.modelContext) private var modelContext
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

            LabeledContent("Container Active") {
                Text(SchemaVersioning.isICloudSyncEnabled ? "Yes" : "No (restart required)")
                    .foregroundStyle(SchemaVersioning.isICloudSyncEnabled ? .green : .orange)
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
            .disabled(!SchemaVersioning.isICloudSyncEnabled)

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
            try modelContext.save()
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

#if os(macOS)
// MARK: - macOS Settings window
//
// ⚠️ WORKAROUND: a custom `Window` scene stands in for SwiftUI's `Settings` scene, which (last tested in 26.3) breaks with `NavigationSplitView`. The window follows the HIG for settings windows: opened with ⌘, via `OpenSettingsCommand`, non-resizable (`.windowResizability(.contentSize)` in `MultiScanApp`), minimize/zoom disabled below, title tracks the pane.
// If a future release fixes the native scene: replace the `Window` in `MultiScanApp` with `Settings { SettingsView() }`, delete `OpenSettingsCommand` and its `CommandGroup(replacing: .appSettings)`, and drop the `onAppear` button-disabling block.

enum SettingsPane: String, CaseIterable, Identifiable {
    case importAndStorage
    case viewer
    #if DEBUG
    case ocrEngine
    #endif

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .importAndStorage: String(localized: "Import and Storage")
        case .viewer: String(localized: "Viewer")
        #if DEBUG
        case .ocrEngine: String(localized: "OCR Engine")
        #endif
        }
    }

    var icon: String {
        switch self {
        case .importAndStorage: "square.and.arrow.down"
        case .viewer: "eye"
        #if DEBUG
        case .ocrEngine: "cpu"
        #endif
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
            case .viewer:
                ViewerSettingsView()
            #if DEBUG
            case .ocrEngine:
                OCREngineSettingsView()
            #endif
            }
        }
        .navigationTitle(selectedPane.wrappedValue.displayName)
        .onAppear {
            // ⚠️ WORKAROUND: the native Settings scene disables these itself.
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "settings" }) {
                window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
                window.standardWindowButton(.zoomButton)?.isEnabled = false
            }
        }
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
                    ViewerSettingsView()
                        .navigationTitle("Viewer")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label("Viewer", systemImage: "eye")
                }

                #if DEBUG
                NavigationLink {
                    OCREngineSettingsView()
                        .navigationTitle("OCR Engine")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label("OCR Engine (Debug)", systemImage: "cpu")
                }
                #endif
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "checkmark")
                    }
                    .buttonStyle(.glassProminent)
                }
            }
        }
    }
}
#endif

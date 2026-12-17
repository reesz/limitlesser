import SwiftUI

struct SettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var fallbackText = ""
    @State private var connectionState: ConnectionState = .unknown
    @State private var engines: EnginesDTO?
    @State private var config: PipelineConfigDTO?
    @State private var displayName = ""
    @State private var savedDisplayName = ""
    @State private var displayNameLoaded = false

    enum ConnectionState: Equatable {
        case unknown, testing, ok, failed(String)
    }

    var body: some View {
        NavigationStack {
            Form {
                appSection
                serverSection
                accountSection
                fallbackSection
                speakersSection
                recordingSection
                generatedContentSection
                PendantImportSettingsSection()
                permissionsSection
                if let engines {
                    pipelineSection(engines)
                }
                aboutSection
                developerSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        saveDisplayNameIfNeeded()
                        dismiss()
                    }
                }
            }
            .task { await load() }
        }
    }

    private var appSection: some View {
        Section {
            AppIconSettingsLink()
            @Bindable var language = model.appLanguage
            Picker("App language", selection: $language.selection) {
                ForEach(AppLanguage.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
        } header: {
            Text("App")
        } footer: {
            Text("System Default follows your iPhone language. English and Deutsch apply immediately.")
        }
    }

    private var serverSection: some View {
        Section {
            ForEach(model.discovery.servers) { server in
                Button {
                    model.serverConfig.setPrimary(server.url)
                    urlText = server.url.absoluteString
                    Task { await testConnection() }
                } label: {
                    HStack {
                        Label(server.name, systemImage: "bonjour")
                        Spacer()
                        if server.url == model.serverConfig.serverURLs.first {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
            }
            TextField("Server URL", text: $urlText)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit { applyURL() }
            HStack {
                Button("Test connection") {
                    applyURL()
                }
                Spacer()
                switch connectionState {
                case .unknown: EmptyView()
                case .testing: ProgressView().controlSize(.small)
                case .ok: Label("Connected", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).labelStyle(.titleAndIcon).font(.footnote)
                case let .failed(message):
                    Label {
                        Text(LocalizedStringKey(message))
                    } icon: {
                        Image(systemName: "xmark.circle")
                    }
                    .foregroundStyle(.red).font(.footnote)
                }
            }
            if model.serverConfig.activeServerIndex > 0, model.sync.serverReachable {
                Label("Connected via fallback server", systemImage: "arrow.triangle.branch")
                    .foregroundStyle(.orange)
                    .font(.footnote)
            }
        } header: {
            Text("Mac server")
        } footer: {
            Text(
                "The pipeline server on your Mac. Discovered automatically via Bonjour, or enter the address manually."
            )
        }
    }

    private var accountSection: some View {
        Section {
            TextField("Your name", text: $displayName)
                .textContentType(.name)
                .onSubmit { saveDisplayNameIfNeeded() }
        } header: {
            Text("Account")
        } footer: {
            Text(
                "Shown to the server admin. Your library follows your iCloud Keychain to your other devices — no account, no cloud."
            )
        }
    }

    private var fallbackSection: some View {
        Section {
            let servers = Array(model.serverConfig.serverURLStrings.enumerated()).dropFirst()
            ForEach(servers, id: \.offset) { index, urlString in
                HStack {
                    Text(urlString)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if index == model.serverConfig.activeServerIndex, model.sync.serverReachable {
                        Label("Active", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.footnote)
                            .labelStyle(.titleAndIcon)
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        model.serverConfig.removeServer(at: index)
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
            }
            HStack {
                TextField("Fallback URL (e.g. Tailscale)", text: $fallbackText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { addFallback() }
                Button {
                    addFallback()
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .disabled(ServerConfig.normalize(fallbackText) == nil)
            }
        } header: {
            Text("Fallback servers")
        } footer: {
            Text(
                "Tried in order when the primary server is unreachable — for example your Mac's Tailscale address while you're away from home. The app switches back automatically once the primary is available again. A bare address works: http:// and port 8420 are filled in for you."
            )
        }
    }

    private var speakersSection: some View {
        Section {
            NavigationLink {
                SpeakerRegistryView()
            } label: {
                Label("Manage speakers", systemImage: "person.2.badge.gearshape")
            }
        } header: {
            Text("Speakers")
        } footer: {
            Text("Rename recurring speakers and pick the label color used across all recordings.")
        }
    }

    private var recordingSection: some View {
        Section {
            @Bindable var config = model.serverConfig
            Picker("Microphone", selection: $config.micSource) {
                Text("iPhone microphone").tag("builtin")
                Text("Headset / AirPods").tag("bluetooth")
            }
            if config.micSource == "bluetooth" {
                Text(
                    "Headset mics use telephone quality (8–16 kHz) — good for solo notes; switch to the iPhone microphone for conversations."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Picker("Live engine", selection: $config.liveEngine) {
                ForEach(LiveEngineChoice.allCases) { choice in
                    Text(choice.label).tag(choice.rawValue)
                }
            }
            Picker("Recording language", selection: $config.languageHint) {
                Text("German").tag("de")
                Text("English").tag("en")
                Text("Mixed").tag("mixed")
            }
            Picker("Text output language", selection: $config.textOutputLanguage) {
                Text("Match spoken language").tag(TextOutputLanguage.automatic)
                Text("English").tag(TextOutputLanguage.english)
                Text("German").tag(TextOutputLanguage.german)
            }
        } header: {
            Text("Recording")
        } footer: {
            Text(
                "Mac transcription follows mixed spoken languages. While offline, your phone uses its language."
            )
        }
    }

    private var generatedContentSection: some View {
        Section {
            @Bindable var config = model.serverConfig
            Picker("Generated output language", selection: $config.generatedOutputLanguage) {
                Text("System Default").tag(GeneratedOutputLanguage.system)
                Text("English").tag(GeneratedOutputLanguage.english)
                Text("Deutsch").tag(GeneratedOutputLanguage.german)
            }
        } header: {
            Text("Generated content")
        } footer: {
            Text(
                "Used for new generated titles, summaries, topics, chapters, and highlights. Transcription language is unchanged."
            )
        }
    }

    private func pipelineSection(_ engines: EnginesDTO) -> some View {
        Section {
            picker(
                "Chapter detail",
                path: ["steps", "summarize", "granularity"],
                options: ["fine", "medium", "coarse"]
            )
            picker("Final transcription", path: ["steps", "final_asr", "engine"], options: engines.asr)
            picker("Diarization", path: ["steps", "diarization", "engine"], options: engines.diarization)
            if let models = engines.llm.availableModels, !models.isEmpty {
                picker("Clean-up model", path: ["steps", "polish", "model"], options: models)
                picker("Summary model", path: ["steps", "summarize", "model"], options: models)
            }
            LabeledContent("LLM backend") {
                HStack(spacing: 6) {
                    Text(engines.llm.backend)
                    Circle()
                        .fill(engines.llm.ok ? Color.green : Color.red)
                        .frame(width: 8, height: 8)
                }
            }
        } header: {
            Text("Pipeline models")
        } footer: {
            Text("Each processing step can use its own engine and model — changes apply to the next run.")
        }
    }

    private func picker(
        _ title: LocalizedStringKey, path: [String], options: [String]
    ) -> some View {
        Picker(
            title,
            selection: Binding<String>(
                get: {
                    pathValue(path) ?? options.first ?? ""
                },
                set: { newValue in
                    Task { await updateConfig(path: path, value: newValue) }
                }
            )
        ) {
            ForEach(options, id: \.self) { option in
                Text(option.components(separatedBy: "/").last ?? option).tag(option)
            }
        }
    }

    private var permissionsSection: some View {
        Section {
            permissionRow(
                "Microphone",
                status: model.permissions.microphone,
                request: { await model.permissions.requestMicrophone() }
            )
            permissionRow(
                "Speech recognition",
                status: model.permissions.speechRecognition,
                request: { await model.permissions.requestSpeechRecognition() }
            )
            HStack {
                Text("Local network")
                Spacer()
                Text(
                    LocalizedStringKey(
                        model.sync.serverReachable ? "Working" : "Check if offline"
                    )
                )
                .foregroundStyle(model.sync.serverReachable ? .green : .secondary)
                .font(.callout)
            }
            Button("Open system settings") {
                model.permissions.openSystemSettings()
            }
        } header: {
            Text("Permissions")
        } footer: {
            Text(
                "Microphone is required to record. Speech recognition powers on-device live transcription. Local network access is requested automatically when connecting to your Mac."
            )
        }
        .task { model.permissions.refresh() }
    }

    private func permissionRow(
        _ title: LocalizedStringKey,
        status: PermissionsManager.Status,
        request: @escaping () async -> Void
    ) -> some View {
        HStack {
            Text(title)
            Spacer()
            switch status {
            case .granted:
                Label {
                    Text(status.label)
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                }
                .foregroundStyle(.green).font(.callout).labelStyle(.titleAndIcon)
            case .denied:
                Button("Open Settings") { model.permissions.openSystemSettings() }
                    .font(.callout).foregroundStyle(.red)
            case .undetermined:
                Button("Allow…") { Task { await request() } }
                    .font(.callout)
            }
        }
    }

    private var aboutSection: some View {
        Section("Diagnostics") {
            LabeledContent("Sync") {
                Text(LocalizedStringKey(model.sync.serverReachable ? "Online" : "Offline"))
            }
            if let last = model.sync.lastSyncAt {
                LabeledContent("Last sync") {
                    Text(last, style: .relative)
                }
            }
        }
    }

    private var developerSection: some View {
        Section {
            @Bindable var config = model.serverConfig
            Toggle("Developer export", isOn: $config.developerExportEnabled)
        } header: {
            Text("Developer")
        } footer: {
            Text(
                "Adds a share option that downloads the recording's full server artifact bundle as a zip file."
            )
        }
    }

    // MARK: - Actions

    private func load() async {
        urlText = model.serverConfig.baseURL.absoluteString
        await testConnection()
        engines = try? await model.api.engines()
        config = try? await model.api.getConfig()
        if !displayNameLoaded, let me = try? await model.api.me() {
            displayName = me.displayName
            savedDisplayName = me.displayName
            displayNameLoaded = true
        }
    }

    private func saveDisplayNameIfNeeded() {
        guard displayName != savedDisplayName else { return }
        let name = displayName
        savedDisplayName = name
        Task { try? await model.api.updateMe(displayName: name) }
    }

    private func applyURL() {
        guard let url = ServerConfig.normalize(urlText) else {
            connectionState = .failed("Invalid URL")
            return
        }
        urlText = url.absoluteString
        model.serverConfig.setPrimary(url)
        Task { await testConnection() }
    }

    private func addFallback() {
        guard let url = ServerConfig.normalize(fallbackText) else { return }
        model.serverConfig.addFallback(url)
        fallbackText = ""
        Task { await model.sync.tick() }
    }

    private func testConnection() async {
        connectionState = .testing
        if await model.api.health() {
            connectionState = .ok
            await model.sync.tick()
        } else {
            connectionState = .failed(String(localized: "Not reachable"))
        }
    }

    private func pathValue(_ path: [String]) -> String? {
        guard let config else { return nil }
        var current: JSONValue? = config.raw
        for key in path {
            guard case let .object(dict) = current else { return nil }
            current = dict[key]
        }
        return current?.stringValue
    }

    private func updateConfig(path: [String], value: String) async {
        guard var root = config?.raw else { return }
        root = Self.setting(root, path: path[...], to: .string(value))
        var updated = config
        updated?.raw = root
        guard let updated else { return }
        try? await model.api.putConfig(updated)
        config = try? await model.api.getConfig()
    }

    private static func setting(
        _ value: JSONValue,
        path: ArraySlice<String>,
        to newValue: JSONValue
    ) -> JSONValue {
        guard let key = path.first else { return newValue }
        guard case var .object(dict) = value else { return value }
        dict[key] = setting(dict[key] ?? .object([:]), path: path.dropFirst(), to: newValue)
        return .object(dict)
    }
}

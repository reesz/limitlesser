import SwiftData
import SwiftUI
import UIKit

/// Where to land when opening a recording from search: position the scrubber
/// at t0 and expand the outline down to the chapter (deep = segment level).
struct SessionFocus: Equatable {
    let recordingID: String
    let t0: Double
    let deep: Bool
}

struct RecordingDeletionFailure: Identifiable, Equatable, Sendable {
    let message: String

    var id: String {
        message
    }
}

struct RecordingDeletionOutcome: Equatable, Sendable {
    let failure: RecordingDeletionFailure?

    var shouldDismiss: Bool {
        failure == nil
    }

    @MainActor
    static func perform(
        _ operation: @MainActor () async throws -> Void
    ) async -> RecordingDeletionOutcome {
        do {
            try await operation()
            return RecordingDeletionOutcome(failure: nil)
        } catch {
            let message = (error as? APIError)?.technicalDescription
                ?? error.localizedDescription
            return RecordingDeletionOutcome(
                failure: RecordingDeletionFailure(message: message)
            )
        }
    }
}

enum RecordingServerScope {
    static func includes(
        recordingServerKey: String?,
        isLocalOnly: Bool,
        activeServerKey: String
    ) -> Bool {
        isLocalOnly || recordingServerKey == nil || recordingServerKey == activeServerKey
    }
}

struct LibraryDetailIdentity: Hashable {
    let recordingID: String
    let serverKey: String
}

struct LibrarySelectionScope: Equatable {
    let serverKey: String
    private let recordingIDs: Set<String>

    init(serverKey: String, recordingIDs: [String]) {
        self.serverKey = serverKey
        self.recordingIDs = Set(recordingIDs)
    }

    func retaining(selection: String?) -> String? {
        guard let selection, recordingIDs.contains(selection) else { return nil }
        return selection
    }

    func detailIdentity(recordingID: String) -> LibraryDetailIdentity {
        LibraryDetailIdentity(recordingID: recordingID, serverKey: serverKey)
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    @State private var showRecorder = false
    @State private var showPendantImport = false
    /// Live query: rows appear the moment the sync engine saves them —
    /// no polling, no gap between "loaded" and "visible".
    @Query(sort: \RecordingEntity.createdAt, order: .reverse)
    private var recordings: [RecordingEntity]
    @Query(sort: \PausedRecordingEntity.startedAt, order: .reverse)
    private var drafts: [PausedRecordingEntity]
    @State private var draftOpenFailed = false
    @State private var selection: String?
    @State private var query = ""
    @State private var searchResults: [SearchGroupDTO] = []
    @State private var searching = false
    @State private var pendingFocus: SessionFocus?
    @State private var knownSpeakers: [SpeakerDTO] = []
    @State private var speakerFilterID: String?
    @State private var showSpeakerRegistry = false
    @State private var folders: [FolderDTO] = []
    @State private var folderFilterID: String?
    @State private var showFolderManager = false
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var folderPickTarget: FolderPickTarget?
    @State private var shareTarget: ShareTarget?
    @State private var deletionFailure: RecordingDeletionFailure?

    struct FolderPickTarget: Identifiable {
        let id: String
        let currentFolderID: String?
    }

    struct ShareTarget: Identifiable {
        let id: String
    }

    private var serverScopedDrafts: [PausedRecordingEntity] {
        drafts.filter {
            $0.serverKey == nil || $0.serverKey == model.serverConfig.activeServerKey
        }
    }

    private var pausedRecordings: [PausedRecordingEntity] {
        // A resumed take keeps its last checkpoint on disk until the next pause
        // or stop. Only the mini bar should represent it while minimized.
        serverScopedDrafts.filter { $0.id != model.recorder.currentRecordingID }
    }

    /// Only the active server's mirrors (plus local-only and not-yet-stamped
    /// rows) — a recording must never be listed when the active server cannot
    /// serve its details.
    private var serverScopedRecordings: [RecordingEntity] {
        let activeKey = model.serverConfig.activeServerKey
        let draftIDs = Set(serverScopedDrafts.map(\.id))
        return recordings.filter {
            !draftIDs.contains($0.id) && RecordingServerScope.includes(
                recordingServerKey: $0.serverKey,
                isLocalOnly: $0.isLocalOnly,
                activeServerKey: activeKey
            )
        }
    }

    private var selectionScope: LibrarySelectionScope {
        LibrarySelectionScope(
            serverKey: model.serverConfig.activeServerKey,
            recordingIDs: serverScopedRecordings.map(\.id)
        )
    }

    private var displayedRecordings: [RecordingEntity] {
        serverScopedRecordings.filter { recording in
            (speakerFilterID == nil || recording.speakerIDs.contains(speakerFilterID!))
                && (folderFilterID == nil || recording.folderID == folderFilterID)
        }
    }

    /// Recordings whose auto-upload retries were exhausted — they wait for
    /// an explicit Upload tap.
    private var pausedUploadRecordings: [RecordingEntity] {
        serverScopedRecordings.filter(\.uploadPaused)
    }

    var body: some View {
        NavigationSplitView {
            list
                .refreshable { await model.sync.refreshLibrary() }
                .navigationTitle("Limitlesser")
                .searchable(text: $query, prompt: "Titles, transcripts, chapters")
                .searchToolbarBehavior(.minimize)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        SettingsButton()
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button("New Folder…", systemImage: "folder.badge.plus") {
                                showNewFolderAlert = true
                            }
                            Button("Manage Folders…", systemImage: "folder.badge.gearshape") {
                                showFolderManager = true
                            }
                        } label: {
                            Label("Folders", systemImage: "folder")
                        }
                        .accessibilityLabel("Folders")
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            if !knownSpeakers.isEmpty {
                                Picker("Speaker", selection: $speakerFilterID) {
                                    Text("All recordings").tag(String?.none)
                                    ForEach(knownSpeakers) { speaker in
                                        Label {
                                            Text(speaker.name)
                                        } icon: {
                                            Image(uiImage: model.avatars.menuIcon(
                                                for: speaker.id,
                                                colorHex: speaker.color
                                                    ?? SpeakerPalette.defaultHex(for: speaker.id)
                                            ))
                                        }
                                        .tag(String?.some(speaker.id))
                                    }
                                }
                                Divider()
                            }
                            Button("Manage speakers…", systemImage: "person.2.badge.gearshape") {
                                showSpeakerRegistry = true
                            }
                        } label: {
                            Label(
                                "Speakers",
                                systemImage: speakerFilterID == nil ? "person.2" : "person.2.fill"
                            )
                        }
                        .accessibilityLabel("Speakers: filter and manage")
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            withAnimation {
                                showPendantImport.toggle()
                            }
                        } label: {
                            Label("Pendant Recording Import", systemImage: "web.camera.fill")
                        }
                        .accessibilityLabel("Pendant Recording Import")
                    }
                    DefaultToolbarItem(kind: .search, placement: .bottomBar)
                    ToolbarSpacer(.flexible, placement: .bottomBar)
                    ToolbarItem(placement: .bottomBar) {
                        Button {
                            showRecorder = true
                        } label: {
                            Label("Record", systemImage: "record.circle.fill")
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.red)
                        .accessibilityLabel("Start recording")
                    }
                }
                .task(id: query) {
                    await runSearch()
                }
                .task(id: model.sync.lastSyncAt) {
                    knownSpeakers = await (try? model.api.speakers()) ?? knownSpeakers
                    folders = await (try? model.api.folders()) ?? folders
                    if let filter = folderFilterID, !folders.contains(where: { $0.id == filter }) {
                        folderFilterID = nil
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if model.recorder.state != .idle {
                        MiniRecorderBar(
                            recorder: model.recorder,
                            onOpen: { showRecorder = true }
                        )
                    }
                }
        } detail: {
            if let selection {
                SessionView(
                    recordingID: selection,
                    focus: pendingFocus?.recordingID == selection ? pendingFocus : nil,
                    serverKey: selectionScope.serverKey
                )
                .id(selectionScope.detailIdentity(recordingID: selection))
            } else {
                ContentUnavailableView(
                    "No recording selected",
                    systemImage: "waveform",
                    description: Text("Pick a conversation or start a new recording.")
                )
            }
        }
        .fullScreenCover(isPresented: $showRecorder) {
            RecordView { recordingID in
                selection = recordingID
            }
        }
        .alert("Could not open the paused recording.", isPresented: $draftOpenFailed) {
            Button("OK", role: .cancel) {}
        }
        .sheet(item: $folderPickTarget) { target in
            FolderPickerSheet(recordingID: target.id, currentFolderID: target.currentFolderID)
        }
        .sheet(item: $shareTarget) { target in
            ShareSheetView(recordingID: target.id)
        }
        .alert(item: $deletionFailure) { failure in
            Alert(
                title: Text("Couldn’t Delete Recording"),
                message: Text(failure.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .onChange(of: selectionScope) { _, scope in
            // A deleted or off-server recording must not leave a dangling detail view.
            selection = scope.retaining(selection: selection)
        }
        .sheet(
            isPresented: $showFolderManager,
            onDismiss: {
                Task {
                    folders = await (try? model.api.folders()) ?? folders
                    if let filter = folderFilterID,
                       !folders.contains(where: { $0.id == filter }) {
                        folderFilterID = nil
                    }
                }
            },
            content: {
                FolderManagerView()
            }
        )
        .alert("New Folder", isPresented: $showNewFolderAlert) {
            TextField("Name", text: $newFolderName)
            Button("Create") {
                Task {
                    let name = newFolderName.trimmingCharacters(in: .whitespaces)
                    newFolderName = ""
                    if !name.isEmpty {
                        try? await model.api.createFolder(name: name)
                        folders = await (try? model.api.folders()) ?? folders
                    }
                }
            }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        }
        .sheet(isPresented: $showSpeakerRegistry) {
            NavigationStack {
                SpeakerRegistryView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showSpeakerRegistry = false }
                        }
                    }
            }
        }
    }

    private var list: some View {
        List(selection: $selection) {
            if showPendantImport {
                PendantImportView()
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if serverScopedRecordings.isEmpty, pausedRecordings.isEmpty, query.isEmpty,
               model.recorder.state == .idle {
                Group {
                    if !model.sync.initialLoadComplete {
                        ProgressView("Loading recordings…")
                    } else if !model.sync.serverReachable {
                        ContentUnavailableView(
                            "Server unreachable",
                            systemImage: "wifi.slash",
                            description: Text("Recordings on your Mac appear once it's back on the network.")
                        )
                    } else {
                        ContentUnavailableView(
                            "No recordings yet",
                            systemImage: "mic",
                            description: Text("Tap record to capture your first conversation.")
                        )
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if !query.isEmpty {
                searchSection
            } else {
                if !pausedRecordings.isEmpty {
                    Section("Paused") {
                        ForEach(pausedRecordings) { draft in
                            Button {
                                if model.recorder.openPaused(draft) {
                                    showRecorder = true
                                } else {
                                    draftOpenFailed = true
                                }
                            } label: {
                                PausedRecordingRow(draft: draft)
                            }
                            .buttonStyle(.plain)
                            .disabled(model.recorder.state != .idle)
                        }
                    }
                }
                if !folders.isEmpty {
                    Section {
                        Picker("Folder", selection: $folderFilterID) {
                            Image(uiImage: Self.segmentImage(
                                title: String(localized: "All", locale: locale),
                                systemImage: "rectangle.stack"
                            ))
                            .accessibilityLabel(Text("All"))
                            .tag(String?.none)
                            ForEach(folders) { folder in
                                Image(uiImage: Self.segmentImage(
                                    title: folder.name,
                                    systemImage: folder.icon ?? "folder"
                                ))
                                .accessibilityLabel(Text(verbatim: folder.name))
                                .tag(String?.some(folder.id))
                            }
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                    }
                    .listSectionSpacing(8)
                }
                Section {
                    if model.sync.authRejected {
                        Label(
                            "Server rejected this device's account key — update the Mac server to a build with accounts.",
                            systemImage: "person.crop.circle.badge.exclamationmark"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                    if !model.sync.serverReachable {
                        Label(
                            "Mac server unreachable — recordings stay on this device until it returns.",
                            systemImage: "wifi.slash"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                    if model.sync.serverReachable, !pausedUploadRecordings.isEmpty {
                        HStack(spacing: 8) {
                            Label(
                                "\(pausedUploadRecordings.count) recordings waiting",
                                systemImage: "arrow.up.circle"
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            Spacer()
                            Button("Upload all") {
                                let ids = pausedUploadRecordings.map(\.id)
                                Task { await model.sync.retryUploads(recordingIDs: ids) }
                            }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderless)
                        }
                    }
                    if speakerFilterID != nil, displayedRecordings.isEmpty {
                        ContentUnavailableView(
                            "No recordings with this speaker",
                            systemImage: "person.2.slash",
                            description: Text("Recordings appear here once this voice is detected in them.")
                        )
                    }
                    ForEach(displayedRecordings, id: \.id) { recording in
                        RecordingRow(
                            recording: recording,
                            serverReachable: model.sync.serverReachable,
                            retryUpload: {
                                Task { await model.sync.retryUpload(recordingID: recording.id) }
                            }
                        )
                        .tag(recording.id)
                        .contextMenu {
                            Button("Share…", systemImage: "square.and.arrow.up") {
                                shareTarget = ShareTarget(id: recording.id)
                            }
                            Button("Set Folder…", systemImage: "folder") {
                                folderPickTarget = FolderPickTarget(
                                    id: recording.id, currentFolderID: recording.folderID
                                )
                            }
                        }
                    }
                    .onDelete { indexSet in
                        Task {
                            let doomed = indexSet.map { displayedRecordings[$0].id }
                            for id in doomed {
                                let outcome = await RecordingDeletionOutcome.perform {
                                    try await model.sync.deleteRecording(id: id)
                                }
                                if let failure = outcome.failure {
                                    deletionFailure = failure
                                    break
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var searchSection: some View {
        if searching, searchResults.isEmpty {
            HStack {
                ProgressView().controlSize(.small)
                Text("Searching…").foregroundStyle(.secondary)
            }
        } else if searchResults.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            ForEach(searchResults.filter { $0.semantic != true }) { group in
                Section {
                    Button {
                        pendingFocus = nil
                        selection = group.recording.id
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "waveform")
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.recording.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(RecordingRow.displayDate(group.recording.createdAt, locale: locale))
                                    if let duration = group.recording.durationS {
                                        Text("· \(TimelineModel.timeText(duration))")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)

                    ForEach(group.chapters) { chapter in
                        SearchChapterRow(
                            chapter: chapter,
                            openAt: { t0, deep in
                                pendingFocus = SessionFocus(
                                    recordingID: group.recording.id, t0: t0, deep: deep
                                )
                                selection = group.recording.id
                            }
                        )
                    }
                }
            }

            let related = searchResults.filter { $0.semantic == true }
            if !related.isEmpty {
                Section("Related") {
                    ForEach(related) { group in
                        Button {
                            pendingFocus = nil
                            selection = group.recording.id
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.recording.title)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    if let snippet = group.snippet, !snippet.isEmpty {
                                        Text(snippet)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func runSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else {
            searchResults = []
            searching = false
            return
        }
        searching = true
        try? await Task.sleep(for: .milliseconds(250)) // debounce while typing
        guard !Task.isCancelled else { return }
        searchResults = await (try? model.api.search(query: trimmed)) ?? []
        searching = false
    }

    /// UISegmentedControl can display a title or an image, but not both.
    /// Bake the folder symbol and title into one template image so the
    /// segmented control can tint the complete label for each state.
    private static func segmentImage(title: String, systemImage: String) -> UIImage {
        let font = UIFont.systemFont(ofSize: 13, weight: .medium)
        let symbol = UIImage(
            systemName: systemImage,
            withConfiguration: UIImage.SymbolConfiguration(font: font)
        ) ?? UIImage()
        let spacing: CGFloat = 5
        let text = NSAttributedString(string: title, attributes: [.font: font])
        let textSize = text.size()
        let size = CGSize(
            width: symbol.size.width + spacing + ceil(textSize.width),
            height: max(symbol.size.height, ceil(textSize.height))
        )
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            symbol.draw(at: CGPoint(x: 0, y: (size.height - symbol.size.height) / 2))
            text.draw(at: CGPoint(
                x: symbol.size.width + spacing,
                y: (size.height - textSize.height) / 2
            ))
        }
        return image.withRenderingMode(.alwaysTemplate)
    }
}

private struct PausedRecordingRow: View {
    let draft: PausedRecordingEntity

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(.orange)
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                if let title = draft.title {
                    Text(verbatim: title).lineLimit(1)
                } else {
                    Text("Recording paused")
                }
                Text(draft.startedAt, format: .dateTime.day().month().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(TimelineModel.timeText(draft.durationS))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

struct RecordingRow: View {
    @Environment(\.locale) private var locale
    let recording: RecordingEntity
    var serverReachable = true
    var retryUpload: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            statusIcon
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(recording.title)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(Self.displayDate(recording.createdAt, locale: locale))
                    if let duration = recording.durationS {
                        Text("· \(TimelineModel.timeText(duration))")
                    }
                    if let folder = recording.folderName {
                        Text("·")
                        Image(systemName: recording.folderIcon ?? "folder")
                            .imageScale(.small)
                        Text(folder)
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                uploadStatus
                if !recording.speakerNames.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: "person.2.fill")
                            .foregroundStyle(.tertiary)
                        speakerLine
                    }
                    .font(.caption2)
                    .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var uploadStatus: some View {
        let presentation = RecordingUploadPresentation.make(
            recording: recording,
            serverReachable: serverReachable,
            locale: locale
        )
        if presentation.canRetry {
            Button(presentation.statusText ?? "Upload failed — Retry") {
                retryUpload?()
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.semibold))
            // Red only for failures; a waiting manual upload is not an error.
            .foregroundStyle(
                presentation.isTerminalFailure ? AnyShapeStyle(.red) : AnyShapeStyle(.tint)
            )
        } else if let statusText = presentation.statusText {
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let detail = presentation.technicalDetail {
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    /// Names in each speaker's registry label color, comma-separated.
    private var speakerLine: Text {
        recording.speakerNames.enumerated().reduce(Text(verbatim: "")) { line, pair in
            let (index, name) = pair
            let stored = index < recording.speakerColors.count ? recording.speakerColors[index] : ""
            let speakerID = index < recording.speakerIDs.count ? recording.speakerIDs[index] : nil
            let color = SpeakerPalette.color(
                explicit: stored.isEmpty ? nil : stored, speakerID: speakerID
            )
            let styled = Text(name).fontWeight(.medium).foregroundStyle(color ?? Color.secondary)
            let separator = index > 0 ? Text(", ").foregroundStyle(Color.secondary) : Text(verbatim: "")
            return line + separator + styled
        }
    }

    private static let isoParser: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return parser
    }()

    /// "Fr., 8. Aug., 12:44" / "Fri, Aug 8, 12:44 PM" — device-locale format
    /// with a short weekday up front and a spoken month name.
    static func displayDate(_ createdAt: String, locale: Locale = .autoupdatingCurrent) -> String {
        guard let date = isoParser.date(from: String(createdAt.prefix(19))) else {
            return String(createdAt.prefix(16)).replacingOccurrences(of: "T", with: " ")
        }
        let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        if sameYear {
            return date.formatted(
                .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()
                    .locale(locale)
            )
        }
        return date.formatted(
            .dateTime.weekday(.abbreviated).day().month(.abbreviated).year().hour().minute()
                .locale(locale)
        )
    }

    @ViewBuilder private var statusIcon: some View {
        let presentation = RecordingUploadPresentation.make(
            recording: recording,
            serverReachable: serverReachable,
            locale: locale
        )
        if recording.uploadPaused {
            Image(systemName: "arrow.up.circle").foregroundStyle(.secondary)
        } else {
            statusIconByStatus(presentation: presentation)
        }
    }

    @ViewBuilder private func statusIconByStatus(
        presentation: RecordingUploadPresentation
    ) -> some View {
        switch recording.status {
        case "ready":
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "processing":
            if recording.blocked {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                RecordingProgressRing(progress: presentation.progress)
            }
        case "error":
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case "upload_error":
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case "recording":
            Image(systemName: "record.circle").foregroundStyle(.red)
        case "uploading":
            RecordingProgressRing(progress: presentation.progress)
        default:
            Image(systemName: "arrow.up.circle").foregroundStyle(.secondary)
        }
    }
}

struct RecordingUploadPresentation: Equatable {
    let statusText: String?
    let technicalDetail: String?
    let canRetry: Bool
    /// A server-side terminal state; unlike an outbox failure, it cannot be retried locally.
    let isTerminalFailure: Bool
    /// `nil` means there is no trustworthy local or server total yet.
    let progress: Double?

    init(
        statusText: String?,
        technicalDetail: String?,
        canRetry: Bool,
        isTerminalFailure: Bool = false,
        progress: Double?
    ) {
        self.statusText = statusText
        self.technicalDetail = technicalDetail
        self.canRetry = canRetry
        self.isTerminalFailure = isTerminalFailure
        self.progress = progress
    }

    static func make(
        recording: RecordingEntity,
        serverReachable: Bool,
        locale: Locale = .autoupdatingCurrent
    ) -> RecordingUploadPresentation {
        // Auto-retries exhausted: the upload waits for an explicit tap.
        if recording.uploadPaused {
            if serverReachable {
                return RecordingUploadPresentation(
                    statusText: String(localized: "Upload to Mac", locale: locale),
                    technicalDetail: recording.lastUploadError,
                    canRetry: true,
                    progress: nil
                )
            }
            return RecordingUploadPresentation(
                statusText: String(
                    localized: "Waiting — tap Upload when your Mac is back",
                    locale: locale
                ),
                technicalDetail: recording.lastUploadError,
                canRetry: false,
                progress: nil
            )
        }
        if recording.status == "upload_error" || recording.lastUploadError != nil {
            return RecordingUploadPresentation(
                statusText: String(localized: "Upload failed — Retry", locale: locale),
                technicalDetail: recording.lastUploadError,
                canRetry: true,
                isTerminalFailure: true,
                progress: nil
            )
        }
        switch recording.status {
        case "ready":
            return .init(statusText: nil, technicalDetail: nil, canRetry: false, progress: nil)
        case "processing":
            let progress = stepProgress(recording)
            let statusText = if recording.jobsTotal > 0 {
                String(
                    localized: "Processing on Mac · \(recording.jobsDone)/\(recording.jobsTotal) steps",
                    locale: locale
                )
            } else {
                String(localized: "Processing on Mac", locale: locale)
            }
            return .init(
                statusText: statusText, technicalDetail: nil, canRetry: false, progress: progress
            )
        case "error":
            return .init(
                statusText: String(localized: "Processing failed", locale: locale),
                technicalDetail: nil,
                canRetry: false,
                isTerminalFailure: true,
                progress: nil
            )
        case "uploading" where recording.lastUploadStage == "create":
            return .init(
                statusText: String(localized: "Creating on Mac", locale: locale),
                technicalDetail: nil,
                canRetry: false,
                progress: nil
            )
        case "uploading" where recording.lastUploadStage == "audio":
            if let totalBytes = trustedLocalAudioSize(for: recording) {
                let uploadedBytes = min(max(recording.uploadedBytes, 0), totalBytes)
                let progress = Double(uploadedBytes) / Double(totalBytes)
                return .init(
                    statusText: String(
                        localized: "Uploading \(formattedBytes(uploadedBytes, locale: locale)) / \(formattedBytes(totalBytes, locale: locale)) · \(Int((progress * 100).rounded()))%",
                        locale: locale
                    ),
                    technicalDetail: nil,
                    canRetry: false,
                    progress: progress
                )
            }
            return .init(
                statusText: String(localized: "Uploading", locale: locale),
                technicalDetail: nil,
                canRetry: false,
                progress: nil
            )
        case "uploading":
            return .init(
                statusText: String(localized: "Uploading", locale: locale),
                technicalDetail: nil,
                canRetry: false,
                progress: nil
            )
        case "awaiting_upload" where !serverReachable:
            return .init(
                statusText: String(localized: "Waiting for Mac", locale: locale),
                technicalDetail: nil,
                canRetry: false,
                progress: nil
            )
        case "awaiting_upload":
            return .init(
                statusText: String(localized: "On this iPhone", locale: locale),
                technicalDetail: nil,
                canRetry: false,
                progress: nil
            )
        case "recording":
            return .init(
                statusText: String(localized: "Creating on Mac", locale: locale),
                technicalDetail: nil,
                canRetry: false,
                progress: nil
            )
        default:
            return .init(statusText: recording.status, technicalDetail: nil, canRetry: false, progress: nil)
        }
    }

    private static func stepProgress(_ recording: RecordingEntity) -> Double? {
        guard recording.jobsTotal > 0 else { return nil }
        return min(max(Double(recording.jobsDone) / Double(recording.jobsTotal), 0), 1)
    }

    private static func trustedLocalAudioSize(for recording: RecordingEntity) -> Int? {
        guard let relativePath = recording.localAudioPath,
              !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              URL(fileURLWithPath: relativePath).lastPathComponent == relativePath,
              relativePath != ".",
              relativePath != ".."
        else {
            return nil
        }
        let directory = StoreSupport.audioDirectory().standardizedFileURL
        let url = directory.appendingPathComponent(relativePath).standardizedFileURL
        guard url.deletingLastPathComponent() == directory,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0
        else {
            return nil
        }
        return size
    }

    private static func formattedBytes(_ bytes: Int, locale: Locale) -> String {
        Int64(bytes).formatted(.byteCount(style: .file).locale(locale))
    }
}

private struct RecordingProgressRing: View {
    let progress: Double?

    var body: some View {
        if let progress {
            ZStack {
                Circle()
                    .stroke(.tertiary, lineWidth: 2)
                Circle()
                    .trim(from: 0, to: max(progress, 0.001))
                    .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 18, height: 18)
            .accessibilityValue("\(Int((progress * 100).rounded())) percent")
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

struct SettingsButton: View {
    @State private var showSettings = false

    var body: some View {
        Button {
            showSettings = true
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet()
        }
    }
}

/// One matched chapter inside a search result group: shows why it matched and
/// expands into the matching transcript lines.
struct SearchChapterRow: View {
    let chapter: SearchChapterDTO
    let openAt: (_ t0: Double, _ deep: Bool) -> Void

    var body: some View {
        if chapter.segments.isEmpty {
            label
        } else {
            DisclosureGroup {
                ForEach(chapter.segments) { segment in
                    Button {
                        openAt(segment.t0, true)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(TimelineModel.timeText(segment.t0))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Text(segment.snippet)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                    .buttonStyle(.plain)
                }
            } label: {
                label
            }
        }
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "list.bullet.indent")
                .font(.caption)
                .foregroundStyle(chapter.matched ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            VStack(alignment: .leading, spacing: 2) {
                Text(chapter.title)
                    .font(.footnote.weight(chapter.matched ? .semibold : .regular))
                    .lineLimit(1)
                if let snippet = chapter.snippet {
                    Text(snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            Text(TimelineModel.timeText(chapter.t0))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 12)
        .contentShape(Rectangle())
        .onTapGesture { openAt(chapter.t0, false) }
    }
}

/// Ongoing recording, minimized: pulsing dot, (working) title, elapsed time,
/// stop — tap anywhere else to reopen the full record view.
struct MiniRecorderBar: View {
    let recorder: RecordingCoordinator
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if recorder.state == .paused {
                Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
            } else {
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(.red)
                    .symbolEffect(.pulse, isActive: recorder.state == .recording)
            }
            VStack(alignment: .leading, spacing: 1) {
                Group {
                    if recorder.state == .paused {
                        Text("Recording paused")
                    } else if let workingTitle = recorder.workingTitle {
                        Text(verbatim: workingTitle)
                    } else {
                        Text("Recording…")
                    }
                }
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                Text(TimelineModel.timeText(recorder.elapsed))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            Spacer()
            Button {
                Task { await recorder.stop() }
            } label: {
                Image(systemName: "stop.fill")
                    .frame(width: 40, height: 36)
                    .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 11))
                    .contentShape(RoundedRectangle(cornerRadius: 11))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop recording")
            .disabled(!recorder.state.canStop)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: Capsule())
        .contentShape(Capsule())
        .onTapGesture(perform: onOpen)
        .padding(.horizontal, 14)
        .padding(.bottom, 2)
    }
}

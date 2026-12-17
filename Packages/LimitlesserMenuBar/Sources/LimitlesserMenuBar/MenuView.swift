import AppKit
import LimitlesserIcons
import MenuBarCore
import SwiftUI
import UniformTypeIdentifiers

struct MenuView: View {
    enum Tab: String, CaseIterable {
        case status = "Status"
        case recordings = "Recordings"
        case users = "Users"
    }

    @ObservedObject var monitor: ServerMonitor
    @ObservedObject var ingest: IngestFlowModel
    @ObservedObject var iconSelection: MenuBarIconSelection
    let onClose: () -> Void

    @State private var showsIcons = false
    @State private var urlDraft = ""
    @State private var tab: Tab = .recordings
    @State private var dropTargeted = false
    @State private var chosenLanguage = "de"
    @State private var hoveredRecording: String?
    @State private var adminError: String?
    @State private var confirmDeleteRecording: RecordingSummary?
    @State private var confirmDeleteUser: ServerUsers.User?
    @State private var confirmDeleteEmptyUsers = false
    @State private var renamingUserID: Int?
    @State private var renameDraft = ""

    private static let contentHeight: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    iconPicker
                    Circle().fill(dotColor).frame(width: 9, height: 9)
                    TextField("Server URL", text: $urlDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { monitor.setBaseURL(urlDraft) }
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Close (Esc). The window stays open while you drag files in.")
                }
                if monitor.connection == .forbidden {
                    Text("Stats are localhost-only — point at a port on this Mac.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if showsTabs {
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            .padding([.horizontal, .top], 12)
            .padding(.bottom, 8)

            Group {
                switch ingest.flow {
                case .idle:
                    tabContent
                case .tracking(let items):
                    VStack(alignment: .leading, spacing: 0) {
                        trackingBanner(items)
                        tabContent
                    }
                case .choosing(let files, let users):
                    attributionPrompt(files: files, users: users)
                case .uploading(let items):
                    uploadingView(items)
                }
            }
            .frame(height: Self.contentHeight, alignment: .top)

            dropZone
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            Divider()

            HStack {
                Button("Open Debug UI") {
                    if let base = monitor.baseURL {
                        NSWorkspace.shared.open(ServerEndpoints.debugUIURL(base: base))
                    }
                }
                Button("Refresh") {
                    Task { await monitor.refresh() }
                }
                Spacer()
                if let updated = monitor.lastUpdated {
                    Text("Updated \(updated.formatted(date: .omitted, time: .standard))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            .controlSize(.small)
            .padding(12)
        }
        .frame(width: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        .onAppear {
            urlDraft = monitor.baseURLString
            monitor.start()
            Task { await monitor.refresh() }
        }
    }

    private var iconPicker: some View {
        Button {
            showsIcons.toggle()
        } label: {
            HStack(spacing: 4) {
                MenuBarMark(iconSelection.icon).frame(width: 18, height: 18)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Menu bar icon")
        .accessibilityValue(Text(verbatim: iconSelection.icon.rawValue))
        .help("Change menu bar icon")
        .popover(isPresented: $showsIcons, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Menu bar icon").font(.headline)
                AppIconGrid(selection: iconSelection.icon) { icon in
                    iconSelection.icon = icon
                    showsIcons = false
                }
            }
            .frame(width: 360)
            .padding(18)
        }
    }

    private var showsTabs: Bool {
        switch ingest.flow {
        case .idle, .tracking: true
        case .choosing, .uploading: false
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let adminError {
                Text(adminError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
            switch tab {
            case .status: statusTab
            case .recordings: recordingsTab
            case .users: usersTab
            }
        }
        .confirmationDialog(
            "Delete recording \"\(confirmDeleteRecording?.title ?? "")\"?",
            isPresented: Binding(
                get: { confirmDeleteRecording != nil },
                set: { if !$0 { confirmDeleteRecording = nil } })
        ) {
            Button("Delete recording", role: .destructive) {
                guard let rec = confirmDeleteRecording else { return }
                confirmDeleteRecording = nil
                Task { adminError = await monitor.deleteRecording(rec.id) }
            }
        } message: {
            Text("Removes the recording and all its artifacts from the server.")
        }
        .confirmationDialog(
            "Delete user \(confirmDeleteUser?.label ?? "")?",
            isPresented: Binding(
                get: { confirmDeleteUser != nil },
                set: { if !$0 { confirmDeleteUser = nil } })
        ) {
            Button("Delete user", role: .destructive) {
                guard let user = confirmDeleteUser else { return }
                confirmDeleteUser = nil
                Task { adminError = await monitor.deleteUser(user.id) }
            }
        } message: {
            Text("Only possible once the user owns no recordings.")
        }
        .confirmationDialog(
            "Delete \(emptyUsers.count) empty user\(emptyUsers.count == 1 ? "" : "s")?",
            isPresented: $confirmDeleteEmptyUsers
        ) {
            Button("Delete empty users", role: .destructive) {
                Task { adminError = await monitor.deleteEmptyUsers() }
            }
        } message: {
            Text("Removes every user with no recordings whose name is still the default (User #id). Admins are kept.")
        }
    }

    // MARK: - Users tab

    @ViewBuilder
    private var usersTab: some View {
        if monitor.users.isEmpty {
            VStack {
                Spacer()
                Text("No users known yet.").foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(monitor.users) { user in
                        userRow(user)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            HStack {
                Text("Right-click a user to rename or delete. Assign recordings from the Recordings tab.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Delete empty users\(emptyUsers.isEmpty ? "" : " (\(emptyUsers.count))")…") {
                    confirmDeleteEmptyUsers = true
                }
                .controlSize(.small)
                .disabled(emptyUsers.isEmpty)
                .help("Removes users with no recordings whose name is still the default.")
            }
            .padding(.horizontal, 12)
        }
    }

    /// Users the bulk cleanup would remove: nameless, recording-less,
    /// never an admin — mirrors the server's rule.
    private var emptyUsers: [ServerUsers.User] {
        monitor.users.filter { $0.recordings == 0 && $0.displayName.isEmpty && $0.isAdmin == 0 }
    }

    @ViewBuilder
    private func userRow(_ user: ServerUsers.User) -> some View {
        if renamingUserID == user.id {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle")
                TextField("Name", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submitRename(user) }
                Button("Save") { submitRename(user) }
                    .controlSize(.small)
                Button("Cancel") { renamingUserID = nil }
                    .controlSize(.small)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
        } else {
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle")
                Text(user.label)
                Text("#\(user.id)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if user.isAdmin != 0 {
                    Text("admin")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.2)))
                }
                Spacer()
                Text("\(user.recordings) recording\(user.recordings == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .contextMenu {
                Button("Rename…") {
                    renameDraft = user.displayName
                    renamingUserID = user.id
                }
                Button("Delete…", role: .destructive) { confirmDeleteUser = user }
                    .disabled(user.recordings > 0)
                if user.recordings > 0 {
                    Text("Has recordings — reassign or delete them first")
                }
            }
        }
    }

    private func submitRename(_ user: ServerUsers.User) {
        let name = renameDraft.trimmingCharacters(in: .whitespaces)
        renamingUserID = nil
        guard !name.isEmpty, name != user.displayName else { return }
        Task { adminError = await monitor.renameUser(user.id, to: name) }
    }

    // MARK: - Status tab

    @ViewBuilder
    private var statusTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let stats = monitor.stats {
                HStack(spacing: 24) {
                    statBox(count: stats.users, label: "Users")
                    statBox(count: stats.recordings, label: "Recordings")
                    statBox(count: stats.jobs.running.count, label: "Running")
                    statBox(count: stats.jobs.queued.count, label: "Queued")
                }
                Divider()
                jobsSection(stats.jobs)
                Spacer(minLength: 0)
            } else if monitor.connection == .unreachable {
                Spacer()
                HStack {
                    Spacer()
                    Label("Server unreachable", systemImage: "waveform.slash")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Spacer()
            } else {
                Spacer()
                HStack { Spacer(); ProgressView(); Spacer() }
                Spacer()
            }
        }
        .padding(12)
    }

    // MARK: - Recordings tab

    @ViewBuilder
    private var recordingsTab: some View {
        if monitor.recordingGroups.isEmpty {
            VStack {
                Spacer()
                Text("No recordings on the server yet.")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2, pinnedViews: .sectionHeaders) {
                    ForEach(monitor.recordingGroups) { group in
                        Section {
                            ForEach(group.recordings) { rec in
                                recordingRow(rec)
                            }
                        } header: {
                            groupHeader(group)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
        }
    }

    private func groupHeader(_ group: RecordingGroup) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "person.circle")
                .foregroundStyle(.secondary)
            Text(group.label)
                .font(.subheadline.weight(.semibold))
            Text("\(group.recordings.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
        .background(.regularMaterial)
    }

    private func recordingRow(_ rec: RecordingSummary) -> some View {
        Button {
            openTimeline(rec)
        } label: {
            HStack(spacing: 8) {
                Circle().fill(statusColor(rec.status)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(rec.title.isEmpty ? rec.id : rec.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle(rec))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .opacity(hoveredRecording == rec.id ? 1 : 0)
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hoveredRecording == rec.id ? Color.primary.opacity(0.07) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hoveredRecording =
                inside ? rec.id : (hoveredRecording == rec.id ? nil : hoveredRecording)
        }
        .help("Open transcript & chapters in the debug UI")
        .contextMenu {
            Button("Open transcript & chapters") { openTimeline(rec) }
            Button("Open stages & artifacts") {
                if let base = monitor.baseURL {
                    NSWorkspace.shared.open(
                        base.appendingPathComponent("debug/recordings/\(rec.id)"))
                }
            }
            Button("Copy recording ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(rec.id, forType: .string)
            }
            Divider()
            Menu("Assign to") {
                ForEach(monitor.users.filter { $0.id != rec.userId }) { user in
                    Button("\(user.label) #\(user.id)") {
                        Task { adminError = await monitor.reassignRecording(rec.id, to: user.id) }
                    }
                }
            }
            Button("Delete recording…", role: .destructive) { confirmDeleteRecording = rec }
        }
    }

    private func openTimeline(_ rec: RecordingSummary) {
        if let base = monitor.baseURL {
            NSWorkspace.shared.open(ServerEndpoints.timelineURL(base: base, recordingID: rec.id))
        }
    }

    private func subtitle(_ rec: RecordingSummary) -> String {
        var parts = [Format.recordingDate(rec.createdAt), Format.duration(rec.durationS)]
        if rec.status != "ready" {
            parts.append(rec.status)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Drop zone

    private var dropZone: some View {
        HStack(spacing: 10) {
            Image(systemName: dropTargeted ? "arrow.down.circle.fill" : "waveform.badge.plus")
                .font(.title2)
                .foregroundStyle(dropTargeted ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(dropTargeted ? "Release to ingest" : "Drop audio files here")
                    .font(.callout.weight(.medium))
                Text("This window stays open while you drag from Finder — or drop onto the menu bar icon.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Choose files…") { chooseFiles() }
                .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(dropTargeted ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    dropTargeted ? Color.accentColor : Color.secondary.opacity(0.4),
                    style: StrokeStyle(lineWidth: dropTargeted ? 2 : 1, dash: [5, 4]))
        )
        .animation(.easeInOut(duration: 0.12), value: dropTargeted)
    }

    // MARK: - Ingest entry points

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let loaders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !loaders.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in loaders {
                guard
                    let item = try? await provider.loadItem(
                        forTypeIdentifier: UTType.fileURL.identifier),
                    let url = urlFromProviderItem(item)
                else { continue }
                urls.append(url)
            }
            await ingest.begin(urls: urls, monitor: monitor)
        }
        return true
    }

    private func urlFromProviderItem(_ item: any NSSecureCoding) -> URL? {
        if let url = item as? URL { return url }
        if let data = item as? Data {
            return URL(dataRepresentation: data, relativeTo: nil)
        }
        return nil
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .mpeg4Movie]
        panel.level = .modalPanel
        guard panel.runModal() == .OK else { return }
        Task { await ingest.begin(urls: panel.urls, monitor: monitor) }
    }

    @ViewBuilder
    private func attributionPrompt(files: [IngestFile], users: [ServerUsers.User]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                files.count == 1 ? files[0].name : "\(files.count) audio files",
                systemImage: "waveform")
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
            if files.count > 1 {
                Text(files.map(\.name).joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Picker("Language", selection: $chosenLanguage) {
                Text("Deutsch").tag("de")
                Text("English").tag("en")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text("Who owns this recording?")
                .font(.subheadline.weight(.semibold))
            if users.isEmpty {
                Text("Could not load the user list from the server.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(users) { user in
                        Button {
                            Task {
                                await ingest.upload(
                                    files: files, userID: user.id,
                                    languageHint: chosenLanguage)
                            }
                        } label: {
                            HStack {
                                Image(systemName: "person.crop.circle")
                                Text(user.label)
                                if user.isAdmin != 0 {
                                    Text("admin")
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.secondary.opacity(0.2)))
                                }
                                Spacer()
                                Text("\(user.recordings) recordings")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                }
            }
            Button("Cancel") { ingest.cancel() }
                .controlSize(.small)
        }
        .padding(12)
    }

    @ViewBuilder
    private func uploadingView(_ items: [UploadItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Uploading").font(.headline)
            ForEach(items) { item in
                HStack(spacing: 6) {
                    uploadStateIcon(item.state)
                    Text(item.file.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if case .failed(let detail) = item.state {
                        Text(detail).font(.caption).foregroundStyle(.red).lineLimit(1)
                    }
                }
            }
            Spacer()
        }
        .padding(12)
    }

    @ViewBuilder
    private func uploadStateIcon(_ state: UploadItem.State) -> some View {
        switch state {
        case .waiting:
            Image(systemName: "clock").foregroundStyle(.secondary)
        case .uploading:
            ProgressView().controlSize(.small)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    /// Compact live card above the tabs: per ingested file, what the
    /// pipeline is doing right now (from the same stats feed the Status
    /// tab uses, so it updates as jobs progress).
    private func trackingBanner(_ items: [UploadItem]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Ingest").font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    ingest.cancel()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss — processing continues on the server.")
            }
            ForEach(items) { item in
                HStack(spacing: 6) {
                    uploadStateIcon(trackedState(item))
                    Text(item.file.name)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(trackedDetail(item))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08))
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    /// While jobs still run, the check mark would be a lie — show a spinner
    /// until the pipeline is done with the recording.
    private func trackedState(_ item: UploadItem) -> UploadItem.State {
        guard case .done(let recordingID) = item.state, let recordingID else { return item.state }
        let summary = IngestActivity.summary(
            recordingID: recordingID, jobs: monitor.stats?.jobs,
            recordings: monitor.recordingGroups)
        switch summary {
        case "done": return .done(recordingID: recordingID)
        case "failed": return .failed("failed")
        default: return .uploading
        }
    }

    private func trackedDetail(_ item: UploadItem) -> String {
        switch item.state {
        case .done(let recordingID?):
            return IngestActivity.summary(
                recordingID: recordingID, jobs: monitor.stats?.jobs,
                recordings: monitor.recordingGroups)
        case .done(nil):
            return "uploaded"
        case .failed(let detail):
            return detail
        case .waiting, .uploading:
            return ""
        }
    }

    // MARK: - Small helpers

    private var dotColor: Color {
        switch monitor.connection {
        case .live: .green
        case .connecting: .yellow
        case .unreachable, .forbidden: .red
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "ready": .green
        case "processing": .blue
        case "error": .red
        default: .secondary
        }
    }

    private func statBox(count: Int, label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(count)").font(.title2.monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func jobsSection(_ jobs: ServerStats.Jobs) -> some View {
        if jobs.running.isEmpty, jobs.queued.isEmpty, jobs.blocked == 0, jobs.failed == 0 {
            Text("No active jobs")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(jobs.running) { job in
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        jobLine(job)
                    }
                }
                ForEach(jobs.queued) { job in
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        jobLine(job)
                    }
                }
                if jobs.blocked > 0 || jobs.failed > 0 {
                    Text("\(jobs.blocked) blocked · \(jobs.failed) failed")
                        .font(.caption)
                        .foregroundStyle(jobs.failed > 0 ? .red : .secondary)
                }
            }
        }
    }

    private func jobLine(_ job: ServerStats.Job) -> some View {
        Text("\(job.stage) — \(job.recordingTitle)")
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

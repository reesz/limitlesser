import SwiftUI

/// General per-recording configuration (top-right button in the session
/// view): title with auto-suggestion, folder, and guarded deletion.
struct RecordingSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recordingID: String
    let currentTitle: String
    let currentFolderID: String?
    let currentFolderName: String?
    /// The recording's persisted generated-content language ("en"/"de"), if any.
    var currentOutputLanguage: String?
    /// True while generation stages are pending/running server-side — keeps
    /// the regenerate button honest across the whole multi-minute run.
    var regenerationBusy = false
    let onSaveTitle: (String) async -> Void
    let onChanged: () async -> Void
    @State private var regenerating = false
    @State private var cancelling = false
    @State private var regenLanguage: GeneratedOutputLanguage = .system

    private var regenInFlight: Bool {
        regenerating || regenerationBusy
    }

    @State private var title = ""
    @State private var folderID: String?
    @State private var folderName: String?
    @State private var generating = false
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var deletionFailure: RecordingDeletionFailure?

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title", text: $title, axis: .vertical)
                        .lineLimit(1 ... 3)
                    Button {
                        Task { await generateTitle() }
                    } label: {
                        HStack {
                            Label("Suggest a title", systemImage: "sparkles")
                            if generating {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(generating)
                }

                Section("Folder") {
                    NavigationLink {
                        FolderChoiceList(selectedID: folderID) { id, name in
                            folderID = id
                            folderName = name
                        }
                    } label: {
                        HStack {
                            Label("Folder", systemImage: "folder")
                            Spacer()
                            if let folderName {
                                Text(folderName)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("None")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    Picker("Output language", selection: $regenLanguage) {
                        Text("System Default").tag(GeneratedOutputLanguage.system)
                        Text("English").tag(GeneratedOutputLanguage.english)
                        Text("Deutsch").tag(GeneratedOutputLanguage.german)
                    }
                    .disabled(regenInFlight)
                    if regenInFlight {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Regenerating…")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(role: .destructive) {
                                Task { await cancelRegeneration() }
                            } label: {
                                Label("Stop", systemImage: "stop.fill")
                                    .labelStyle(.titleAndIcon)
                            }
                            .disabled(cancelling)
                        }
                    } else {
                        Button {
                            Task { await regenerateContent() }
                        } label: {
                            Label("Regenerate Content", systemImage: "arrow.clockwise")
                        }
                    }
                } footer: {
                    Text(
                        "Chapters, summary, title and the conversation map are generated again in the selected language, which is saved for this recording. The transcript itself is unchanged. Stopping keeps whatever each unfinished step had before."
                    )
                }

                Section {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        HStack(spacing: 8) {
                            if deleting {
                                ProgressView().tint(.white).controlSize(.small)
                            }
                            Label("Delete Recording", systemImage: "trash")
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(deleting)
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog(
                "Delete this recording?",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("Delete Recording", role: .destructive) {
                    Task { await deleteRecording() }
                }
            } message: {
                Text(
                    "The recording and any local audio are removed from this iPhone. If it was uploaded, it is also removed from your Mac."
                )
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            title = currentTitle
            folderID = currentFolderID
            folderName = currentFolderName
            regenLanguage = switch currentOutputLanguage {
            case "en": .english
            case "de": .german
            default: .system
            }
        }
        .alert(item: $deletionFailure) { failure in
            Alert(
                title: Text("Couldn’t Delete Recording"),
                message: Text(failure.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    private func generateTitle() async {
        generating = true
        if let suggestion = try? await model.api.generateTitle(id: recordingID) {
            title = suggestion
        }
        generating = false
    }

    private func save() async {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed != currentTitle {
            await onSaveTitle(trimmed)
        }
        if folderID != currentFolderID {
            await model.sync.submitEdit(
                recordingID: recordingID,
                edit: EditDTO(
                    targetType: "recording", targetID: recordingID,
                    field: "folder", value: folderID ?? ""
                )
            )
            await model.sync.refreshLibrary()
        }
        await onChanged()
        dismiss()
    }

    /// Regenerate every derived layer in the language chosen in this sheet
    /// (per-recording override; System Default resolves to the device
    /// language). The choice is persisted onto the recording server-side
    /// before the stages re-run.
    private func regenerateContent() async {
        // Local flag covers the gap until the refreshed timeline reports the
        // stages as pending/running (regenerationBusy takes over from there).
        regenerating = true
        try? await model.api.regenerate(id: recordingID, outputLanguage: regenLanguage.resolved())
        await onChanged()
        regenerating = false
    }

    private func cancelRegeneration() async {
        cancelling = true
        defer { cancelling = false }
        try? await model.api.cancelRegeneration(id: recordingID)
        await onChanged()
        regenerating = false
    }

    private func deleteRecording() async {
        deleting = true
        let outcome = await RecordingDeletionOutcome.perform {
            try await model.sync.deleteRecording(id: recordingID)
        }
        deleting = false
        if outcome.shouldDismiss {
            dismiss()
        } else {
            deletionFailure = outcome.failure
        }
    }
}

import SwiftUI

/// Move one merged-transcript paragraph to a different speaker: another
/// voice in this recording, any known registry speaker, or a new person.
struct ReassignSpeakerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    let block: PolishBlockDTO
    let groups: [TimelineModel.SpeakerGroup]
    let groupName: (TimelineModel.SpeakerGroup) -> String
    let knownSpeakers: [SpeakerDTO]
    let onPickLabel: (String) async -> Void
    let onPickSpeaker: (SpeakerDTO) async -> Void
    let onCreate: (String) async -> Void

    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                let current = block.speakerRawLabel ?? ""
                let others = groups.filter { !$0.labels.contains(current) }
                if !others.isEmpty {
                    Section("In this recording") {
                        ForEach(others) { group in
                            Button {
                                pick { await onPickLabel(group.primaryLabel) }
                            } label: {
                                speakerRow(
                                    name: groupName(group),
                                    speakerID: group.speakerId, color: group.color
                                )
                            }
                        }
                    }
                }
                let linked = Set(groups.compactMap(\.speakerId))
                let unlinked = knownSpeakers.filter { !linked.contains($0.id) }
                if !unlinked.isEmpty {
                    Section("Known speakers") {
                        ForEach(unlinked) { speaker in
                            Button {
                                pick { await onPickSpeaker(speaker) }
                            } label: {
                                speakerRow(
                                    name: speaker.name,
                                    speakerID: speaker.id, color: speaker.color
                                )
                            }
                        }
                    }
                }
                Section {
                    TextField("Speaker name", text: $name)
                        .textInputAutocapitalization(.words)
                        .onSubmit(create)
                } header: {
                    Text("New speaker")
                } footer: {
                    Text(
                        "Creates a new speaker without a voice sample — they won't be recognized automatically in other recordings."
                    )
                }
            }
            .navigationTitle("Reassign speaker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: create)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func speakerRow(name: String, speakerID: String?, color: String?) -> some View {
        HStack(spacing: 12) {
            SpeakerAvatarView(
                image: app.avatars.image(for: speakerID),
                dotColor: SpeakerPalette.color(explicit: color, speakerID: speakerID),
                size: 38
            )
            Text(name).font(.body.weight(.medium)).foregroundStyle(.primary)
        }
    }

    private func pick(_ action: @escaping () async -> Void) {
        Task { await action() }
        dismiss()
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        pick { await onCreate(trimmed) }
    }
}

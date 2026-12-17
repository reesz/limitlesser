import SwiftUI

/// Name a detected voice by ear: play short samples of that speaker from
/// across the recording, then type a name — or point at a known speaker.
struct SpeakerNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    let voice: SpeakerAssignmentDTO
    let displayLabel: String
    let samples: [MergedSegmentDTO]
    let knownSpeakers: [SpeakerDTO]
    let playback: PlaybackController
    /// "This is a different, new person": submit creates + relinks instead of
    /// renaming the currently linked speaker.
    var createNew: Bool = false
    let onSubmitName: (String) async -> Void
    let onAssign: (SpeakerDTO) async -> Void
    /// Long-press on one sample: hand just that paragraph to someone else —
    /// the way to pull a second person out of a mixed voice. The sheet
    /// content comes from the session (same one the transcript uses).
    var reassignSheet: ((MergedSegmentDTO) -> AnyView)?
    /// Long-press on one sample: it is silence / not a speaker.
    var onSnippetNoise: ((MergedSegmentDTO) -> Void)?
    /// The whole voice is silence, fragments, or a mix nobody can name.
    var onNotASpeaker: (() -> Void)?

    @State private var name = ""
    @State private var reassigning: MergedSegmentDTO?

    private static let maxSampleSeconds = 10.0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Speaker name", text: $name)
                        .textInputAutocapitalization(.words)
                        .onSubmit { save() }
                } header: {
                    Text("Name")
                } footer: {
                    Text(
                        createNew
                            ? "Creates a new speaker and moves this voice to them — the old name keeps its other recordings."
                            : "The name follows this voice into every other recording it appears in."
                    )
                }

                if !samples.isEmpty {
                    Section {
                        ForEach(samples) { segment in
                            sampleRow(segment)
                        }
                    } header: {
                        Text("Voice samples")
                    } footer: {
                        Text(
                            reassignSheet == nil
                                ? "Tap a sample to hear this speaker."
                                : "Tap a sample to hear this speaker. Long-press one that is someone else to assign just that snippet."
                        )
                    }
                }

                if let onNotASpeaker {
                    Section {
                        Button(role: .destructive) {
                            onNotASpeaker()
                            dismiss()
                        } label: {
                            Label("Not a speaker", systemImage: "speaker.slash")
                        }
                    } header: {
                        if voice.suspectNoise == true {
                            Text("Not a speaker?")
                        }
                    } footer: {
                        Text(
                            voice.suspectNoise == true
                                ? "Mostly fragments at a low word rate — probably silence and stray syllables, or a mix nobody can name. Hides this voice; its snippets stay in the transcript and can still be assigned from there."
                                : "Silence, fragments, or a mix nobody can name. Hides this voice; its snippets stay in the transcript and can still be assigned from there."
                        )
                    }
                }

                let others = knownSpeakers.filter { $0.id != voice.speakerId }
                if !others.isEmpty {
                    Section("This is…") {
                        ForEach(others) { speaker in
                            Button {
                                Task { await onAssign(speaker) }
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    SpeakerAvatarView(
                                        image: app.avatars.image(for: speaker.id),
                                        dotColor: SpeakerPalette.color(
                                            explicit: speaker.color, speakerID: speaker.id
                                        ),
                                        size: 38
                                    )
                                    Text(speaker.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(createNew ? String(localized: "New speaker") : displayLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { name = createNew ? "" : (voice.name ?? "") }
        .onDisappear { playback.stopSnippet() }
        .sheet(item: $reassigning) { segment in
            if let reassignSheet {
                reassignSheet(segment)
            }
        }
    }

    private func sampleRow(_ segment: MergedSegmentDTO) -> some View {
        let isActive = playback.snippetID == segment.id && playback.state == .playing
        return Button {
            playback.playSnippet(
                id: segment.id,
                from: segment.t0,
                to: min(segment.t1, segment.t0 + Self.maxSampleSeconds)
            )
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isActive ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TimelineModel.timeText(segment.t0))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(segment.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if isActive {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(.tint)
                        .symbolEffect(.variableColor.iterative, isActive: true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if reassignSheet != nil {
                Button("Assign this snippet to…", systemImage: "person.crop.circle.badge.questionmark") {
                    playback.stopSnippet()
                    reassigning = segment
                }
            }
            if let onSnippetNoise {
                Button("Silence / not a speaker", systemImage: "speaker.slash") {
                    playback.stopSnippet()
                    onSnippetNoise(segment)
                }
            }
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        Task { await onSubmitName(trimmed) }
        dismiss()
    }
}

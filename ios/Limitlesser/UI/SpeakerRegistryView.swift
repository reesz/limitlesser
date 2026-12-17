import PhotosUI
import SwiftUI
import UIKit

/// The global speaker registry: everyone ever named, with their label color.
/// Reached from the home-screen speaker menu and from Settings.
struct SpeakerRegistryView: View {
    @Environment(AppModel.self) private var model
    @State private var speakers: [SpeakerDTO] = []
    @State private var loaded = false

    var body: some View {
        List {
            if speakers.isEmpty, loaded {
                ContentUnavailableView(
                    "No speakers yet",
                    systemImage: "person.2",
                    description: Text("Name a detected voice in any recording to start the registry.")
                )
            }
            ForEach(speakers) { speaker in
                NavigationLink {
                    SpeakerEditorView(speaker: speaker, onSaved: { await reload() })
                } label: {
                    HStack(spacing: 12) {
                        SpeakerAvatarView(
                            image: model.avatars.image(for: speaker.id),
                            dotColor: SpeakerPalette.color(
                                explicit: speaker.color, speakerID: speaker.id
                            ),
                            size: 46
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(speaker.name)
                                .font(.body.weight(.semibold))
                            if let recordings = speaker.recordings {
                                Text("\(recordings) recordings")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Speakers")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
    }

    private func reload() async {
        speakers = await (try? model.api.speakers()) ?? speakers
        loaded = true
    }
}

/// Rename a registry speaker and pick their label color.
struct SpeakerEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let speaker: SpeakerDTO
    let onSaved: () async -> Void

    /// A freshly picked photo waiting in the circular cropper.
    struct CropCandidate: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    @State private var name = ""
    @State private var selectedHex: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var cropCandidate: CropCandidate?

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    SpeakerAvatarView(
                        image: model.avatars.image(for: speaker.id),
                        dotColor: selectedHex.flatMap { Color(hexString: $0) },
                        size: 60
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        PhotosPicker("Choose photo…", selection: $photoItem, matching: .images)
                        if model.avatars.image(for: speaker.id) != nil {
                            Button("Remove photo", role: .destructive) {
                                model.avatars.removeImage(for: speaker.id)
                            }
                        }
                    }
                    .font(.callout)
                }
                .padding(.vertical, 2)
            } footer: {
                Text("The photo stays on this device — it is never uploaded.")
            }
            Section("Name") {
                TextField("Name", text: $name)
                    .textInputAutocapitalization(.words)
            }
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 14) {
                    ForEach(SpeakerPalette.hexes, id: \.self) { hex in
                        Button {
                            selectedHex = hex
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color(hexString: hex) ?? .secondary)
                                    .frame(width: 36, height: 36)
                                if selectedHex?.lowercased() == hex.lowercased() {
                                    Image(systemName: "checkmark")
                                        .font(.footnote.bold())
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Label color")
            } footer: {
                Text("Used for this person's name everywhere — transcripts, recordings, search.")
            }
        }
        .navigationTitle(speaker.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task { await save() }
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear {
            name = speaker.name
            selectedHex = speaker.color ?? SpeakerPalette.defaultHex(for: speaker.id)
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let raw = UIImage(data: data) {
                    cropCandidate = CropCandidate(image: raw.normalizedUp())
                }
                photoItem = nil
            }
        }
        .fullScreenCover(item: $cropCandidate) { candidate in
            CircularCropView(image: candidate.image) { cropped in
                model.avatars.setImage(cropped, for: speaker.id)
            }
        }
    }

    private func save() async {
        try? await model.api.updateSpeaker(
            id: speaker.id,
            name: name.trimmingCharacters(in: .whitespaces),
            color: selectedHex
        )
        await onSaved()
        dismiss()
    }
}

import SwiftUI

/// SF Symbols offered for folder icons — varied enough to scan a library
/// at a glance.
enum FolderIcons {
    static let all = [
        "folder", "tray.full", "briefcase", "person.2",
        "lightbulb", "book", "graduationcap", "brain.head.profile",
        "heart", "star", "flag", "tag",
        "cart", "banknote", "hammer", "wrench.and.screwdriver",
        "mic", "music.note", "video", "phone",
        "airplane", "car", "house", "leaf",
        "gamecontroller", "calendar", "stethoscope", "fork.knife",
    ]
}

/// One folder choice: tinted icon tile, name, recording count, selection mark.
/// `neutral` styles utility rows (e.g. "New Folder…") without the accent wash.
struct FolderRowLabel: View {
    let name: String
    let icon: String
    let count: Int?
    let isSelected: Bool
    var neutral = false
    var localizesName = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(neutral ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(.tint))
                .frame(width: 40, height: 40)
                .background(
                    neutral
                        ? AnyShapeStyle(Color(.tertiarySystemFill))
                        : AnyShapeStyle(.tint.opacity(0.14)),
                    in: RoundedRectangle(cornerRadius: 10)
                )
            VStack(alignment: .leading, spacing: 1) {
                Group {
                    if localizesName {
                        Text(LocalizedStringKey(name))
                    } else {
                        Text(verbatim: name)
                    }
                }
                .font(.body.weight(.medium))
                .foregroundStyle(Color.primary)
                if let count {
                    Text("\(count) recordings")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
            Spacer()
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Modal to put a recording into a folder (or take it out) — sized to its
/// content, one folder per recording, picking a new one moves it.
struct FolderPickerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recordingID: String
    let currentFolderID: String?

    @State private var folders: [FolderDTO] = []
    @State private var showNewFolder = false
    @State private var newFolderName = ""

    private var preferredHeight: CGFloat {
        // nav bar + rows (No Folder + folders + New Folder) + paddings
        min(620, 130 + CGFloat(folders.count + 2) * 62)
    }

    var body: some View {
        NavigationStack {
            List {
                Button {
                    Task { await assign(folderID: "") }
                } label: {
                    FolderRowLabel(
                        name: "No Folder", icon: "tray", count: nil,
                        isSelected: currentFolderID == nil, localizesName: true
                    )
                }
                ForEach(folders) { folder in
                    Button {
                        Task { await assign(folderID: folder.id) }
                    } label: {
                        FolderRowLabel(
                            name: folder.name, icon: folder.icon ?? "folder",
                            count: folder.recordings,
                            isSelected: currentFolderID == folder.id
                        )
                    }
                }
                Button {
                    showNewFolder = true
                } label: {
                    FolderRowLabel(
                        name: "New Folder…", icon: "folder.badge.plus", count: nil,
                        isSelected: false, neutral: true, localizesName: true
                    )
                }
            }
            .navigationTitle("Set Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .alert("New Folder", isPresented: $showNewFolder) {
                TextField("Name", text: $newFolderName)
                Button("Create & Move") {
                    Task { await createAndAssign() }
                }
                Button("Cancel", role: .cancel) { newFolderName = "" }
            }
            .task {
                folders = await (try? model.api.folders()) ?? []
            }
        }
        .presentationDetents([.height(preferredHeight)])
        .presentationDragIndicator(.visible)
    }

    private func createAndAssign() async {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        newFolderName = ""
        guard !name.isEmpty else { return }
        guard let folder = try? await model.api.createFolder(name: name) else { return }
        await assign(folderID: folder.id)
    }

    private func assign(folderID: String) async {
        await model.sync.submitEdit(
            recordingID: recordingID,
            edit: EditDTO(
                targetType: "recording", targetID: recordingID, field: "folder", value: folderID
            )
        )
        await model.sync.refreshLibrary()
        dismiss()
    }
}

/// Folder list pushed inside the recording-settings sheet: pick and pop.
struct FolderChoiceList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let selectedID: String?
    let onSelect: (String?, String?) -> Void

    @State private var folders: [FolderDTO] = []
    @State private var showNewFolder = false
    @State private var newFolderName = ""

    var body: some View {
        List {
            Button {
                onSelect(nil, nil)
                dismiss()
            } label: {
                FolderRowLabel(
                    name: "No Folder", icon: "tray", count: nil,
                    isSelected: selectedID == nil, localizesName: true
                )
            }
            ForEach(folders) { folder in
                Button {
                    onSelect(folder.id, folder.name)
                    dismiss()
                } label: {
                    FolderRowLabel(
                        name: folder.name, icon: folder.icon ?? "folder",
                        count: folder.recordings,
                        isSelected: selectedID == folder.id
                    )
                }
            }
            Button {
                showNewFolder = true
            } label: {
                FolderRowLabel(
                    name: "New Folder…", icon: "folder.badge.plus", count: nil,
                    isSelected: false, neutral: true, localizesName: true
                )
            }
        }
        .navigationTitle("Folder")
        .navigationBarTitleDisplayMode(.inline)
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") {
                Task {
                    let name = newFolderName.trimmingCharacters(in: .whitespaces)
                    newFolderName = ""
                    guard !name.isEmpty,
                          let folder = try? await model.api.createFolder(name: name) else { return }
                    onSelect(folder.id, folder.name)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        }
        .task {
            folders = await (try? model.api.folders()) ?? []
        }
    }
}

/// Create, rename and delete folders (home menu → Manage Folders).
struct FolderManagerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var folders: [FolderDTO] = []
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var editTarget: FolderDTO?

    var body: some View {
        NavigationStack {
            List {
                if folders.isEmpty {
                    ContentUnavailableView(
                        "No folders yet",
                        systemImage: "folder",
                        description: Text("Folders keep the library tidy — one per recording.")
                    )
                }
                ForEach(folders) { folder in
                    Button {
                        editTarget = folder
                    } label: {
                        FolderRowLabel(
                            name: folder.name, icon: folder.icon ?? "folder",
                            count: folder.recordings,
                            isSelected: false
                        )
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task {
                                try? await model.api.deleteFolder(id: folder.id)
                                await reload()
                                await model.sync.refreshLibrary()
                            }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
                Section {
                    Button("New Folder…", systemImage: "folder.badge.plus") {
                        showNewFolder = true
                    }
                }
            }
            .navigationTitle("Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("New Folder", isPresented: $showNewFolder) {
                TextField("Name", text: $newFolderName)
                Button("Create") {
                    Task {
                        let name = newFolderName.trimmingCharacters(in: .whitespaces)
                        newFolderName = ""
                        if !name.isEmpty {
                            try? await model.api.createFolder(name: name)
                            await reload()
                        }
                    }
                }
                Button("Cancel", role: .cancel) { newFolderName = "" }
            }
            .sheet(item: $editTarget) { folder in
                FolderEditorSheet(folder: folder) {
                    await reload()
                    await model.sync.refreshLibrary()
                }
            }
            .task { await reload() }
        }
    }

    private func reload() async {
        folders = await (try? model.api.folders()) ?? folders
    }
}

/// Rename a folder and pick its SF Symbol from a grid.
struct FolderEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let folder: FolderDTO
    let onSaved: () async -> Void

    @State private var name = ""
    @State private var selectedIcon = "folder"

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $name)
                }
                Section("Icon") {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 14
                    ) {
                        ForEach(FolderIcons.all, id: \.self) { icon in
                            Button {
                                selectedIcon = icon
                            } label: {
                                Image(systemName: icon)
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(
                                        icon == selectedIcon
                                            ? AnyShapeStyle(.white)
                                            : AnyShapeStyle(Color.primary)
                                    )
                                    .frame(width: 56, height: 56)
                                    .background(
                                        icon == selectedIcon
                                            ? AnyShapeStyle(.tint)
                                            : AnyShapeStyle(Color(.tertiarySystemFill)),
                                        in: RoundedRectangle(cornerRadius: 13)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle(folder.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                name = folder.name
                selectedIcon = folder.icon ?? "folder"
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() async {
        try? await model.api.updateFolder(
            id: folder.id,
            name: name.trimmingCharacters(in: .whitespaces),
            icon: selectedIcon
        )
        await onSaved()
        dismiss()
    }
}

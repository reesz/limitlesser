import SwiftUI

struct EditTarget: Identifiable {
    let type: String
    let id: String
    let field: String
    let current: String
    let original: String?
}

struct EditSheet: View {
    let target: EditTarget
    var onGenerate: (() async -> String?)?
    let onSave: (String) async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var value = ""
    @State private var saving = false
    @State private var generating = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $value)
                        .frame(minHeight: 120)
                        .accessibilityLabel(Text(editAccessibilityLabel))
                }
                if onGenerate != nil {
                    Section {
                        Button {
                            generating = true
                            Task {
                                if let suggestion = await onGenerate?() {
                                    value = suggestion
                                }
                                generating = false
                            }
                        } label: {
                            HStack {
                                Label("Auto-generate from summary", systemImage: "sparkles")
                                if generating {
                                    Spacer()
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(generating)
                    }
                }
                if let original = target.original ?? (target.current != value ? nil : nil) {
                    Section("Generated version") {
                        Text(original).foregroundStyle(.secondary)
                        Button("Reset to generated") {
                            value = original
                        }
                    }
                } else if let original = target.original {
                    Section("Generated version") {
                        Text(original).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(editTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            await onSave(value)
                            dismiss()
                        }
                    }
                    .disabled(saving || value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { value = target.current }
        }
        .presentationDetents([.medium, .large])
    }

    private var fieldName: String {
        switch target.field {
        case "name": String(localized: "Name", locale: locale)
        case "one_liner": String(localized: "One-liner", locale: locale)
        case "summary": String(localized: "Summary", locale: locale)
        case "text": String(localized: "Text", locale: locale)
        case "title": String(localized: "Title", locale: locale)
        default: target.field
        }
    }

    private var editTitle: String {
        String(localized: "Edit \(fieldName)", locale: locale)
    }

    private var editAccessibilityLabel: String {
        String(localized: "Edited \(fieldName)", locale: locale)
    }
}

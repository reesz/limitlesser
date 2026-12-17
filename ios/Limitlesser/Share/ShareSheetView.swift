import SwiftUI
import UIKit

struct ShareOptionsTransition: Equatable {
    let options: ShareOptions
    let stashedOptions: ShareOptions?

    static func audio(
        enabled: Bool, options: ShareOptions, stashedOptions: ShareOptions?
    ) -> ShareOptionsTransition {
        if enabled {
            var audioOnly = options
            audioOnly.includeTranscript = false
            audioOnly.includeChapters = false
            audioOnly.includeSummary = false
            return ShareOptionsTransition(options: audioOnly, stashedOptions: options)
        }
        return ShareOptionsTransition(
            options: stashedOptions ?? options,
            stashedOptions: nil
        )
    }

    static func developerZip(
        enabled: Bool, options: ShareOptions, stashedOptions: ShareOptions?
    ) -> ShareOptionsTransition {
        if enabled {
            return ShareOptionsTransition(options: ShareOptions(), stashedOptions: options)
        }
        return ShareOptionsTransition(
            options: stashedOptions ?? options,
            stashedOptions: nil
        )
    }
}

/// Bottom sheet: pick what to share and in which format, then hand the
/// built payload to the native share sheet.
struct ShareSheetView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let recordingID: String

    enum Format: String, CaseIterable, Identifiable {
        case markdown, raw, developerZip

        var id: String {
            rawValue
        }

        func localizedLabel(locale: Locale) -> String {
            switch self {
            case .markdown: String(localized: "Markdown", locale: locale)
            case .raw: String(localized: "Raw", locale: locale)
            case .developerZip: String(localized: "ZIP", locale: locale)
            }
        }

        var icon: String {
            switch self {
            case .markdown: "number"
            case .raw: "text.alignleft"
            case .developerZip: "doc.zipper"
            }
        }
    }

    private enum Phase: Equatable {
        case idle
        case working(Double?)
        case failed(String)
    }

    @State private var timeline: TimelineDTO?
    @State private var loadFailed = false
    @State private var includeAudio = false
    @State private var options = ShareOptions()
    /// Content selection stashed while the exclusive audio export is on.
    @State private var savedOptions: ShareOptions?
    /// Selection stashed while the everything-included zip format is active.
    @State private var savedZipOptions: ShareOptions?
    @State private var format: Format = .markdown
    @State private var phase: Phase = .idle
    @State private var activityItems: [Any] = []
    @State private var showActivity = false
    @State private var shareTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Group {
                if let timeline {
                    form(timeline)
                } else if loadFailed {
                    ContentUnavailableView {
                        Label("Couldn't load recording", systemImage: "wifi.slash")
                    } description: {
                        Text("The recording details couldn't be fetched from the server.")
                    } actions: {
                        Button("Retry") {
                            loadFailed = false
                            Task { await load() }
                        }
                    }
                } else {
                    ProgressView("Loading…")
                }
            }
            .navigationTitle("Share Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        shareTask?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
        .sheet(isPresented: $showActivity, onDismiss: ShareFiles.cleanup) {
            ActivityView(items: activityItems)
        }
    }

    // MARK: - Sections

    private func form(_ timeline: TimelineDTO) -> some View {
        Form {
            contentSection(timeline)
            formatSection
            shareSection
        }
    }

    private func contentSection(_ timeline: TimelineDTO) -> some View {
        Section {
            if (timeline.recording.durationS ?? 0) > 0 {
                Toggle(isOn: $includeAudio) {
                    Label("Audio recording", systemImage: "waveform")
                }
                .onChange(of: includeAudio) {
                    // Zip mode drives the audio toggle programmatically.
                    guard format != .developerZip else { return }
                    withAnimation {
                        let transition = ShareOptionsTransition.audio(
                            enabled: includeAudio,
                            options: options,
                            stashedOptions: savedOptions
                        )
                        options = transition.options
                        savedOptions = transition.stashedOptions
                    }
                }
            }
            Group {
                Toggle(isOn: $options.includeTranscript) {
                    Label("Transcript", systemImage: "text.bubble")
                }
                if options.includeTranscript {
                    Picker("Version", selection: $options.transcriptVariant) {
                        Image(uiImage: Self.segmentImage(
                            title: String(localized: "Cleaned", locale: locale),
                            systemImage: "sparkles"
                        ))
                        .tag(ShareOptions.TranscriptVariant.polished)
                        Image(uiImage: Self.segmentImage(
                            title: String(localized: "Raw", locale: locale), systemImage: "mic"
                        ))
                        .tag(ShareOptions.TranscriptVariant.raw)
                    }
                    .pickerStyle(.segmented)
                }
                if !timeline.topics.isEmpty {
                    Toggle(isOn: $options.includeChapters) {
                        Label("Chapters", systemImage: "list.bullet.indent")
                    }
                }
                if let overview = timeline.overview, !overview.summary.isEmpty {
                    Toggle(isOn: $options.includeSummary) {
                        Label("Summary & key points", systemImage: "sparkle.text.clipboard")
                    }
                }
            }
            .disabled(includeAudio)
        } header: {
            Text("Content")
        } footer: {
            if format == .developerZip {
                Text("The developer zip always contains the complete artifact bundle.")
            } else if includeAudio {
                Text("Audio is shared on its own — turn it off to share text content.")
            }
        }
        .disabled(format == .developerZip)
    }

    private var formatSection: some View {
        Section("Format") {
            Picker("Format", selection: $format) {
                ForEach(availableFormats) { format in
                    Image(uiImage: Self.segmentImage(
                        title: format.localizedLabel(locale: locale), systemImage: format.icon
                    ))
                    .tag(format)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: format) {
                withAnimation {
                    if format == .developerZip {
                        // Zip contains everything: show every toggle on.
                        let transition = ShareOptionsTransition.developerZip(
                            enabled: true,
                            options: options,
                            stashedOptions: savedZipOptions
                        )
                        includeAudio = true
                        options = transition.options
                        savedZipOptions = transition.stashedOptions
                    } else if let saved = savedZipOptions {
                        let transition = ShareOptionsTransition.developerZip(
                            enabled: false,
                            options: options,
                            stashedOptions: saved
                        )
                        options = transition.options
                        includeAudio = false
                        savedZipOptions = transition.stashedOptions
                    }
                }
            }
        }
        .disabled(includeAudio && format != .developerZip)
    }

    private var shareSection: some View {
        Section {
            switch phase {
            case let .working(progress):
                HStack(spacing: 12) {
                    if let progress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                    Button("Cancel") { shareTask?.cancel() }
                }
            case let .failed(message):
                Label {
                    Text(verbatim: message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.footnote)
                .foregroundStyle(.orange)
                shareButton
            case .idle:
                shareButton
            }
        }
    }

    private var shareButton: some View {
        Button {
            shareTask = Task { await performShare() }
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
                .labelStyle(.titleAndIcon)
                .font(.headline)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canShare)
    }

    /// UISegmentedControl takes a title or an image, never both — so bake
    /// icon + text into one template image; the control tints it per state.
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
                x: symbol.size.width + spacing, y: (size.height - textSize.height) / 2
            ))
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    // MARK: - State

    private var availableFormats: [Format] {
        model.serverConfig.developerExportEnabled ? Format.allCases : [.markdown, .raw]
    }

    private var canShare: Bool {
        guard let timeline else { return false }
        if format == .developerZip || includeAudio {
            return true
        }
        return ShareContentAvailability(timeline: timeline).canShare(options: options)
    }

    // MARK: - Actions

    private func load() async {
        if let cached = model.sync.cachedTimeline(id: recordingID) {
            timeline = cached
            return
        }
        do {
            timeline = try await model.api.timeline(id: recordingID)
        } catch {
            loadFailed = true
        }
    }

    private func performShare() async {
        guard let timeline else { return }
        phase = .working(nil)
        do {
            let filename = ShareFiles.sanitizedFilename(
                timeline.recording.title, fallback: recordingID
            )
            var items: [Any] = []
            if format == .developerZip {
                items = try await [download(path: "export.zip", filename: "\(filename).zip")]
            } else if includeAudio {
                items = try await [download(path: "audio", filename: "\(filename).m4a")]
            } else if options.includesAnyText {
                let document = ShareDocumentBuilder.document(timeline: timeline, options: options)
                if format == .markdown {
                    try items.append(ShareFiles.writeMarkdown(
                        MarkdownRenderer.render(document), filename: filename
                    ))
                } else {
                    items.append(PlainTextRenderer.render(document))
                }
            }
            phase = .idle
            activityItems = items
            showActivity = true
        } catch is CancellationError {
            phase = .idle
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func download(path: String, filename: String) async throws -> URL {
        let destination = try ShareFiles.shareDirectory().appendingPathComponent(filename)
        try await model.api.downloadFile(
            path: "/v1/recordings/\(recordingID)/\(path)", to: destination
        ) { value in
            Task { @MainActor in
                phase = .working(value)
            }
        }
        return destination
    }
}

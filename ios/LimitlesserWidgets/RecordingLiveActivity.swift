import ActivityKit
import SwiftUI
import WidgetKit

/// Lock-screen banner + Dynamic Island for an ongoing recording: record dot,
/// (generated) title, ticking elapsed time — and a transit-style line whose
/// "stops" are the chapters generated so far.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            Group {
                if context.state.isProcessing {
                    ProcessingActivityView(state: context.state, isStale: context.isStale)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: "record.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.red)
                                .symbolEffect(.pulse, isActive: true)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                recordingTitle(context.state.title)
                                HStack(spacing: 4) {
                                    Text("Recording")
                                    Text("·")
                                    Text(context.attributes.startedAt, style: .timer)
                                        .monospacedDigit()
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        if context.state.chapterCount > 0 {
                            ChapterTransitLine(
                                count: context.state.chapterCount,
                                currentTitle: context.state.chapterTitle
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, context.state.isProcessing ? 10 : 12)
            .activityBackgroundTint(context.state.isProcessing ? ActivityPalette.background : Color.black
                .opacity(0.55))
            .activitySystemActionForegroundColor(.red)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    activityIcon(context.state)
                        .font(.title2)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 1) {
                        recordingTitle(context.state.title)
                        if context.state.isProcessing {
                            Text(context.state.statusText)
                                .font(.caption2)
                                .lineLimit(1)
                        } else if let chapter = context.state.chapterTitle {
                            Text(chapter)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.isProcessing {
                        if context.state.durationSeconds != nil {
                            Text(context.state.durationText)
                                .monospacedDigit()
                                .font(.subheadline)
                        }
                    } else {
                        Text(context.attributes.startedAt, style: .timer)
                            .monospacedDigit()
                            .font(.subheadline)
                            .frame(width: 56)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.isProcessing, !context.state.isTerminal {
                        ProcessingStepsView(state: context.state, isStale: context.isStale)
                    } else if !context.state.isProcessing, context.state.chapterCount > 0 {
                        ChapterTransitLine(
                            count: context.state.chapterCount,
                            currentTitle: context.state.chapterTitle
                        )
                    }
                }
            } compactLeading: {
                activityIcon(context.state)
            } compactTrailing: {
                if context.state.isProcessing {
                    if context.state.isTerminal {
                        Image(systemName: context.state
                            .phase == "completed" ? "checkmark" : "exclamationmark")
                    } else if context.state.isPreparing {
                        Image(systemName: "hourglass")
                            .foregroundStyle(.orange)
                    } else {
                        ProgressView(value: context.state.progress)
                            .progressViewStyle(.circular)
                            .tint(.orange)
                    }
                } else {
                    Text(context.attributes.startedAt, style: .timer)
                        .monospacedDigit()
                        .frame(width: 48)
                }
            } minimal: {
                activityIcon(context.state)
            }
        }
    }

    private func activityIcon(_ state: RecordingActivityAttributes.ContentState) -> some View {
        Image(systemName: state.isProcessing
            ? (state.phase == "completed" ? "checkmark.circle.fill"
                : state.phase == "failed" ? "exclamationmark.circle.fill" : "waveform.badge.magnifyingglass")
            : "record.circle.fill")
            .foregroundStyle(state.phase == "completed" ? Color.green
                : state.phase == "failed" ? Color.red : state.isProcessing ? Color.orange : Color.red)
    }

    private func recordingTitle(_ title: String) -> some View {
        Group {
            if title.isEmpty {
                Text("New recording")
            } else {
                Text(verbatim: title)
            }
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
    }
}

/// A public-transit-style line: one stop per generated chapter, the newest
/// stop enlarged (that's where the conversation currently is).
struct ChapterTransitLine: View {
    let count: Int
    let currentTitle: String?

    private static let maxStops = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                if count > Self.maxStops {
                    Text("+\(count - Self.maxStops)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                }
                let visible = min(count, Self.maxStops)
                ForEach(0 ..< visible, id: \.self) { index in
                    let isCurrent = index == visible - 1
                    Circle()
                        .fill(isCurrent ? Color.red : Color.orange.opacity(0.85))
                        .frame(width: isCurrent ? 9 : 6, height: isCurrent ? 9 : 6)
                    if index < visible - 1 {
                        Rectangle()
                            .fill(Color.orange.opacity(0.45))
                            .frame(height: 2)
                            .frame(maxWidth: .infinity)
                    }
                }
                // Dashed "under construction" tail toward the next stop.
                Rectangle()
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 26, height: 2)
                    .padding(.leading, 2)
            }
            HStack(spacing: 6) {
                if let currentTitle {
                    Text(currentTitle)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Text("\(count) chapters")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Opaque surfaces keep the same contrast over a wallpaper and in previews.
private enum ActivityPalette {
    static let background = Color(red: 19 / 255, green: 19 / 255, blue: 19 / 255)
    static let pending = Color(red: 32 / 255, green: 32 / 255, blue: 33 / 255)
    static let completed = Color(red: 22 / 255, green: 38 / 255, blue: 26 / 255)
    static let active = Color(red: 71 / 255, green: 47 / 255, blue: 25 / 255)
    static let muted = Color(white: 0.72)
    static let track = Color(red: 51 / 255, green: 51 / 255, blue: 53 / 255)
}

struct ProcessingActivityView: View {
    let state: RecordingActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                if state.isTerminal {
                    Image(systemName: state
                        .phase == "completed" ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(state.phase == "completed" ? Color.green : Color.red)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if state.isTerminal {
                        Text(state.statusText)
                            .font(.headline)
                            .foregroundStyle(state.phase == "completed" ? Color.green : Color.red)
                    }
                    Text(state.title.isEmpty ? String(localized: "New recording") : state.title)
                        .font(.subheadline.weight(state.isTerminal ? .regular : .semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    if state.durationSeconds != nil {
                        Text(state.durationText).monospacedDigit()
                    }
                    if state.chapterCount > 0 {
                        if state.durationSeconds != nil {
                            Text("·")
                        }
                        Text("\(state.chapterCount) chapters")
                    }
                }
                .font(.caption2)
                .foregroundStyle(ActivityPalette.muted)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.top, 2)
            }
            if !state.isTerminal {
                ProcessingStepsView(state: state, isStale: isStale)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

private struct ProcessingStepsView: View {
    let state: RecordingActivityAttributes.ContentState
    let isStale: Bool

    private var running: [RecordingActivityAttributes.ProcessingStage] {
        (state.stages ?? []).filter { $0.state == "running" }
    }

    private var attention: [RecordingActivityAttributes.ProcessingStage] {
        (state.stages ?? []).filter { $0.state == "failed" || $0.state == "blocked" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !state.isPreparing, let stages = state.stages, !stages.isEmpty {
                stageRail(stages)
                    .padding(.vertical, 6)
            }
            if isStale {
                statusPanel(
                    title: String(localized: "Waiting for an update"),
                    detail: String(localized: "Open the app to check progress"),
                    symbol: "clock.arrow.circlepath"
                )
            } else if state.isPreparing {
                statusPanel(
                    title: state.statusText,
                    detail: state.stages?.isEmpty == false
                        ? String(localized: "Your recording is waiting for its turn")
                        : String(localized: "Getting ready for the processing steps"),
                    symbol: state.stages?.isEmpty == false ? "hourglass" : "waveform"
                )
            } else if !running.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(running.prefix(2)) { stage in
                        activeRow(stage, showsDetail: running.count == 1)
                    }
                }

                if running.count > 2 {
                    Text("+\(running.count - 2) more running")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else if running.count == 1 {
                    nextStep
                }
            } else if let stage = attention.first {
                statusPanel(title: stage.label, detail: stage.statusLabel, symbol: stage.symbol)
            } else {
                Text(state.statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ActivityPalette.muted)
                nextStep
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func statusPanel(title: String, detail: String, symbol: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.orange)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(detail).font(.caption2).foregroundStyle(ActivityPalette.muted).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var nextStep: some View {
        if let next = state.stages?.first(where: { $0.state == "pending" }) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right")
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(next.activityTitle)
                    .lineLimit(1)
                    .accessibilityLabel(Text("Up next: \(next.activityTitle)"))
                Spacer(minLength: 4)
                if let estimate = next.estimateText {
                    Text(estimate).monospacedDigit().lineLimit(1)
                }
            }
            .font(.caption2)
            .foregroundStyle(ActivityPalette.muted)
        }
    }

    private func activeRow(
        _ stage: RecordingActivityAttributes.ProcessingStage,
        showsDetail: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: stage.activitySymbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(stage.activityTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    if let estimate = stage.estimateText {
                        Text(estimate)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(ActivityPalette.muted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
                if showsDetail {
                    Text(stage.detail)
                        .font(.caption2)
                        .foregroundStyle(ActivityPalette.muted)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func stageRail(_ stages: [RecordingActivityAttributes.ProcessingStage]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(stages.enumerated()), id: \.element.id) { index, stage in
                ZStack {
                    Circle().fill(nodeFill(stage))
                    if stage.state == "done" {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                    } else if stage.state == "failed" || stage.state == "blocked" {
                        Image(systemName: stage.state == "failed" ? "exclamationmark" : "pause.fill")
                            .font(.system(size: 9, weight: .bold))
                    } else {
                        Text("\(index + 1)")
                            .font(.system(size: 10, weight: stage.state == "running" ? .bold : .medium))
                    }
                }
                .foregroundStyle(nodeForeground(stage))
                .frame(width: stages.count > 12 ? 14 : 18, height: 18)
                .overlay {
                    if stage.state == "running" {
                        Circle().strokeBorder(Color.orange, lineWidth: 1.5)
                    }
                }
                .accessibilityLabel(Text("\(stage.label): \(stage.statusLabel)"))
                if index < stages.count - 1 {
                    Rectangle()
                        .fill(stage.state == "done" ? Color.green.opacity(0.65) : ActivityPalette.track)
                        .frame(height: 2)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func nodeForeground(_ stage: RecordingActivityAttributes.ProcessingStage) -> Color {
        switch stage.state {
        case "done": .green
        case "running": .orange
        case "failed": .red
        case "blocked": .yellow
        default: Color(white: 0.6)
        }
    }

    private func nodeFill(_ stage: RecordingActivityAttributes.ProcessingStage) -> Color {
        switch stage.state {
        case "done": ActivityPalette.completed
        case "running": ActivityPalette.active
        case "failed": Color.red.opacity(0.15)
        case "blocked": Color.yellow.opacity(0.15)
        default: ActivityPalette.pending
        }
    }
}

import SwiftUI

extension TimelineModel.ProcessingSegment {
    var label: LocalizedStringKey {
        switch self {
        case .progress: "Progress"
        case .transcript: "Transcript"
        case .chapters: "Chapters"
        }
    }
}

/// Pipeline progress rows — checkmark, spinner, time-based progress ring,
/// ETA, and failure details. Shared by the session detail list and the
/// record screen's post-stop Progress tab.
struct StageProgressRows: View {
    @Environment(\.locale) private var locale
    let rows: [TimelineModel.StageRow]
    /// Baseline for the time-based ring: when this timeline snapshot arrived.
    let timelineReceivedAt: Date
    let terminalFailure: Bool

    var body: some View {
        ForEach(rows) { row in
            HStack {
                if row.state == "running", !terminalFailure,
                   let etaS = row.etaS, let runningS = row.runningS {
                    // Time-based progress: elapsed vs the ETA
                    // estimate, ticking once per second.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let elapsed = runningS
                            + context.date.timeIntervalSince(timelineReceivedAt)
                        let progress = min(elapsed / max(etaS, 1), 0.97)
                        HStack {
                            StageProgressRing(progress: progress)
                            Text(verbatim: row.stage)
                            Spacer()
                            Text(verbatim: TimelineModel.etaText(
                                max(etaS - elapsed, 5), locale: locale
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    stageIcon(
                        terminalFailure && row.state == "running"
                            ? "failed" : row.state
                    )
                    Text(verbatim: row.stage)
                    Spacer()
                    if let eta = row.etaText {
                        Text(verbatim: eta)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listRowSeparator(.hidden)
            if let detail = row.detail {
                Text(verbatim: detail)
                    .font(.caption2)
                    .foregroundStyle(row.state == "failed" ? .red : .orange)
            }
        }
    }

    @ViewBuilder private func stageIcon(_ state: String) -> some View {
        switch state {
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "running": ProgressView().controlSize(.small)
        case "failed": Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case "blocked": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case "warning": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        default: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        }
    }
}

/// Truthful stand-in row while stage details are not available yet —
/// upload still pending, or the timeline fetch failing.
struct SessionPlaceholderRow: View {
    let presentation: SessionPlaceholderPresentation

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon(for: presentation.kind)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: presentation.title)
                    .font(.headline)
                Text(verbatim: presentation.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let detail = presentation.technicalDetail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func icon(
        for kind: SessionPlaceholderPresentation.Kind
    ) -> some View {
        switch kind {
        case .pending:
            ProgressView().controlSize(.small)
        case .failure:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .unavailable:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

/// Small circular ring showing a running stage's time-based progress
/// (elapsed vs its ETA estimate).
struct StageProgressRing: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle()
                .stroke(.quaternary, lineWidth: 2)
            Circle()
                .trim(from: 0, to: max(progress, 0.02))
                .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        // Visual diameter = frame + stroke — sized to match the ~16pt SF
        // circle icons of the neighboring rows.
        .frame(width: 14, height: 14)
        .padding(.horizontal, 1)
        .animation(.linear(duration: 1), value: progress)
        .accessibilityLabel("In progress")
        .accessibilityValue("\(Int(progress * 100)) percent of estimate")
    }
}

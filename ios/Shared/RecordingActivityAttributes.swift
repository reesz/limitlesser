import ActivityKit
import Foundation

/// Shared between the app and the widget extension: the lock-screen /
/// Dynamic Island Live Activity for an ongoing recording.
struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Working title — starts generic, replaced by the generated title
        /// once the server has polished the first live transcript batch.
        var title: String
        /// Newest (= current) preliminary chapter, once live chapters exist.
        var chapterTitle: String?
        /// Total preliminary chapters so far.
        var chapterCount: Int = 0
        // Optional additions keep activities created by older app versions decodable.
        var phase: String?
        var durationSeconds: Int?
        var stages: [ProcessingStage]?

        var isProcessing: Bool {
            phase != nil && phase != "recording"
        }

        var isTerminal: Bool {
            phase == "completed" || phase == "failed"
        }

        /// Suppress the empty rail until a job actually starts or needs attention.
        var isPreparing: Bool {
            isProcessing && !isTerminal && (stages ?? []).allSatisfy { $0.state == "pending" }
        }

        var completedSteps: Int {
            stages?.filter { $0.state == "done" }.count ?? 0
        }

        var progress: Double {
            guard let stages, !stages.isEmpty else { return 0 }
            return Double(completedSteps) / Double(stages.count)
        }

        var durationText: String {
            guard let durationSeconds else { return "–" }
            let seconds = max(0, durationSeconds)
            return String(format: "%d:%02d", seconds / 60, seconds % 60)
        }

        var statusText: String {
            switch phase {
            case "completed": String(localized: "Recording ready")
            case "failed": String(localized: "Processing failed")
            default:
                if let active = stages?.first(where: { $0.state == "running" }) {
                    active.label
                } else if stages?.contains(where: { $0.state == "failed" }) == true {
                    String(localized: "Processing failed")
                } else if stages?.contains(where: { $0.state == "blocked" }) == true {
                    String(localized: "Processing blocked")
                } else if let stages, !stages.isEmpty {
                    if stages.allSatisfy({ $0.state == "done" }) {
                        String(localized: "Finalizing recording")
                    } else {
                        String(localized: "Queued for processing")
                    }
                } else {
                    String(localized: "Preparing recording")
                }
            }
        }
    }

    struct ProcessingStage: Codable, Hashable, Identifiable {
        let id: String
        let state: String
        /// Estimated total duration learned by the server; never measured progress.
        var estimatedSeconds: Double?

        var estimateText: String? {
            guard let estimatedSeconds, estimatedSeconds.isFinite, estimatedSeconds > 0 else { return nil }
            let duration = Duration.seconds(estimatedSeconds.rounded(.up))
                .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
            return String(localized: "≈ \(duration) total")
        }

        var label: String {
            switch id {
            case "transcode": String(localized: "Prepare audio")
            case "final_asr": String(localized: "Full transcription")
            case "diarize": String(localized: "Speaker detection")
            case "merge": String(localized: "Combine speakers")
            case "summarize_final": String(localized: "Final summary")
            case "polish": String(localized: "Clean up live text")
            case "summarize_prelim": String(localized: "Preliminary summary")
            case "tree_final": String(localized: "Conversation map")
            case "tree_prelim": String(localized: "Preliminary map")
            case "overview": String(localized: "Overview & highlights")
            default: String(localized: "Processing")
            }
        }

        var activityTitle: String {
            switch id {
            case "final_asr": String(localized: "Transcribing")
            case "diarize": String(localized: "Identifying speakers")
            case "summarize_final", "summarize_prelim": String(localized: "Writing summary")
            case "tree_final", "tree_prelim": String(localized: "Mapping conversation")
            case "overview": String(localized: "Gathering highlights")
            default: label
            }
        }

        var detail: String {
            switch id {
            case "transcode": String(localized: "Getting the audio ready")
            case "final_asr": String(localized: "Turning speech into text")
            case "diarize": String(localized: "Finding who spoke when")
            case "merge": String(localized: "Matching words to speakers")
            case "summarize_final", "summarize_prelim": String(localized: "Finding themes and key points")
            case "polish": String(localized: "Refining the live transcript")
            case "tree_final", "tree_prelim": String(localized: "Connecting topics and ideas")
            case "overview": String(localized: "Bringing the main takeaways together")
            default: String(localized: "Working on your recording")
            }
        }

        var activitySymbol: String {
            switch id {
            case "transcode": "waveform"
            case "final_asr", "polish": "text.alignleft"
            case "diarize", "merge": "person.2.fill"
            case "summarize_final", "summarize_prelim": "text.quote"
            case "tree_final", "tree_prelim": "point.3.connected.trianglepath.dotted"
            default: "sparkles"
            }
        }

        var statusLabel: String {
            switch state {
            case "done": String(localized: "Done")
            case "running": String(localized: "Running")
            case "blocked": String(localized: "Blocked")
            case "failed": String(localized: "Failed")
            default: String(localized: "Pending")
            }
        }

        var symbol: String {
            switch state {
            case "done": "checkmark.circle.fill"
            case "running": "arrow.trianglehead.2.clockwise.rotate.90.circle.fill"
            case "failed": "xmark.circle.fill"
            case "blocked": "pause.circle.fill"
            default: "circle"
            }
        }
    }

    /// Recording start, drives the ticking elapsed timer.
    var startedAt: Date
    var recordingID: String?
}

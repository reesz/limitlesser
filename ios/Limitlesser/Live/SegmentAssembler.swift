import Foundation

/// Bookkeeping for volatile→final segment lifecycles, shared by both the
/// on-device engine (SpeechAnalyzer volatile results) and the live transcript UI.
/// Volatile updates replace the current open segment; finalization freezes its id.
struct SegmentAssembler {
    private(set) var segments: [LiveSegmentDTO] = []
    private var openIndex: Int?
    private var counter = 0
    let engineTag: String

    init(engineTag: String) {
        self.engineTag = engineTag
    }

    mutating func volatileUpdate(text: String, t0: Double, t1: Double, conf: Double?) -> LiveSegmentDTO {
        let segment = LiveSegmentDTO(
            id: "ls-\(String(format: "%04d", counter))",
            t0: t0, t1: t1, text: text, isFinal: false, conf: conf,
            engine: engineTag, ts: Self.timestamp()
        )
        if let index = openIndex {
            segments[index] = segment
        } else {
            openIndex = segments.count
            segments.append(segment)
        }
        return segment
    }

    mutating func finalize(text: String, t0: Double, t1: Double, conf: Double?) -> LiveSegmentDTO {
        let segment = LiveSegmentDTO(
            id: "ls-\(String(format: "%04d", counter))",
            t0: t0, t1: t1, text: text, isFinal: true, conf: conf,
            engine: engineTag, ts: Self.timestamp()
        )
        if let index = openIndex {
            segments[index] = segment
        } else {
            segments.append(segment)
        }
        openIndex = nil
        counter += 1
        return segment
    }

    /// Merge a segment arriving from the server (mac engines): replace by id.
    mutating func merge(remote segment: LiveSegmentDTO) {
        if let index = segments.firstIndex(where: { $0.id == segment.id }) {
            if !segments[index].isFinal {
                segments[index] = segment
            }
        } else {
            segments.append(segment)
            segments.sort { $0.t0 < $1.t0 }
        }
    }

    var finalSegments: [LiveSegmentDTO] {
        segments.filter(\.isFinal)
    }

    static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }
}

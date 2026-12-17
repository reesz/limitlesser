import Foundation

/// An unmodified observation of the pendant and local clocks.
public struct ClockAnchor: Sendable, Equatable {
    public let deviceMilliseconds: Int64
    public let wallMilliseconds: Int64
    public let monotonicNanoseconds: UInt64

    public init(
        deviceMilliseconds: Int64,
        wallMilliseconds: Int64,
        monotonicNanoseconds: UInt64
    ) {
        self.deviceMilliseconds = deviceMilliseconds
        self.wallMilliseconds = wallMilliseconds
        self.monotonicNanoseconds = monotonicNanoseconds
    }
}

public enum ClockModelError: Error, Sendable, Equatable {
    case insufficientDistinctAnchors
}

/// A robust, derived conversion from device-clock milliseconds to wall-clock milliseconds.
public struct ClockModel: Sendable, Equatable {
    public let slope: Double
    public let intercept: Double

    public init(slope: Double, intercept: Double) {
        self.slope = slope
        self.intercept = intercept
    }

    /// Fits a repeated-median line using per-anchor median slopes and a median intercept.
    public static func fit(_ anchors: [ClockAnchor]) throws -> Self {
        var anchorSlopes: [Double] = []
        anchorSlopes.reserveCapacity(anchors.count)

        for reference in anchors {
            var pairSlopes: [Double] = []
            pairSlopes.reserveCapacity(max(anchors.count - 1, 0))
            for other in anchors {
                let deviceDelta = difference(other.deviceMilliseconds, reference.deviceMilliseconds)
                guard deviceDelta != 0 else { continue }
                let wallDelta = difference(other.wallMilliseconds, reference.wallMilliseconds)
                pairSlopes.append(wallDelta / deviceDelta)
            }
            if let anchorSlope = median(pairSlopes) {
                anchorSlopes.append(anchorSlope)
            }
        }

        guard let slope = median(anchorSlopes) else {
            throw ClockModelError.insufficientDistinctAnchors
        }

        let intercepts = anchors.map {
            Double($0.wallMilliseconds) - slope * Double($0.deviceMilliseconds)
        }
        guard let intercept = median(intercepts) else {
            throw ClockModelError.insufficientDistinctAnchors
        }
        return Self(slope: slope, intercept: intercept)
    }

    /// Returns a corrected value derived from this model; it never changes source anchors.
    public func correctedWallMilliseconds(for deviceMilliseconds: Int64) -> Double {
        slope * Double(deviceMilliseconds) + intercept
    }
}

public enum TimelineDiscontinuityKind: Sendable, Equatable {
    case deviceRollback
    case reconnect
    case invalidEpoch
    case longCaptureGap
}

/// Immutable metadata describing a point where downstream consumers must not infer continuity.
public struct TimelineDiscontinuity: Sendable, Equatable {
    public let kind: TimelineDiscontinuityKind
    public let previousAnchor: ClockAnchor?
    public let anchor: ClockAnchor

    public init(
        kind: TimelineDiscontinuityKind,
        previousAnchor: ClockAnchor?,
        anchor: ClockAnchor
    ) {
        self.kind = kind
        self.previousAnchor = previousAnchor
        self.anchor = anchor
    }
}

/// A contiguous run of raw anchors with a separately derived drift model.
public struct TimelineEpoch: Sendable, Equatable {
    public let index: Int
    public let anchors: [ClockAnchor]
    public let isValid: Bool
    public let clockModel: ClockModel?

    public init(index: Int, anchors: [ClockAnchor], isValid: Bool, clockModel: ClockModel?) {
        self.index = index
        self.anchors = anchors
        self.isValid = isValid
        self.clockModel = clockModel
    }
}

/// Deterministically partitions anchor observations into clock epochs and discontinuities.
public struct Timeline: Sendable, Equatable {
    public static let earliestValidWallMilliseconds: Int64 = 1_577_836_800_000
    public static let longCaptureGapNanoseconds: UInt64 = 120_000_000_000

    public let epochs: [TimelineEpoch]
    public let discontinuities: [TimelineDiscontinuity]

    public init(anchors: [ClockAnchor], reconnectBoundaries: Set<UInt64> = []) {
        guard let firstAnchor = anchors.first else {
            epochs = []
            discontinuities = []
            return
        }

        var builtEpochs: [TimelineEpoch] = []
        var builtDiscontinuities: [TimelineDiscontinuity] = []
        var currentAnchors = [firstAnchor]
        var currentIsValid = Self.isValidWallClock(firstAnchor.wallMilliseconds)

        if !currentIsValid {
            builtDiscontinuities.append(TimelineDiscontinuity(
                kind: .invalidEpoch,
                previousAnchor: nil,
                anchor: firstAnchor
            ))
        }

        for anchor in anchors.dropFirst() {
            let previous = currentAnchors.last!
            let anchorIsValid = Self.isValidWallClock(anchor.wallMilliseconds)
            let reconnect = reconnectBoundaries.contains(anchor.monotonicNanoseconds)
            let rollback = anchor.deviceMilliseconds < previous.deviceMilliseconds
            let validityChanged = anchorIsValid != currentIsValid

            if anchor.monotonicNanoseconds > previous.monotonicNanoseconds,
               anchor.monotonicNanoseconds - previous.monotonicNanoseconds > Self.longCaptureGapNanoseconds {
                builtDiscontinuities.append(TimelineDiscontinuity(
                    kind: .longCaptureGap,
                    previousAnchor: previous,
                    anchor: anchor
                ))
            }

            guard reconnect || rollback || validityChanged else {
                currentAnchors.append(anchor)
                continue
            }

            builtEpochs.append(Self.makeEpoch(
                index: builtEpochs.count,
                anchors: currentAnchors,
                isValid: currentIsValid
            ))

            if reconnect {
                builtDiscontinuities.append(TimelineDiscontinuity(
                    kind: .reconnect,
                    previousAnchor: previous,
                    anchor: anchor
                ))
            }
            if rollback {
                builtDiscontinuities.append(TimelineDiscontinuity(
                    kind: .deviceRollback,
                    previousAnchor: previous,
                    anchor: anchor
                ))
            }
            if !anchorIsValid {
                builtDiscontinuities.append(TimelineDiscontinuity(
                    kind: .invalidEpoch,
                    previousAnchor: previous,
                    anchor: anchor
                ))
            }

            currentAnchors = [anchor]
            currentIsValid = anchorIsValid
        }

        builtEpochs.append(Self.makeEpoch(
            index: builtEpochs.count,
            anchors: currentAnchors,
            isValid: currentIsValid
        ))
        epochs = builtEpochs
        discontinuities = builtDiscontinuities
    }

    private static func isValidWallClock(_ milliseconds: Int64) -> Bool {
        milliseconds >= earliestValidWallMilliseconds
    }

    private static func makeEpoch(index: Int, anchors: [ClockAnchor], isValid: Bool) -> TimelineEpoch {
        TimelineEpoch(
            index: index,
            anchors: anchors,
            isValid: isValid,
            clockModel: isValid ? try? ClockModel.fit(anchors) : nil
        )
    }
}

private func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    if sorted.count.isMultiple(of: 2) {
        return (sorted[middle - 1] + sorted[middle]) / 2
    }
    return sorted[middle]
}

private func difference(_ minuend: Int64, _ subtrahend: Int64) -> Double {
    let result = minuend.subtractingReportingOverflow(subtrahend)
    if !result.overflow {
        return Double(result.partialValue)
    }
    return Double(minuend) - Double(subtrahend)
}

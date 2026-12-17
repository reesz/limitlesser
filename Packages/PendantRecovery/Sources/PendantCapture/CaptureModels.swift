import Foundation
import PendantProtocol

public struct CaptureSchemaVersion: Codable, Hashable, Sendable {
    public static let current = Self(major: 1, minor: 1)

    public let major: Int
    public let minor: Int

    public init(major: Int, minor: Int = 0) {
        self.major = major
        self.minor = minor
    }
}

public enum CaptureCompletionState: String, Codable, Sendable {
    case open
    case clean
    case interrupted
    case recovered
}

public enum CaptureMode: String, Codable, Sendable {
    case downloadFlash
    case liveStream
    case recordToFlash

    public init(_ mode: PendantMode) {
        switch mode {
        case .downloadFlash: self = .downloadFlash
        case .liveStream: self = .liveStream
        case .recordToFlash: self = .recordToFlash
        }
    }
}

public struct CaptureMetadata: Codable, Equatable, Sendable {
    public let applicationBuild: String
    public let platformVersion: String
    public let bindingID: UUID?
    public let peripheralIdentifier: UUID?
    public let advertisedName: String?
    public let advertisedIdentity: String?
    public let expectedOldestPage: Int?
    public let expectedStorageSession: Int?
    public let protocolAssumptions: [String]

    public init(
        applicationBuild: String = "unknown",
        platformVersion: String = "unknown",
        bindingID: UUID? = nil,
        peripheralIdentifier: UUID? = nil,
        advertisedName: String? = nil,
        advertisedIdentity: String? = nil,
        expectedOldestPage: Int? = nil,
        expectedStorageSession: Int? = nil,
        protocolAssumptions: [String] = []
    ) {
        self.applicationBuild = applicationBuild
        self.platformVersion = platformVersion
        self.bindingID = bindingID
        self.peripheralIdentifier = peripheralIdentifier
        self.advertisedName = advertisedName
        self.advertisedIdentity = advertisedIdentity
        self.expectedOldestPage = expectedOldestPage
        self.expectedStorageSession = expectedStorageSession
        self.protocolAssumptions = protocolAssumptions
    }
}

public struct CaptureBundleIdentity: Codable, Equatable, Sendable {
    public let captureID: UUID
    public let applicationBuild: String
    public let platformVersion: String

    public init(captureID: UUID, applicationBuild: String, platformVersion: String) {
        self.captureID = captureID
        self.applicationBuild = applicationBuild
        self.platformVersion = platformVersion
    }
}

public struct CaptureCodecFacts: Codable, Equatable, Sendable {
    public let recordFormatVersion: UInt8
    public let sampleRate: Int
    public let channels: Int
    public let frameDurationMilliseconds: Int
    public let serviceUUID: String
    public let txUUID: String
    public let rxUUID: String

    public init(
        recordFormatVersion: UInt8 = BinaryRecordCodec.version,
        sampleRate: Int = PendantAudioFormat.sampleRate,
        channels: Int = PendantAudioFormat.channels,
        frameDurationMilliseconds: Int = 20,
        serviceUUID: String = PendantUUIDs.service,
        txUUID: String = PendantUUIDs.tx,
        rxUUID: String = PendantUUIDs.rx
    ) {
        self.recordFormatVersion = recordFormatVersion
        self.sampleRate = sampleRate
        self.channels = channels
        self.frameDurationMilliseconds = frameDurationMilliseconds
        self.serviceUUID = serviceUUID
        self.txUUID = txUUID
        self.rxUUID = rxUUID
    }
}

public struct CaptureClockAnchor: Codable, Equatable, Sendable {
    public let deviceMilliseconds: Int64
    public let wallMilliseconds: Int64
    public let monotonicNanoseconds: UInt64

    public init(deviceMilliseconds: Int64, wallMilliseconds: Int64, monotonicNanoseconds: UInt64) {
        self.deviceMilliseconds = deviceMilliseconds
        self.wallMilliseconds = wallMilliseconds
        self.monotonicNanoseconds = monotonicNanoseconds
    }

    public init(_ anchor: ClockAnchor) {
        self.init(
            deviceMilliseconds: anchor.deviceMilliseconds,
            wallMilliseconds: anchor.wallMilliseconds,
            monotonicNanoseconds: anchor.monotonicNanoseconds
        )
    }
}

public struct CaptureClock: Codable, Equatable, Sendable {
    public let epoch: Int
    public let anchors: [CaptureClockAnchor]
    public let slope: Double?
    public let intercept: Double?
    public let isValid: Bool

    public init(
        epoch: Int,
        anchors: [CaptureClockAnchor],
        slope: Double? = nil,
        intercept: Double? = nil,
        isValid: Bool
    ) {
        self.epoch = epoch
        self.anchors = anchors
        self.slope = slope
        self.intercept = intercept
        self.isValid = isValid
    }

    public init(_ epoch: TimelineEpoch) {
        self.init(
            epoch: epoch.index,
            anchors: epoch.anchors.map(CaptureClockAnchor.init),
            slope: epoch.clockModel?.slope,
            intercept: epoch.clockModel?.intercept,
            isValid: epoch.isValid
        )
    }
}

public struct CaptureWarning: Codable, Equatable, Sendable {
    public enum Severity: String, Codable, Sendable {
        case information
        case warning
        case error
    }

    public let code: String
    public let message: String
    public let severity: Severity
    public let file: String?
    public let offset: Int?

    public init(
        code: String,
        message: String,
        severity: Severity = .warning,
        file: String? = nil,
        offset: Int? = nil
    ) {
        self.code = code
        self.message = message
        self.severity = severity
        self.file = file
        self.offset = offset
    }
}

public struct CaptureCounts: Codable, Equatable, Sendable {
    public let notifications: UInt64
    public let writes: UInt64
    public let opusFrames: UInt64
    public let flashPages: UInt64
    public let events: UInt64

    public init(
        notifications: UInt64 = 0,
        writes: UInt64 = 0,
        opusFrames: UInt64 = 0,
        flashPages: UInt64 = 0,
        events: UInt64 = 0
    ) {
        self.notifications = notifications
        self.writes = writes
        self.opusFrames = opusFrames
        self.flashPages = flashPages
        self.events = events
    }
}

public struct CaptureFileInventory: Codable, Equatable, Sendable {
    public let path: String
    public let byteCount: UInt64
    public let recordCount: UInt64?

    public init(path: String, byteCount: UInt64, recordCount: UInt64? = nil) {
        self.path = path
        self.byteCount = byteCount
        self.recordCount = recordCount
    }
}

public struct CaptureFileDigest: Codable, Equatable, Sendable {
    public let path: String
    public let sha256: String

    public init(path: String, sha256: String) {
        self.path = path
        self.sha256 = sha256
    }
}

/// Contents of `integrity/sha256.json` for immutable bundle files.
public struct CaptureDigestInventory: Codable, Equatable, Sendable {
    public let algorithm: String
    public let files: [CaptureFileDigest]

    public init(algorithm: String = "SHA-256", files: [CaptureFileDigest]) {
        self.algorithm = algorithm
        self.files = files
    }
}

public struct CaptureManifest: Codable, Equatable, Sendable {
    public let schemaVersion: CaptureSchemaVersion
    public let captureID: UUID
    public let completionState: CaptureCompletionState
    public let createdAt: Date
    public let closedAt: Date?
    public let metadata: CaptureMetadata
    public let codec: CaptureCodecFacts
    public let modes: [CaptureMode]
    public let clocks: [CaptureClock]
    public let warnings: [CaptureWarning]
    public let counts: CaptureCounts
    public let files: [CaptureFileInventory]
    public let digests: [CaptureFileDigest]
    public let parserVersion: String

    public init(
        schemaVersion: CaptureSchemaVersion = .current,
        captureID: UUID = UUID(),
        completionState: CaptureCompletionState = .open,
        createdAt: Date = Date(),
        closedAt: Date? = nil,
        metadata: CaptureMetadata,
        codec: CaptureCodecFacts = .init(),
        modes: [CaptureMode] = [],
        clocks: [CaptureClock] = [],
        warnings: [CaptureWarning] = [],
        counts: CaptureCounts = .init(),
        files: [CaptureFileInventory] = [],
        digests: [CaptureFileDigest] = [],
        parserVersion: String = "1"
    ) {
        self.schemaVersion = schemaVersion
        self.captureID = captureID
        self.completionState = completionState
        self.createdAt = createdAt
        self.closedAt = closedAt
        self.metadata = metadata
        self.codec = codec
        self.modes = modes
        self.clocks = clocks
        self.warnings = warnings
        self.counts = counts
        self.files = files
        self.digests = digests
        self.parserVersion = parserVersion
    }
}

public enum BLEJournalEventKind: String, Codable, Sendable {
    case discovered
    case connected
    case disconnected
    case notification
    case writeRequested
    case writeCompleted
    case modeTransition
    case parserWarning
    case transportError
}

/// A JSON journal entry. Raw notification and write bytes remain unmodified in `payload`.
public struct BLEJournalEvent: Codable, Equatable, Sendable {
    public let sequence: UInt64
    public let kind: BLEJournalEventKind
    public let monotonicNanoseconds: UInt64
    public let wallMilliseconds: Int64
    public let peripheralIdentifier: UUID?
    public let characteristicUUID: String?
    public let payload: Data?
    public let message: String?
    public let metadata: [String: String]

    public init(
        sequence: UInt64,
        kind: BLEJournalEventKind,
        monotonicNanoseconds: UInt64,
        wallMilliseconds: Int64,
        peripheralIdentifier: UUID? = nil,
        characteristicUUID: String? = nil,
        payload: Data? = nil,
        message: String? = nil,
        metadata: [String: String] = [:]
    ) {
        self.sequence = sequence
        self.kind = kind
        self.monotonicNanoseconds = monotonicNanoseconds
        self.wallMilliseconds = wallMilliseconds
        self.peripheralIdentifier = peripheralIdentifier
        self.characteristicUUID = characteristicUUID
        self.payload = payload
        self.message = message
        self.metadata = metadata
    }
}

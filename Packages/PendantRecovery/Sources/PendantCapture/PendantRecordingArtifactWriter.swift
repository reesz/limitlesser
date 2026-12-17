import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct PendantRecordingArtifact: Codable, Sendable, Equatable {
    public let sourceKey: String
    public let relativeAudioPath: String
    public let audioSHA256: String
    public let packetCount: Int
    public let durationMilliseconds: UInt64
    public let firstPage: Int
    public let lastPage: Int
    public let warnings: [String]
    public let highlights: [VerifiedPendantHighlight]

    public init(
        sourceKey: String,
        relativeAudioPath: String,
        audioSHA256: String,
        packetCount: Int,
        durationMilliseconds: UInt64,
        firstPage: Int,
        lastPage: Int,
        warnings: [String],
        highlights: [VerifiedPendantHighlight] = []
    ) {
        self.sourceKey = sourceKey
        self.relativeAudioPath = relativeAudioPath
        self.audioSHA256 = audioSHA256
        self.packetCount = packetCount
        self.durationMilliseconds = durationMilliseconds
        self.firstPage = firstPage
        self.lastPage = lastPage
        self.warnings = warnings
        self.highlights = highlights
    }

    private enum CodingKeys: String, CodingKey {
        case sourceKey, relativeAudioPath, audioSHA256, packetCount
        case durationMilliseconds, firstPage, lastPage, warnings, highlights
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceKey = try container.decode(String.self, forKey: .sourceKey)
        relativeAudioPath = try container.decode(String.self, forKey: .relativeAudioPath)
        audioSHA256 = try container.decode(String.self, forKey: .audioSHA256)
        packetCount = try container.decode(Int.self, forKey: .packetCount)
        durationMilliseconds = try container.decode(UInt64.self, forKey: .durationMilliseconds)
        firstPage = try container.decode(Int.self, forKey: .firstPage)
        lastPage = try container.decode(Int.self, forKey: .lastPage)
        warnings = try container.decode([String].self, forKey: .warnings)
        highlights = try container.decodeIfPresent(
            [VerifiedPendantHighlight].self,
            forKey: .highlights
        ) ?? []
    }
}

public struct EncodedPendantRecording: Sendable {
    public let sourceKey: String
    public let oggOpus: Data
    public let audioSHA256: String
    public let packetCount: Int
    public let durationMilliseconds: UInt64
    public let recordedAtMilliseconds: Int64
    public let highlights: [VerifiedPendantHighlight]

    public init(
        sourceKey: String,
        oggOpus: Data,
        audioSHA256: String,
        packetCount: Int,
        durationMilliseconds: UInt64,
        recordedAtMilliseconds: Int64,
        highlights: [VerifiedPendantHighlight] = []
    ) {
        self.sourceKey = sourceKey
        self.oggOpus = oggOpus
        self.audioSHA256 = audioSHA256
        self.packetCount = packetCount
        self.durationMilliseconds = durationMilliseconds
        self.recordedAtMilliseconds = recordedAtMilliseconds
        self.highlights = highlights
    }
}

public struct PendantRecordingAudioEncoder: Sendable {
    private let oggWriter: OggOpusWriter

    public init(oggWriter: OggOpusWriter = OggOpusWriter()) {
        self.oggWriter = oggWriter
    }

    public func encode(_ recording: VerifiedPendantRecording) throws -> EncodedPendantRecording {
        let streamID = try Self.streamID(sourceKey: recording.sourceKey)
        let ogg = try oggWriter.encode(captureID: streamID, packets: recording.opusPackets)
        return EncodedPendantRecording(
            sourceKey: recording.sourceKey,
            oggOpus: ogg,
            audioSHA256: Digest.sha256(ogg).hexString,
            packetCount: recording.packetCount,
            durationMilliseconds: recording.durationMilliseconds,
            recordedAtMilliseconds: recording.recordedAtMilliseconds,
            highlights: recording.highlights
        )
    }

    private static func streamID(sourceKey: String) throws -> UUID {
        guard sourceKey.count == 64,
              SHA256Digest(hexString: sourceKey) != nil else {
            throw PendantRecordingArtifactWriterError.invalidSourceKey(sourceKey)
        }
        let characters = Array(sourceKey.prefix(32))
        let formatted = String(characters[0 ..< 8]) + "-"
            + String(characters[8 ..< 12]) + "-"
            + String(characters[12 ..< 16]) + "-"
            + String(characters[16 ..< 20]) + "-"
            + String(characters[20 ..< 32])
        guard let uuid = UUID(uuidString: formatted) else {
            throw PendantRecordingArtifactWriterError.invalidSourceKey(sourceKey)
        }
        return uuid
    }
}

public enum PendantRecordingArtifactWriterError: Error, Sendable, Equatable {
    case invalidDestination(URL)
    case destinationAlreadyExists(URL)
    case tooManyRecordings
    case invalidSourceKey(String)
    case publishFailed(code: Int32)
    case unsupportedPlatform
}

public struct PendantRecordingArtifactWriter {
    private let audioEncoder: PendantRecordingAudioEncoder
    private let fileManager: FileManager

    public init(
        oggWriter: OggOpusWriter = OggOpusWriter(),
        fileManager: FileManager = .default
    ) {
        audioEncoder = PendantRecordingAudioEncoder(oggWriter: oggWriter)
        self.fileManager = fileManager
    }

    @discardableResult
    public func write(
        _ recordings: [VerifiedPendantRecording],
        to outputDirectory: URL
    ) throws -> [PendantRecordingArtifact] {
        guard outputDirectory.isFileURL,
              outputDirectory.path.hasPrefix("/"),
              !outputDirectory.lastPathComponent.isEmpty,
              outputDirectory.lastPathComponent != ".",
              outputDirectory.lastPathComponent != ".." else {
            throw PendantRecordingArtifactWriterError.invalidDestination(outputDirectory)
        }
        let parent = outputDirectory.deletingLastPathComponent().standardizedFileURL
        var parentIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory),
              parentIsDirectory.boolValue else {
            throw PendantRecordingArtifactWriterError.invalidDestination(outputDirectory)
        }
        guard !fileManager.fileExists(atPath: outputDirectory.path) else {
            throw PendantRecordingArtifactWriterError.destinationAlreadyExists(outputDirectory)
        }

        let staging = parent.appendingPathComponent(
            ".\(outputDirectory.lastPathComponent).\(UUID().uuidString).partial",
            isDirectory: true
        )
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        var published = false
        defer {
            if !published { try? fileManager.removeItem(at: staging) }
        }

        var artifacts: [PendantRecordingArtifact] = []
        artifacts.reserveCapacity(recordings.count)
        for (index, recording) in recordings.enumerated() {
            guard index < 9_999 else {
                throw PendantRecordingArtifactWriterError.tooManyRecordings
            }
            let relativePath = String(format: "recording-%04d.ogg", index + 1)
            let destination = staging.appendingPathComponent(relativePath)
            let encoded = try audioEncoder.encode(recording)
            try Self.writeDurably(encoded.oggOpus, to: destination)
            artifacts.append(PendantRecordingArtifact(
                sourceKey: encoded.sourceKey,
                relativeAudioPath: relativePath,
                audioSHA256: encoded.audioSHA256,
                packetCount: encoded.packetCount,
                durationMilliseconds: encoded.durationMilliseconds,
                firstPage: recording.firstPage,
                lastPage: recording.lastPage,
                warnings: recording.warnings,
                highlights: encoded.highlights
            ))
        }
        try Self.writeDurably(
            Self.encodeManifest(artifacts),
            to: staging.appendingPathComponent("recordings.json")
        )
        try Self.synchronizeDirectory(staging)
        try Self.publishExclusively(staging, to: outputDirectory)
        published = true
        try Self.synchronizeDirectory(parent)
        return artifacts
    }

    public static func encodeManifest(_ artifacts: [PendantRecordingArtifact]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(artifacts)
        data.append(0x0A)
        return data
    }
}

private extension PendantRecordingArtifactWriter {
    static func writeDurably(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    static func synchronizeDirectory(_ url: URL) throws {
        #if canImport(Darwin)
        let descriptor = url.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard descriptor >= 0 else {
            throw PendantRecordingArtifactWriterError.publishFailed(code: errno)
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 || errno == EINVAL || errno == ENOTSUP else {
            throw PendantRecordingArtifactWriterError.publishFailed(code: errno)
        }
        #else
        throw PendantRecordingArtifactWriterError.unsupportedPlatform
        #endif
    }

    static func publishExclusively(_ staging: URL, to destination: URL) throws {
        #if canImport(Darwin)
        let result = staging.path.withCString { stagingPath in
            destination.path.withCString { destinationPath in
                renameatx_np(AT_FDCWD, stagingPath, AT_FDCWD, destinationPath, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else {
            if errno == EEXIST {
                throw PendantRecordingArtifactWriterError.destinationAlreadyExists(destination)
            }
            throw PendantRecordingArtifactWriterError.publishFailed(code: errno)
        }
        #else
        throw PendantRecordingArtifactWriterError.unsupportedPlatform
        #endif
    }
}

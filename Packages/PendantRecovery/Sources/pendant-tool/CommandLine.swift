import Foundation
import PendantCapture

enum PendantCLICommand: Equatable, Sendable {
    case help
    case inspect(bundle: URL, json: Bool)
    case verify(bundle: URL, json: Bool)
    case export(bundle: URL, format: AudioExportFormat, output: URL, ffmpeg: URL?)
    case decodeEvents(bundle: URL)
    case materializeRecordings(bundle: URL, output: URL, json: Bool)
}

enum PendantCLIParseError: Error, Equatable, Sendable {
    case missingCommand
    case unknownCommand(String)
    case missingOperand(command: String)
    case missingOptionValue(String)
    case missingRequiredOption(String)
    case duplicateOption(String)
    case unknownOption(String)
    case unsupportedFormat(String)
    case unexpectedArgument(String)
}

protocol PendantAudioExporting {
    @discardableResult
    func export(
        bundle: URL,
        format: AudioExportFormat,
        destination: URL,
        ffmpegURL: URL?
    ) throws -> AudioExportResult
}

extension AudioExporter: PendantAudioExporting {}

protocol PendantBundleVerifying {
    func verify(_ bundleURL: URL) -> VerificationReport
    func verificationSnapshot(_ bundleURL: URL) -> CaptureBundleVerificationSnapshot
    func verifiedFlashCapture(_ bundleURL: URL) throws -> VerifiedFlashCapture
}

extension BundleVerifier: PendantBundleVerifying {}

private enum PendantCLIExecutionError: Error {
    case missingVerifiedData(String)
    case outputInsideSourceBundle(URL)
}

struct PendantCLIResult: Equatable, Sendable {
    let exitCode: Int32
    let standardOutput: String
    let standardError: String
}

struct PendantCLI {
    private enum ExitCode {
        static let success: Int32 = 0
        static let usage: Int32 = 2
        static let invalidBundle: Int32 = 3
        static let operationalFailure: Int32 = 4
    }

    private let verifier: any PendantBundleVerifying
    private let exporter: any PendantAudioExporting

    init(
        verifier: any PendantBundleVerifying = BundleVerifier(),
        exporter: any PendantAudioExporting = AudioExporter()
    ) {
        self.verifier = verifier
        self.exporter = exporter
    }

    func run(_ arguments: [String]) -> PendantCLIResult {
        let command: PendantCLICommand
        do {
            command = try Self.parse(arguments)
        } catch let error as PendantCLIParseError {
            return Self.result(
                exitCode: ExitCode.usage,
                standardError: "error: \(Self.message(for: error))\n"
            )
        } catch {
            return Self.result(
                exitCode: ExitCode.operationalFailure,
                standardError: "error: unable to parse arguments\n"
            )
        }

        switch command {
        case .help:
            return Self.result(standardOutput: Self.usage)
        case .inspect(let bundle, let json):
            return inspect(bundle, json: json)
        case .verify(let bundle, let json):
            return verify(bundle, json: json)
        case .export(let bundle, let format, let output, let ffmpeg):
            return export(bundle, format: format, output: output, ffmpeg: ffmpeg)
        case .decodeEvents(let bundle):
            return decodeEvents(bundle)
        case .materializeRecordings(let bundle, let output, _):
            return materializeRecordings(bundle, output: output)
        }
    }

    static func parse(_ arguments: [String]) throws -> PendantCLICommand {
        guard let command = arguments.first else {
            throw PendantCLIParseError.missingCommand
        }

        switch command {
        case "help", "--help", "-h":
            guard arguments.count == 1 else {
                throw PendantCLIParseError.unexpectedArgument(arguments[1])
            }
            return .help
        case "inspect":
            return try parseReportCommand(arguments, command: command) {
                .inspect(bundle: $0, json: $1)
            }
        case "verify":
            return try parseReportCommand(arguments, command: command) {
                .verify(bundle: $0, json: $1)
            }
        case "export":
            return try parseExport(arguments)
        case "decode-events":
            guard arguments.count >= 2 else {
                throw PendantCLIParseError.missingOperand(command: command)
            }
            guard arguments.count == 2 else {
                throw errorForUnexpected(arguments[2])
            }
            return .decodeEvents(bundle: URL(fileURLWithPath: arguments[1]))
        case "materialize-recordings":
            return try parseMaterializeRecordings(arguments)
        default:
            throw PendantCLIParseError.unknownCommand(command)
        }
    }

    private static func parseMaterializeRecordings(
        _ arguments: [String]
    ) throws -> PendantCLICommand {
        guard arguments.count >= 2 else {
            throw PendantCLIParseError.missingOperand(command: "materialize-recordings")
        }
        var output: URL?
        var json = false
        var index = 2
        while index < arguments.count {
            let option = arguments[index]
            switch option {
            case "--json":
                guard !json else { throw PendantCLIParseError.duplicateOption(option) }
                json = true
                index += 1
            case "--output":
                guard output == nil else { throw PendantCLIParseError.duplicateOption(option) }
                guard index + 1 < arguments.count,
                      !arguments[index + 1].hasPrefix("--") else {
                    throw PendantCLIParseError.missingOptionValue(option)
                }
                output = URL(fileURLWithPath: arguments[index + 1])
                index += 2
            default:
                throw errorForUnexpected(option)
            }
        }
        guard let output else {
            throw PendantCLIParseError.missingRequiredOption("--output")
        }
        guard json else {
            throw PendantCLIParseError.missingRequiredOption("--json")
        }
        return .materializeRecordings(
            bundle: URL(fileURLWithPath: arguments[1]),
            output: output,
            json: true
        )
    }

    private static func parseReportCommand(
        _ arguments: [String],
        command: String,
        makeCommand: (URL, Bool) -> PendantCLICommand
    ) throws -> PendantCLICommand {
        guard arguments.count >= 2 else {
            throw PendantCLIParseError.missingOperand(command: command)
        }

        var json = false
        for argument in arguments.dropFirst(2) {
            guard argument == "--json" else {
                throw errorForUnexpected(argument)
            }
            guard !json else {
                throw PendantCLIParseError.duplicateOption("--json")
            }
            json = true
        }
        return makeCommand(URL(fileURLWithPath: arguments[1]), json)
    }

    private static func parseExport(_ arguments: [String]) throws -> PendantCLICommand {
        guard arguments.count >= 2 else {
            throw PendantCLIParseError.missingOperand(command: "export")
        }

        var format: AudioExportFormat?
        var output: URL?
        var ffmpeg: URL?
        var index = 2
        while index < arguments.count {
            let option = arguments[index]
            guard ["--format", "--output", "--ffmpeg"].contains(option) else {
                throw errorForUnexpected(option)
            }
            guard index + 1 < arguments.count,
                  !["--format", "--output", "--ffmpeg"].contains(arguments[index + 1]) else {
                throw PendantCLIParseError.missingOptionValue(option)
            }
            let value = arguments[index + 1]
            switch option {
            case "--format":
                guard format == nil else {
                    throw PendantCLIParseError.duplicateOption(option)
                }
                guard let parsed = AudioExportFormat(rawValue: value) else {
                    throw PendantCLIParseError.unsupportedFormat(value)
                }
                format = parsed
            case "--output":
                guard output == nil else {
                    throw PendantCLIParseError.duplicateOption(option)
                }
                output = URL(fileURLWithPath: value)
            case "--ffmpeg":
                guard ffmpeg == nil else {
                    throw PendantCLIParseError.duplicateOption(option)
                }
                ffmpeg = URL(fileURLWithPath: value)
            default:
                preconditionFailure("validated export option")
            }
            index += 2
        }

        guard let format else {
            throw PendantCLIParseError.missingRequiredOption("--format")
        }
        guard let output else {
            throw PendantCLIParseError.missingRequiredOption("--output")
        }
        return .export(
            bundle: URL(fileURLWithPath: arguments[1]),
            format: format,
            output: output,
            ffmpeg: ffmpeg
        )
    }

    private static func errorForUnexpected(_ argument: String) -> PendantCLIParseError {
        argument.hasPrefix("--") ? .unknownOption(argument) : .unexpectedArgument(argument)
    }

    private func inspect(_ bundle: URL, json: Bool) -> PendantCLIResult {
        let snapshot = verifier.verificationSnapshot(bundle)
        let report = snapshot.report
        if report.errorCategory == .operational {
            return Self.verificationFailure(report)
        }
        do {
            let inspection = try Self.makeInspection(snapshot)
            let output = try json
                ? Self.encodeJSONLine(inspection)
                : Self.renderHumanInspection(inspection)
            return Self.result(
                exitCode: report.isValid ? ExitCode.success : ExitCode.invalidBundle,
                standardOutput: output
            )
        } catch {
            return Self.operationalFailure("inspection failed", error: error)
        }
    }

    private func verify(_ bundle: URL, json: Bool) -> PendantCLIResult {
        let report = verifier.verify(bundle)
        if report.errorCategory == .operational {
            return Self.verificationFailure(report)
        }
        let output = VerificationOutput(report)
        do {
            return Self.result(
                exitCode: report.isValid ? ExitCode.success : ExitCode.invalidBundle,
                standardOutput: try json
                    ? Self.encodeJSONLine(output)
                    : Self.renderHumanVerification(output)
            )
        } catch {
            return Self.operationalFailure("verification output failed", error: error)
        }
    }

    private func export(
        _ bundle: URL,
        format: AudioExportFormat,
        output: URL,
        ffmpeg: URL?
    ) -> PendantCLIResult {
        let report = verifier.verify(bundle)
        if report.errorCategory == .operational {
            return Self.verificationFailure(report)
        }
        guard report.isValid, report.manifest != nil else {
            return Self.verificationFailure(report)
        }

        do {
            let exportResult = try exporter.export(
                bundle: bundle,
                format: format,
                destination: output,
                ffmpegURL: ffmpeg
            )
            return Self.result(
                standardOutput: "exported: \(exportResult.destination.path)\n"
                    + "packet_count: \(exportResult.packetCount)\n"
                    + "duration_ms: \(exportResult.durationMilliseconds)\n"
            )
        } catch AudioExporterError.verificationFailed(let exportReport) {
            return Self.verificationFailure(exportReport)
        } catch {
            return Self.operationalFailure("export failed", error: error)
        }
    }

    private func decodeEvents(_ bundle: URL) -> PendantCLIResult {
        let snapshot = verifier.verificationSnapshot(bundle)
        guard snapshot.report.isValid else {
            return Self.verificationFailure(snapshot.report)
        }

        do {
            guard let data = snapshot.eventJournalData else {
                throw PendantCLIExecutionError.missingVerifiedData(
                    CaptureBundleFile.events.rawValue
                )
            }

            var output = ""
            for event in try Self.decodeCompleteEvents(data) {
                output += try Self.encodeJSONLine(event)
            }
            return Self.result(
                standardOutput: output,
                standardError: Self.renderDiagnostics(
                    snapshot.report.issues.filter { $0.severity == .warning }
                )
            )
        } catch {
            return Self.operationalFailure("event decoding failed", error: error)
        }
    }

    private func materializeRecordings(_ bundle: URL, output: URL) -> PendantCLIResult {
        do {
            guard !Self.isInsideSourceBundle(output, bundle: bundle) else {
                throw PendantCLIExecutionError.outputInsideSourceBundle(output)
            }
            let capture = try verifier.verifiedFlashCapture(bundle)
            let recordings = try RecordingSessionExtractor().extract(capture)
            let artifacts = try PendantRecordingArtifactWriter().write(recordings, to: output)
            return Self.result(standardOutput: String(
                decoding: try PendantRecordingArtifactWriter.encodeManifest(artifacts),
                as: UTF8.self
            ))
        } catch VerifiedFlashCaptureError.verificationFailed(let report) {
            return Self.verificationFailure(report)
        } catch {
            return Self.operationalFailure("recording materialization failed", error: error)
        }
    }

    private static func isInsideSourceBundle(_ output: URL, bundle: URL) -> Bool {
        let root = bundle.resolvingSymlinksInPath().standardizedFileURL.path
        let destination = output.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .appendingPathComponent(output.lastPathComponent)
            .standardizedFileURL.path
        return destination == root || destination.hasPrefix(root + "/")
    }

    private static func makeInspection(
        _ snapshot: CaptureBundleVerificationSnapshot
    ) throws -> InspectionOutput {
        let report = snapshot.report
        guard let manifest = report.manifest else {
            return InspectionOutput(
                manifest: nil,
                storage: .empty,
                checkpointReceipt: nil,
                verification: VerificationOutput(report)
            )
        }

        let storage: InspectionStorage
        if report.isValid {
            guard let ledgerData = snapshot.flashLedgerData else {
                throw PendantCLIExecutionError.missingVerifiedData(
                    CaptureBundleFile.flashLedger.rawValue
                )
            }
            let transitions = try decodeCompleteLedger(ledgerData)
            let ledger = try PageLedger(
                expectedStartIndex: manifest.metadata.expectedOldestPage,
                recordedTransitions: transitions
            )
            let durableIndexes = Set(transitions.compactMap { transition -> Int? in
                guard case .pageCommit(let commit) = transition, commit.isDurable else {
                    return nil
                }
                return commit.key.index
            })
            let range = durableIndexes.min().flatMap { first in
                durableIndexes.max().map { InspectionPageRange(first: first, last: $0) }
            }
            storage = InspectionStorage(
                expectedOldestPage: manifest.metadata.expectedOldestPage,
                pageRange: range,
                durableContiguousWatermark: ledger.durableContiguousWatermark,
                acknowledgedThrough: ledger.acknowledgedThrough
            )
        } else {
            storage = InspectionStorage(
                expectedOldestPage: manifest.metadata.expectedOldestPage,
                pageRange: nil,
                durableContiguousWatermark: nil,
                acknowledgedThrough: nil
            )
        }
        return InspectionOutput(
            manifest: manifest,
            storage: storage,
            checkpointReceipt: snapshot.checkpointReceipt?.rawValue,
            verification: VerificationOutput(report)
        )
    }

    private static func decodeCompleteLedger(_ data: Data) throws -> [PageLedgerRecord] {
        try decodeCompleteNDJSON(data, as: PageLedgerRecord.self)
    }

    private static func decodeCompleteEvents(_ data: Data) throws -> [BLEJournalEvent] {
        try decodeCompleteNDJSON(data, as: BLEJournalEvent.self)
    }

    private static func decodeCompleteNDJSON<Value: Decodable>(
        _ data: Data,
        as type: Value.Type
    ) throws -> [Value] {
        var values: [Value] = []
        var offset = data.startIndex
        while offset < data.endIndex,
              let newline = data[offset...].firstIndex(of: 0x0A) {
            if newline > offset {
                values.append(try JSONDecoder().decode(Value.self, from: Data(data[offset ..< newline])))
            }
            offset = data.index(after: newline)
        }
        return values
    }

    private static func encodeJSONLine<Value: Encodable>(_ value: Value) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self) + "\n"
    }

    private static func renderHumanVerification(_ output: VerificationOutput) -> String {
        var lines = [
            "status: \(output.severity)",
            "valid: \(output.valid)",
            "issues: \(output.issues.count)",
        ]
        lines.append(contentsOf: output.issues.map { issue in
            "\(issue.severity) \(issue.code) \(issue.location): \(issue.message)"
        })
        return lines.joined(separator: "\n") + "\n"
    }

    private static func renderHumanInspection(_ output: InspectionOutput) -> String {
        var lines = [
            "capture_id: \(output.captureID ?? "unknown")",
            "application_build: \(output.applicationBuild ?? "unknown")",
            "platform_version: \(output.platformVersion ?? "unknown")",
            "completion: \(output.completionState ?? "unknown")",
            "created_at: \(output.createdAt ?? "unknown")",
            "closed_at: \(output.closedAt ?? "unknown")",
            "device.identifier: \(output.device.peripheralIdentifier ?? "unknown")",
            "device.name: \(output.device.advertisedName ?? "unknown")",
            "device.identity: \(output.device.advertisedIdentity ?? "unknown")",
            "modes: \(output.modes.isEmpty ? "none" : output.modes.joined(separator: ","))",
            "timeline.epochs: \(output.timeline.count)",
        ]
        for (index, epoch) in output.timeline.enumerated() {
            let slope = epoch.slope.map { String($0) } ?? "unknown"
            let intercept = epoch.intercept.map { String($0) } ?? "unknown"
            lines.append(
                "timeline[\(index)]: epoch=\(epoch.epoch) valid=\(epoch.valid) "
                    + "anchors=\(epoch.anchorCount) slope=\(slope) intercept=\(intercept)"
            )
        }
        lines += [
            "counts.events: \(output.counts.events)",
            "counts.notifications: \(output.counts.notifications)",
            "counts.writes: \(output.counts.writes)",
            "counts.opus_frames: \(output.counts.opusFrames)",
            "counts.flash_pages: \(output.counts.flashPages)",
            "storage.range: \(output.storage.pageRange.map { "\($0.first)...\($0.last)" } ?? "unknown")",
            "storage.expected_oldest: \(output.storage.expectedOldestPage.map { String($0) } ?? "unknown")",
            "storage.durable_watermark: \(output.storage.durableContiguousWatermark.map { String($0) } ?? "unknown")",
            "storage.acknowledged_through: \(output.storage.acknowledgedThrough.map { String($0) } ?? "unknown")",
            "warnings: \(output.warnings.count)",
        ]
        if let checkpointReceipt = output.checkpointReceipt {
            lines.append("checkpoint_receipt: \(checkpointReceipt)")
        }
        lines.append(contentsOf: output.warnings.map {
            "\($0.severity) capture.\($0.code): \($0.message)"
        })
        lines += [
            "verification: \(output.verification.severity)",
            "verification_issues: \(output.verification.issues.count)",
        ]
        lines.append(contentsOf: output.verification.issues.map {
            "\($0.severity) verification.\($0.code) \($0.location): \($0.message)"
        })
        return lines.joined(separator: "\n") + "\n"
    }

    private static func invalidBundleDiagnostics(_ report: VerificationReport) -> PendantCLIResult {
        result(
            exitCode: ExitCode.invalidBundle,
            standardError: renderDiagnostics(report.issues)
        )
    }

    private static func verificationFailure(_ report: VerificationReport) -> PendantCLIResult {
        guard report.errorCategory == .operational else {
            return invalidBundleDiagnostics(report)
        }
        return result(
            exitCode: ExitCode.operationalFailure,
            standardError: renderDiagnostics(report.issues)
        )
    }

    private static func renderDiagnostics(_ issues: [VerificationIssue]) -> String {
        issues.map { issue in
            let output = VerificationIssueOutput(issue)
            return "\(output.severity): \(output.code) \(output.location): \(output.message)\n"
        }.joined()
    }

    private static func operationalFailure(_ context: String, error: Error) -> PendantCLIResult {
        result(
            exitCode: ExitCode.operationalFailure,
            standardError: "error: \(context): \(operationalDescription(error))\n"
        )
    }

    private static func operationalDescription(_ error: Error) -> String {
        switch error {
        case ExecutableLocatorError.invalidExplicitExecutable(let url):
            "invalid ffmpeg executable: \(url.path)"
        case ExecutableLocatorError.ffmpegNotFound:
            "ffmpeg was not found"
        case AudioExporterError.captureStillOpen:
            "the capture is still open"
        case AudioExporterError.destinationInsideSourceBundle(let url):
            "destination is inside the source bundle: \(url.path)"
        case AudioExporterError.destinationDirectoryChanged:
            "destination directory changed during export"
        case AudioExporterError.sourceChangedDuringExport:
            "source bundle changed during export"
        case AudioExporterError.destinationAlreadyExists(let url):
            "destination already exists: \(url.path)"
        case AudioExporterError.processFailed(let exitCode):
            "ffmpeg exited with status \(exitCode)"
        case AudioExporterError.processDidNotCreateOutput:
            "ffmpeg did not create output"
        case AudioExporterError.unsupportedPlatform:
            "audio export is unsupported on this platform"
        case AudioExporterError.publishFailed(let code):
            "unable to publish export (code \(code))"
        case AudioExporterError.verificationFailed:
            "capture verification failed"
        case PendantCLIExecutionError.missingVerifiedData(let path):
            "verified snapshot is missing \(path)"
        case PendantCLIExecutionError.outputInsideSourceBundle(let url):
            "output directory is inside the source bundle: \(url.path)"
        case PendantRecordingArtifactWriterError.invalidDestination(let url):
            "invalid output directory: \(url.path)"
        case PendantRecordingArtifactWriterError.destinationAlreadyExists(let url):
            "output directory already exists: \(url.path)"
        case PendantRecordingArtifactWriterError.tooManyRecordings:
            "too many recordings"
        case PendantRecordingArtifactWriterError.invalidSourceKey:
            "invalid recording source key"
        case PendantRecordingArtifactWriterError.publishFailed(let code):
            "unable to publish recordings (code \(code))"
        case PendantRecordingArtifactWriterError.unsupportedPlatform:
            "recording materialization is unsupported on this platform"
        case RecordingSessionExtractionError.missingPeripheralIdentifier:
            "verified capture has no bound peripheral identifier"
        case RecordingSessionExtractionError.missingStorageSession(let page):
            "verified page \(page) has no bound storage session"
        default:
            String(describing: error)
        }
    }

    private static func result(
        exitCode: Int32 = ExitCode.success,
        standardOutput: String = "",
        standardError: String = ""
    ) -> PendantCLIResult {
        PendantCLIResult(
            exitCode: exitCode,
            standardOutput: standardOutput,
            standardError: standardError
        )
    }

    private static func message(for error: PendantCLIParseError) -> String {
        switch error {
        case .missingCommand:
            "a command is required; use --help for usage"
        case .unknownCommand(let command):
            "unknown command '\(command)'"
        case .missingOperand(let command):
            "\(command) requires a bundle path"
        case .missingOptionValue(let option):
            "\(option) requires a value"
        case .missingRequiredOption(let option):
            "required option \(option) is missing"
        case .duplicateOption(let option):
            "option \(option) was provided more than once"
        case .unknownOption(let option):
            "unknown option '\(option)'"
        case .unsupportedFormat(let format):
            "unsupported export format '\(format)'; expected wav or m4a"
        case .unexpectedArgument(let argument):
            "unexpected argument '\(argument)'"
        }
    }

    private static let usage = """
    Usage: pendant-tool <command> [options]

    Commands:
      inspect <bundle> [--json]
      verify <bundle> [--json]
      export <bundle> --format wav|m4a --output <path> [--ffmpeg <path>]
      decode-events <bundle>

    """
}

private struct VerificationIssueOutput: Codable, Equatable {
    let code: String
    let message: String
    let severity: String
    let file: String?
    let offset: Int?

    init(_ issue: VerificationIssue) {
        code = issue.code
        message = issue.message
        severity = issue.severity.label
        file = issue.file
        offset = issue.offset
    }

    var location: String {
        let path = file ?? "bundle"
        return offset.map { "\(path)@\($0)" } ?? path
    }
}

private struct VerificationOutput: Codable, Equatable {
    let issues: [VerificationIssueOutput]
    let severity: String
    let valid: Bool

    init(_ report: VerificationReport) {
        issues = report.issues.map(VerificationIssueOutput.init)
        severity = report.severity.label
        valid = report.isValid
    }
}

private struct InspectionDevice: Codable, Equatable {
    let peripheralIdentifier: String?
    let advertisedName: String?
    let advertisedIdentity: String?

    static let unknown = Self(
        peripheralIdentifier: nil,
        advertisedName: nil,
        advertisedIdentity: nil
    )
}

private struct InspectionTimeline: Codable, Equatable {
    let epoch: Int
    let anchorCount: Int
    let slope: Double?
    let intercept: Double?
    let valid: Bool
}

private struct InspectionCounts: Codable, Equatable {
    let notifications: UInt64
    let writes: UInt64
    let opusFrames: UInt64
    let flashPages: UInt64
    let events: UInt64

    static let zero = Self(
        notifications: 0,
        writes: 0,
        opusFrames: 0,
        flashPages: 0,
        events: 0
    )
}

private struct InspectionPageRange: Codable, Equatable {
    let first: Int
    let last: Int
}

private struct InspectionStorage: Codable, Equatable {
    let expectedOldestPage: Int?
    let pageRange: InspectionPageRange?
    let durableContiguousWatermark: Int?
    let acknowledgedThrough: Int?

    static let empty = Self(
        expectedOldestPage: nil,
        pageRange: nil,
        durableContiguousWatermark: nil,
        acknowledgedThrough: nil
    )
}

private struct InspectionWarning: Codable, Equatable {
    let code: String
    let message: String
    let severity: String
    let file: String?
    let offset: Int?
}

private struct InspectionOutput: Encodable, Equatable {
    let captureID: String?
    let applicationBuild: String?
    let platformVersion: String?
    let checkpointReceipt: String?
    let completionState: String?
    let createdAt: String?
    let closedAt: String?
    let device: InspectionDevice
    let modes: [String]
    let timeline: [InspectionTimeline]
    let counts: InspectionCounts
    let storage: InspectionStorage
    let warnings: [InspectionWarning]
    let verification: VerificationOutput

    init(
        manifest: CaptureManifest?,
        storage: InspectionStorage,
        checkpointReceipt: String?,
        verification: VerificationOutput
    ) {
        captureID = manifest?.captureID.uuidString
        applicationBuild = manifest?.metadata.applicationBuild
        platformVersion = manifest?.metadata.platformVersion
        self.checkpointReceipt = checkpointReceipt
        completionState = manifest?.completionState.rawValue
        createdAt = manifest.map { Self.formatDate($0.createdAt) }
        closedAt = manifest?.closedAt.map(Self.formatDate)
        if let metadata = manifest?.metadata {
            device = InspectionDevice(
                peripheralIdentifier: metadata.peripheralIdentifier?.uuidString,
                advertisedName: metadata.advertisedName,
                advertisedIdentity: metadata.advertisedIdentity
            )
        } else {
            device = .unknown
        }
        modes = manifest?.modes.map(\.rawValue) ?? []
        timeline = manifest?.clocks.map {
            InspectionTimeline(
                epoch: $0.epoch,
                anchorCount: $0.anchors.count,
                slope: $0.slope,
                intercept: $0.intercept,
                valid: $0.isValid
            )
        } ?? []
        if let counts = manifest?.counts {
            self.counts = InspectionCounts(
                notifications: counts.notifications,
                writes: counts.writes,
                opusFrames: counts.opusFrames,
                flashPages: counts.flashPages,
                events: counts.events
            )
        } else {
            self.counts = .zero
        }
        self.storage = storage
        warnings = manifest?.warnings.map {
            InspectionWarning(
                code: $0.code,
                message: $0.message,
                severity: $0.severity.rawValue,
                file: $0.file,
                offset: $0.offset
            )
        } ?? []
        self.verification = verification
    }

    private enum CodingKeys: String, CodingKey {
        case captureID
        case applicationBuild
        case platformVersion
        case checkpointReceipt
        case completionState
        case createdAt
        case closedAt
        case device
        case modes
        case timeline
        case counts
        case storage
        case warnings
        case verification
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(captureID, forKey: .captureID)
        try container.encodeIfPresent(applicationBuild, forKey: .applicationBuild)
        try container.encodeIfPresent(platformVersion, forKey: .platformVersion)
        try container.encode(checkpointReceipt, forKey: .checkpointReceipt)
        try container.encodeIfPresent(completionState, forKey: .completionState)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(closedAt, forKey: .closedAt)
        try container.encode(device, forKey: .device)
        try container.encode(modes, forKey: .modes)
        try container.encode(timeline, forKey: .timeline)
        try container.encode(counts, forKey: .counts)
        try container.encode(storage, forKey: .storage)
        try container.encode(warnings, forKey: .warnings)
        try container.encode(verification, forKey: .verification)
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

private extension VerificationSeverity {
    var label: String {
        switch self {
        case .valid: "valid"
        case .warning: "warning"
        case .error: "error"
        }
    }
}

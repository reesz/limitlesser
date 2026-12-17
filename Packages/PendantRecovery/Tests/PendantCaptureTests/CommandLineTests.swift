import Foundation
#if canImport(Darwin)
import Darwin
#endif
@testable import PendantCapture
import PendantProtocol
@testable import pendant_tool
import TestSupport
import XCTest

final class CommandLineTests: XCTestCase {
    func testParsesTopLevelHelp() throws {
        XCTAssertEqual(try PendantCLI.parse(["--help"]), .help)
        XCTAssertEqual(try PendantCLI.parse(["help"]), .help)
    }

    func testParsesInspectHumanAndJSONOutput() throws {
        let bundle = URL(fileURLWithPath: "/tmp/capture one.pendantcapture")

        XCTAssertEqual(
            try PendantCLI.parse(["inspect", bundle.path]),
            .inspect(bundle: bundle, json: false)
        )
        XCTAssertEqual(
            try PendantCLI.parse(["inspect", bundle.path, "--json"]),
            .inspect(bundle: bundle, json: true)
        )
    }

    func testParsesVerifyHumanAndJSONOutput() throws {
        let bundle = URL(fileURLWithPath: "/tmp/capture.pendantcapture")

        XCTAssertEqual(
            try PendantCLI.parse(["verify", bundle.path]),
            .verify(bundle: bundle, json: false)
        )
        XCTAssertEqual(
            try PendantCLI.parse(["verify", bundle.path, "--json"]),
            .verify(bundle: bundle, json: true)
        )
    }

    func testParsesExportWithoutTreatingPathsAsShell() throws {
        XCTAssertEqual(
            try PendantCLI.parse([
                "export", "/tmp/a b.pendantcapture", "--format", "wav",
                "--output", "/tmp/x;z.wav",
            ]),
            .export(
                bundle: URL(fileURLWithPath: "/tmp/a b.pendantcapture"),
                format: .wav,
                output: URL(fileURLWithPath: "/tmp/x;z.wav"),
                ffmpeg: nil
            )
        )
    }

    func testParsesBothExportFormatsAndExplicitFFmpeg() throws {
        XCTAssertEqual(
            try PendantCLI.parse([
                "export", "/tmp/source.pendantcapture", "--output", "/tmp/out.m4a",
                "--ffmpeg", "/opt/tools/ffmpeg;safe", "--format", "m4a",
            ]),
            .export(
                bundle: URL(fileURLWithPath: "/tmp/source.pendantcapture"),
                format: .m4a,
                output: URL(fileURLWithPath: "/tmp/out.m4a"),
                ffmpeg: URL(fileURLWithPath: "/opt/tools/ffmpeg;safe")
            )
        )
    }

    func testParsesDecodeEvents() throws {
        XCTAssertEqual(
            try PendantCLI.parse(["decode-events", "/tmp/source.pendantcapture"]),
            .decodeEvents(bundle: URL(fileURLWithPath: "/tmp/source.pendantcapture"))
        )
    }

    func testParsesMaterializeRecordingsWithRequiredOutputAndJSON() throws {
        let bundle = URL(fileURLWithPath: "/tmp/source capture.pendantcapture")
        let output = URL(fileURLWithPath: "/tmp/materialized output")

        XCTAssertEqual(
            try PendantCLI.parse([
                "materialize-recordings", bundle.path, "--output", output.path, "--json",
            ]),
            .materializeRecordings(bundle: bundle, output: output, json: true)
        )
    }

    func testRejectsIncompleteDuplicateAndUnknownMaterializeOptions() {
        XCTAssertThrowsError(try PendantCLI.parse(["materialize-recordings"])) { error in
            XCTAssertEqual(
                error as? PendantCLIParseError,
                .missingOperand(command: "materialize-recordings")
            )
        }
        XCTAssertThrowsError(try PendantCLI.parse([
            "materialize-recordings", "/tmp/source", "--json",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .missingRequiredOption("--output"))
        }
        XCTAssertThrowsError(try PendantCLI.parse([
            "materialize-recordings", "/tmp/source", "--output", "/tmp/out",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .missingRequiredOption("--json"))
        }
        XCTAssertThrowsError(try PendantCLI.parse([
            "materialize-recordings", "/tmp/source", "--output", "/tmp/a",
            "--output", "/tmp/b", "--json",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .duplicateOption("--output"))
        }
        XCTAssertThrowsError(try PendantCLI.parse([
            "materialize-recordings", "/tmp/source", "--output", "/tmp/a",
            "--json", "--verbose",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .unknownOption("--verbose"))
        }
    }

    func testRejectsMissingCommandsAndOperands() {
        XCTAssertThrowsError(try PendantCLI.parse([])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .missingCommand)
        }
        XCTAssertThrowsError(try PendantCLI.parse(["inspect"])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .missingOperand(command: "inspect"))
        }
        XCTAssertThrowsError(try PendantCLI.parse(["decode-events"])) { error in
            XCTAssertEqual(
                error as? PendantCLIParseError,
                .missingOperand(command: "decode-events")
            )
        }
    }

    func testRejectsUnknownCommandsOptionsAndFormats() {
        XCTAssertThrowsError(try PendantCLI.parse(["destroy", "/tmp/source"])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .unknownCommand("destroy"))
        }
        XCTAssertThrowsError(
            try PendantCLI.parse(["verify", "/tmp/source", "--verbose"])
        ) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .unknownOption("--verbose"))
        }
        XCTAssertThrowsError(try PendantCLI.parse([
            "export", "/tmp/source", "--format", "mp3", "--output", "/tmp/out",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .unsupportedFormat("mp3"))
        }
    }

    func testRejectsMissingAndDuplicateExportOptions() {
        XCTAssertThrowsError(try PendantCLI.parse([
            "export", "/tmp/source", "--format", "wav",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .missingRequiredOption("--output"))
        }
        XCTAssertThrowsError(try PendantCLI.parse([
            "export", "/tmp/source", "--format", "wav", "--format", "m4a",
            "--output", "/tmp/out",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .duplicateOption("--format"))
        }
        XCTAssertThrowsError(try PendantCLI.parse([
            "export", "/tmp/source", "--format",
        ])) { error in
            XCTAssertEqual(error as? PendantCLIParseError, .missingOptionValue("--format"))
        }
    }

    func testHelpWritesOnlyStableCommandDataAndReturnsZero() {
        let result = PendantCLI().run(["--help"])

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput, """
        Usage: pendant-tool <command> [options]

        Commands:
          inspect <bundle> [--json]
          verify <bundle> [--json]
          export <bundle> --format wav|m4a --output <path> [--ffmpeg <path>]
          decode-events <bundle>

        """)
        XCTAssertEqual(result.standardError, "")
    }

    func testMaterializeRecordingsPrintsTheExactPublishedManifestWithoutMutatingSource() throws {
        let directory = try TemporaryDirectory()
        let bundle = directory.url.appendingPathComponent("source.pendantcapture", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        let sentinel = bundle.appendingPathComponent("sentinel")
        try Data("immutable".utf8).write(to: sentinel)
        let before = try captureTreeSnapshot(bundle)
        let output = directory.url.appendingPathComponent("recordings", isDirectory: true)
        let frame = validCLIFrame(fill: 0x44)
        let page = VerifiedFlashPage(
            key: PageKey(session: 3, index: 40),
            timestampMilliseconds: 800,
            boundaries: [
                RecordingBoundary(kind: .startRecording, frameOffset: 0),
                RecordingBoundary(kind: .stopRecording, frameOffset: 1),
            ],
            opusPackets: [frame],
            rawPageDigest: Digest.sha256(Data([0x10, 0x28]))
        )
        let capture = VerifiedFlashCapture(
            manifest: CaptureManifest(
                completionState: .clean,
                createdAt: Date(timeIntervalSince1970: 0),
                closedAt: Date(timeIntervalSince1970: 1),
                metadata: CaptureMetadata(
                    peripheralIdentifier: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"),
                    expectedStorageSession: 3
                )
            ),
            pages: [page]
        )
        let verifier = MaterializeCLIVerifier(capture: capture)

        let result = PendantCLI(verifier: verifier).run([
            "materialize-recordings", bundle.path, "--output", output.path, "--json",
        ])

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardError, "")
        XCTAssertEqual(
            Data(result.standardOutput.utf8),
            try Data(contentsOf: output.appendingPathComponent("recordings.json"))
        )
        let artifacts = try JSONDecoder().decode(
            [PendantRecordingArtifact].self,
            from: Data(result.standardOutput.utf8)
        )
        XCTAssertEqual(artifacts.count, 1)
        XCTAssertEqual(artifacts[0].relativeAudioPath, "recording-0001.ogg")
        XCTAssertEqual(artifacts[0].packetCount, 1)
        XCTAssertEqual(try captureTreeSnapshot(bundle), before)
    }

    func testMaterializeRecordingsRejectsOutputInsideSourceBundle() throws {
        let directory = try TemporaryDirectory()
        let bundle = directory.url.appendingPathComponent("source.pendantcapture", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        let output = bundle.appendingPathComponent("derived", isDirectory: true)
        let verifier = MaterializeCLIVerifier(capture: VerifiedFlashCapture(
            manifest: CaptureManifest(
                completionState: .clean,
                createdAt: .init(timeIntervalSince1970: 0),
                closedAt: .init(timeIntervalSince1970: 1),
                metadata: CaptureMetadata(
                    peripheralIdentifier: UUID(), expectedStorageSession: 3
                )
            ),
            pages: []
        ))

        let result = PendantCLI(verifier: verifier).run([
            "materialize-recordings", bundle.path, "--output", output.path, "--json",
        ])

        XCTAssertEqual(result.exitCode, 4)
        XCTAssertEqual(result.standardOutput, "")
        XCTAssertEqual(
            result.standardError,
            "error: recording materialization failed: output directory is inside the source bundle: \(output.path)\n"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testUsageFailureWritesOnlyDiagnosticAndReturnsTwo() {
        let result = PendantCLI().run(["verify"])

        XCTAssertEqual(result.exitCode, 2)
        XCTAssertEqual(result.standardOutput, "")
        XCTAssertEqual(result.standardError, "error: verify requires a bundle path\n")
    }

    func testInspectReportsRichBundleInDeterministicHumanAndJSONFormsWithoutMutation() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let before = try captureTreeSnapshot(bundle)
        let cli = PendantCLI()

        let firstHuman = cli.run(["inspect", bundle.path])
        let secondHuman = cli.run(["inspect", bundle.path])
        let firstJSON = cli.run(["inspect", bundle.path, "--json"])
        let secondJSON = cli.run(["inspect", bundle.path, "--json"])

        XCTAssertEqual(firstHuman, secondHuman)
        XCTAssertEqual(firstJSON, secondJSON)
        XCTAssertEqual(firstHuman.exitCode, 0)
        XCTAssertEqual(firstHuman.standardError, "")
        for expectedLine in [
            "capture_id: 11111111-2222-3333-4444-555555555555",
            "application_build: cli-tests",
            "platform_version: test-os",
            "completion: interrupted",
            "device.identifier: AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
            "device.name: Pendant Fixture",
            "device.identity: fixture-identity",
            "modes: liveStream,downloadFlash",
            "timeline.epochs: 1",
            "counts.events: 3",
            "counts.notifications: 1",
            "counts.opus_frames: 2",
            "counts.flash_pages: 1",
            "storage.range: 40...40",
            "storage.expected_oldest: 40",
            "storage.durable_watermark: 40",
            "storage.acknowledged_through: 40",
            "verification: valid",
        ] {
            XCTAssertTrue(
                firstHuman.standardOutput.contains(expectedLine + "\n"),
                "missing line: \(expectedLine)\n\(firstHuman.standardOutput)"
            )
        }

        XCTAssertEqual(firstJSON.exitCode, 0)
        XCTAssertEqual(firstJSON.standardError, "")
        let inspection = try JSONDecoder().decode(
            CLIInspectionFixture.self,
            from: Data(firstJSON.standardOutput.utf8)
        )
        XCTAssertEqual(inspection.captureID, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(inspection.applicationBuild, "cli-tests")
        XCTAssertEqual(inspection.platformVersion, "test-os")
        XCTAssertEqual(inspection.checkpointReceipt?.hasPrefix("pcv1-"), true)
        XCTAssertEqual(inspection.checkpointReceipt?.count, 69)
        XCTAssertTrue(firstHuman.standardOutput.contains(
            "checkpoint_receipt: \(try XCTUnwrap(inspection.checkpointReceipt))\n"
        ))
        XCTAssertEqual(inspection.completionState, "interrupted")
        XCTAssertEqual(inspection.device.advertisedName, "Pendant Fixture")
        XCTAssertEqual(inspection.modes, ["liveStream", "downloadFlash"])
        XCTAssertEqual(inspection.timeline.map(\.epoch), [3])
        XCTAssertEqual(inspection.counts.opusFrames, 2)
        XCTAssertEqual(inspection.storage.pageRange, .init(first: 40, last: 40))
        XCTAssertEqual(inspection.storage.durableContiguousWatermark, 40)
        XCTAssertEqual(inspection.storage.acknowledgedThrough, 40)
        XCTAssertTrue(inspection.warnings.isEmpty)
        XCTAssertEqual(inspection.verification.severity, "valid")
        XCTAssertTrue(inspection.verification.valid)
        XCTAssertEqual(try captureTreeSnapshot(bundle), before)
    }

    func testInspectUsesLedgerBytesFromTheExactVerifiedSnapshotAfterSourceReplacement() async throws {
        let directory = try TemporaryDirectory()
        let original = try await makeRichCLIBundle(in: directory)
        let replacement = try await makeEmptyCLIBundle(in: directory)
        let displaced = directory.url.appendingPathComponent("inspect-displaced.pendantcapture")
        let verified = BundleVerifier().verificationSnapshot(original)
        XCTAssertTrue(verified.report.isValid)
        let verifier = ReplacingCLIVerifier(snapshot: verified) {
            try FileManager.default.moveItem(at: original, to: displaced)
            try FileManager.default.moveItem(at: replacement, to: original)
        }

        let result = PendantCLI(verifier: verifier).run(["inspect", original.path, "--json"])

        XCTAssertNil(verifier.replacementError)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardError, "")
        let inspection = try JSONDecoder().decode(
            CLIInspectionFixture.self,
            from: Data(result.standardOutput.utf8)
        )
        XCTAssertEqual(inspection.storage.pageRange, .init(first: 40, last: 40))
        XCTAssertEqual(inspection.storage.durableContiguousWatermark, 40)
        XCTAssertEqual(inspection.storage.acknowledgedThrough, 40)
    }

    func testVerifyWarningReturnsZeroAndPrintsEveryIssueInStableHumanAndJSONForms() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let framesURL = bundle.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        let warningOffset = try Data(contentsOf: framesURL).count
        let torn = Data(BinaryRecordCodec.encode(BinaryRecord(
            kind: .opusFrame,
            sequence: 99,
            monotonicNanoseconds: 0,
            wallMilliseconds: 0,
            payload: validCLIFrame(fill: 0x77)
        )).prefix(12))
        try appendCLIData(torn, to: framesURL)
        try updateCLIInventoryByteCount(
            in: bundle,
            file: .audioFrames,
            addedByteCount: torn.count
        )
        let before = try captureTreeSnapshot(bundle)
        let cli = PendantCLI()

        let human = cli.run(["verify", bundle.path])
        let json = cli.run(["verify", bundle.path, "--json"])

        XCTAssertEqual(human.exitCode, 0)
        XCTAssertEqual(human.standardError, "")
        XCTAssertEqual(human.standardOutput, """
        status: warning
        valid: true
        issues: 1
        warning truncated_tail audio/opus.frames@\(warningOffset): The interrupted stream ends with a recoverable truncated record.

        """)
        XCTAssertEqual(json.exitCode, 0)
        XCTAssertEqual(json.standardError, "")
        XCTAssertEqual(
            json.standardOutput,
            "{\"issues\":[{\"code\":\"truncated_tail\",\"file\":\"audio/opus.frames\",\"message\":\"The interrupted stream ends with a recoverable truncated record.\",\"offset\":\(warningOffset),\"severity\":\"warning\"}],\"severity\":\"warning\",\"valid\":true}\n"
        )
        XCTAssertEqual(try captureTreeSnapshot(bundle), before)
    }

    func testInspectWithVerificationWarningSuppressesCheckpointReceipt() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let framesURL = bundle.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        let torn = Data(BinaryRecordCodec.encode(BinaryRecord(
            kind: .opusFrame,
            sequence: 99,
            monotonicNanoseconds: 0,
            wallMilliseconds: 0,
            payload: validCLIFrame(fill: 0x77)
        )).prefix(12))
        try appendCLIData(torn, to: framesURL)
        try updateCLIInventoryByteCount(
            in: bundle,
            file: .audioFrames,
            addedByteCount: torn.count
        )

        let result = PendantCLI().run(["inspect", bundle.path, "--json"])
        let inspection = try JSONDecoder().decode(
            CLIInspectionFixture.self,
            from: Data(result.standardOutput.utf8)
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(inspection.verification.severity, "warning")
        XCTAssertNil(inspection.checkpointReceipt)
    }

    func testManifestWarningSuppressesCheckpointReceiptInVerifierAndCLI() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(
            in: directory,
            warnings: [CaptureWarning(
                code: "clock_gap",
                message: "fixture warning",
                severity: .warning,
                file: CaptureBundleFile.events.rawValue,
                offset: 0
            )]
        )

        let snapshot = BundleVerifier().verificationSnapshot(bundle)
        let human = PendantCLI().run(["inspect", bundle.path])
        let json = PendantCLI().run(["inspect", bundle.path, "--json"])
        let inspection = try JSONDecoder().decode(
            CLIInspectionFixture.self,
            from: Data(json.standardOutput.utf8)
        )

        XCTAssertTrue(snapshot.report.issues.isEmpty)
        XCTAssertEqual(snapshot.report.manifest?.warnings.map(\.code), ["clock_gap"])
        XCTAssertNil(snapshot.checkpointReceipt)
        XCTAssertFalse(human.standardOutput.contains("checkpoint_receipt:"))
        XCTAssertNil(inspection.checkpointReceipt)
    }

    func testVerifyInvalidBundlePrintsAllIssuesAndReturnsThree() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let manifestURL = bundle.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
        try Data("{".utf8).write(to: manifestURL)
        let before = try captureTreeSnapshot(bundle)

        let result = PendantCLI().run(["verify", bundle.path])

        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.standardError, "")
        XCTAssertTrue(result.standardOutput.hasPrefix("status: error\nvalid: false\nissues: 1\n"))
        XCTAssertTrue(result.standardOutput.contains("error invalid_manifest manifest.json@0:"))
        XCTAssertEqual(try captureTreeSnapshot(bundle), before)
    }

    func testInspectInvalidBundleReturnsThreeAndPreservesAvailableCommandData() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        try Data("{".utf8).write(
            to: bundle.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
        )

        let result = PendantCLI().run(["inspect", bundle.path, "--json"])

        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.standardError, "")
        let inspection = try JSONDecoder().decode(
            CLIInspectionFixture.self,
            from: Data(result.standardOutput.utf8)
        )
        XCTAssertNil(inspection.captureID)
        XCTAssertEqual(inspection.verification.severity, "error")
        XCTAssertFalse(inspection.verification.valid)
        XCTAssertEqual(inspection.verification.issues.map(\.code), ["invalid_manifest"])
    }

    func testMissingBundleIsOperationalAcrossAllCommands() throws {
        let directory = try TemporaryDirectory()
        let bundle = directory.url.appendingPathComponent(
            "missing.pendantcapture",
            isDirectory: true
        )
        let output = directory.url.appendingPathComponent("missing.wav")
        let exporter = RecordingCLIExporter()
        let cli = PendantCLI(exporter: exporter)

        for arguments in operationalCLIArguments(bundle: bundle, output: output) {
            let result = cli.run(arguments)

            XCTAssertEqual(result.exitCode, 4, "arguments: \(arguments)")
            XCTAssertEqual(result.standardOutput, "", "arguments: \(arguments)")
            XCTAssertTrue(
                result.standardError.contains("error: bundle_io_error"),
                "arguments: \(arguments), stderr: \(result.standardError)"
            )
        }
        XCTAssertTrue(exporter.invocations.isEmpty)
    }

    #if canImport(Darwin)
    func testUnreadableBundleRootIsOperationalAcrossAllCommands() throws {
        let directory = try TemporaryDirectory()
        let bundle = directory.url.appendingPathComponent(
            "unreadable.pendantcapture",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: bundle.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: bundle.path
            )
        }
        let output = directory.url.appendingPathComponent("unreadable.wav")
        let exporter = RecordingCLIExporter()
        let cli = PendantCLI(exporter: exporter)

        for arguments in operationalCLIArguments(bundle: bundle, output: output) {
            let result = cli.run(arguments)

            XCTAssertEqual(result.exitCode, 4, "arguments: \(arguments)")
            XCTAssertEqual(result.standardOutput, "", "arguments: \(arguments)")
            XCTAssertTrue(
                result.standardError.contains("error: bundle_io_error"),
                "arguments: \(arguments), stderr: \(result.standardError)"
            )
        }
        XCTAssertTrue(exporter.invocations.isEmpty)
    }

    func testUnreadableRequiredFileIsOperationalAcrossAllCommands() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let manifest = bundle.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: manifest.path
            )
        }
        let output = directory.url.appendingPathComponent("unreadable-child.wav")
        let exporter = RecordingCLIExporter()
        let cli = PendantCLI(exporter: exporter)

        for arguments in operationalCLIArguments(bundle: bundle, output: output) {
            let result = cli.run(arguments)

            XCTAssertEqual(result.exitCode, 4, "arguments: \(arguments)")
            XCTAssertEqual(result.standardOutput, "", "arguments: \(arguments)")
            XCTAssertTrue(
                result.standardError.contains("error: bundle_io_error"),
                "arguments: \(arguments), stderr: \(result.standardError)"
            )
        }
        XCTAssertTrue(exporter.invocations.isEmpty)
    }

    func testUnreadableRequiredDirectoryIsOperationalAcrossAllCommands() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let rawDirectory = bundle.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: rawDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: rawDirectory.path
            )
        }
        let output = directory.url.appendingPathComponent("unreadable-directory.wav")
        let exporter = RecordingCLIExporter()
        let cli = PendantCLI(exporter: exporter)

        for arguments in operationalCLIArguments(bundle: bundle, output: output) {
            let result = cli.run(arguments)

            XCTAssertEqual(result.exitCode, 4, "arguments: \(arguments)")
            XCTAssertEqual(result.standardOutput, "", "arguments: \(arguments)")
            XCTAssertTrue(
                result.standardError.contains("error: bundle_io_error"),
                "arguments: \(arguments), stderr: \(result.standardError)"
            )
        }
        XCTAssertTrue(exporter.invocations.isEmpty)
    }

    func testUnixSocketAtRequiredFilePathIsInvalidAcrossAllCommands() async throws {
        let directory = try TemporaryDirectory()
        let generatedBundle = try await makeRichCLIBundle(in: directory)
        let shortParent = URL(
            fileURLWithPath: "/tmp/pendant-cli-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: shortParent,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: shortParent) }
        let bundle = shortParent.appendingPathComponent("socket.pendantcapture", isDirectory: true)
        try FileManager.default.moveItem(at: generatedBundle, to: bundle)
        let manifest = bundle.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
        try FileManager.default.removeItem(at: manifest)
        let socketDescriptor = try bindCLIUnixSocket(at: manifest)
        defer { Darwin.close(socketDescriptor) }
        let output = shortParent.appendingPathComponent("socket.wav")
        let exporter = RecordingCLIExporter()
        let cli = PendantCLI(exporter: exporter)

        for arguments in operationalCLIArguments(bundle: bundle, output: output) {
            let result = cli.run(arguments)

            XCTAssertEqual(result.exitCode, 3, "arguments: \(arguments)")
            if ["inspect", "verify"].contains(arguments[0]) {
                XCTAssertTrue(result.standardOutput.contains("unsafe_filesystem_object"))
                XCTAssertEqual(result.standardError, "")
            } else {
                XCTAssertEqual(result.standardOutput, "")
                XCTAssertTrue(result.standardError.contains("unsafe_filesystem_object"))
            }
        }
        XCTAssertTrue(exporter.invocations.isEmpty)
    }
    #endif

    func testDecodeEventsEmitsOnlyCompleteVerifiedNormalizedRecords() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let eventsURL = bundle.appendingPathComponent(CaptureBundleFile.events.rawValue)
        let completeByteCount = try Data(contentsOf: eventsURL).count
        let tail = Data("{\"sequence\":999".utf8)
        try appendCLIData(tail, to: eventsURL)
        try updateCLIInventoryByteCount(in: bundle, file: .events, addedByteCount: tail.count)
        let before = try captureTreeSnapshot(bundle)

        let result = PendantCLI().run(["decode-events", bundle.path])

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(
            result.standardOutput,
            richCLIEventOutput
        )
        XCTAssertEqual(
            result.standardError,
            "warning: truncated_tail events.ndjson@\(completeByteCount): The interrupted journal ends with a recoverable truncated record.\n"
        )
        XCTAssertEqual(try captureTreeSnapshot(bundle), before)
    }

    func testDecodeEventsUsesEventBytesFromTheExactVerifiedSnapshotAfterSourceReplacement() async throws {
        let directory = try TemporaryDirectory()
        let original = try await makeRichCLIBundle(in: directory)
        let replacement = try await makeEmptyCLIBundle(in: directory)
        let displaced = directory.url.appendingPathComponent("decode-displaced.pendantcapture")
        let verified = BundleVerifier().verificationSnapshot(original)
        XCTAssertTrue(verified.report.isValid)
        let verifier = ReplacingCLIVerifier(snapshot: verified) {
            try FileManager.default.moveItem(at: original, to: displaced)
            try FileManager.default.moveItem(at: replacement, to: original)
        }

        let result = PendantCLI(verifier: verifier).run(["decode-events", original.path])

        XCTAssertNil(verifier.replacementError)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardError, "")
        XCTAssertEqual(
            result.standardOutput,
            richCLIEventOutput
        )
    }

    func testDecodeEventsEmitsNothingWhenAnyCompleteRecordIsInvalid() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let invalidLine = Data("{}\n".utf8)
        try appendCLIData(
            invalidLine,
            to: bundle.appendingPathComponent(CaptureBundleFile.events.rawValue)
        )
        try updateCLIInventoryByteCount(
            in: bundle,
            file: .events,
            addedByteCount: invalidLine.count
        )

        let result = PendantCLI().run(["decode-events", bundle.path])

        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.standardOutput, "")
        XCTAssertTrue(result.standardError.contains("error: corrupt_ndjson_record"))
    }

    func testExportVerifiesThenDelegatesLiteralPathsAndReportsDestinationAndDuration() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let destination = directory.url.appendingPathComponent("voice output;safe.wav")
        let ffmpeg = URL(fileURLWithPath: "/opt/tools/ffmpeg;literal")
        let exporter = RecordingCLIExporter()
        let before = try captureTreeSnapshot(bundle)

        let result = PendantCLI(exporter: exporter).run([
            "export", bundle.path, "--format", "wav", "--output", destination.path,
            "--ffmpeg", ffmpeg.path,
        ])

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardError, "")
        XCTAssertEqual(
            result.standardOutput,
            "exported: \(destination.path)\npacket_count: 2\nduration_ms: 40\n"
        )
        XCTAssertEqual(
            exporter.invocations,
            [.init(
                bundle: URL(fileURLWithPath: bundle.path),
                format: .wav,
                destination: URL(fileURLWithPath: destination.path),
                ffmpeg: URL(fileURLWithPath: ffmpeg.path)
            )]
        )
        XCTAssertEqual(try captureTreeSnapshot(bundle), before)
    }

    func testExportDurationUsesVerifiedTenAndTwentyMillisecondPacketTOCs() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: CaptureMetadata(applicationBuild: "duration", platformVersion: "tests")
        )
        try await writer.appendLiveFrames(
            [validCLIFrame(toc: 0xB0, fill: 0x10), validCLIFrame(toc: 0xB8, fill: 0x20)],
            sourceSequence: 1
        )
        _ = try await writer.close(.interrupted)
        let destination = directory.url.appendingPathComponent("duration.wav")

        let result = PendantCLI(exporter: RecordingCLIExporter(result: AudioExportResult(
            destination: destination,
            packetCount: 2,
            durationMilliseconds: 30
        ))).run([
            "export", writer.bundleURL.path, "--format", "wav", "--output", destination.path,
        ])

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(
            result.standardOutput,
            "exported: \(destination.path)\npacket_count: 2\nduration_ms: 30\n"
        )
    }

    func testExportReportsMetadataFromExporterSnapshotAfterCoherentSourceReplacement() async throws {
        let directory = try TemporaryDirectory()
        let original = try await makeRichCLIBundle(in: directory)
        let replacementWriter = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: CaptureMetadata(applicationBuild: "replacement", platformVersion: "tests")
        )
        try await replacementWriter.appendLiveFrames(
            [validCLIFrame(toc: 0xB0, fill: 0x44)],
            sourceSequence: 1
        )
        _ = try await replacementWriter.close(.interrupted)
        let replacement = replacementWriter.bundleURL
        let displaced = directory.url.appendingPathComponent("displaced.pendantcapture")
        let destination = directory.url.appendingPathComponent("replaced.wav")
        let exporter = RecordingCLIExporter(
            result: AudioExportResult(
                destination: destination,
                packetCount: 1,
                durationMilliseconds: 10
            ),
            beforeReturn: {
                try FileManager.default.moveItem(at: original, to: displaced)
                try FileManager.default.moveItem(at: replacement, to: original)
            }
        )

        let result = PendantCLI(exporter: exporter).run([
            "export", original.path, "--format", "wav", "--output", destination.path,
        ])

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(
            result.standardOutput,
            "exported: \(destination.path)\npacket_count: 1\nduration_ms: 10\n"
        )
    }

    func testExportInvalidBundleReturnsThreeWithoutDelegating() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        try Data("{".utf8).write(
            to: bundle.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
        )
        let exporter = RecordingCLIExporter()

        let result = PendantCLI(exporter: exporter).run([
            "export", bundle.path, "--format", "wav", "--output",
            directory.url.appendingPathComponent("out.wav").path,
        ])

        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.standardOutput, "")
        XCTAssertTrue(result.standardError.contains("error: invalid_manifest"))
        XCTAssertTrue(exporter.invocations.isEmpty)
    }

    func testExportOperationalFailureReturnsFourOnStderr() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeRichCLIBundle(in: directory)
        let exporter = RecordingCLIExporter(error: CLIExporterFixtureError.failed)

        let result = PendantCLI(exporter: exporter).run([
            "export", bundle.path, "--format", "m4a", "--output",
            directory.url.appendingPathComponent("out.m4a").path,
        ])

        XCTAssertEqual(result.exitCode, 4)
        XCTAssertEqual(result.standardOutput, "")
        XCTAssertEqual(result.standardError, "error: export failed: failed\n")
    }
}

private struct CLIInspectionFixture: Decodable {
    struct Device: Decodable {
        let advertisedName: String?
    }

    struct Timeline: Decodable {
        let epoch: Int
    }

    struct Counts: Decodable {
        let opusFrames: UInt64
    }

    struct PageRange: Decodable, Equatable {
        let first: Int
        let last: Int
    }

    struct Storage: Decodable {
        let pageRange: PageRange?
        let durableContiguousWatermark: Int?
        let acknowledgedThrough: Int?
    }

    struct Warning: Decodable {
        let code: String
    }

    struct Issue: Decodable {
        let code: String
    }

    struct Verification: Decodable {
        let severity: String
        let valid: Bool
        let issues: [Issue]
    }

    let captureID: String?
    let applicationBuild: String?
    let platformVersion: String?
    let checkpointReceipt: String?
    let completionState: String?
    let device: Device
    let modes: [String]
    let timeline: [Timeline]
    let counts: Counts
    let storage: Storage
    let warnings: [Warning]
    let verification: Verification
}

private struct CLIExportInvocation: Equatable {
    let bundle: URL
    let format: AudioExportFormat
    let destination: URL
    let ffmpeg: URL?
}

private enum CLIExporterFixtureError: Error {
    case failed
}

private final class RecordingCLIExporter: PendantAudioExporting {
    private(set) var invocations: [CLIExportInvocation] = []
    let error: Error?
    let result: AudioExportResult?
    let beforeReturn: (() throws -> Void)?

    init(
        error: Error? = nil,
        result: AudioExportResult? = nil,
        beforeReturn: (() throws -> Void)? = nil
    ) {
        self.error = error
        self.result = result
        self.beforeReturn = beforeReturn
    }

    func export(
        bundle: URL,
        format: AudioExportFormat,
        destination: URL,
        ffmpegURL: URL?
    ) throws -> AudioExportResult {
        invocations.append(.init(
            bundle: bundle,
            format: format,
            destination: destination,
            ffmpeg: ffmpegURL
        ))
        if let error { throw error }
        try beforeReturn?()
        return result ?? AudioExportResult(
            destination: destination,
            packetCount: 2,
            durationMilliseconds: 40
        )
    }
}

private final class ReplacingCLIVerifier: PendantBundleVerifying {
    let snapshot: CaptureBundleVerificationSnapshot
    let beforeReturn: () throws -> Void
    private(set) var replacementError: Error?

    init(
        snapshot: CaptureBundleVerificationSnapshot,
        beforeReturn: @escaping () throws -> Void
    ) {
        self.snapshot = snapshot
        self.beforeReturn = beforeReturn
    }

    func verify(_: URL) -> VerificationReport {
        snapshot.report
    }

    func verificationSnapshot(_: URL) -> CaptureBundleVerificationSnapshot {
        do {
            try beforeReturn()
        } catch {
            replacementError = error
        }
        return snapshot
    }

    func verifiedFlashCapture(_ bundleURL: URL) throws -> VerifiedFlashCapture {
        try BundleVerifier().verifiedFlashCapture(bundleURL)
    }
}

private struct MaterializeCLIVerifier: PendantBundleVerifying {
    let capture: VerifiedFlashCapture

    func verify(_: URL) -> VerificationReport {
        VerificationReport(manifest: capture.manifest, issues: [])
    }

    func verificationSnapshot(_: URL) -> CaptureBundleVerificationSnapshot {
        BundleVerifier().verificationSnapshot(URL(fileURLWithPath: "/definitely/missing"))
    }

    func verifiedFlashCapture(_: URL) throws -> VerifiedFlashCapture {
        capture
    }
}

private func makeRichCLIBundle(
    in directory: TemporaryDirectory,
    warnings: [CaptureWarning] = []
) async throws -> URL {
    let peripheralID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: CaptureMetadata(
            applicationBuild: "cli-tests",
            platformVersion: "test-os",
            peripheralIdentifier: peripheralID,
            advertisedName: "Pendant Fixture",
            advertisedIdentity: "fixture-identity",
            expectedOldestPage: 40,
            expectedStorageSession: 3,
            protocolAssumptions: ["fixture"]
        )
    )
    try await writer.appendBLE(BLEJournalEvent(
        sequence: 7,
        kind: .notification,
        monotonicNanoseconds: 7_000,
        wallMilliseconds: 1_700_000_000_000,
        peripheralIdentifier: peripheralID,
        characteristicUUID: "11111111-1111-1111-1111-111111111111",
        payload: Data([0x01, 0x02]),
        message: "fixture event",
        metadata: ["z": "last", "a": "first"]
    ))
    try await writer.appendLiveFrames([validCLIFrame(fill: 0x31)], sourceSequence: 7)
    _ = try await writer.persistFlashPage(FlashPage(
        index: 40,
        session: 3,
        sequence: 40,
        timestampMilliseconds: 800,
        markers: SessionMarkers(),
        rawData: Data([0x10, 0x28]),
        opusFrames: [validCLIFrame(fill: 0x32)],
        classification: .audio
    ))
    var acknowledgementEncoder = CommandEncoder(messageIndex: 41, requestID: 73)
    let acknowledgementPayload = try acknowledgementEncoder.encode(
        .acknowledgeProcessedPages(upToIndex: 40)
    )
    try await writer.appendBLE(BLEJournalEvent(
        sequence: 8,
        kind: .writeRequested,
        monotonicNanoseconds: 7_001,
        wallMilliseconds: 1_700_000_000_001,
        peripheralIdentifier: peripheralID,
        characteristicUUID: PendantUUIDs.tx,
        payload: acknowledgementPayload,
        metadata: ["write_kind": "with_response"]
    ))
    try await writer.appendBLE(BLEJournalEvent(
        sequence: 9,
        kind: .writeCompleted,
        monotonicNanoseconds: 7_002,
        wallMilliseconds: 1_700_000_000_002,
        peripheralIdentifier: peripheralID,
        characteristicUUID: PendantUUIDs.tx,
        payload: acknowledgementPayload,
        metadata: ["result": "success"]
    ))
    try await writer.markAcknowledgementSent(upToIndex: 40)
    _ = try await writer.close(.interrupted)

    try rewriteCLIManifest(in: writer.bundleURL) { manifest in
        CaptureManifest(
            schemaVersion: manifest.schemaVersion,
            captureID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            completionState: manifest.completionState,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            closedAt: Date(timeIntervalSince1970: 1_700_000_001),
            metadata: manifest.metadata,
            codec: manifest.codec,
            modes: [.liveStream, .downloadFlash],
            clocks: [CaptureClock(
                epoch: 3,
                anchors: [CaptureClockAnchor(
                    deviceMilliseconds: 800,
                    wallMilliseconds: 1_700_000_000_000,
                    monotonicNanoseconds: 7_000
                )],
                slope: 1.0,
                intercept: 1_699_999_999_200,
                isValid: true
            )],
            warnings: warnings,
            counts: manifest.counts,
            files: manifest.files,
            digests: manifest.digests,
            parserVersion: manifest.parserVersion
        )
    }
    return writer.bundleURL
}

private let richCLIEventOutput = """
{"characteristicUUID":"11111111-1111-1111-1111-111111111111","kind":"notification","message":"fixture event","metadata":{"a":"first","z":"last"},"monotonicNanoseconds":7000,"payload":"AQI=","peripheralIdentifier":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","sequence":7,"wallMilliseconds":1700000000000}
{"characteristicUUID":"632DE002-604C-446B-A80F-7963E950F3FB","kind":"writeRequested","metadata":{"write_kind":"with_response"},"monotonicNanoseconds":7001,"payload":"CCkQABgBIgs6Aggo8gEECEoQAA==","peripheralIdentifier":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","sequence":8,"wallMilliseconds":1700000000001}
{"characteristicUUID":"632DE002-604C-446B-A80F-7963E950F3FB","kind":"writeCompleted","metadata":{"result":"success"},"monotonicNanoseconds":7002,"payload":"CCkQABgBIgs6Aggo8gEECEoQAA==","peripheralIdentifier":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","sequence":9,"wallMilliseconds":1700000000002}

"""

private func makeEmptyCLIBundle(in directory: TemporaryDirectory) async throws -> URL {
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: CaptureMetadata(applicationBuild: "empty", platformVersion: "tests")
    )
    _ = try await writer.close(.interrupted)
    return writer.bundleURL
}

private func validCLIFrame(fill: UInt8) -> Data {
    validCLIFrame(toc: 0xF8, fill: fill)
}

private func operationalCLIArguments(bundle: URL, output: URL) -> [[String]] {
    [
        ["inspect", bundle.path],
        ["verify", bundle.path],
        ["decode-events", bundle.path],
        ["export", bundle.path, "--format", "wav", "--output", output.path],
        ["materialize-recordings", bundle.path, "--output", output.path, "--json"],
    ]
}

#if canImport(Darwin)
private func bindCLIUnixSocket(at url: URL) throws -> Int32 {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    do {
        var address = sockaddr_un()
        let path = Array(url.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(length)
        guard let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path) else {
            throw POSIXError(.EINVAL)
        }
        withUnsafeMutableBytes(of: &address) { bytes in
            for (index, byte) in path.enumerated() {
                bytes[pathOffset + index] = UInt8(bitPattern: byte)
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length)
            }
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return descriptor
    } catch {
        Darwin.close(descriptor)
        throw error
    }
}
#endif

private func validCLIFrame(toc: UInt8, fill: UInt8) -> Data {
    Data([toc]) + Data(repeating: fill, count: 39)
}

private func appendCLIData(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
}

private func updateCLIInventoryByteCount(
    in bundle: URL,
    file: CaptureBundleFile,
    addedByteCount: Int
) throws {
    try rewriteCLIManifest(in: bundle) { manifest in
        CaptureManifest(
            schemaVersion: manifest.schemaVersion,
            captureID: manifest.captureID,
            completionState: manifest.completionState,
            createdAt: manifest.createdAt,
            closedAt: manifest.closedAt,
            metadata: manifest.metadata,
            codec: manifest.codec,
            modes: manifest.modes,
            clocks: manifest.clocks,
            warnings: manifest.warnings,
            counts: manifest.counts,
            files: manifest.files.map { inventory in
                inventory.path == file.rawValue
                    ? CaptureFileInventory(
                        path: inventory.path,
                        byteCount: inventory.byteCount + UInt64(addedByteCount),
                        recordCount: inventory.recordCount
                    )
                    : inventory
            },
            digests: manifest.digests,
            parserVersion: manifest.parserVersion
        )
    }
}

private func rewriteCLIManifest(
    in bundle: URL,
    transform: (CaptureManifest) -> CaptureManifest
) throws {
    let url = bundle.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let manifest = try decoder.decode(CaptureManifest.self, from: Data(contentsOf: url))
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(transform(manifest)).write(to: url)
}

private func captureTreeSnapshot(_ root: URL) throws -> [String: Data] {
    let keys: Set<URLResourceKey> = [.isRegularFileKey]
    let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: Array(keys),
        options: [],
        errorHandler: nil
    )
    var snapshot: [String: Data] = [:]
    while let url = enumerator?.nextObject() as? URL {
        guard try url.resourceValues(forKeys: keys).isRegularFile == true else { continue }
        let relative = String(url.path.dropFirst(root.path.count + 1))
        snapshot[relative] = try Data(contentsOf: url)
    }
    return snapshot
}

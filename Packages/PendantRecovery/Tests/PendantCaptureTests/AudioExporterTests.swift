import Foundation
import PendantCapture
import PendantProtocol
import TestSupport
import XCTest

final class AudioExporterTests: XCTestCase {
    func testExportResultUsesExactVerifiedTenAndTwentyMillisecondPacketDurations() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: CaptureMetadata(applicationBuild: "duration-result", platformVersion: "tests")
        )
        try await writer.appendLiveFrames([
            Data([0xB0]) + Data(repeating: 0x10, count: 39),
            Data([0xB8]) + Data(repeating: 0x20, count: 39),
        ], sourceSequence: 1)
        _ = try await writer.close(.clean)
        let destination = directory.url.appendingPathComponent("duration.wav")
        let runner = FakeProcessRunner(output: Data("wav".utf8))

        let result = try AudioExporter(processRunner: runner).export(
            bundle: writer.bundleURL,
            format: .wav,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )

        XCTAssertEqual(result, AudioExportResult(
            destination: destination,
            packetCount: 2,
            durationMilliseconds: 30
        ))
    }

    func testWAVExportUsesExactArgumentsAndAtomicallyPublishesOutput() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        let destination = directory.url.appendingPathComponent("voice output.wav")
        let runner = FakeProcessRunner(output: Data("wav".utf8))
        let exporter = AudioExporter(processRunner: runner)

        try exporter.export(
            bundle: bundle,
            format: .wav,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )

        let invocation = try XCTUnwrap(runner.invocations.first)
        let staging = URL(fileURLWithPath: invocation.arguments[4])
        let temporaryDestination = URL(fileURLWithPath: try XCTUnwrap(invocation.arguments.last))
        XCTAssertEqual(invocation.executableURL.path, "/usr/bin/true")
        XCTAssertEqual(invocation.arguments, [
            "-hide_banner", "-nostdin", "-y", "-i", staging.path,
            "-map_metadata", "-1", "-ac", "1", "-ar", "16000",
            "-c:a", "pcm_s16le", temporaryDestination.path,
        ])
        let workspace = staging.deletingLastPathComponent()
        XCTAssertEqual(temporaryDestination.deletingLastPathComponent(), workspace)
        XCTAssertEqual(
            workspace.deletingLastPathComponent().resolvingSymlinksInPath(),
            destination.deletingLastPathComponent().resolvingSymlinksInPath()
        )
        XCTAssertEqual(try Data(contentsOf: destination), Data("wav".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryDestination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))
    }

    func testM4AExportUsesAACArguments() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        let destination = directory.url.appendingPathComponent("voice.m4a")
        let runner = FakeProcessRunner(output: Data("m4a".utf8))

        try AudioExporter(processRunner: runner).export(
            bundle: bundle,
            format: .m4a,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )

        let arguments = try XCTUnwrap(runner.invocations.first?.arguments)
        let staging = arguments[4]
        let temporaryDestination = try XCTUnwrap(arguments.last)
        XCTAssertEqual(arguments, [
            "-hide_banner", "-nostdin", "-y", "-i", staging,
            "-map_metadata", "-1", "-ac", "1", "-ar", "16000",
            "-c:a", "aac", "-b:a", "64k", temporaryDestination,
        ])
    }

    func testVerificationFailureHappensBeforeProcessLaunch() throws {
        let directory = try TemporaryDirectory()
        let runner = FakeProcessRunner(output: Data())
        let destination = directory.url.appendingPathComponent("invalid.wav")

        XCTAssertThrowsError(try AudioExporter(processRunner: runner).export(
            bundle: directory.url.appendingPathComponent("missing.pendantcapture"),
            format: .wav,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )) { error in
            guard case AudioExporterError.verificationFailed(let report) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(report.severity, .error)
        }
        XCTAssertTrue(runner.invocations.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testNonzeroExitPreservesBundleAndRemovesOnlyOwnedTemporaryFiles() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        let sourceBefore = try snapshot(bundle)
        let sentinel = directory.url.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)
        let destination = directory.url.appendingPathComponent("failed.wav")
        let runner = FakeProcessRunner(exitCode: 19, output: Data("partial".utf8))

        XCTAssertThrowsError(try AudioExporter(processRunner: runner).export(
            bundle: bundle,
            format: .wav,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )) { error in
            XCTAssertEqual(error as? AudioExporterError, .processFailed(exitCode: 19))
        }

        XCTAssertEqual(try snapshot(bundle), sourceBefore)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let invocation = try XCTUnwrap(runner.invocations.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: invocation.arguments[4]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(invocation.arguments.last)))
    }

    func testRefusesExistingDestinationWithoutLaunchingOrOverwriting() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        let destination = directory.url.appendingPathComponent("existing.wav")
        try Data("sentinel".utf8).write(to: destination)
        let runner = FakeProcessRunner(output: Data("replacement".utf8))

        XCTAssertThrowsError(try AudioExporter(processRunner: runner).export(
            bundle: bundle,
            format: .wav,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )) { error in
            XCTAssertEqual(error as? AudioExporterError, .destinationAlreadyExists(destination))
        }

        XCTAssertTrue(runner.invocations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: destination), Data("sentinel".utf8))
    }

    func testSuccessfulExportDoesNotMutateSourceBundle() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        let before = try snapshot(bundle)
        let destination = directory.url.appendingPathComponent("success.wav")

        try AudioExporter(processRunner: FakeProcessRunner(output: Data("output".utf8))).export(
            bundle: bundle,
            format: .wav,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )

        XCTAssertEqual(try snapshot(bundle), before)
    }

    func testExecutableLocatorRejectsRelativePATHComponents() throws {
        let directory = try TemporaryDirectory()
        let executable = directory.url.appendingPathComponent("ffmpeg")
        XCTAssertTrue(FileManager.default.createFile(atPath: executable.path, contents: Data()))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        XCTAssertEqual(
            try ExecutableLocator(environment: ["PATH": "relative::\(directory.url.path)"])
                .locateFFmpeg(explicitURL: nil),
            executable
        )
        XCTAssertThrowsError(
            try ExecutableLocator(environment: ["PATH": "relative:"])
                .locateFFmpeg(explicitURL: nil)
        ) { error in
            XCTAssertEqual(error as? ExecutableLocatorError, .ffmpegNotFound)
        }
    }

    func testExecutableLocatorResolvesHomebrewStyleExecutableSymlink() throws {
        let directory = try TemporaryDirectory()
        let bin = directory.url.appendingPathComponent("bin", isDirectory: true)
        let cellar = directory.url
            .appendingPathComponent("Cellar", isDirectory: true)
            .appendingPathComponent("ffmpeg", isDirectory: true)
            .appendingPathComponent("7.1.1", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cellar, withIntermediateDirectories: true)
        let executable = cellar.appendingPathComponent("ffmpeg")
        XCTAssertTrue(FileManager.default.createFile(atPath: executable.path, contents: Data()))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let linkedExecutable = bin.appendingPathComponent("ffmpeg")
        try FileManager.default.createSymbolicLink(at: linkedExecutable, withDestinationURL: executable)

        let located = try ExecutableLocator(environment: ["PATH": bin.path])
            .locateFFmpeg(explicitURL: nil)

        XCTAssertEqual(located, executable.resolvingSymlinksInPath().standardizedFileURL)
    }

    func testRejectsOpenBundleBeforeProcessLaunch() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: CaptureMetadata(applicationBuild: "open-export", platformVersion: "tests")
        )
        let packet = Data(base64Encoded: "uH60QCiH4jZko0aUDwO9fWnod26dN+Fe2DECBgsFJcRJ/Dor1qFxdQ==")!  // Synthetic 440 Hz tone
        try await writer.appendLiveFrames([packet], sourceSequence: 1)
        let runner = FakeProcessRunner(output: Data("should-not-run".utf8))

        XCTAssertThrowsError(try AudioExporter(processRunner: runner).export(
            bundle: writer.bundleURL,
            format: .wav,
            destination: directory.url.appendingPathComponent("open.wav"),
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )) { error in
            XCTAssertEqual(error as? AudioExporterError, .captureStillOpen)
        }
        XCTAssertTrue(runner.invocations.isEmpty)
    }

    func testRejectsDestinationInsideBundleIncludingSymlinkAlias() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bundle.path)
        let alias = directory.url.appendingPathComponent("bundle-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: bundle)

        for destination in [
            bundle.appendingPathComponent("inside.wav"),
            alias.appendingPathComponent("through-alias.wav"),
        ] {
            let runner = FakeProcessRunner(output: Data("should-not-run".utf8))
            XCTAssertThrowsError(try AudioExporter(processRunner: runner).export(
                bundle: bundle,
                format: .wav,
                destination: destination,
                ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
            )) { error in
                XCTAssertEqual(error as? AudioExporterError, .destinationInsideSourceBundle(destination))
            }
            XCTAssertTrue(runner.invocations.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testDestinationParentSwapCannotRedirectOrLeakExportArtifacts() async throws {
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        let sourceBefore = try snapshot(bundle)
        let exportParent = directory.url.appendingPathComponent("exports", isDirectory: true)
        let movedParent = directory.url.appendingPathComponent("moved-exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: false)
        let destination = exportParent.appendingPathComponent("voice.wav")
        let runner = FakeProcessRunner(output: Data("output".utf8)) {
            try FileManager.default.moveItem(at: exportParent, to: movedParent)
            try FileManager.default.createSymbolicLink(at: exportParent, withDestinationURL: bundle)
        }

        XCTAssertThrowsError(try AudioExporter(processRunner: runner).export(
            bundle: bundle,
            format: .wav,
            destination: destination,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )) { error in
            XCTAssertEqual(error as? AudioExporterError, .destinationDirectoryChanged)
        }

        XCTAssertEqual(try snapshot(bundle), sourceBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: movedParent.path), [])
    }

    #if os(macOS)
    func testDefaultRunnerExportsGenuinePacketWhenFFmpegIsInstalled() async throws {
        do {
            _ = try ExecutableLocator().locateFFmpeg(explicitURL: nil)
        } catch ExecutableLocatorError.ffmpegNotFound {
            throw XCTSkip("ffmpeg is not installed")
        }
        let directory = try TemporaryDirectory()
        let bundle = try await makeExportBundle(in: directory)
        let destination = directory.url.appendingPathComponent("decoded.wav")

        try AudioExporter().export(
            bundle: bundle,
            format: .wav,
            destination: destination,
            ffmpegURL: nil
        )

        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertGreaterThan((attributes[.size] as? NSNumber)?.intValue ?? 0, 44)
    }
    #endif
}

private struct Invocation: Equatable {
    let executableURL: URL
    let arguments: [String]
}

private final class FakeProcessRunner: ProcessRunning {
    let exitCode: Int32
    let output: Data?
    let afterOutput: (() throws -> Void)?
    private(set) var invocations: [Invocation] = []

    init(exitCode: Int32 = 0, output: Data?, afterOutput: (() throws -> Void)? = nil) {
        self.exitCode = exitCode
        self.output = output
        self.afterOutput = afterOutput
    }

    func run(executableURL: URL, arguments: [String]) throws -> ProcessRunResult {
        invocations.append(Invocation(executableURL: executableURL, arguments: arguments))
        if let output, let path = arguments.last {
            try output.write(to: URL(fileURLWithPath: path))
        }
        try afterOutput?()
        return ProcessRunResult(exitCode: exitCode)
    }
}

private func makeExportBundle(in directory: TemporaryDirectory) async throws -> URL {
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: CaptureMetadata(applicationBuild: "export-tests", platformVersion: "tests")
    )
    let genuineOpusPacket = Data(base64Encoded: "uH60QCiH4jZko0aUDwO9fWnod26dN+Fe2DECBgsFJcRJ/Dor1qFxdQ==")!  // Synthetic 440 Hz tone
    try await writer.appendLiveFrames([genuineOpusPacket], sourceSequence: 1)
    _ = try await writer.close(.clean)
    return writer.bundleURL
}

private func snapshot(_ directory: URL) throws -> [String: Data] {
    let keys: [URLResourceKey] = [.isRegularFileKey]
    let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: keys,
        options: [],
        errorHandler: nil
    )
    var result: [String: Data] = [:]
    while let url = enumerator?.nextObject() as? URL {
        let values = try url.resourceValues(forKeys: Set(keys))
        guard values.isRegularFile == true else { continue }
        result[url.path.replacingOccurrences(of: directory.path + "/", with: "")] = try Data(contentsOf: url)
    }
    return result
}

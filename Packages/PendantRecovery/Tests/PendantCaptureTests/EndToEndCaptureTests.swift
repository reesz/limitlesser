import Foundation
import PendantCapture
import PendantProtocol
import TestSupport
import XCTest

final class EndToEndCaptureTests: XCTestCase, @unchecked Sendable {
    func testFragmentedFlashRecoveryPersistsVerifiesAndExportsWithoutMutatingCapture() async throws {
        let keepFixtures = ProcessInfo.processInfo.environment["PENDANT_KEEP_FIXTURES"] == "1"
        if keepFixtures {
            try resetRetainedArtifacts()
        }

        let directory = try TemporaryDirectory()
        let peripheralID = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        let expectedFrames = try genuineOpusPackets()
        let rawPages = [
            FixtureBuilder.flashPage(
                timestampMilliseconds: 1_750_000_000_000,
                audioContainers: [FixtureBuilder.frameContainer(Array(expectedFrames[0 ... 1]))],
                didStartSession: true,
                didStartRecording: true
            ),
            FixtureBuilder.flashPage(
                timestampMilliseconds: 1_750_000_000_040,
                audioContainers: [FixtureBuilder.frameContainer([expectedFrames[2]])],
                didStopSession: true,
                didStopRecording: true
            ),
        ]
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 40, session: 7, sequence: 400, pageData: rawPages[0]),
            FixtureBuilder.storageBuffer(index: 41, session: 7, sequence: 401, pageData: rawPages[1]),
        ])
        let notifications = FixtureBuilder.notifications(
            messageIndex: 900,
            payload: payload,
            cuts: [payload.count / 3, payload.count * 2 / 3]
        )
        XCTAssertEqual(notifications.count, 3)

        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: CaptureMetadata(
                applicationBuild: "end-to-end-tests",
                platformVersion: "synthetic",
                protocolAssumptions: ["synthetic Limitless-compatible flash fixture"]
            )
        )
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .discovered,
            monotonicNanoseconds: 1_000,
            wallMilliseconds: 1_750_000_000_000,
            peripheralIdentifier: peripheralID,
            message: "synthetic fixture device"
        ))
        try await writer.prepareFlashDrain(storageState: StorageState(
            oldestFlashPage: 40,
            newestFlashPage: 41,
            currentStorageSession: 7,
            freeCapturePages: 998,
            totalCapturePages: 1_000
        ))

        var reassembler = FragmentReassembler()
        var completedPayload: Data?
        for (offset, notification) in notifications.enumerated() {
            let eventSequence = UInt64(offset + 1)
            try await writer.appendBLE(BLEJournalEvent(
                sequence: eventSequence,
                kind: .notification,
                monotonicNanoseconds: 2_000 + eventSequence,
                wallMilliseconds: 1_750_000_000_000 + Int64(eventSequence),
                peripheralIdentifier: peripheralID,
                characteristicUUID: PendantUUIDs.tx,
                payload: notification
            ))

            let fragment = try BLEFragment.decode(notification)
            switch try reassembler.ingest(fragment) {
            case .waiting:
                break
            case .complete(let messageIndex, let reassembled):
                XCTAssertEqual(messageIndex, 900)
                XCTAssertNil(completedPayload, "one notification set must complete exactly once")
                completedPayload = reassembled
            case .duplicate:
                XCTFail("the deterministic fixture contains no duplicate fragment")
            }
        }

        let decodedPages = try PendantPayloadDecoder.flashPages(
            from: XCTUnwrap(completedPayload)
        )
        XCTAssertEqual(decodedPages.map(\.index), [40, 41])
        XCTAssertEqual(decodedPages.map(\.session), [7, 7])
        XCTAssertEqual(decodedPages.map(\.sequence), [400, 401])
        XCTAssertEqual(decodedPages.map(\.rawData), rawPages)
        XCTAssertEqual(decodedPages.flatMap(\.opusFrames), expectedFrames)

        var durableCommits: [PageCommit] = []
        for page in decodedPages {
            durableCommits.append(try await writer.persistFlashPage(page))
        }
        XCTAssertTrue(durableCommits.allSatisfy(\.isDurable))
        XCTAssertEqual(durableCommits.map(\.key), [
            PageKey(session: 7, index: 40),
            PageKey(session: 7, index: 41),
        ])
        XCTAssertEqual(
            durableCommits.flatMap(\.frameDigests).map(\.hexString),
            [
                "087107b60b10ad6c216479ed587588c779552efd55d6f9c076f03fc478be59fa",
                "00f8a271759956552d901cfb24f1d42b1ce41066f7571b3c3fb2202628efe222",
                "c57a4d0dfb24c456d6a3183c3850770b82a054b249a20088648e3688d33e8108",
            ]
        )

        let manifest = try await writer.close(.clean)
        let sourceAfterClose = try bundleBytes(at: writer.bundleURL)
        let report = BundleVerifier().verify(writer.bundleURL)
        XCTAssertTrue(report.isValid, "verification issues: \(report.issues)")
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(report.manifest, manifest)
        XCTAssertEqual(try bundleBytes(at: writer.bundleURL), sourceAfterClose)
        XCTAssertEqual(UUID(uuidString: manifest.captureID.uuidString), manifest.captureID)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(manifest.closedAt), manifest.createdAt)
        XCTAssertEqual(manifest.counts.notifications, 3)
        XCTAssertEqual(manifest.counts.flashPages, 2)
        XCTAssertEqual(manifest.counts.opusFrames, 3)
        XCTAssertEqual(manifest.metadata.peripheralIdentifier, peripheralID)
        XCTAssertEqual(manifest.metadata.expectedOldestPage, 40)
        XCTAssertEqual(manifest.metadata.expectedStorageSession, 7)

        try assertExactPhysicalRecords(
            in: writer.bundleURL,
            notifications: notifications,
            rawPages: rawPages,
            expectedFrames: expectedFrames
        )
        try assertExactLedger(in: writer.bundleURL, durableCommits: durableCommits)

        let sourceBeforeExport = sourceAfterClose
        let oggURL = directory.url.appendingPathComponent("synthetic-e2e.ogg")
        try OggOpusWriter().write(
            captureID: manifest.captureID,
            packets: expectedFrames,
            to: oggURL
        )
        XCTAssertEqual(try Data(contentsOf: oggURL).prefix(4), Data("OggS".utf8))
        XCTAssertEqual(try bundleBytes(at: writer.bundleURL), sourceBeforeExport)

        let durationProbeURL = directory.url.appendingPathComponent("duration-probe.wav")
        let durationProbe = try AudioExporter(
            processRunner: FixtureOutputProcessRunner()
        ).export(
            bundle: writer.bundleURL,
            format: .wav,
            destination: durationProbeURL,
            ffmpegURL: URL(fileURLWithPath: "/usr/bin/true")
        )
        let expectedDuration = UInt64(
            expectedFrames.count * 1_000 / PendantAudioFormat.framesPerSecond
        )
        XCTAssertEqual(durationProbe.packetCount, UInt64(expectedFrames.count))
        XCTAssertEqual(durationProbe.durationMilliseconds, expectedDuration)
        XCTAssertEqual(try bundleBytes(at: writer.bundleURL), sourceBeforeExport)

        var wavURL: URL?
        if let ffmpegURL = try? ExecutableLocator().locateFFmpeg(explicitURL: nil) {
            let destination = directory.url.appendingPathComponent("synthetic-e2e.wav")
            let result = try AudioExporter().export(
                bundle: writer.bundleURL,
                format: .wav,
                destination: destination,
                ffmpegURL: ffmpegURL
            )
            XCTAssertEqual(result.packetCount, UInt64(expectedFrames.count))
            XCTAssertEqual(result.durationMilliseconds, expectedDuration)
            XCTAssertGreaterThan(try Data(contentsOf: destination).count, 44)
            wavURL = destination
        }
        XCTAssertEqual(try bundleBytes(at: writer.bundleURL), sourceBeforeExport)

        if keepFixtures {
            try retainArtifacts(bundle: writer.bundleURL, ogg: oggURL, wav: wavURL)
        }
    }
}

private extension EndToEndCaptureTests {
    func assertExactPhysicalRecords(
        in bundleURL: URL,
        notifications: [Data],
        rawPages: [Data],
        expectedFrames: [Data]
    ) throws {
        let notificationRecords = BinaryRecordCodec.scan(try Data(
            contentsOf: bundleURL.appendingPathComponent(CaptureBundleFile.notifications.rawValue)
        ))
        XCTAssertEqual(notificationRecords.terminalState, .complete)
        XCTAssertEqual(
            notificationRecords.records.map(\.record.kind),
            Array(repeating: .notification, count: 3)
        )
        XCTAssertEqual(notificationRecords.records.map(\.record.sequence), [1, 2, 3])
        XCTAssertEqual(notificationRecords.records.map(\.record.payload), notifications)

        let pages = BinaryRecordCodec.scan(try Data(contentsOf: bundleURL.appendingPathComponent(
            CaptureBundleFile.flashPages.rawValue
        )))
        XCTAssertEqual(pages.terminalState, .complete)
        XCTAssertEqual(pages.records.map(\.record.kind), [.flashPage, .flashPage])
        XCTAssertEqual(pages.records.map(\.record.sequence), [40, 41])
        XCTAssertEqual(pages.records.map(\.record.payload), rawPages)

        let frames = BinaryRecordCodec.scan(try Data(contentsOf: bundleURL.appendingPathComponent(
            CaptureBundleFile.audioFrames.rawValue
        )))
        XCTAssertEqual(frames.terminalState, .complete)
        XCTAssertEqual(frames.records.map(\.record.kind), Array(repeating: .opusFrame, count: 3))
        XCTAssertEqual(
            frames.records.map(\.record.flags),
            Array(repeating: CaptureBinaryRecordFlags.pageDerivedFrame, count: 3)
        )
        XCTAssertEqual(frames.records.map(\.record.sequence), [40, 40, 41])
        XCTAssertEqual(frames.records.map(\.record.payload), expectedFrames)
    }

    func assertExactLedger(in bundleURL: URL, durableCommits: [PageCommit]) throws {
        let data = try Data(contentsOf: bundleURL.appendingPathComponent(
            CaptureBundleFile.flashLedger.rawValue
        ))
        let records: [PageLedgerRecord] = try data
            .split(separator: 0x0A, omittingEmptySubsequences: true)
            .map { try JSONDecoder().decode(PageLedgerRecord.self, from: Data($0)) }
        XCTAssertEqual(records.count, 4)

        var pending: [PageCommit] = []
        var durable: [PageCommit] = []
        for (offset, record) in records.enumerated() {
            guard case .pageCommit(let commit) = record else {
                return XCTFail("ledger transition \(offset) must be a page commit")
            }
            if offset.isMultiple(of: 2) {
                XCTAssertFalse(commit.isDurable)
                pending.append(commit)
            } else {
                XCTAssertTrue(commit.isDurable)
                durable.append(commit)
            }
        }
        XCTAssertEqual(pending.map(\.key), [
            PageKey(session: 7, index: 40),
            PageKey(session: 7, index: 41),
        ])
        XCTAssertEqual(durable, durableCommits)
        XCTAssertEqual(pending.map(\.rawDigest), durable.map(\.rawDigest))
        XCTAssertEqual(pending.map(\.pageDigest), durable.map(\.pageDigest))
        XCTAssertEqual(pending.map(\.frameDigests), durable.map(\.frameDigests))
    }

    func genuineOpusPackets() throws -> [Data] {
        try [
            "b8b4a80f0f9d95c337d0ce4574e56279040ef4c4dfb5f1ab0da14c6940b2436c091f9f1b0ef0aa99780978a019940341da30e9b00c9334bb3a02b7ad",
            "b8b2484ed0e495eefeec24b2a71099ef3b7dec54b3e51211867a499591a7ad1be8776acae9710dcc0f09cf3eb17771de36e1a27cd26cbd1598a81bad",
            "b8acaa12613ffb5619430a48db95a3dcd69586400e6de85d9ff249537dfc7352a92c3d86e1eb14f66ed75e79431a4df12a7ffbddfaab6fa3d7ab91ad",
        ].map(decodeHex)
    }

    func decodeHex(_ value: String) throws -> Data {
        guard value.count.isMultiple(of: 2) else {
            throw FixtureError.invalidHex
        }
        var bytes = Data()
        bytes.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index ..< next], radix: 16) else {
                throw FixtureError.invalidHex
            }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    func bundleBytes(at bundleURL: URL) throws -> [String: Data] {
        let rootPath = bundleURL.standardizedFileURL.path
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: bundleURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ))
        var snapshot: [String: Data] = [:]
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let relativePath = String(fileURL.standardizedFileURL.path.dropFirst(rootPath.count + 1))
            snapshot[relativePath] = try Data(contentsOf: fileURL)
        }
        return snapshot
    }

    func resetRetainedArtifacts() throws {
        let directory = acceptanceDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in [
            "synthetic-e2e.pendantcapture",
            "synthetic-e2e.ogg",
            "synthetic-e2e.wav",
        ] {
            let artifact = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: artifact.path) {
                try FileManager.default.removeItem(at: artifact)
            }
        }
    }

    func retainArtifacts(bundle: URL, ogg: URL, wav: URL?) throws {
        let destinationBundle = acceptanceDirectory.appendingPathComponent(
            "synthetic-e2e.pendantcapture",
            isDirectory: true
        )
        try FileManager.default.copyItem(at: bundle, to: destinationBundle)
        try FileManager.default.copyItem(
            at: ogg,
            to: acceptanceDirectory.appendingPathComponent("synthetic-e2e.ogg")
        )
        if let wav {
            try FileManager.default.copyItem(
                at: wav,
                to: acceptanceDirectory.appendingPathComponent("synthetic-e2e.wav")
            )
        }
    }

    var acceptanceDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/acceptance", isDirectory: true)
    }
}

private enum FixtureError: Error {
    case invalidHex
    case missingExportOutput
}

private struct FixtureOutputProcessRunner: ProcessRunning, Sendable {
    func run(executableURL _: URL, arguments: [String]) throws -> ProcessRunResult {
        guard let outputPath = arguments.last else {
            throw FixtureError.missingExportOutput
        }
        try Data("RIFF synthetic duration probe".utf8).write(
            to: URL(fileURLWithPath: outputPath)
        )
        return ProcessRunResult(exitCode: 0)
    }
}

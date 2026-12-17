import Foundation
@testable import PendantCapture
import PendantProtocol
import TestSupport
import XCTest

final class VerifiedPendantCleanupTests: XCTestCase {
    private let peripheralIdentifier = UUID(
        uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"
    )!

    func testAuthorizesExactCleanContiguousCaptureAndReextractsOrderedSources() async throws {
        let directory = try TemporaryDirectory()
        let state = cleanupStorageState()
        let bundleURL = try await cleanupBundle(
            in: directory,
            state: .clean,
            pages: [
                cleanupPage(index: 10, didStartRecording: true),
                cleanupPage(index: 11),
                cleanupPage(index: 12, didStopRecording: true),
            ]
        )

        let authorization = try BundleVerifier().verifiedPendantCleanupAuthorization(
            bundleURL,
            originalStorageState: state,
            expectedOrderedSourceKeys: try currentSourceKeys(in: bundleURL)
        )

        XCTAssertEqual(authorization.peripheralIdentifier, peripheralIdentifier)
        XCTAssertEqual(authorization.originalStorageState, state)
        XCTAssertEqual(authorization.resolvedPageRange.firstPage, 10)
        XCTAssertEqual(authorization.resolvedPageRange.lastPage, 12)
        XCTAssertEqual(authorization.resolvedPageRange.count, 3)
        XCTAssertEqual(authorization.orderedSourceKeys.count, 1)
        XCTAssertEqual(authorization.orderedSourceKeys.first?.count, 64)
        XCTAssertEqual(Set(authorization.orderedSourceKeys).count, 1)
    }

    func testAuthorizesEmptySourcesOnlyWhenCaptureHasZeroOpusPackets() async throws {
        let diagnosticDirectory = try TemporaryDirectory()
        let diagnosticOnly = try await cleanupBundle(
            in: diagnosticDirectory,
            state: .clean,
            pages: [cleanupPage(index: 10, frames: [])]
        )
        let storageState = StorageState(
            oldestFlashPage: 10,
            newestFlashPage: 10,
            currentStorageSession: 7,
            freeCapturePages: 99,
            totalCapturePages: 100
        )

        let authorization = try BundleVerifier().verifiedPendantCleanupAuthorization(
            diagnosticOnly,
            originalStorageState: storageState,
            expectedOrderedSourceKeys: []
        )

        XCTAssertTrue(authorization.orderedSourceKeys.isEmpty)

        let opusDirectory = try TemporaryDirectory()
        let opusWithoutSources = try await cleanupBundle(
            in: opusDirectory,
            state: .clean,
            pages: [cleanupPage(index: 10, didStartRecording: true)]
        )
        XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
            opusWithoutSources,
            originalStorageState: storageState,
            expectedOrderedSourceKeys: []
        )) { error in
            XCTAssertEqual(
                error as? VerifiedPendantCleanupAuthorizationError,
                .emptySourceKeysWithOpusPackets
            )
        }
    }

    func testRejectsInterruptedWarningBearingAndIdentityMissingCaptures() async throws {
        let state = cleanupStorageState()

        let interruptedDirectory = try TemporaryDirectory()
        let interrupted = try await cleanupBundle(
            in: interruptedDirectory,
            state: .interrupted,
            pages: [
                cleanupPage(index: 10, didStartRecording: true),
                cleanupPage(index: 11),
                cleanupPage(index: 12, didStopRecording: true),
            ]
        )
        XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
            interrupted,
            originalStorageState: state,
            expectedOrderedSourceKeys: []
        )) { error in
            XCTAssertEqual(
                error as? VerifiedPendantCleanupAuthorizationError,
                .captureNotClean(.interrupted)
            )
        }

        let warningDirectory = try TemporaryDirectory()
        let warningBearing = try await cleanupBundle(
            in: warningDirectory,
            state: .clean,
            pages: [
                cleanupPage(index: 10, didStartRecording: true),
                cleanupPage(index: 11),
                cleanupPage(index: 12, didStopRecording: true),
            ]
        )
        try rewriteCleanupManifest(in: warningBearing) { manifest in
            copyCleanupManifest(
                manifest,
                warnings: [CaptureWarning(code: "fixture_warning", message: "warning")]
            )
        }
        XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
            warningBearing,
            originalStorageState: state,
            expectedOrderedSourceKeys: []
        )) { error in
            XCTAssertEqual(
                error as? VerifiedPendantCleanupAuthorizationError,
                .captureHasWarnings
            )
        }

        let missingIdentityDirectory = try TemporaryDirectory()
        let missingIdentity = try await cleanupBundle(
            in: missingIdentityDirectory,
            state: .clean,
            peripheralIdentifier: nil,
            pages: [
                cleanupPage(index: 10, didStartRecording: true),
                cleanupPage(index: 11),
                cleanupPage(index: 12, didStopRecording: true),
            ]
        )
        XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
            missingIdentity,
            originalStorageState: state,
            expectedOrderedSourceKeys: []
        )) { error in
            XCTAssertEqual(
                error as? VerifiedPendantCleanupAuthorizationError,
                .missingPeripheralIdentifier
            )
        }
    }

    func testRejectsStorageStateThatDoesNotResolveToExactCapturedRange() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await cleanupBundle(
            in: directory,
            state: .clean,
            pages: [
                cleanupPage(index: 10, didStartRecording: true),
                cleanupPage(index: 11),
                cleanupPage(index: 12, didStopRecording: true),
            ]
        )
        let mismatches = [
            StorageState(
                oldestFlashPage: 10,
                newestFlashPage: 13,
                currentStorageSession: 7,
                freeCapturePages: 97,
                totalCapturePages: 100
            ),
            StorageState(
                oldestFlashPage: 10,
                newestFlashPage: 12,
                currentStorageSession: 7,
                freeCapturePages: 197,
                totalCapturePages: 200
            ),
            StorageState(
                oldestFlashPage: 9,
                newestFlashPage: 12,
                currentStorageSession: 7,
                freeCapturePages: 96,
                totalCapturePages: 100
            ),
            StorageState(
                oldestFlashPage: 10,
                newestFlashPage: 12,
                currentStorageSession: 8,
                freeCapturePages: 97,
                totalCapturePages: 100
            ),
            StorageState(
                oldestFlashPage: 10,
                newestFlashPage: 11,
                currentStorageSession: 7,
                freeCapturePages: 98,
                totalCapturePages: 100
            ),
        ]

        for mismatch in mismatches {
            XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
                bundleURL,
                originalStorageState: mismatch,
                expectedOrderedSourceKeys: []
            )) { error in
                XCTAssertEqual(
                    error as? VerifiedPendantCleanupAuthorizationError,
                    .storageEvidenceMismatch
                )
            }
        }
    }

    func testRejectsInvalidEmptyAndGappedRanges() async throws {
        let invalidDirectory = try TemporaryDirectory()
        let invalid = try await cleanupBundle(
            in: invalidDirectory,
            state: .clean,
            pages: [cleanupPage(index: 10)]
        )
        XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
            invalid,
            originalStorageState: StorageState(
                oldestFlashPage: 10,
                newestFlashPage: 10,
                currentStorageSession: 7,
                freeCapturePages: 101,
                totalCapturePages: 100
            ),
            expectedOrderedSourceKeys: []
        )) { error in
            XCTAssertEqual(
                error as? VerifiedPendantCleanupAuthorizationError,
                .invalidOriginalStorageState
            )
        }

        XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
            invalid,
            originalStorageState: StorageState(
                oldestFlashPage: 10,
                newestFlashPage: 10,
                currentStorageSession: 7,
                freeCapturePages: 100,
                totalCapturePages: 100
            ),
            expectedOrderedSourceKeys: []
        )) { error in
            XCTAssertEqual(
                error as? VerifiedPendantCleanupAuthorizationError,
                .emptyPageRange
            )
        }

        let gappedDirectory = try TemporaryDirectory()
        let gapped = try await cleanupBundle(
            in: gappedDirectory,
            state: .clean,
            pages: [
                cleanupPage(index: 10, didStartRecording: true),
                cleanupPage(index: 12, didStopRecording: true),
            ]
        )
        XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
            gapped,
            originalStorageState: cleanupStorageState(),
            expectedOrderedSourceKeys: []
        ))
    }

    func testAuthorizesExactLegacyAndCurrentReceiptEvidenceWithAuditGrouping() async throws {
        let directory = try TemporaryDirectory()
        let pages = try nineChunkThreePhysicalSessionPages()
        let bundleURL = try await cleanupBundle(in: directory, state: .clean, pages: pages)
        let storageState = cleanupStorageState(lastPage: 18)

        let legacy = try BundleVerifier().verifiedPendantCleanupAuthorization(
            bundleURL,
            originalStorageState: storageState,
            expectedOrderedSourceKeys: Self.legacyNineSourceKeys
        )
        let current = try BundleVerifier().verifiedPendantCleanupAuthorization(
            bundleURL,
            originalStorageState: storageState,
            expectedOrderedSourceKeys: Self.currentThreeSourceKeys
        )

        XCTAssertEqual(legacy.peripheralIdentifier, peripheralIdentifier)
        XCTAssertEqual(legacy.originalStorageState, storageState)
        XCTAssertEqual(legacy.resolvedPageRange.firstPage, 10)
        XCTAssertEqual(legacy.resolvedPageRange.lastPage, 18)
        XCTAssertEqual(legacy.resolvedPageRange.count, 9)
        XCTAssertEqual(legacy.receiptGroupingVersion, .completedVADChunksV1)
        XCTAssertEqual(legacy.orderedSourceKeys, Self.legacyNineSourceKeys)
        XCTAssertEqual(legacy.currentOrderedSourceKeys, Self.currentThreeSourceKeys)
        XCTAssertEqual(current.receiptGroupingVersion, .physicalSessionsV2)
        XCTAssertEqual(current.orderedSourceKeys, Self.currentThreeSourceKeys)
        XCTAssertEqual(current.currentOrderedSourceKeys, Self.currentThreeSourceKeys)
    }

    func testRejectsChangedReorderedMissingAdditionalDuplicateAndForeignReceiptKeys() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await cleanupBundle(
            in: directory,
            state: .clean,
            pages: try nineChunkThreePhysicalSessionPages()
        )
        let storageState = cleanupStorageState(lastPage: 18)
        var changed = Self.legacyNineSourceKeys
        changed[4] = String(repeating: "0", count: 64)
        var reordered = Self.legacyNineSourceKeys
        reordered.swapAt(0, 1)
        var additional = Self.legacyNineSourceKeys
        additional.append(String(repeating: "f", count: 64))
        var duplicate = Self.legacyNineSourceKeys
        duplicate[4] = duplicate[3]
        let invalidLists = [
            changed,
            reordered,
            Array(Self.legacyNineSourceKeys.dropLast()),
            additional,
            duplicate,
            [String(repeating: "a", count: 64)],
        ]

        for invalid in invalidLists {
            XCTAssertThrowsError(try BundleVerifier().verifiedPendantCleanupAuthorization(
                bundleURL,
                originalStorageState: storageState,
                expectedOrderedSourceKeys: invalid
            )) { error in
                XCTAssertEqual(
                    error as? RecordingSessionExtractionError,
                    .sourceKeyEvidenceMismatch
                )
            }
        }
    }

    private func cleanupStorageState(lastPage: Int = 12) -> StorageState {
        let count = lastPage - 10 + 1
        return StorageState(
            oldestFlashPage: 10,
            newestFlashPage: lastPage,
            currentStorageSession: 7,
            freeCapturePages: 100 - count,
            totalCapturePages: 100
        )
    }

    private func currentSourceKeys(in bundleURL: URL) throws -> [String] {
        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
        return try RecordingSessionExtractor().extract(capture).map(\.sourceKey)
    }

    private func cleanupBundle(
        in directory: TemporaryDirectory,
        state: CaptureCompletionState,
        peripheralIdentifier: UUID? = UUID(
            uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"
        ),
        pages: [FlashPage]
    ) async throws -> URL {
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: CaptureMetadata(
                applicationBuild: "cleanup-tests",
                platformVersion: "tests",
                peripheralIdentifier: peripheralIdentifier,
                expectedOldestPage: pages.first?.index,
                expectedStorageSession: 7,
                protocolAssumptions: ["synthetic cleanup fixture"]
            )
        )
        if let firstPage = pages.first?.index, let lastPage = pages.last?.index {
            let pageCount = lastPage - firstPage + 1
            let storageState = StorageState(
                oldestFlashPage: firstPage,
                newestFlashPage: lastPage,
                currentStorageSession: 7,
                freeCapturePages: 100 - pageCount,
                totalCapturePages: 100
            )
            try await writer.appendBLE(BLEJournalEvent(
                sequence: 0,
                kind: .notification,
                monotonicNanoseconds: 1,
                wallMilliseconds: 1,
                peripheralIdentifier: peripheralIdentifier,
                characteristicUUID: PendantUUIDs.rx,
                payload: cleanupStorageNotification(storageState)
            ))
        }
        for page in pages {
            _ = try await writer.persistFlashPage(page)
        }
        _ = try await writer.close(state)
        return writer.bundleURL
    }

    private func cleanupStorageNotification(_ state: StorageState) throws -> Data {
        var storage = WireWriter()
        try storage.appendVarint(fieldNumber: 1, value: UInt64(state.oldestFlashPage))
        try storage.appendVarint(fieldNumber: 2, value: UInt64(state.newestFlashPage))
        try storage.appendVarint(fieldNumber: 3, value: UInt64(state.currentStorageSession))
        try storage.appendVarint(fieldNumber: 4, value: UInt64(state.freeCapturePages))
        try storage.appendVarint(fieldNumber: 5, value: UInt64(state.totalCapturePages))
        var deviceStatus = WireWriter()
        try deviceStatus.appendBytes(fieldNumber: 5, value: storage.data)
        var payload = WireWriter()
        try payload.appendBytes(fieldNumber: 5, value: deviceStatus.data)
        return FixtureBuilder.notification(BLEFragment(
            messageIndex: 1,
            sequence: 0,
            fragmentCount: 1,
            payload: payload.data
        ))
    }

    private func cleanupPage(
        index: Int,
        frames: [Data] = [FixtureBuilder.opusFrame(fill: 0x44)],
        didStartRecording: Bool = false,
        didStopRecording: Bool = false
    ) -> FlashPage {
        let timestamp = UInt64(index) * 20
        let rawData = FixtureBuilder.flashPage(
            timestampMilliseconds: timestamp,
            audioContainers: frames.isEmpty ? nil : [FixtureBuilder.frameContainer(frames)],
            didStartRecording: didStartRecording,
            didStopRecording: didStopRecording
        )
        return FlashPage(
            index: index,
            session: 7,
            sequence: index,
            timestampMilliseconds: Int64(timestamp),
            markers: SessionMarkers(
                didStartRecording: didStartRecording,
                didStopRecording: didStopRecording
            ),
            rawData: rawData,
            opusFrames: frames,
            classification: frames.isEmpty ? .diagnostic : .audio
        )
    }

    private func nineChunkThreePhysicalSessionPages() throws -> [FlashPage] {
        try [
            physicalCleanupPage(
                index: 10,
                frames: [1, 2],
                toggleOrdinal: 17,
                toggleTimestampMilliseconds: 1_700_000_010_000
            ),
            physicalCleanupPage(index: 11, frames: [3, 4]),
            physicalCleanupPage(index: 12, frames: [5, 6], toggleOrdinal: 18),
            physicalCleanupPage(
                index: 13,
                frames: [7, 8],
                toggleOrdinal: 19,
                toggleTimestampMilliseconds: 1_700_000_013_000
            ),
            physicalCleanupPage(index: 14, frames: [9, 10]),
            physicalCleanupPage(index: 15, frames: [11, 12], toggleOrdinal: 20),
            physicalCleanupPage(
                index: 16,
                frames: [13, 14],
                toggleOrdinal: 21,
                toggleTimestampMilliseconds: 1_700_000_016_000
            ),
            physicalCleanupPage(index: 17, frames: [15, 16]),
            physicalCleanupPage(index: 18, frames: [17, 18], toggleOrdinal: 22),
        ]
    }

    private func physicalCleanupPage(
        index: Int,
        frames bytes: [UInt8],
        toggleOrdinal: UInt64? = nil,
        toggleTimestampMilliseconds: UInt64? = nil
    ) throws -> FlashPage {
        var page = WireWriter()
        try page.appendVarint(fieldNumber: 1, value: UInt64(1_700_000_000_000 + index * 1000))
        try page.appendVarint(fieldNumber: 2, value: 1)

        if let toggleOrdinal, !toggleOrdinal.isMultiple(of: 2) {
            try page.appendBytes(
                fieldNumber: 3,
                value: physicalToggleWrapper(
                    ordinal: toggleOrdinal,
                    timestampMilliseconds: toggleTimestampMilliseconds
                )
            )
        }

        if let toggleOrdinal,
           toggleOrdinal.isMultiple(of: 2),
           let trailingByte = bytes.last {
            var audio = WireWriter()
            try audio.appendVarint(fieldNumber: 8, value: 1)
            for byte in bytes.dropLast() {
                try audio.appendBytes(
                    fieldNumber: 4,
                    value: FixtureBuilder.opusFrame(toc: 0xB8, fill: byte)
                )
            }
            var wrapper = WireWriter()
            try wrapper.appendVarint(fieldNumber: 1, value: 1)
            try wrapper.appendBytes(fieldNumber: 2, value: audio.data)
            try page.appendBytes(fieldNumber: 3, value: wrapper.data)
            try page.appendBytes(
                fieldNumber: 3,
                value: physicalToggleWrapper(
                    ordinal: toggleOrdinal,
                    timestampMilliseconds: toggleTimestampMilliseconds
                )
            )

            var trailingAudio = WireWriter()
            try trailingAudio.appendBytes(
                fieldNumber: 4,
                value: FixtureBuilder.opusFrame(toc: 0xB8, fill: trailingByte)
            )
            try trailingAudio.appendVarint(fieldNumber: 9, value: 1)
            var trailingWrapper = WireWriter()
            try trailingWrapper.appendVarint(fieldNumber: 1, value: 2)
            try trailingWrapper.appendBytes(fieldNumber: 2, value: trailingAudio.data)
            try page.appendBytes(fieldNumber: 3, value: trailingWrapper.data)
        } else {
            var audio = WireWriter()
            try audio.appendVarint(fieldNumber: 8, value: 1)
            for byte in bytes {
                try audio.appendBytes(
                    fieldNumber: 4,
                    value: FixtureBuilder.opusFrame(toc: 0xB8, fill: byte)
                )
            }
            try audio.appendVarint(fieldNumber: 9, value: 1)
            var wrapper = WireWriter()
            try wrapper.appendVarint(fieldNumber: 1, value: 1)
            try wrapper.appendBytes(fieldNumber: 2, value: audio.data)
            try page.appendBytes(fieldNumber: 3, value: wrapper.data)
        }

        return try PendantPayloadDecoder.persistedFlashPage(
            from: page.data,
            index: index,
            session: 7,
            sequence: index,
            profile: .nonDestructiveImport
        )
    }

    private func physicalToggleWrapper(
        ordinal: UInt64,
        timestampMilliseconds: UInt64?
    ) throws -> Data {
        var toggle = WireWriter()
        try toggle.appendVarint(fieldNumber: 1, value: 2)
        try toggle.appendVarint(fieldNumber: 2, value: 1)
        try toggle.appendVarint(fieldNumber: 3, value: 2)
        try toggle.appendVarint(fieldNumber: 4, value: ordinal)
        try toggle.appendVarint(
            fieldNumber: 6,
            value: timestampMilliseconds ?? 1_000_000 + ordinal
        )
        try toggle.appendVarint(fieldNumber: 8, value: 800)

        var wrapper = WireWriter()
        try wrapper.appendVarint(fieldNumber: 1, value: ordinal)
        try wrapper.appendBytes(fieldNumber: 3, value: toggle.data)
        return wrapper.data
    }

    private static let legacyNineSourceKeys = [
        "9698b0522275dc4c556458104325054c49d237e36e586845b7f797cc9d8c7a38",
        "f640755e6232609c35a89559ce7f0a18366615268c769c0b9525eb4172921913",
        "919f11671106dc52ab5d0b20a24967c3e8794c4c7baf7f48495bf0f7269bdbaa",
        "0fbe516afa541ae870eab056db823b5db138d2949fe3cd66ae81294705cd7758",
        "02611940ecc00fe3ef369b7bc518e1208e94e433c792a70965eafa1d7e636433",
        "576c015f5183e29986c755d9750d5af18a4e3ebf0d7f15c85daa32c7bc5c437a",
        "60bf571105735d0d8e187db19fec1dbf2e9f5ca20782d13a3f5568b8c9794909",
        "b35bc4dcbd012877733b075c90d45cb9b98327a814c8867c2bfeb561469c706c",
        "4a84fb9d8820a318acb7e261354ca80e1c2276a8a7a313530a7313e667e5b1ae",
    ]

    private static let currentThreeSourceKeys = [
        "3508a2be7366a092691a8e0a1ed82d0281da91fd8b8c8e115c683e7fa64892d3",
        "95685c4ba47136e89509987fd0e2bf64a6a69fb9ce50fbef18550aec48308fc4",
        "4931ee42176a4da3c454f510fc1b4fbe968187a33546e3a1d901efaf8389c09e",
    ]
}

private func rewriteCleanupManifest(
    in bundleURL: URL,
    transform: (CaptureManifest) -> CaptureManifest
) throws {
    let manifestURL = bundleURL.appendingPathComponent(CaptureBundleFile.manifest.rawValue)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let manifest = try decoder.decode(CaptureManifest.self, from: Data(contentsOf: manifestURL))
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(transform(manifest)).write(to: manifestURL)
}

private func copyCleanupManifest(
    _ manifest: CaptureManifest,
    warnings: [CaptureWarning]
) -> CaptureManifest {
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
        warnings: warnings,
        counts: manifest.counts,
        files: manifest.files,
        digests: manifest.digests,
        parserVersion: manifest.parserVersion
    )
}

import Foundation
import PendantProtocol
import TestSupport
import XCTest
@testable import PendantCapture

final class VerifiedFlashCaptureTests: XCTestCase {
    func testReturnsClosedDurablePagesWithParsedBoundariesInPhysicalOrder() async throws {
        let directory = try TemporaryDirectory()
        let firstFrames = [
            FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x11),
            FixtureBuilder.opusFrame(toc: 0x78, fill: 0x22),
        ]
        let secondFrames = [FixtureBuilder.opusFrame(toc: 0xF8, fill: 0x33)]
        let first = importPage(
            index: 10,
            timestampMilliseconds: 1_000,
            frames: firstFrames,
            didStartSession: true,
            didStartRecording: true,
            includeKnownOpaqueSibling: true
        )
        let second = importPage(
            index: 11,
            timestampMilliseconds: 1_020,
            frames: secondFrames,
            didStopSession: true,
            didStopRecording: true
        )
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [first, second],
            state: .clean
        )

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)

        XCTAssertEqual(capture.manifest.completionState, .clean)
        XCTAssertEqual(capture.pages.map(\.key), [
            PageKey(session: 7, index: 10),
            PageKey(session: 7, index: 11),
        ])
        XCTAssertEqual(capture.pages.map(\.timestampMilliseconds), [1_000, 1_020])
        XCTAssertEqual(capture.pages.map(\.opusPackets), [firstFrames, secondFrames])
        XCTAssertEqual(capture.pages.map(\.boundaries), [
            [
                RecordingBoundary(kind: .startSession, frameOffset: 0),
                RecordingBoundary(kind: .startRecording, frameOffset: 2),
            ],
            [
                RecordingBoundary(kind: .stopSession, frameOffset: 0),
                RecordingBoundary(kind: .stopRecording, frameOffset: 1),
            ],
        ])
        XCTAssertEqual(capture.pages.map(\.rawPageDigest), [
            Digest.sha256(first.rawData),
            Digest.sha256(second.rawData),
        ])
    }

    func testLegacyPagesProduceEmptyOpaqueDiagnosticsSummary() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10), importPage(index: 11)],
            state: .clean
        )

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)

        XCTAssertEqual(capture.opaqueDiagnostics, .empty)
    }

    func testVerifiedCaptureEnrichesAndBoundsButtonEnvelopeEvidence() async throws {
        let directory = try TemporaryDirectory()
        var envelope = WireWriter()
        try envelope.appendVarint(fieldNumber: 1, value: 2)
        try envelope.appendBytes(
            fieldNumber: 99,
            value: Data(repeating: 0xA5, count: VerifiedButtonEnvelopeCandidate.maximumEnvelopeHexByteCount)
        )
        var wrapperExtraFields = WireWriter()
        try wrapperExtraFields.appendBytes(fieldNumber: 3, value: envelope.data)
        let page = importPage(
            index: 10,
            frames: [],
            wrapperExtraFields: wrapperExtraFields.data
        )
        let bundleURL = try await closedBundle(in: directory, pages: [page], state: .clean)

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
        let candidate = try XCTUnwrap(capture.pages[0].buttonEnvelopeCandidates.first)

        XCTAssertEqual(candidate.pageKey, PageKey(session: 7, index: 10))
        XCTAssertEqual(candidate.pageIndex, 10)
        XCTAssertEqual(candidate.storageSession, 7)
        XCTAssertEqual(candidate.pageDigest, Digest.sha256(page.rawData))
        XCTAssertEqual(candidate.envelopeDigest, Digest.sha256(envelope.data))
        XCTAssertEqual(candidate.wrapperOrdinal, 0)
        XCTAssertEqual(candidate.frameOffset, 0)
        XCTAssertEqual(candidate.scalars, [
            .init(fieldNumber: 1, wireType: 0, unsignedValue: 2),
        ])
        XCTAssertEqual(
            candidate.envelopeHex,
            Data(envelope.data.prefix(VerifiedButtonEnvelopeCandidate.maximumEnvelopeHexByteCount)).hexString
        )
        XCTAssertTrue(candidate.isEnvelopeHexTruncated)
        XCTAssertEqual(candidate.envelopeHex.count, VerifiedButtonEnvelopeCandidate.maximumEnvelopeHexByteCount * 2)
    }

    func testButtonEvidenceReportSerializesBoundedVerifiedCandidateWithoutAudioBytes() async throws {
        let directory = try TemporaryDirectory()
        var envelope = WireWriter()
        try envelope.appendVarint(fieldNumber: 1, value: 2)
        try envelope.appendBytes(
            fieldNumber: 99,
            value: Data(repeating: 0xA5, count: VerifiedButtonEnvelopeCandidate.maximumEnvelopeHexByteCount)
        )
        var wrapperExtraFields = WireWriter()
        try wrapperExtraFields.appendBytes(fieldNumber: 3, value: envelope.data)
        let adjacentAudio = FixtureBuilder.opusFrame(toc: 0x78, fill: 0xD4)
        let page = importPage(
            index: 10,
            frames: [adjacentAudio],
            wrapperExtraFields: wrapperExtraFields.data
        )
        let bundleURL = try await closedBundle(in: directory, pages: [page], state: .clean)

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)
        let report = VerifiedButtonEvidenceReport(capture: capture)
        let data = try JSONEncoder().encode(report)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let candidates = try XCTUnwrap(object["candidates"] as? [[String: Any]])
        guard let candidate = candidates.first else {
            return XCTFail("the verified capture should produce one button-envelope candidate")
        }

        XCTAssertEqual(object["captureID"] as? String, capture.manifest.captureID.uuidString)
        XCTAssertEqual(object["completionState"] as? String, "clean")
        XCTAssertEqual(candidate["pageIndex"] as? Int, 10)
        XCTAssertEqual(candidate["storageSession"] as? Int, 7)
        XCTAssertEqual(candidate["wrapperOrdinal"] as? Int, 0)
        XCTAssertEqual(candidate["frameOffset"] as? Int, 0)
        XCTAssertEqual(candidate["pageDigest"] as? String, Digest.sha256(page.rawData).hexString)
        XCTAssertEqual(candidate["envelopeDigest"] as? String, Digest.sha256(envelope.data).hexString)
        XCTAssertEqual(
            candidate["envelopeHex"] as? String,
            Data(envelope.data.prefix(VerifiedButtonEnvelopeCandidate.maximumEnvelopeHexByteCount)).hexString
        )
        XCTAssertEqual(candidate["isEnvelopeHexTruncated"] as? Bool, true)
        let scalar = try XCTUnwrap((candidate["scalars"] as? [[String: Any]])?.first)
        XCTAssertEqual(scalar["fieldNumber"] as? Int, 1)
        XCTAssertEqual(scalar["wireType"] as? Int, 0)
        XCTAssertEqual(scalar["unsignedValue"] as? Int, 2)
        XCTAssertFalse(
            String(decoding: data, as: UTF8.self).contains(adjacentAudio.hexString),
            "the evidence report must not include adjacent audio bytes"
        )
    }

    func testVerifiedCaptureRetainsMalformedButtonEnvelopeWithoutBlockingAudioImport() async throws {
        let directory = try TemporaryDirectory()
        let malformedRawEnvelope = Data([0x08])
        var wrapperExtraFields = WireWriter()
        try wrapperExtraFields.appendBytes(fieldNumber: 3, value: malformedRawEnvelope)
        let frame = FixtureBuilder.opusFrame(toc: 0x78, fill: 0x6C)
        let page = importPage(
            index: 10,
            frames: [frame],
            didStartSession: true,
            didStartRecording: true,
            wrapperExtraFields: wrapperExtraFields.data
        )
        let bundleURL = try await closedBundle(in: directory, pages: [page], state: .clean)

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)

        XCTAssertEqual(capture.pages[0].opusPackets, [frame])
        XCTAssertEqual(capture.pages[0].boundaries, [
            RecordingBoundary(kind: .startSession, frameOffset: 0),
            RecordingBoundary(kind: .startRecording, frameOffset: 1),
        ])
        XCTAssertEqual(capture.pages[0].buttonEnvelopeCandidates, [
            VerifiedButtonEnvelopeCandidate(
                pageKey: PageKey(session: 7, index: 10),
                pageDigest: Digest.sha256(page.rawData),
                candidate: PendantButtonEnvelopeCandidate(
                    wrapperOrdinal: 0,
                    frameOffset: 0,
                    scalars: [],
                    rawEnvelope: malformedRawEnvelope
                )
            ),
        ])
    }

    func testReplaysAndAggregatesOpaqueDiagnosticsFromVerifiedRawPages() async throws {
        let directory = try TemporaryDirectory()
        var diagnosticOpaqueFields = WireWriter()
        try diagnosticOpaqueFields.appendBytes(fieldNumber: 10, value: Data([0xAA]))
        try diagnosticOpaqueFields.appendFixed32(
            fieldNumber: 77,
            value: Data(repeating: 0xBB, count: 4)
        )
        var mixedOpaqueFields = WireWriter()
        try mixedOpaqueFields.appendBytes(fieldNumber: 10, value: Data([0xCC, 0xDD]))
        let pages = [
            importPage(
                index: 10,
                frames: [],
                wrapperExtraFields: diagnosticOpaqueFields.data
            ),
            importPage(index: 11, wrapperExtraFields: mixedOpaqueFields.data),
            importPage(index: 12),
        ]
        let bundleURL = try await closedBundle(
            in: directory,
            pages: pages,
            state: .clean
        )

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)

        XCTAssertEqual(capture.pages[0].opaqueWrapperSiblings.count, 2)
        XCTAssertEqual(capture.pages[1].opaqueWrapperSiblings.count, 1)
        XCTAssertEqual(capture.pages[2].opaqueWrapperSiblings, [])
        XCTAssertEqual(capture.pages.map(\.rawPageDigest), pages.map { Digest.sha256($0.rawData) })
        XCTAssertEqual(capture.opaqueDiagnostics.pageCount, 2)
        XCTAssertEqual(capture.opaqueDiagnostics.recordCount, 3)
        XCTAssertEqual(
            capture.opaqueDiagnostics.signatures,
            [
                .init(fieldNumber: 10, wireType: 2, occurrenceCount: 2),
                .init(fieldNumber: 77, wireType: 5, occurrenceCount: 1),
            ]
        )
    }

    func testOpaqueDiagnosticSignaturesSortByWireTypeWithinFieldNumber() async throws {
        let directory = try TemporaryDirectory()
        var opaqueFields = WireWriter()
        try opaqueFields.appendFixed32(
            fieldNumber: 77,
            value: Data(repeating: 0xAA, count: 4)
        )
        try opaqueFields.appendBytes(fieldNumber: 77, value: Data([0xBB]))
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10, frames: [], wrapperExtraFields: opaqueFields.data)],
            state: .clean
        )

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)

        XCTAssertEqual(capture.opaqueDiagnostics.signatures, [
            .init(fieldNumber: 77, wireType: 2, occurrenceCount: 1),
            .init(fieldNumber: 77, wireType: 5, occurrenceCount: 1),
        ])
    }

    func testTamperedOpaquePageStillFailsBaseBundleVerification() async throws {
        let directory = try TemporaryDirectory()
        var opaqueFields = WireWriter()
        try opaqueFields.appendBytes(fieldNumber: 10, value: Data([0xAA]))
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10, frames: [], wrapperExtraFields: opaqueFields.data)],
            state: .clean
        )
        let pagesURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        var bytes = try Data(contentsOf: pagesURL)
        bytes[bytes.index(before: bytes.endIndex)] ^= 0x01
        try bytes.write(to: pagesURL)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertFalse(report.isValid)
        XCTAssertThrowsError(try BundleVerifier().verifiedFlashCapture(bundleURL))
    }

    func testBaseVerifierRejectsDuplicatePersistedPageRecordBeforeReplay() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10)],
            state: .interrupted
        )
        let pagesURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        let bytes = try Data(contentsOf: pagesURL)
        let record = try BinaryRecordCodec.decode(bytes)
        let duplicate = Data(bytes[record.offset ..< record.nextOffset])
        try append(duplicate, to: pagesURL)
        try rewriteManifest(in: bundleURL) { manifest in
            copyManifest(
                manifest,
                counts: CaptureCounts(
                    notifications: manifest.counts.notifications,
                    writes: manifest.counts.writes,
                    opusFrames: manifest.counts.opusFrames,
                    flashPages: manifest.counts.flashPages + 1,
                    events: manifest.counts.events
                ),
                files: increasingInventory(
                    manifest.files,
                    file: .flashPages,
                    byteCount: duplicate.count,
                    recordCount: 1
                )
            )
        }

        assertBaseVerifierRejectsInvalidLedger(bundleURL)
    }

    func testBaseVerifierRejectsFrameLedgerMismatchBeforeReplay() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10)],
            state: .interrupted
        )
        let framesURL = bundleURL.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        let scan = BinaryRecordCodec.scan(try Data(contentsOf: framesURL))
        let records = scan.records.map(\.record)
        let changed = records.enumerated().map { index, record in
            BinaryRecord(
                kind: record.kind,
                flags: record.flags,
                sequence: record.sequence,
                monotonicNanoseconds: record.monotonicNanoseconds,
                wallMilliseconds: record.wallMilliseconds,
                payload: index == 0 ? FixtureBuilder.opusFrame(fill: 0xEF) : record.payload
            )
        }
        try encodeBinaryRecords(changed).write(to: framesURL)

        assertBaseVerifierRejectsInvalidLedger(bundleURL)
    }

    func testBaseVerifierRejectsPageDigestMismatchBeforeReplay() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10)],
            state: .interrupted
        )
        let ledgerURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashLedger.rawValue)
        let records = try decodeLedger(try Data(contentsOf: ledgerURL))
        let wrongDigest = try XCTUnwrap(SHA256Digest(bytes: Data(repeating: 0xA5, count: 32)))
        let changed = records.map { record -> PageLedgerRecord in
            guard case .pageCommit(let commit) = record else { return record }
            return .pageCommit(PageCommit(
                key: commit.key,
                rawDigest: commit.rawDigest,
                pageDigest: wrongDigest,
                frameDigests: commit.frameDigests,
                isDurable: commit.isDurable
            ))
        }
        try encodeNDJSON(changed).write(to: ledgerURL)

        assertBaseVerifierRejectsInvalidLedger(bundleURL)
    }

    func testBaseVerifierRejectsSurplusPageDerivedFrameBeforeReplay() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10)],
            state: .interrupted
        )
        let framesURL = bundleURL.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        let frameData = try Data(contentsOf: framesURL)
        let frame = try BinaryRecordCodec.decode(frameData)
        let surplus = Data(frameData[frame.offset ..< frame.nextOffset])
        try append(surplus, to: framesURL)
        try rewriteManifest(in: bundleURL) { manifest in
            copyManifest(
                manifest,
                counts: CaptureCounts(
                    notifications: manifest.counts.notifications,
                    writes: manifest.counts.writes,
                    opusFrames: manifest.counts.opusFrames + 1,
                    flashPages: manifest.counts.flashPages,
                    events: manifest.counts.events
                ),
                files: increasingInventory(
                    manifest.files,
                    file: .audioFrames,
                    byteCount: surplus.count,
                    recordCount: 1
                )
            )
        }

        assertBaseVerifierRejectsInvalidLedger(bundleURL)
    }

    func testReplayRejectsPhysicalPageOrderWhenVerifierIsClean() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10, frames: []), importPage(index: 11, frames: [])],
            state: .interrupted
        )
        let pagesURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        let records = BinaryRecordCodec.scan(try Data(contentsOf: pagesURL)).records.map(\.record)
        try encodeBinaryRecords(Array(records.reversed())).write(to: pagesURL)

        assertVerifierCleanAndReplayRejects(bundleURL)
    }

    func testReplayRejectsCrossPageFrameOrderWhenVerifierIsClean() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10), importPage(index: 11)],
            state: .interrupted
        )
        let framesURL = bundleURL.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        let records = BinaryRecordCodec.scan(try Data(contentsOf: framesURL)).records.map(\.record)
        try encodeBinaryRecords(Array(records.reversed())).write(to: framesURL)

        assertVerifierCleanAndReplayRejects(bundleURL)
    }

    func testReplayRejectsParsedPacketDisagreementWhenVerifierIsClean() async throws {
        let directory = try TemporaryDirectory()
        let original = importPage(index: 10, frames: [FixtureBuilder.opusFrame(fill: 0x44)])
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [original],
            state: .interrupted
        )
        let changed = importPage(index: 10, frames: [FixtureBuilder.opusFrame(fill: 0x99)])
        try replaceRawPageAndLedger(
            in: bundleURL,
            index: 10,
            rawPage: changed.rawData
        )

        assertVerifierCleanAndReplayRejects(bundleURL)
    }

    func testReplayRejectsParsedTimestampDisagreementWhenVerifierIsClean() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10, timestampMilliseconds: 1_000)],
            state: .interrupted
        )
        let changed = importPage(index: 10, timestampMilliseconds: 1_001)
        try replaceRawPageAndLedger(
            in: bundleURL,
            index: 10,
            rawPage: changed.rawData
        )

        assertVerifierCleanAndReplayRejects(bundleURL)
    }

    func testRejectsOpenManifestEvenWhenVerifierHasNoIssues() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: importMetadata(expectedOldestPage: 10)
        )
        _ = try await writer.persistFlashPage(importPage(index: 10))

        let report = BundleVerifier().verify(writer.bundleURL)
        XCTAssertTrue(report.issues.isEmpty, "\(report.issues)")
        XCTAssertThrowsError(try BundleVerifier().verifiedFlashCapture(writer.bundleURL))
    }

    func testRejectsWarningOnlyTruncatedBinaryTail() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [importPage(index: 10)],
            state: .interrupted
        )
        let pagesURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        let originalCount = try Data(contentsOf: pagesURL).count
        let tornRecord = BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: 11,
            monotonicNanoseconds: 0,
            wallMilliseconds: 1_020,
            payload: importPage(index: 11).rawData
        )).prefix(12)
        try append(Data(tornRecord), to: pagesURL)
        try rewriteManifest(in: bundleURL) { manifest in
            copyManifest(
                manifest,
                files: manifest.files.map { inventory in
                    inventory.path == CaptureBundleFile.flashPages.rawValue
                        ? CaptureFileInventory(
                            path: inventory.path,
                            byteCount: inventory.byteCount + UInt64(tornRecord.count),
                            recordCount: inventory.recordCount
                        )
                        : inventory
                }
            )
        }

        let report = BundleVerifier().verify(bundleURL)
        XCTAssertTrue(report.isValid, "\(report.issues)")
        XCTAssertTrue(report.issues.contains {
            $0.code == "truncated_tail"
                && $0.file == CaptureBundleFile.flashPages.rawValue
                && $0.offset == originalCount
                && $0.severity == .warning
        })
        XCTAssertThrowsError(try BundleVerifier().verifiedFlashCapture(bundleURL))
    }

    func testIncludesDiagnosticOnlyDurablePage() async throws {
        let directory = try TemporaryDirectory()
        let page = importPage(index: 10, frames: [])
        let bundleURL = try await closedBundle(
            in: directory,
            pages: [page],
            state: .clean
        )

        let capture = try BundleVerifier().verifiedFlashCapture(bundleURL)

        XCTAssertEqual(capture.pages.count, 1)
        XCTAssertEqual(capture.pages[0].key, PageKey(session: 7, index: 10))
        XCTAssertEqual(capture.pages[0].opusPackets, [])
        XCTAssertEqual(capture.pages[0].rawPageDigest, Digest.sha256(page.rawData))
    }

    func testReplayRejectsInvalidDiagnosticPageRootGrammarWhenVerifierIsClean() async throws {
        for (offset, testCase) in FixtureBuilder.invalidDiagnosticRootPages().enumerated() {
            let directory = try TemporaryDirectory()
            let index = 20 + offset
            let page = FlashPage(
                index: index,
                session: 7,
                sequence: index,
                timestampMilliseconds: testCase.wallMilliseconds,
                markers: SessionMarkers(),
                rawData: testCase.rawPage,
                opusFrames: [],
                classification: .diagnostic
            )
            let bundleURL = try await closedBundle(
                in: directory,
                pages: [page],
                state: .clean
            )

            let report = BundleVerifier().verify(bundleURL)
            XCTAssertTrue(report.issues.isEmpty, "\(testCase.name): \(report.issues)")
            XCTAssertThrowsError(
                try BundleVerifier().verifiedFlashCapture(bundleURL),
                testCase.name
            ) { error in
                guard case .unparseablePage(let key) = error as? VerifiedFlashCaptureError else {
                    return XCTFail("Unexpected replay error: \(error)")
                }
                XCTAssertEqual(key, PageKey(session: 7, index: index), testCase.name)
            }
        }
    }
}

private enum VerifiedFlashFixtureError: Error {
    case missingPage(Int)
    case mutationChangedInventoriedByteCount
}

private func assertBaseVerifierRejectsInvalidLedger(
    _ bundleURL: URL,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let report = BundleVerifier().verify(bundleURL)
    XCTAssertFalse(report.issues.isEmpty, file: file, line: line)
    XCTAssertTrue(
        report.issues.allSatisfy {
            $0.code == "invalid_ledger"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && $0.severity == .error
        },
        "Unexpected verifier issues: \(report.issues)",
        file: file,
        line: line
    )
}

private func assertVerifierCleanAndReplayRejects(
    _ bundleURL: URL,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let report = BundleVerifier().verify(bundleURL)
    XCTAssertTrue(report.issues.isEmpty, "\(report.issues)", file: file, line: line)
    XCTAssertThrowsError(
        try BundleVerifier().verifiedFlashCapture(bundleURL),
        file: file,
        line: line
    ) { error in
        guard case .inconsistentDurableReplay = error as? VerifiedFlashCaptureError else {
            return XCTFail("Unexpected replay error: \(error)", file: file, line: line)
        }
    }
}

private func replaceRawPageAndLedger(
    in bundleURL: URL,
    index: Int,
    rawPage: Data
) throws {
    let pagesURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
    let originalPageBytes = try Data(contentsOf: pagesURL)
    let scan = BinaryRecordCodec.scan(originalPageBytes)
    var replacementRecordData: Data?
    let changedRecords = scan.records.map { decoded -> BinaryRecord in
        guard decoded.record.sequence == UInt64(index) else { return decoded.record }
        let changed = BinaryRecord(
            kind: decoded.record.kind,
            flags: decoded.record.flags,
            sequence: decoded.record.sequence,
            monotonicNanoseconds: decoded.record.monotonicNanoseconds,
            wallMilliseconds: decoded.record.wallMilliseconds,
            payload: rawPage
        )
        replacementRecordData = BinaryRecordCodec.encode(changed)
        return changed
    }
    guard let replacementRecordData else {
        throw VerifiedFlashFixtureError.missingPage(index)
    }
    let changedPageBytes = encodeBinaryRecords(changedRecords)
    guard changedPageBytes.count == originalPageBytes.count else {
        throw VerifiedFlashFixtureError.mutationChangedInventoriedByteCount
    }

    let ledgerURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashLedger.rawValue)
    let originalLedgerBytes = try Data(contentsOf: ledgerURL)
    let changedLedger = try decodeLedger(originalLedgerBytes).map { record -> PageLedgerRecord in
        guard case .pageCommit(let commit) = record,
              commit.key.index == index else { return record }
        return .pageCommit(PageCommit(
            key: commit.key,
            rawDigest: Digest.sha256(rawPage),
            pageDigest: Digest.sha256(replacementRecordData),
            frameDigests: commit.frameDigests,
            isDurable: commit.isDurable
        ))
    }
    let changedLedgerBytes = try encodeNDJSON(changedLedger)
    guard changedLedgerBytes.count == originalLedgerBytes.count else {
        throw VerifiedFlashFixtureError.mutationChangedInventoriedByteCount
    }
    try changedPageBytes.write(to: pagesURL)
    try changedLedgerBytes.write(to: ledgerURL)
}

private func increasingInventory(
    _ files: [CaptureFileInventory],
    file: CaptureBundleFile,
    byteCount: Int,
    recordCount: UInt64
) -> [CaptureFileInventory] {
    files.map { inventory in
        guard inventory.path == file.rawValue else { return inventory }
        return CaptureFileInventory(
            path: inventory.path,
            byteCount: inventory.byteCount + UInt64(byteCount),
            recordCount: inventory.recordCount.map { $0 + recordCount }
        )
    }
}

private func closedBundle(
    in directory: TemporaryDirectory,
    pages: [FlashPage],
    state: CaptureCompletionState
) async throws -> URL {
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: importMetadata(expectedOldestPage: pages.first?.index)
    )
    for page in pages {
        _ = try await writer.persistFlashPage(page)
    }
    _ = try await writer.close(state)
    return writer.bundleURL
}

private func importMetadata(expectedOldestPage: Int?) -> CaptureMetadata {
    CaptureMetadata(
        applicationBuild: "verified-import-tests",
        platformVersion: "tests",
        peripheralIdentifier: UUID(
            uuidString: "11111111-2222-3333-4444-555555555555"
        )!,
        expectedOldestPage: expectedOldestPage,
        expectedStorageSession: 7,
        protocolAssumptions: ["synthetic import fixture"]
    )
}

private func importPage(
    index: Int,
    timestampMilliseconds: UInt64? = nil,
    frames: [Data] = [FixtureBuilder.opusFrame(fill: 0x44)],
    didStartSession: Bool = false,
    didStopSession: Bool = false,
    didStartRecording: Bool = false,
    didStopRecording: Bool = false,
    includeKnownOpaqueSibling: Bool = false,
    wrapperExtraFields: Data = Data()
) -> FlashPage {
    let timestamp = timestampMilliseconds ?? UInt64(index) * 20
    var wrapperExtraFields = wrapperExtraFields
    if includeKnownOpaqueSibling {
        var opaqueMetadata = WireWriter()
        try! opaqueMetadata.appendVarint(fieldNumber: 1, value: 42)
        var opaqueSibling = WireWriter()
        try! opaqueSibling.appendBytes(fieldNumber: 3, value: opaqueMetadata.data)
        wrapperExtraFields = opaqueSibling.data
    }
    let rawData = FixtureBuilder.flashPage(
        timestampMilliseconds: timestamp,
        audioContainers: frames.isEmpty ? nil : [FixtureBuilder.frameContainer(frames)],
        didStartSession: didStartSession,
        didStopSession: didStopSession,
        didStartRecording: didStartRecording,
        didStopRecording: didStopRecording,
        wrapperExtraFields: wrapperExtraFields
    )
    return FlashPage(
        index: index,
        session: 7,
        sequence: index,
        timestampMilliseconds: Int64(timestamp),
        markers: SessionMarkers(
            didStartSession: didStartSession,
            didStopSession: didStopSession,
            didStartRecording: didStartRecording,
            didStopRecording: didStopRecording
        ),
        rawData: rawData,
        opusFrames: frames,
        classification: frames.isEmpty ? .diagnostic : .audio
    )
}

private func decodeLedger(_ data: Data) throws -> [PageLedgerRecord] {
    try data.split(separator: 0x0A, omittingEmptySubsequences: true).map {
        try JSONDecoder().decode(PageLedgerRecord.self, from: Data($0))
    }
}

private func encodeNDJSON<T: Encodable>(_ values: [T]) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var data = Data()
    for value in values {
        data.append(try encoder.encode(value))
        data.append(0x0A)
    }
    return data
}

private func encodeBinaryRecords(_ records: [BinaryRecord]) -> Data {
    records.reduce(into: Data()) { bytes, record in
        bytes.append(BinaryRecordCodec.encode(record))
    }
}

private func append(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

private func rewriteManifest(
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

private func copyManifest(
    _ manifest: CaptureManifest,
    counts: CaptureCounts? = nil,
    files: [CaptureFileInventory]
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
        warnings: manifest.warnings,
        counts: counts ?? manifest.counts,
        files: files,
        digests: manifest.digests,
        parserVersion: manifest.parserVersion
    )
}

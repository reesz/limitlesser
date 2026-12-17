import Foundation
import PendantCapture
import PendantProtocol
import TestSupport
import XCTest

final class BundleVerifierTests: XCTestCase {
    func testCheckpointFingerprintCoversEveryFixedFileByteForByte() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)

        let fingerprint = try XCTUnwrap(
            BundleVerifier().verificationSnapshot(writer.bundleURL).acknowledgementFingerprint
        )

        XCTAssertEqual(Set(fingerprint.files.keys), Set(CaptureBundleFile.allCases))
        for file in CaptureBundleFile.allCases {
            let data = try Data(
                contentsOf: writer.bundleURL.appendingPathComponent(file.rawValue)
            )
            XCTAssertEqual(fingerprint.files[file]?.byteCount, UInt64(data.count), file.rawValue)
            XCTAssertEqual(fingerprint.files[file]?.sha256, Digest.sha256(data), file.rawValue)
        }
    }

    func testVerifierAndWriterRejectJournalIdentityThatConflictsWithBoundManifest() async throws {
        let directory = try TemporaryDirectory()
        let expectedID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let conflictingID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        try await writer.appendBLE(identityEvent(sequence: 0, peripheralIdentifier: expectedID))
        _ = try await writer.close(.interrupted)
        try encodeNDJSON([
            identityEvent(sequence: 0, peripheralIdentifier: conflictingID),
        ]).write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
        )

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "peripheral_identity_mismatch"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.severity == .error
        })
        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(
                error as? CaptureBundleError,
                .peripheralIdentityConflict(expected: expectedID, reported: conflictingID)
            )
        }
    }

    func testVerifierRejectsMultipleIdentitiesWhenManifestIsUnbound() async throws {
        let directory = try TemporaryDirectory()
        let firstID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let secondID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        _ = try await writer.close(.interrupted)
        try encodeNDJSON([
            identityEvent(sequence: 0, peripheralIdentifier: firstID),
            identityEvent(sequence: 1, peripheralIdentifier: secondID),
        ]).write(
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
        )
        try rewriteManifest(in: writer.bundleURL) { manifest in
            copyManifest(
                manifest,
                metadata: CaptureMetadata(
                    applicationBuild: manifest.metadata.applicationBuild,
                    platformVersion: manifest.metadata.platformVersion,
                    peripheralIdentifier: nil,
                    expectedOldestPage: manifest.metadata.expectedOldestPage,
                    expectedStorageSession: manifest.metadata.expectedStorageSession,
                    protocolAssumptions: manifest.metadata.protocolAssumptions
                )
            )
        }

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "multiple_peripheral_identities"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.severity == .error
        })
    }

    func testPreparedFlashDrainManifestReplaysOriginalAnchorAndStorageSession() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        try await writer.prepareFlashDrain(storageState: StorageState(
            oldestFlashPage: 1,
            newestFlashPage: 1,
            currentStorageSession: 7,
            freeCapturePages: 10,
            totalCapturePages: 100
        ))
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        _ = try await writer.close(.clean)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.isValid)
        XCTAssertEqual(report.manifest?.metadata.expectedOldestPage, 1)
        XCTAssertEqual(report.manifest?.metadata.expectedStorageSession, 7)
    }

    func testVerifierRejectsLedgerPageFromFutureConfiguredStorageSession() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        _ = try await writer.close(.interrupted)
        try rewriteManifest(in: writer.bundleURL) { manifest in
            copyManifest(
                manifest,
                metadata: CaptureMetadata(
                    applicationBuild: manifest.metadata.applicationBuild,
                    platformVersion: manifest.metadata.platformVersion,
                    expectedOldestPage: 1,
                    expectedStorageSession: 6,
                    protocolAssumptions: manifest.metadata.protocolAssumptions
                )
            )
        }

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertFalse(report.isValid)
        XCTAssertTrue(report.issues.contains {
            $0.code == "storage_session_mismatch"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && $0.severity == .error
        })
        XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
            XCTAssertEqual(error as? CaptureBundleError, .invalidLedger)
        }
    }

    func testVerifierAcceptsHistoricalPageSessionsUnderCurrentStorageAnchor() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        try await writer.prepareFlashDrain(storageState: StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 102,
            currentStorageSession: 7,
            freeCapturePages: 97,
            totalCapturePages: 100
        ))
        _ = try await writer.persistFlashPage(parseableFlashPage(index: 100, session: 6))
        _ = try await writer.persistFlashPage(parseableFlashPage(index: 101, session: 6))
        _ = try await writer.persistFlashPage(parseableFlashPage(index: 102, session: 7))
        _ = try await writer.close(.clean)

        let verifier = BundleVerifier()
        let report = verifier.verify(writer.bundleURL)
        XCTAssertTrue(report.isValid, "\(report.issues)")
        XCTAssertEqual(report.manifest?.metadata.expectedStorageSession, 7)
        let capture = try verifier.verifiedFlashCapture(writer.bundleURL)
        XCTAssertEqual(capture.pages.map(\.key), [
            PageKey(session: 6, index: 100),
            PageKey(session: 6, index: 101),
            PageKey(session: 7, index: 102),
        ])
    }

    func testVerifierRejectsMissingAndNegativePageSessionsUnderCurrentStorageAnchor() async throws {
        for invalidSession: Int? in [nil, -1] {
            let directory = try TemporaryDirectory()
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: fixtureMetadata(expectedOldestPage: 1)
            )
            _ = try await writer.persistFlashPage(
                parseableFlashPage(index: 1, session: invalidSession)
            )
            _ = try await writer.close(.interrupted)
            try rewriteManifest(in: writer.bundleURL) { manifest in
                copyManifest(
                    manifest,
                    metadata: CaptureMetadata(
                        applicationBuild: manifest.metadata.applicationBuild,
                        platformVersion: manifest.metadata.platformVersion,
                        expectedOldestPage: 1,
                        expectedStorageSession: 7,
                        protocolAssumptions: manifest.metadata.protocolAssumptions
                    )
                )
            }

            let report = BundleVerifier().verify(writer.bundleURL)
            XCTAssertTrue(report.issues.contains {
                $0.code == "storage_session_mismatch"
                    && $0.file == CaptureBundleFile.flashLedger.rawValue
                    && $0.severity == .error
            })
            XCTAssertThrowsError(try CaptureBundleWriter(reopening: writer.bundleURL)) { error in
                XCTAssertEqual(error as? CaptureBundleError, .invalidLedger)
            }
        }
    }

    func testMissingBundleIsClassifiedAsOperationalIOFailure() throws {
        let directory = try TemporaryDirectory()
        let missing = directory.url.appendingPathComponent(
            "missing.pendantcapture",
            isDirectory: true
        )

        let report = BundleVerifier().verify(missing)

        XCTAssertEqual(report.severity, .error)
        XCTAssertEqual(report.errorCategory, .operational)
        XCTAssertEqual(report.issues.map(\.category), [.operational])
        XCTAssertEqual(report.issues.map(\.code), ["bundle_io_error"])
    }

    func testVerificationReportCanonicalizesIssueOrder() {
        let issues = [
            VerificationIssue(code: "warning", message: "w", severity: .warning, file: "a", offset: 0),
            VerificationIssue(code: "z", message: "z", severity: .error, file: "z", offset: nil),
            VerificationIssue(code: "later", message: "l", severity: .error, file: "a", offset: 10),
            VerificationIssue(code: "earlier", message: "e", severity: .error, file: "a", offset: 2),
        ]

        let report = VerificationReport(manifest: nil, issues: issues)

        XCTAssertEqual(report.issues.map(\.code), ["earlier", "later", "z", "warning"])
    }

    func testCleanBundleVerifiesWithoutIssues() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBundle(in: directory, state: .clean)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertEqual(report.severity, .valid)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(report.manifest?.completionState, .clean)
    }

    func testVerifierRejectsEveryMismatchedPendantCodecUUID() async throws {
        let directory = try TemporaryDirectory()
        let invalidUUID = "00000000-0000-0000-0000-000000000000"
        let cases: [(name: String, codec: CaptureCodecFacts)] = [
            (
                "service UUID",
                CaptureCodecFacts(serviceUUID: invalidUUID)
            ),
            (
                "TX UUID",
                CaptureCodecFacts(txUUID: invalidUUID)
            ),
            (
                "RX UUID",
                CaptureCodecFacts(rxUUID: invalidUUID)
            ),
        ]

        for testCase in cases {
            let bundleURL = try await makeBundle(in: directory, state: .clean)
            try rewriteManifest(in: bundleURL) { manifest in
                copyManifest(manifest, codec: testCase.codec)
            }

            let report = BundleVerifier().verify(bundleURL)

            XCTAssertFalse(report.isValid, testCase.name)
            XCTAssertTrue(
                report.issues.contains {
                    $0.code == "unsupported_codec_facts"
                        && $0.file == CaptureBundleFile.manifest.rawValue
                        && $0.offset == 0
                        && $0.severity == .error
                },
                testCase.name
            )
        }
    }

    func testVerifierRejectsEveryRawBLECorrelationFactMismatch() async throws {
        let directory = try TemporaryDirectory()
        let streams: [(name: String, file: CaptureBundleFile)] = [
            ("notification", .notifications),
            ("write", .writes),
        ]
        let mutations: [(name: String, mutation: RawBLEFactMutation)] = [
            ("sequence", .sequence),
            ("monotonic timestamp", .monotonicNanoseconds),
            ("wall timestamp", .wallMilliseconds),
            ("payload", .payload),
        ]

        for stream in streams {
            for mutation in mutations {
                let bundleURL = try await makeBLECorrelationBundle(in: directory)
                let rawURL = bundleURL.appendingPathComponent(stream.file.rawValue)
                var records = try decodedBinaryRecords(at: rawURL)
                records[0] = mutation.mutation.mutating(records[0])
                try encodeBinaryRecords(records).write(to: rawURL)

                let report = BundleVerifier().verify(bundleURL)
                let context = "\(stream.name) \(mutation.name)"

                XCTAssertTrue(
                    report.issues.contains {
                        $0.code == "raw_ble_record_mismatch"
                            && $0.file == stream.file.rawValue
                            && $0.offset == 0
                            && $0.severity == .error
                    },
                    context
                )
            }
        }
    }

    func testVerifierAcceptsExactNotificationAndWriteRawProjections() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBLECorrelationBundle(in: directory)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertTrue(report.isValid)
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testVerifierRejectsMissingAndOrphanRawBLERecords() async throws {
        let directory = try TemporaryDirectory()
        let cases: [(
            name: String,
            file: CaptureBundleFile,
            expectedCode: String,
            mutation: RawBLECountMutation
        )] = [
            ("missing notification", .notifications, "missing_raw_ble_record", .missing),
            ("orphan notification", .notifications, "orphan_raw_ble_record", .orphan),
            ("missing write", .writes, "missing_raw_ble_record", .missing),
            ("orphan write", .writes, "orphan_raw_ble_record", .orphan),
        ]

        for testCase in cases {
            let bundleURL = try await makeBLECorrelationBundle(in: directory)
            let rawURL = bundleURL.appendingPathComponent(testCase.file.rawValue)
            var records = try decodedBinaryRecords(at: rawURL)
            try testCase.mutation.apply(to: &records)
            try encodeBinaryRecords(records).write(to: rawURL)

            let report = BundleVerifier().verify(bundleURL)

            XCTAssertTrue(
                report.issues.contains {
                    $0.code == testCase.expectedCode
                        && $0.file == testCase.file.rawValue
                        && $0.severity == .error
                },
                testCase.name
            )
        }
    }

    func testVerifierStillRejectsCompleteMismatchBeforeInterruptedRawTail() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBLECorrelationBundle(in: directory)
        let rawURL = bundleURL.appendingPathComponent(CaptureBundleFile.notifications.rawValue)
        var records = try decodedBinaryRecords(at: rawURL)
        records[0] = RawBLEFactMutation.payload.mutating(records[0])
        var bytes = encodeBinaryRecords(records)
        bytes.append(BinaryRecordCodec.encode(records[0]).prefix(12))
        try bytes.write(to: rawURL)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "raw_ble_record_mismatch"
                && $0.file == CaptureBundleFile.notifications.rawValue
                && $0.offset == 0
                && $0.severity == .error
        })
        XCTAssertTrue(report.issues.contains {
            $0.code == "truncated_tail"
                && $0.file == CaptureBundleFile.notifications.rawValue
                && $0.severity == .warning
        })
    }

    func testVerifierTreatsCompleteRawRecordBeyondInterruptedEventTailAsOrphan() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBLECorrelationBundle(in: directory)
        let event = correlationEvent(sequence: 4, kind: .notification, payload: Data([0x44]))
        let eventURL = bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
        try append(Data(try encodeNDJSON([event]).dropLast()), to: eventURL)
        let rawURL = bundleURL.appendingPathComponent(CaptureBundleFile.notifications.rawValue)
        try append(
            BinaryRecordCodec.encode(rawRecord(for: event, kind: .notification)),
            to: rawURL
        )

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "orphan_raw_ble_record"
                && $0.file == CaptureBundleFile.notifications.rawValue
                && $0.severity == .error
        })
        XCTAssertTrue(report.issues.contains {
            $0.code == "truncated_tail"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.severity == .warning
        })
    }

    func testVerifierRejectsFabricatedLedgerAcknowledgementWithoutSuccessfulWrite() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        let ledgerURL = writer.bundleURL.appendingPathComponent(
            CaptureBundleFile.flashLedger.rawValue
        )
        let acknowledgementOffset = try Data(contentsOf: ledgerURL).count
        try await writer.markAcknowledgementSent(upToIndex: 1)
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "acknowledgement_without_successful_write"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && $0.offset == acknowledgementOffset
                && $0.severity == .error
        })
    }

    func testVerifierAcceptsOrderedLedgerAcknowledgementBackedByExactSuccessfulWrite() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        var encoder = CommandEncoder(messageIndex: 41, requestID: 73)
        let payload = try encoder.encode(.acknowledgeProcessedPages(upToIndex: 1))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .writeRequested,
            monotonicNanoseconds: 10,
            wallMilliseconds: 20,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["write_kind": "with_response"]
        ))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 1,
            kind: .writeCompleted,
            monotonicNanoseconds: 11,
            wallMilliseconds: 21,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["result": "success"]
        ))
        try await writer.markAcknowledgementSent(upToIndex: 1)
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.isValid)
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testVerifierAcceptsCanonicalAcknowledgementAcrossValidCounterRange() async throws {
        let directory = try TemporaryDirectory()
        let counters: [(messageIndex: UInt64, requestIDBeforeEncoding: UInt64)] = [
            (0, 0),
            (41, 73),
            (UInt64.max - 1, UInt64.max - 1),
        ]

        for counter in counters {
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: fixtureMetadata(expectedOldestPage: 1)
            )
            _ = try await writer.persistFlashPage(flashPage(index: 1))
            var encoder = CommandEncoder(
                messageIndex: counter.messageIndex,
                requestID: counter.requestIDBeforeEncoding
            )
            let payload = try encoder.encode(.acknowledgeProcessedPages(upToIndex: 1))
            try await writer.appendBLE(BLEJournalEvent(
                sequence: 0,
                kind: .writeRequested,
                monotonicNanoseconds: 10,
                wallMilliseconds: 20,
                characteristicUUID: PendantUUIDs.tx,
                payload: payload,
                metadata: ["write_kind": "with_response"]
            ))
            try await writer.appendBLE(BLEJournalEvent(
                sequence: 1,
                kind: .writeCompleted,
                monotonicNanoseconds: 11,
                wallMilliseconds: 21,
                characteristicUUID: PendantUUIDs.tx,
                payload: payload,
                metadata: ["result": "success"]
            ))
            try await writer.markAcknowledgementSent(upToIndex: 1)
            _ = try await writer.close(.interrupted)

            let report = BundleVerifier().verify(writer.bundleURL)

            XCTAssertTrue(report.isValid, "counter: \(counter)")
            XCTAssertTrue(report.issues.isEmpty, "counter: \(counter)")
        }
    }

    func testVerifierRejectsEachIncompleteAcknowledgementWriteAtItsJournalEvent() async throws {
        let directory = try TemporaryDirectory()
        let cases: [(AckWriteFixture, String, BLEJournalEventKind)] = [
            (.missingCompletion, "ack_write_missing_completion", .writeRequested),
            (.failedCompletion, "ack_write_completion_failed", .writeCompleted),
            (.withoutResponse, "ack_write_not_response_required", .writeRequested),
            (.mismatchedCompletionPayload, "ack_write_payload_mismatch", .writeCompleted),
        ]

        for (fixture, expectedCode, expectedKind) in cases {
            let bundleURL = try await makeAcknowledgementEvidenceBundle(
                in: directory,
                fixture: fixture,
                recordLedgerAcknowledgement: true
            )
            let expectedOffset = try eventOffsets(in: bundleURL).first {
                $0.event.kind == expectedKind
            }?.offset

            let report = BundleVerifier().verify(bundleURL)

            XCTAssertTrue(
                report.issues.contains {
                    $0.code == expectedCode
                        && $0.file == CaptureBundleFile.events.rawValue
                        && $0.offset == expectedOffset
                        && $0.severity == .error
                },
                "fixture: \(fixture)"
            )
        }
    }

    func testVerifierRejectsSuccessfulAcknowledgementWriteWithoutLedgerTransition() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeAcknowledgementEvidenceBundle(
            in: directory,
            fixture: .successful,
            recordLedgerAcknowledgement: false
        )
        let completionOffset = try XCTUnwrap(eventOffsets(in: bundleURL).first {
            $0.event.kind == .writeCompleted
        }?.offset)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "successful_ack_write_without_ledger_transition"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.offset == completionOffset
                && $0.severity == .error
        })
    }

    func testVerifierRejectsLedgerAndSuccessfulWriteIndexMismatchAtLedgerTransition() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeAcknowledgementEvidenceBundle(
            in: directory,
            fixture: .successful,
            requestIndex: 2,
            ledgerIndex: 1,
            recordLedgerAcknowledgement: true
        )
        let acknowledgementOffset = try XCTUnwrap(
            ndjsonOffsets(try Data(contentsOf: bundleURL.appendingPathComponent(
                CaptureBundleFile.flashLedger.rawValue
            ))).first {
                if case .acknowledgedThrough = $0.record { return true }
                return false
            }?.offset
        )

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "acknowledgement_index_mismatch"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && $0.offset == acknowledgementOffset
                && $0.severity == .error
        })
    }

    func testVerifierRejectsDuplicateLedgerAcknowledgementAtSecondTransition() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeAcknowledgementEvidenceBundle(
            in: directory,
            fixture: .successful,
            recordLedgerAcknowledgement: true
        )
        let ledgerURL = bundleURL.appendingPathComponent(CaptureBundleFile.flashLedger.rawValue)
        let duplicateOffset = try Data(contentsOf: ledgerURL).count
        try append(try encodeNDJSON([PageLedgerRecord.acknowledgedThrough(1)]), to: ledgerURL)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "duplicate_acknowledgement_transition"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && $0.offset == duplicateOffset
                && $0.severity == .error
        })
    }

    func testVerifierRejectsDuplicateSuccessfulAcknowledgementWriteAtSecondCompletion() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        var encoder = CommandEncoder(messageIndex: 41, requestID: 73)
        let payload = try encoder.encode(.acknowledgeProcessedPages(upToIndex: 1))
        for sequence in stride(from: UInt64(0), through: 2, by: 2) {
            try await writer.appendBLE(BLEJournalEvent(
                sequence: sequence,
                kind: .writeRequested,
                monotonicNanoseconds: 10 + sequence,
                wallMilliseconds: 20 + Int64(sequence),
                characteristicUUID: PendantUUIDs.tx,
                payload: payload,
                metadata: ["write_kind": "with_response"]
            ))
            try await writer.appendBLE(BLEJournalEvent(
                sequence: sequence + 1,
                kind: .writeCompleted,
                monotonicNanoseconds: 11 + sequence,
                wallMilliseconds: 21 + Int64(sequence),
                characteristicUUID: PendantUUIDs.tx,
                payload: payload,
                metadata: ["result": "success"]
            ))
        }
        try await writer.markAcknowledgementSent(upToIndex: 1)
        _ = try await writer.close(.interrupted)
        let secondCompletionOffset = try XCTUnwrap(eventOffsets(in: writer.bundleURL).last {
            $0.event.kind == .writeCompleted
        }?.offset)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "duplicate_successful_ack_write"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.offset == secondCompletionOffset
                && $0.severity == .error
        })
    }

    func testVerifierRejectsEveryMalformedOrAmbiguousAcknowledgementEncodingAtRequest() async throws {
        let directory = try TemporaryDirectory()

        for fixture in MalformedAckCommandFixture.allCases {
            let bundleURL = try await makeMalformedAcknowledgementEvidenceBundle(
                in: directory,
                fixture: fixture
            )
            let requestOffset = try XCTUnwrap(eventOffsets(in: bundleURL).first {
                $0.event.kind == .writeRequested
            }?.offset)

            let report = BundleVerifier().verify(bundleURL)

            XCTAssertTrue(
                report.issues.contains {
                    $0.code == "malformed_ack_write"
                        && $0.file == CaptureBundleFile.events.rawValue
                        && $0.offset == requestOffset
                        && $0.severity == .error
                },
                "fixture: \(fixture)"
            )
        }
    }

    func testVerifierRejectsSuccessfulAcknowledgementCompletionWithoutRequest() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        var encoder = CommandEncoder(messageIndex: 41, requestID: 73)
        let payload = try encoder.encode(.acknowledgeProcessedPages(upToIndex: 1))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .writeCompleted,
            monotonicNanoseconds: 10,
            wallMilliseconds: 20,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["result": "success"]
        ))
        try await writer.markAcknowledgementSent(upToIndex: 1)
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "ack_write_completion_without_request"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.offset == 0
                && $0.severity == .error
        })
    }

    func testVerifierRejectsAcknowledgementCompletionAfterNonAcknowledgementRequest() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        var requestEncoder = CommandEncoder(messageIndex: 10, requestID: 20)
        let requestPayload = try requestEncoder.encode(.setMode(.liveStream))
        var completionEncoder = CommandEncoder(messageIndex: 11, requestID: 21)
        let completionPayload = try completionEncoder.encode(
            .acknowledgeProcessedPages(upToIndex: 1)
        )
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .writeRequested,
            monotonicNanoseconds: 10,
            wallMilliseconds: 20,
            characteristicUUID: PendantUUIDs.tx,
            payload: requestPayload,
            metadata: ["write_kind": "with_response"]
        ))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 1,
            kind: .writeCompleted,
            monotonicNanoseconds: 11,
            wallMilliseconds: 21,
            characteristicUUID: PendantUUIDs.tx,
            payload: completionPayload,
            metadata: ["result": "success"]
        ))
        try await writer.markAcknowledgementSent(upToIndex: 1)
        _ = try await writer.close(.interrupted)
        let completionOffset = try XCTUnwrap(eventOffsets(in: writer.bundleURL).last?.offset)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "ack_write_completion_without_request"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.offset == completionOffset
                && $0.severity == .error
        })
    }

    func testVerifierIndependentlyRejectsMalformedAndOversizedCompletionsAfterNonAcknowledgementRequest() async throws {
        let directory = try TemporaryDirectory()
        var canonicalACKEncoder = CommandEncoder(messageIndex: 11, requestID: 21)
        var oversizedACK = try canonicalACKEncoder.encode(
            .acknowledgeProcessedPages(upToIndex: 1)
        )
        var padding = WireWriter()
        try padding.appendBytes(fieldNumber: 5, value: Data(repeating: 0, count: 4_096))
        oversizedACK.append(padding.data)
        let cases: [(payload: Data, code: String)] = [
            (try malformedAcknowledgementCommand(.duplicateFieldSeven), "malformed_ack_write"),
            (oversizedACK, "oversized_tx_write"),
        ]

        for testCase in cases {
            let writer = try CaptureBundleWriter(
                parentDirectory: directory.url,
                metadata: fixtureMetadata(expectedOldestPage: nil)
            )
            var requestEncoder = CommandEncoder(messageIndex: 10, requestID: 20)
            let requestPayload = try requestEncoder.encode(.setMode(.liveStream))
            try await writer.appendBLE(BLEJournalEvent(
                sequence: 0,
                kind: .writeRequested,
                monotonicNanoseconds: 10,
                wallMilliseconds: 20,
                characteristicUUID: PendantUUIDs.tx,
                payload: requestPayload,
                metadata: ["write_kind": "with_response"]
            ))
            try await writer.appendBLE(BLEJournalEvent(
                sequence: 1,
                kind: .writeCompleted,
                monotonicNanoseconds: 11,
                wallMilliseconds: 21,
                characteristicUUID: PendantUUIDs.tx,
                payload: testCase.payload,
                metadata: ["result": "success"]
            ))
            _ = try await writer.close(.interrupted)
            let completionOffset = try XCTUnwrap(eventOffsets(in: writer.bundleURL).last?.offset)

            let report = BundleVerifier().verify(writer.bundleURL)

            XCTAssertTrue(report.issues.contains {
                $0.code == testCase.code
                    && $0.file == CaptureBundleFile.events.rawValue
                    && $0.offset == completionOffset
                    && $0.severity == .error
            })
        }
    }

    func testVerifierRejectsOrphanMalformedAcknowledgementLikeCompletion() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        let payload = try malformedAcknowledgementCommand(.duplicateFieldSeven)
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .writeCompleted,
            monotonicNanoseconds: 10,
            wallMilliseconds: 20,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["result": "success"]
        ))
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "malformed_ack_write"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.offset == 0
                && $0.severity == .error
        })
    }

    func testVerifierRejectsFailedOrphanAcknowledgementCompletionByResult() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        var encoder = CommandEncoder(messageIndex: 41, requestID: 73)
        let payload = try encoder.encode(.acknowledgeProcessedPages(upToIndex: 1))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .writeCompleted,
            monotonicNanoseconds: 10,
            wallMilliseconds: 20,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["result": "failure"]
        ))
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "ack_write_completion_failed"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.offset == 0
                && $0.severity == .error
        })
    }

    func testVerifierRejectsAcknowledgementRequestOrCompletionOutsideExactTXCharacteristic() async throws {
        let directory = try TemporaryDirectory()
        let cases: [(String?, String?, BLEJournalEventKind)] = [
            (PendantUUIDs.rx, PendantUUIDs.tx, .writeRequested),
            (PendantUUIDs.tx, PendantUUIDs.rx, .writeCompleted),
            (nil, PendantUUIDs.tx, .writeRequested),
            (PendantUUIDs.tx, nil, .writeCompleted),
        ]

        for (requestCharacteristic, completionCharacteristic, expectedKind) in cases {
            let bundleURL = try await makeAcknowledgementEvidenceBundle(
                in: directory,
                fixture: .successful,
                recordLedgerAcknowledgement: true,
                requestCharacteristic: requestCharacteristic,
                completionCharacteristic: completionCharacteristic
            )
            let expectedOffset = try XCTUnwrap(eventOffsets(in: bundleURL).first {
                $0.event.kind == expectedKind
            }?.offset)

            let report = BundleVerifier().verify(bundleURL)

            XCTAssertTrue(report.issues.contains {
                $0.code == "ack_write_wrong_characteristic"
                    && $0.file == CaptureBundleFile.events.rawValue
                    && $0.offset == expectedOffset
                    && $0.severity == .error
            })
        }
    }

    func testVerifierRejectsOversizedTXWriteThatPadsAValidAcknowledgement() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        var encoder = CommandEncoder(messageIndex: 41, requestID: 73)
        var payload = try encoder.encode(.acknowledgeProcessedPages(upToIndex: 1))
        var padding = WireWriter()
        try padding.appendBytes(fieldNumber: 5, value: Data(repeating: 0, count: 4_096))
        payload.append(padding.data)
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .writeRequested,
            monotonicNanoseconds: 10,
            wallMilliseconds: 20,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["write_kind": "with_response"]
        ))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 1,
            kind: .writeCompleted,
            monotonicNanoseconds: 11,
            wallMilliseconds: 21,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["result": "success"]
        ))
        try await writer.markAcknowledgementSent(upToIndex: 1)
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "oversized_tx_write"
                && $0.file == CaptureBundleFile.events.rawValue
                && $0.offset == 0
                && $0.severity == .error
        })
    }

    func testVerifierLeavesSmallNonAcknowledgementWriteSemanticsUnaffected() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        var encoder = CommandEncoder(messageIndex: 41, requestID: 73)
        let payload = try encoder.encode(.setMode(.liveStream))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 0,
            kind: .writeRequested,
            monotonicNanoseconds: 10,
            wallMilliseconds: 20,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload
        ))
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 1,
            kind: .writeCompleted,
            monotonicNanoseconds: 11,
            wallMilliseconds: 21,
            characteristicUUID: PendantUUIDs.tx,
            payload: payload,
            metadata: ["result": "failure"]
        ))
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.isValid)
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testVerifierRejectsRepeatedPageRecordForDurableKey() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        _ = try await writer.close(.interrupted)
        let pagesURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        try append(try Data(contentsOf: pagesURL), to: pagesURL)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "invalid_ledger"
                && $0.message.contains("exactly one matching page")
                && $0.severity == .error
        })
    }

    func testVerifierRejectsExtraPageDerivedFrameForDurableKey() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        _ = try await writer.close(.interrupted)
        let framesURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        let frame = BinaryRecordCodec.encode(BinaryRecord(
            kind: .opusFrame,
            flags: CaptureBinaryRecordFlags.pageDerivedFrame,
            sequence: 1,
            monotonicNanoseconds: 0,
            wallMilliseconds: 20,
            payload: validOpusPacket(fill: 0x99)
        ))
        try append(frame, to: framesURL)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "invalid_ledger"
                && $0.message.contains("exactly its committed frame sequence")
                && $0.severity == .error
        })
    }

    func testVerifierRejectsOrphanPageAndPageDerivedFrame() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.close(.interrupted)
        let page = BinaryRecordCodec.encode(BinaryRecord(
            kind: .flashPage,
            sequence: 9,
            monotonicNanoseconds: 0,
            wallMilliseconds: 180,
            payload: Data([0x10, 0x09])
        ))
        let frame = BinaryRecordCodec.encode(BinaryRecord(
            kind: .opusFrame,
            flags: CaptureBinaryRecordFlags.pageDerivedFrame,
            sequence: 9,
            monotonicNanoseconds: 0,
            wallMilliseconds: 180,
            payload: validOpusPacket(fill: 0x09)
        ))
        try append(
            page,
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashPages.rawValue)
        )
        try append(
            frame,
            to: writer.bundleURL.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        )

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertTrue(report.issues.contains {
            $0.code == "invalid_ledger" && $0.message.contains("no durable ledger commit")
        })
    }

    func testInterruptedBundleReportsTruncatedFinalRecordWithoutMutatingIt() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBundle(in: directory, state: .interrupted)
        let framesURL = bundleURL.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        let originalFrames = try Data(contentsOf: framesURL)
        let tornRecord = BinaryRecordCodec.encode(BinaryRecord(
            kind: .opusFrame,
            sequence: 99,
            monotonicNanoseconds: 0,
            wallMilliseconds: 0,
            payload: validOpusPacket(fill: 0x77)
        )).prefix(12)
        try append(Data(tornRecord), to: framesURL)
        try rewriteManifest(in: bundleURL) { manifest in
            copyManifest(
                manifest,
                files: manifest.files.map {
                    $0.path == CaptureBundleFile.audioFrames.rawValue
                        ? CaptureFileInventory(
                            path: $0.path,
                            byteCount: $0.byteCount + UInt64(tornRecord.count),
                            recordCount: $0.recordCount
                        )
                        : $0
                }
            )
        }
        let before = try Data(contentsOf: framesURL)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertEqual(report.severity, .warning)
        XCTAssertTrue(report.issues.contains {
            $0.code == "truncated_tail"
                && $0.file == CaptureBundleFile.audioFrames.rawValue
                && $0.offset == originalFrames.count
                && $0.severity == .warning
        })
        XCTAssertEqual(try Data(contentsOf: framesURL), before)
    }

    func testDigestMismatchIsAnErrorWithFileDiagnostic() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBundle(in: directory, state: .clean)
        let logURL = bundleURL.appendingPathComponent(CaptureBundleFile.diagnosticsLog.rawValue)
        try append(Data("changed".utf8), to: logURL)

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertEqual(report.severity, .error)
        XCTAssertTrue(report.issues.contains {
            $0.code == "digest_mismatch"
                && $0.file == CaptureBundleFile.diagnosticsLog.rawValue
                && $0.severity == .error
        })
    }

    func testUnsupportedMajorSchemaIsRejectedAtManifest() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBundle(in: directory, state: .interrupted)
        try rewriteManifest(in: bundleURL) {
            copyManifest($0, schemaVersion: CaptureSchemaVersion(major: 2))
        }

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertEqual(report.severity, .error)
        XCTAssertTrue(report.issues.contains {
            $0.code == "unsupported_schema"
                && $0.file == CaptureBundleFile.manifest.rawValue
                && $0.offset == 0
        })
    }

    func testFutureMinorSchemaRemainsAvailableForReadOnlyVerification() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBundle(in: directory, state: .interrupted)
        let futureVersion = CaptureSchemaVersion(
            major: CaptureSchemaVersion.current.major,
            minor: CaptureSchemaVersion.current.minor + 1
        )
        try rewriteManifest(in: bundleURL) {
            copyManifest($0, schemaVersion: futureVersion)
        }

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertTrue(report.isValid)
        XCTAssertEqual(report.manifest?.schemaVersion, futureVersion)
    }

    func testInvalidOpusFrameReportsItsBinaryRecordOffset() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        try await writer.appendLiveFrames([Data([0xF8, 0x01])], sourceSequence: 1)
        _ = try await writer.close(.interrupted)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertEqual(report.severity, .error)
        XCTAssertTrue(report.issues.contains {
            $0.code == "invalid_opus_frame"
                && $0.file == CaptureBundleFile.audioFrames.rawValue
                && $0.offset == 0
        })
    }

    func testManifestCountMismatchIsAnError() async throws {
        let directory = try TemporaryDirectory()
        let bundleURL = try await makeBundle(in: directory, state: .clean)
        try rewriteManifest(in: bundleURL) { manifest in
            copyManifest(
                manifest,
                counts: CaptureCounts(
                    notifications: manifest.counts.notifications,
                    writes: manifest.counts.writes,
                    opusFrames: manifest.counts.opusFrames + 1,
                    flashPages: manifest.counts.flashPages,
                    events: manifest.counts.events
                )
            )
        }

        let report = BundleVerifier().verify(bundleURL)

        XCTAssertEqual(report.severity, .error)
        XCTAssertTrue(report.issues.contains {
            $0.code == "manifest_count_mismatch"
                && $0.file == CaptureBundleFile.manifest.rawValue
                && $0.offset == 0
        })
    }

    func testLedgerGapIsAWarningAtTheLaterDurableCommitOffset() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        _ = try await writer.persistFlashPage(flashPage(index: 3))
        _ = try await writer.close(.interrupted)
        let ledgerURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashLedger.rawValue)
        let ledger = try Data(contentsOf: ledgerURL)
        let expectedOffset = try XCTUnwrap(ndjsonOffsets(ledger).first { item in
            guard case .pageCommit(let commit) = item.record else { return false }
            return commit.key.index == 3 && commit.isDurable
        }?.offset)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertEqual(report.severity, .warning)
        XCTAssertTrue(report.issues.contains {
            $0.code == "ledger_gap"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && $0.offset == expectedOffset
                && $0.severity == .warning
        })
    }

    func testInteriorFrameChecksumCorruptionIsAnErrorAtRecordOffset() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: nil)
        )
        try await writer.appendLiveFrames(
            [validOpusPacket(fill: 0x11), validOpusPacket(fill: 0x22)],
            sourceSequence: 1
        )
        _ = try await writer.close(.interrupted)
        let framesURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.audioFrames.rawValue)
        var bytes = try Data(contentsOf: framesURL)
        bytes[BinaryRecordCodec.headerByteCount] ^= 0x01
        try bytes.write(to: framesURL)

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertEqual(report.severity, .error)
        XCTAssertTrue(report.issues.contains {
            $0.code == "corrupt_binary_record"
                && $0.file == CaptureBundleFile.audioFrames.rawValue
                && $0.offset == 0
                && $0.severity == .error
        })
    }

    func testRecordedLedgerHaltIsTerminalCorruptionAtItsOffset() async throws {
        let directory = try TemporaryDirectory()
        let writer = try CaptureBundleWriter(
            parentDirectory: directory.url,
            metadata: fixtureMetadata(expectedOldestPage: 1)
        )
        _ = try await writer.persistFlashPage(flashPage(index: 1))
        _ = try await writer.close(.interrupted)
        let ledgerURL = writer.bundleURL.appendingPathComponent(CaptureBundleFile.flashLedger.rawValue)
        let haltOffset = try Data(contentsOf: ledgerURL).count
        let addedRecords: [PageLedgerRecord] = [
            .halted(.conflictingDuplicate),
            .acknowledgedThrough(1),
        ]
        let addedBytes = try encodeNDJSON(addedRecords)
        try append(addedBytes, to: ledgerURL)
        try rewriteManifest(in: writer.bundleURL) { manifest in
            copyManifest(
                manifest,
                files: manifest.files.map { entry in
                    guard entry.path == CaptureBundleFile.flashLedger.rawValue else { return entry }
                    return CaptureFileInventory(
                        path: entry.path,
                        byteCount: entry.byteCount + UInt64(addedBytes.count),
                        recordCount: (entry.recordCount ?? 0) + UInt64(addedRecords.count)
                    )
                }
            )
        }

        let report = BundleVerifier().verify(writer.bundleURL)

        XCTAssertEqual(report.severity, .error)
        XCTAssertTrue(report.issues.contains {
            $0.code == "invalid_ledger"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && $0.offset == haltOffset
                && $0.severity == .error
        })
        XCTAssertTrue(report.issues.contains {
            $0.code == "record_after_terminal_halt"
                && $0.file == CaptureBundleFile.flashLedger.rawValue
                && ($0.offset ?? 0) > haltOffset
                && $0.severity == .error
        })
    }
}

private func makeBundle(
    in directory: TemporaryDirectory,
    state: CaptureCompletionState
) async throws -> URL {
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: fixtureMetadata(expectedOldestPage: nil)
    )
    try await writer.appendBLE(BLEJournalEvent(
        sequence: 1,
        kind: .notification,
        monotonicNanoseconds: 1_000,
        wallMilliseconds: 1_700_000_000_000,
        payload: Data([0x01, 0x02])
    ))
    try await writer.appendLiveFrames([validOpusPacket()], sourceSequence: 1)
    _ = try await writer.close(state)
    return writer.bundleURL
}

private func makeBLECorrelationBundle(in directory: TemporaryDirectory) async throws -> URL {
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: fixtureMetadata(expectedOldestPage: nil)
    )
    try await writer.appendBLE(correlationEvent(sequence: 0, kind: .discovered))
    try await writer.appendBLE(correlationEvent(sequence: 1, kind: .notification, payload: nil))
    try await writer.appendBLE(
        correlationEvent(sequence: 2, kind: .writeRequested, payload: Data([0x20, 0xA5]))
    )
    try await writer.appendBLE(
        correlationEvent(sequence: 3, kind: .writeCompleted, payload: Data([0x30, 0xA5]))
    )
    _ = try await writer.close(.interrupted)
    return writer.bundleURL
}

private enum AckWriteFixture: Equatable {
    case successful
    case missingCompletion
    case failedCompletion
    case withoutResponse
    case mismatchedCompletionPayload
}

private enum MalformedAckCommandFixture: CaseIterable, Equatable {
    case fieldFourOnly
    case missingOuterMessageIndex
    case duplicateOuterMessageIndex
    case wrongTypeOuterMessageIndex
    case missingOuterZeroConstant
    case wrongOuterZeroConstant
    case missingOuterOneConstant
    case wrongOuterOneConstant
    case duplicateOuterPayload
    case wrongTypeOuterPayloadDuplicate
    case duplicateFieldSeven
    case wrongTypeFieldSeven
    case duplicateNestedIndex
    case wrongTypeNestedIndex
    case truncatedNestedIndex
    case nonCanonicalNestedIndex
    case missingRequestData
    case duplicateRequestData
    case wrongTypeRequestData
    case zeroRequestID
    case duplicateRequestID
    case wrongTypeRequestID
    case missingRequestZeroConstant
    case wrongRequestZeroConstant
}

private func makeAcknowledgementEvidenceBundle(
    in directory: TemporaryDirectory,
    fixture: AckWriteFixture,
    requestIndex: Int = 1,
    ledgerIndex: Int = 1,
    recordLedgerAcknowledgement: Bool,
    requestCharacteristic: String? = PendantUUIDs.tx,
    completionCharacteristic: String? = PendantUUIDs.tx
) async throws -> URL {
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: fixtureMetadata(expectedOldestPage: 1)
    )
    for index in 1 ... max(requestIndex, ledgerIndex) {
        _ = try await writer.persistFlashPage(flashPage(index: index))
    }
    var requestEncoder = CommandEncoder(messageIndex: 41, requestID: 73)
    let requestPayload = try requestEncoder.encode(
        .acknowledgeProcessedPages(upToIndex: requestIndex)
    )
    try await writer.appendBLE(BLEJournalEvent(
        sequence: 0,
        kind: .writeRequested,
        monotonicNanoseconds: 10,
        wallMilliseconds: 20,
        characteristicUUID: requestCharacteristic,
        payload: requestPayload,
        metadata: [
            "write_kind": fixture == .withoutResponse
                ? "without_response"
                : "with_response",
        ]
    ))

    if fixture != .missingCompletion {
        let completionPayload: Data
        if fixture == .mismatchedCompletionPayload {
            var completionEncoder = CommandEncoder(messageIndex: 41, requestID: 73)
            completionPayload = try completionEncoder.encode(
                .acknowledgeProcessedPages(upToIndex: requestIndex + 1)
            )
        } else {
            completionPayload = requestPayload
        }
        try await writer.appendBLE(BLEJournalEvent(
            sequence: 1,
            kind: .writeCompleted,
            monotonicNanoseconds: 11,
            wallMilliseconds: 21,
            characteristicUUID: completionCharacteristic,
            payload: completionPayload,
            metadata: [
                "result": fixture == .failedCompletion ? "failure" : "success",
            ]
        ))
    }
    if recordLedgerAcknowledgement {
        try await writer.markAcknowledgementSent(upToIndex: ledgerIndex)
    }
    _ = try await writer.close(.interrupted)
    return writer.bundleURL
}

private func makeMalformedAcknowledgementEvidenceBundle(
    in directory: TemporaryDirectory,
    fixture: MalformedAckCommandFixture
) async throws -> URL {
    let writer = try CaptureBundleWriter(
        parentDirectory: directory.url,
        metadata: fixtureMetadata(expectedOldestPage: 1)
    )
    _ = try await writer.persistFlashPage(flashPage(index: 1))
    let payload = try malformedAcknowledgementCommand(fixture)
    try await writer.appendBLE(BLEJournalEvent(
        sequence: 0,
        kind: .writeRequested,
        monotonicNanoseconds: 10,
        wallMilliseconds: 20,
        characteristicUUID: PendantUUIDs.tx,
        payload: payload,
        metadata: ["write_kind": "with_response"]
    ))
    try await writer.appendBLE(BLEJournalEvent(
        sequence: 1,
        kind: .writeCompleted,
        monotonicNanoseconds: 11,
        wallMilliseconds: 21,
        characteristicUUID: PendantUUIDs.tx,
        payload: payload,
        metadata: ["result": "success"]
    ))
    try await writer.markAcknowledgementSent(upToIndex: 1)
    _ = try await writer.close(.interrupted)
    return writer.bundleURL
}

private func malformedAcknowledgementCommand(
    _ fixture: MalformedAckCommandFixture
) throws -> Data {
    if fixture == .fieldFourOnly {
        return Data([0x22, 0x04, 0x3A, 0x02, 0x08, 0x01])
    }

    var acknowledgement = WireWriter()
    switch fixture {
    case .duplicateNestedIndex:
        try acknowledgement.appendVarint(fieldNumber: 1, value: 1)
        try acknowledgement.appendVarint(fieldNumber: 1, value: 1)
    case .wrongTypeNestedIndex:
        try acknowledgement.appendBytes(fieldNumber: 1, value: Data([0x01]))
    case .truncatedNestedIndex:
        break
    default:
        try acknowledgement.appendVarint(fieldNumber: 1, value: 1)
    }
    let acknowledgementData: Data
    switch fixture {
    case .truncatedNestedIndex:
        acknowledgementData = Data([0x08, 0x80])
    case .nonCanonicalNestedIndex:
        acknowledgementData = Data([0x08, 0x81, 0x00])
    default:
        acknowledgementData = acknowledgement.data
    }

    var payload = WireWriter()
    switch fixture {
    case .duplicateFieldSeven:
        try payload.appendBytes(fieldNumber: 7, value: acknowledgementData)
        try payload.appendBytes(fieldNumber: 7, value: acknowledgementData)
    case .wrongTypeFieldSeven:
        try payload.appendVarint(fieldNumber: 7, value: 1)
    default:
        try payload.appendBytes(fieldNumber: 7, value: acknowledgementData)
    }
    var request = WireWriter()
    switch fixture {
    case .zeroRequestID:
        try request.appendVarint(fieldNumber: 1, value: 0)
    case .duplicateRequestID:
        try request.appendVarint(fieldNumber: 1, value: 74)
        try request.appendVarint(fieldNumber: 1, value: 74)
    case .wrongTypeRequestID:
        try request.appendBytes(fieldNumber: 1, value: Data([74]))
    default:
        try request.appendVarint(fieldNumber: 1, value: 74)
    }
    if fixture != .missingRequestZeroConstant {
        try request.appendVarint(
            fieldNumber: 2,
            value: fixture == .wrongRequestZeroConstant ? 1 : 0
        )
    }
    switch fixture {
    case .missingRequestData:
        break
    case .duplicateRequestData:
        try payload.appendBytes(fieldNumber: 30, value: request.data)
        try payload.appendBytes(fieldNumber: 30, value: request.data)
    case .wrongTypeRequestData:
        try payload.appendVarint(fieldNumber: 30, value: 0)
    default:
        try payload.appendBytes(fieldNumber: 30, value: request.data)
    }

    var wrapper = WireWriter()
    switch fixture {
    case .missingOuterMessageIndex:
        break
    case .duplicateOuterMessageIndex:
        try wrapper.appendVarint(fieldNumber: 1, value: 41)
        try wrapper.appendVarint(fieldNumber: 1, value: 41)
    case .wrongTypeOuterMessageIndex:
        try wrapper.appendBytes(fieldNumber: 1, value: Data([41]))
    default:
        try wrapper.appendVarint(fieldNumber: 1, value: 41)
    }
    if fixture != .missingOuterZeroConstant {
        try wrapper.appendVarint(
            fieldNumber: 2,
            value: fixture == .wrongOuterZeroConstant ? 1 : 0
        )
    }
    if fixture != .missingOuterOneConstant {
        try wrapper.appendVarint(
            fieldNumber: 3,
            value: fixture == .wrongOuterOneConstant ? 0 : 1
        )
    }
    try wrapper.appendBytes(fieldNumber: 4, value: payload.data)
    switch fixture {
    case .duplicateOuterPayload:
        try wrapper.appendBytes(fieldNumber: 4, value: payload.data)
    case .wrongTypeOuterPayloadDuplicate:
        try wrapper.appendVarint(fieldNumber: 4, value: 0)
    default:
        break
    }
    return wrapper.data
}

private func eventOffsets(
    in bundleURL: URL
) throws -> [(offset: Int, event: BLEJournalEvent)] {
    let data = try Data(
        contentsOf: bundleURL.appendingPathComponent(CaptureBundleFile.events.rawValue)
    )
    var result: [(Int, BLEJournalEvent)] = []
    var offset = 0
    for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
        let event = try JSONDecoder().decode(BLEJournalEvent.self, from: Data(line))
        result.append((offset, event))
        offset += line.count + 1
    }
    return result
}

private func correlationEvent(
    sequence: UInt64,
    kind: BLEJournalEventKind,
    payload: Data? = nil
) -> BLEJournalEvent {
    BLEJournalEvent(
        sequence: sequence,
        kind: kind,
        monotonicNanoseconds: 10_000 + sequence,
        wallMilliseconds: 1_700_000_000_000 + Int64(sequence),
        payload: payload
    )
}

private enum RawBLEFactMutation {
    case sequence
    case monotonicNanoseconds
    case wallMilliseconds
    case payload

    func mutating(_ record: BinaryRecord) -> BinaryRecord {
        BinaryRecord(
            kind: record.kind,
            flags: record.flags,
            sequence: self == .sequence ? record.sequence + 100 : record.sequence,
            monotonicNanoseconds: self == .monotonicNanoseconds
                ? record.monotonicNanoseconds + 100
                : record.monotonicNanoseconds,
            wallMilliseconds: self == .wallMilliseconds
                ? record.wallMilliseconds + 100
                : record.wallMilliseconds,
            payload: self == .payload ? record.payload + Data([0xFF]) : record.payload
        )
    }
}

private enum RawBLECountMutation {
    case missing
    case orphan

    func apply(to records: inout [BinaryRecord]) throws {
        switch self {
        case .missing:
            records.removeLast()
        case .orphan:
            records.append(try XCTUnwrap(records.last))
        }
    }
}

private func decodedBinaryRecords(at url: URL) throws -> [BinaryRecord] {
    let scan = BinaryRecordCodec.scan(try Data(contentsOf: url))
    let records = try XCTUnwrap(
        scan.terminalState == .complete ? scan.records : nil,
        "The writer fixture did not produce a complete raw stream."
    )
    return records.map(\.record)
}

private func encodeBinaryRecords(_ records: [BinaryRecord]) -> Data {
    records.reduce(into: Data()) { bytes, record in
        bytes.append(BinaryRecordCodec.encode(record))
    }
}

private func rawRecord(for event: BLEJournalEvent, kind: BinaryRecordKind) -> BinaryRecord {
    BinaryRecord(
        kind: kind,
        sequence: event.sequence,
        monotonicNanoseconds: event.monotonicNanoseconds,
        wallMilliseconds: event.wallMilliseconds,
        payload: event.payload ?? Data()
    )
}

private func fixtureMetadata(expectedOldestPage: Int?) -> CaptureMetadata {
    CaptureMetadata(
        applicationBuild: "tests",
        platformVersion: "tests",
        peripheralIdentifier: UUID(
            uuidString: "11111111-2222-3333-4444-555555555555"
        )!,
        expectedOldestPage: expectedOldestPage,
        protocolAssumptions: ["synthetic fixture"]
    )
}

private func identityEvent(
    sequence: UInt64,
    peripheralIdentifier: UUID
) -> BLEJournalEvent {
    BLEJournalEvent(
        sequence: sequence,
        kind: .discovered,
        monotonicNanoseconds: sequence,
        wallMilliseconds: Int64(sequence),
        peripheralIdentifier: peripheralIdentifier
    )
}

private func validOpusPacket(fill: UInt8 = 0x33) -> Data {
    Data([0xF8]) + Data(repeating: fill, count: 39)
}

private func flashPage(index: Int) -> FlashPage {
    FlashPage(
        index: index,
        session: 7,
        sequence: index,
        timestampMilliseconds: Int64(index) * 20,
        markers: SessionMarkers(),
        rawData: Data([0x10, UInt8(truncatingIfNeeded: index)]),
        opusFrames: [validOpusPacket(fill: UInt8(truncatingIfNeeded: index))],
        classification: .audio
    )
}

private func parseableFlashPage(index: Int, session: Int?) -> FlashPage {
    let packet = validOpusPacket(fill: UInt8(truncatingIfNeeded: index))
    let timestamp = UInt64(index) * 20
    return FlashPage(
        index: index,
        session: session,
        sequence: index,
        timestampMilliseconds: Int64(timestamp),
        markers: SessionMarkers(),
        rawData: FixtureBuilder.flashPage(
            timestampMilliseconds: timestamp,
            audioContainers: [FixtureBuilder.frameContainer([packet])]
        ),
        opusFrames: [packet],
        classification: .audio
    )
}

private func ndjsonOffsets(_ data: Data) throws -> [(offset: Int, record: PageLedgerRecord)] {
    var result: [(Int, PageLedgerRecord)] = []
    var offset = 0
    for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
        let record = try JSONDecoder().decode(PageLedgerRecord.self, from: Data(line))
        result.append((offset, record))
        offset += line.count + 1
    }
    return result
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

private func append(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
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
    schemaVersion: CaptureSchemaVersion? = nil,
    metadata: CaptureMetadata? = nil,
    codec: CaptureCodecFacts? = nil,
    counts: CaptureCounts? = nil,
    files: [CaptureFileInventory]? = nil
) -> CaptureManifest {
    CaptureManifest(
        schemaVersion: schemaVersion ?? manifest.schemaVersion,
        captureID: manifest.captureID,
        completionState: manifest.completionState,
        createdAt: manifest.createdAt,
        closedAt: manifest.closedAt,
        metadata: metadata ?? manifest.metadata,
        codec: codec ?? manifest.codec,
        modes: manifest.modes,
        clocks: manifest.clocks,
        warnings: manifest.warnings,
        counts: counts ?? manifest.counts,
        files: files ?? manifest.files,
        digests: manifest.digests,
        parserVersion: manifest.parserVersion
    )
}

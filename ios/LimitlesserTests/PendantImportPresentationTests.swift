@testable import Limitlesser
import PendantBLE
import PendantCapture
import PendantProtocol
import SwiftData
import SwiftUI
import UIKit
import XCTest

final class PendantImportPresentationTests: XCTestCase {
    func testPresentationSuiteUsesEnglishAutoupdatingLocale() {
        XCTAssertEqual(String(localized: "Pending", locale: .autoupdatingCurrent), "Pending")
    }

    @MainActor
    func testHistoryProjectionPrefersReceiptAndKeepsDistinctStagefulFailureDetails() throws {
        let captureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let receipt = try makeReceipt(
            sourceKeys: [],
            disposition: .retained,
            captureID: captureID
        )
        let receiptSnapshot = PendantImportHistorySnapshot.make(
            receipt: receipt,
            sources: [],
            recordings: []
        )
        let receiptFailure = PendantImportFailureHistorySnapshot(entry: failureEntry(
            captureID: captureID,
            stage: .stoppingTransport,
            timestamp: Date(timeIntervalSince1970: 1_786_272_001)
        ))
        let retainedFailure = try PendantImportFailureHistorySnapshot(entry: failureEntry(
            captureID: XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555")),
            stage: .sealingCapture,
            timestamp: Date(timeIntervalSince1970: 1_786_272_002)
        ))

        let rows = PendantImportHistoryRow.make(
            receipts: [receiptSnapshot],
            failures: [receiptFailure, retainedFailure]
        )

        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.captureID), [
            "11111111-2222-3333-4444-555555555555",
            "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
        ])
        guard case let .failure(snapshot) = rows[0] else {
            return XCTFail("the receipt-less failure should remain")
        }
        XCTAssertEqual(snapshot.stage, .sealingCapture)
        XCTAssertEqual(
            snapshot.friendlyMessage,
            "Limitlesser could not finish sealing the local copy. The downloaded copy was preserved; try again."
        )
        XCTAssertEqual(
            snapshot.technicalDetails,
            "ExampleError\nExampleDomain (42)\nExact localized detail\nExact reflected detail"
        )
    }

    @MainActor
    func testGroupingRepairHistoryProjectsCorrectedRecordingsAndCompletion() throws {
        let sourceKeys = (0 ..< 9).map { index in
            String(format: "%064x", index + 1)
        }
        let receipt = try makeReceipt(sourceKeys: sourceKeys, disposition: .retained)
        receipt.reconciliationVersion = 1
        receipt.correctedSourceKeys = [sourceKeys[0], sourceKeys[3], sourceKeys[6]]
        receipt.reconciliationState = .completed
        let recordings = receipt.correctedSourceKeys.indices.map { index in
            makeRecording(id: "server-\(index)", status: "ready")
        }
        let sources = zip(receipt.correctedSourceKeys, recordings).map {
            PendantSourceEntity(sourceKey: $0.0, recordingID: $0.1.id)
        }

        let snapshot = PendantImportHistorySnapshot.make(
            receipt: receipt,
            sources: sources,
            recordings: recordings
        )

        XCTAssertEqual(snapshot.recordings.count, 3)
        XCTAssertEqual(snapshot.groupingRepairSummary, "Grouping repair complete")
    }

    @MainActor
    func testActiveGroupingRepairUsesCorrectedHistoryMetadataAndKeepsMissingRowsPending() throws {
        let sourceKeys = (0 ..< 9).map { index in
            String(format: "%064x", index + 1)
        }
        let receipt = try makeReceipt(sourceKeys: sourceKeys, disposition: .retained)
        receipt.submissionCompletedAt = Date(timeIntervalSince1970: 1_786_272_100)
        receipt.recordingRecordedAtMilliseconds = [1, 2, 3, 4, 5, 6, 7, 8, 9]
        receipt.recordingDurationMilliseconds = [10, 20, 30, 40, 50, 60, 70, 80, 90]
        receipt.reconciliationVersion = 1
        receipt.reconciliationState = .registering
        receipt.correctedSourceKeys = [sourceKeys[0], sourceKeys[3], sourceKeys[6]]
        receipt.correctedRecordedAtMilliseconds = [1_700_000_111_000, 1_700_000_222_000, 1_700_000_333_000]
        receipt.correctedDurationMilliseconds = [111, 222, 333]

        let snapshot = PendantImportHistorySnapshot.make(
            receipt: receipt,
            sources: [],
            recordings: []
        )

        XCTAssertEqual(snapshot.recordings.map(\.recordedAt), [
            Date(timeIntervalSince1970: 1_700_000_111),
            Date(timeIntervalSince1970: 1_700_000_222),
            Date(timeIntervalSince1970: 1_700_000_333),
        ])
        XCTAssertEqual(snapshot.recordings.map(\.duration), [0.111, 0.222, 0.333])
        XCTAssertEqual(snapshot.recordings.map(\.availability), [.pending, .pending, .pending])
        XCTAssertEqual(snapshot.uploadSummary, "Pending")
    }

    func testCachedPendantStatusInterpolatesExactLastCheckDate() throws {
        let checkedAt = Date(timeIntervalSince1970: 1_786_272_000)
        let formattedDate = checkedAt.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened)
        )
        let presentation = try PendantDeviceStatusPresentation.make(
            status: PendantDeviceStatusSnapshot(
                state: .idle,
                batteryLevel: 54,
                sampledAt: checkedAt,
                wasReachable: true
            ),
            knownPeripheralIdentifier: XCTUnwrap(UUID(
                uuidString: "11111111-2222-3333-4444-555555555555"
            ))
        )

        XCTAssertEqual(
            presentation.statusText,
            "Last checked \(formattedDate) · 54%"
        )
        XCTAssertFalse(presentation.statusText.contains("Connected"))

        let failed = try PendantDeviceStatusPresentation.make(
            status: PendantDeviceStatusSnapshot(
                state: .idle,
                batteryLevel: nil,
                sampledAt: checkedAt,
                wasReachable: false
            ),
            knownPeripheralIdentifier: XCTUnwrap(UUID(
                uuidString: "11111111-2222-3333-4444-555555555555"
            ))
        )
        XCTAssertEqual(
            failed.statusText,
            "Last check failed \(formattedDate) · Battery unavailable"
        )
    }

    func testPendantBatteryPercentageUsesIntegerPercentagePointsInEveryLocale() {
        XCTAssertEqual(
            PendantDeviceStatusPresentation.batteryLevelText(
                98,
                locale: Locale(identifier: "en_US")
            ),
            "98%"
        )
        XCTAssertEqual(
            PendantDeviceStatusPresentation.batteryLevelText(
                98,
                locale: Locale(identifier: "de_DE")
            ),
            "98\u{00A0}%"
        )
    }

    func testUnidentifiedPendantCanBeCheckedOnlyWhileTheOperationGateIsIdle() throws {
        let idle = PendantDeviceStatusPresentation.make(
            status: PendantDeviceStatusSnapshot(
                state: .unidentified,
                batteryLevel: nil,
                sampledAt: nil,
                wasReachable: nil
            ),
            knownPeripheralIdentifier: nil
        )
        let busy = PendantDeviceStatusPresentation.make(
            status: PendantDeviceStatusSnapshot(
                state: .unidentified,
                batteryLevel: nil,
                sampledAt: nil,
                wasReachable: nil,
                operationIsBusy: true
            ),
            knownPeripheralIdentifier: nil
        )
        let checking = PendantDeviceStatusPresentation.make(
            status: PendantDeviceStatusSnapshot(
                state: .checking,
                batteryLevel: nil,
                sampledAt: nil,
                wasReachable: nil
            ),
            knownPeripheralIdentifier: nil
        )

        XCTAssertTrue(idle.canCheck)
        XCTAssertFalse(busy.canCheck)
        XCTAssertFalse(checking.canCheck)
        XCTAssertEqual(idle.statusText, "Check to identify your Pendant")
        let germanResources = try XCTUnwrap(
            Bundle.main.url(forResource: "de", withExtension: "lproj")
        )
        let germanBundle = try XCTUnwrap(Bundle(url: germanResources))
        XCTAssertEqual(
            germanBundle.localizedString(
                forKey: "Check to identify your Pendant",
                value: nil,
                table: nil
            ),
            "Zum Identifizieren des Pendants auf „Prüfen“ tippen."
        )
    }

    @MainActor
    func testCheckPersistsOnlyAStatusVerifiedDiscoveredPeripheral() async throws {
        let defaults = try makePendantStatusDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let gate = PendantBLEOperationGate()
        let discovered = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        var requestedTargets: [UUID?] = []
        let status = PendantDeviceStatus(
            preferences: preferences,
            operationGate: gate,
            now: { Date(timeIntervalSince1970: 1_786_272_000) },
            statusProbe: { target in
                requestedTargets.append(target)
                return PendantDeviceStatusProbeResult(
                    peripheralIdentifier: discovered,
                    batteryLevel: 79,
                    storageState: StorageState(
                        oldestFlashPage: 100,
                        newestFlashPage: 105,
                        currentStorageSession: 7,
                        freeCapturePages: 95,
                        totalCapturePages: 100
                    ),
                    storageError: nil,
                    statusResponseWasValidated: true
                )
            }
        )

        await status.check()

        XCTAssertEqual(requestedTargets.count, 1)
        XCTAssertNil(requestedTargets[0])
        XCTAssertEqual(preferences.knownPeripheralIdentifier, discovered)
        XCTAssertEqual(
            PendantPreferences(defaults: defaults).knownPeripheralIdentifier,
            discovered
        )
        XCTAssertEqual(status.state, .reachable)
        XCTAssertEqual(status.batteryLevel, 79)
        XCTAssertFalse(gate.isBusy)
    }

    @MainActor
    func testCheckDoesNotPersistAnUnverifiedDiscoveredPeripheral() async throws {
        let defaults = try makePendantStatusDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let discovered = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        let status = PendantDeviceStatus(
            preferences: preferences,
            operationGate: PendantBLEOperationGate(),
            statusProbe: { _ in
                PendantDeviceStatusProbeResult(
                    peripheralIdentifier: discovered,
                    batteryLevel: 79,
                    storageState: nil,
                    storageError: "invalid status response",
                    statusResponseWasValidated: false
                )
            }
        )

        await status.check()

        XCTAssertNil(preferences.knownPeripheralIdentifier)
        guard case .failed = status.state else {
            return XCTFail("an unverified discovery must fail the check")
        }
    }

    @MainActor
    func testCheckFailureLeavesAnUnidentifiedPendantUnpersisted() async throws {
        let defaults = try makePendantStatusDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let status = PendantDeviceStatus(
            preferences: preferences,
            operationGate: PendantBLEOperationGate(),
            statusProbe: { _ in throw PendantStatusProbeTestError.unavailable }
        )

        await status.check()

        XCTAssertNil(preferences.knownPeripheralIdentifier)
        guard case .failed = status.state else {
            return XCTFail("a failed discovery must fail the check")
        }
    }

    @MainActor
    func testSavedPeripheralIsTheExactStatusProbeTarget() async throws {
        let defaults = try makePendantStatusDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let saved = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        preferences.rememberVerifiedPeripheral(saved)
        let status = PendantDeviceStatus(
            preferences: preferences,
            operationGate: PendantBLEOperationGate(),
            statusProbe: { target in
                guard target == saved else { throw PendantStatusProbeTestError.wrongTarget }
                return PendantDeviceStatusProbeResult(
                    peripheralIdentifier: saved,
                    batteryLevel: 64,
                    storageState: nil,
                    storageError: "pages unavailable",
                    statusResponseWasValidated: false
                )
            }
        )

        await status.check()

        XCTAssertEqual(status.state, .reachable)
        XCTAssertEqual(preferences.knownPeripheralIdentifier, saved)
    }

    @MainActor
    func testSavedPeripheralIsNeverReplacedByAForeignProbeResult() async throws {
        let defaults = try makePendantStatusDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let saved = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        let foreign = try XCTUnwrap(
            UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        )
        preferences.rememberVerifiedPeripheral(saved)
        let status = PendantDeviceStatus(
            preferences: preferences,
            operationGate: PendantBLEOperationGate(),
            statusProbe: { _ in
                PendantDeviceStatusProbeResult(
                    peripheralIdentifier: foreign,
                    batteryLevel: 64,
                    storageState: nil,
                    storageError: nil,
                    statusResponseWasValidated: true
                )
            }
        )

        await status.check()

        XCTAssertEqual(preferences.knownPeripheralIdentifier, saved)
        guard case .failed = status.state else {
            return XCTFail("a foreign result must fail an exact-target check")
        }
    }

    @MainActor
    func testBusyOperationGateDoesNotStartASecondStatusProbe() async throws {
        let defaults = try makePendantStatusDefaults()
        let preferences = PendantPreferences(defaults: defaults)
        let saved = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        preferences.rememberVerifiedPeripheral(saved)
        let gate = PendantBLEOperationGate()
        let owner = try gate.acquire()
        defer { gate.release(owner) }
        var probeCalls = 0
        let status = PendantDeviceStatus(
            preferences: preferences,
            operationGate: gate,
            statusProbe: { _ in
                probeCalls += 1
                throw PendantStatusProbeTestError.unavailable
            }
        )

        await status.check()

        XCTAssertEqual(probeCalls, 0)
        XCTAssertEqual(status.state, .idle)
        XCTAssertTrue(gate.isBusy)
    }

    private enum PendantStatusProbeTestError: Error {
        case unavailable
        case wrongTarget
    }

    private func makePendantStatusDefaults() throws -> UserDefaults {
        let suite = "pendant-status-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @MainActor
    func testRecordingDeletionFailurePreservesTechnicalErrorAndPreventsDismissal() async {
        let responseBody = String(repeating: "backend deletion detail; ", count: 20)

        let outcome = await RecordingDeletionOutcome.perform {
            throw APIError.badStatus(503, responseBody)
        }

        XCTAssertEqual(
            outcome.failure?.message,
            "Server error 503: \(responseBody)"
        )
        XCTAssertFalse(outcome.shouldDismiss)
    }

    @MainActor
    func testSuccessfulRecordingDeletionAllowsDismissal() async {
        let outcome = await RecordingDeletionOutcome.perform {}

        XCTAssertNil(outcome.failure)
        XCTAssertTrue(outcome.shouldDismiss)
    }

    func testRecordingRowsExplainEveryUploadStateWithoutRelyingOnIcons() {
        let recording = RecordingEntity(
            id: "local-state",
            title: "Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "awaiting_upload",
            isLocalOnly: true
        )

        XCTAssertEqual(
            RecordingUploadPresentation.make(recording: recording, serverReachable: true).statusText,
            "On this iPhone"
        )
        XCTAssertEqual(
            RecordingUploadPresentation.make(recording: recording, serverReachable: false).statusText,
            "Waiting for Mac"
        )
        recording.status = "uploading"
        recording.lastUploadStage = "create"
        XCTAssertEqual(
            RecordingUploadPresentation.make(recording: recording, serverReachable: true).statusText,
            "Creating on Mac"
        )
        recording.lastUploadStage = "audio"
        XCTAssertEqual(
            RecordingUploadPresentation.make(recording: recording, serverReachable: true).statusText,
            "Uploading"
        )
        recording.status = "processing"
        XCTAssertEqual(
            RecordingUploadPresentation.make(recording: recording, serverReachable: true).statusText,
            "Processing on Mac"
        )
        recording.status = "ready"
        XCTAssertNil(
            RecordingUploadPresentation.make(recording: recording, serverReachable: true).statusText
        )
        recording.status = "upload_error"
        recording.lastUploadError = "Server error 401: account key required"
        let failed = RecordingUploadPresentation.make(
            recording: recording,
            serverReachable: true
        )
        XCTAssertEqual(failed.statusText, "Upload failed — Retry")
        XCTAssertEqual(failed.technicalDetail, "Server error 401: account key required")
        XCTAssertTrue(failed.canRetry)
    }

    func testPausedUploadWaitsForManualTapAndOutranksStoredErrors() {
        let recording = RecordingEntity(
            id: "local-paused",
            title: "Waiting recording",
            createdAt: "2026-08-22T10:00:00",
            status: "awaiting_upload",
            isLocalOnly: true
        )
        recording.uploadPaused = true
        recording.uploadAutoAttempts = 4

        let reachable = RecordingUploadPresentation.make(
            recording: recording, serverReachable: true
        )
        XCTAssertEqual(reachable.statusText, "Upload to Mac")
        XCTAssertTrue(reachable.canRetry)
        XCTAssertFalse(reachable.isTerminalFailure)

        let offline = RecordingUploadPresentation.make(
            recording: recording, serverReachable: false
        )
        XCTAssertEqual(offline.statusText, "Waiting — tap Upload when your Mac is back")
        XCTAssertFalse(offline.canRetry)

        // The paused state outranks a stored upload error but keeps its detail.
        recording.status = "upload_error"
        recording.lastUploadError = "Server error 503"
        let pausedWithError = RecordingUploadPresentation.make(
            recording: recording, serverReachable: true
        )
        XCTAssertEqual(pausedWithError.statusText, "Upload to Mac")
        XCTAssertEqual(pausedWithError.technicalDetail, "Server error 503")
        XCTAssertTrue(pausedWithError.canRetry)
    }

    func testTerminalProcessingErrorHasNoProgressOrUploadRetry() {
        let recording = RecordingEntity(
            id: "terminal-processing-error",
            title: "Pendant recording",
            createdAt: "2026-08-09T12:00:00",
            status: "error",
            isLocalOnly: false
        )
        recording.jobsDone = 3
        recording.jobsTotal = 5

        let presentation = RecordingUploadPresentation.make(
            recording: recording,
            serverReachable: true
        )

        XCTAssertEqual(presentation.statusText, "Processing failed")
        XCTAssertTrue(presentation.isTerminalFailure)
        XCTAssertFalse(presentation.canRetry)
        XCTAssertNil(presentation.progress)
    }

    func testProgressStatesUsePlainLanguageAndExposeNumericProgress() {
        let downloading = PendantImportPresentation.make(
            state: .downloading(completed: 2, total: 5),
            hasResumableImport: true,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: true
        )
        XCTAssertEqual(downloading.statusText, "Copying 2 of 5…")
        XCTAssertEqual(downloading.progress, .init(completed: 2, total: 5))

        let submitting = PendantImportPresentation.make(
            state: .submitting(completed: 3, total: 7, imported: 2, alreadyImported: 1),
            hasResumableImport: true,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: true
        )
        XCTAssertEqual(submitting.statusText, "Adding 3 of 7…")
        XCTAssertEqual(submitting.detailText, "2 new, 1 already in Library")
        XCTAssertEqual(submitting.progress, .init(completed: 3, total: 7))
    }

    func testTransitionStatesUseRequiredPlainLanguage() {
        let cases: [(PendantImportState, String)] = [
            (.connecting, "Looking for Pendant…"),
            (.checking, "Checking stored recordings…"),
            (.restoring, "Finishing the copy and returning the Pendant to storage mode…"),
            (.verifying, "Checking copied recordings…"),
        ]

        for (state, expected) in cases {
            let presentation = PendantImportPresentation.make(
                state: state,
                hasResumableImport: false,
                isAvailable: true,
                unavailableReason: nil,
                isBusy: true
            )
            XCTAssertEqual(presentation.statusText, expected)
        }
    }

    func testConnectingExplainsWhatTheUserCanDo() {
        let presentation = PendantImportPresentation.make(
            state: .connecting,
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: true
        )

        XCTAssertEqual(
            presentation.detailText,
            "Keep the Pendant nearby and make sure it is charged."
        )
    }

    func testCompletedStateDistinguishesNoRecordingsFromImportedResults() {
        let empty = PendantImportPresentation.make(
            state: .completed(
                imported: 0,
                alreadyImported: 0,
                opaqueDiagnostics: .empty
            ),
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false
        )
        XCTAssertEqual(empty.statusText, "No recordings found.")

        let imported = PendantImportPresentation.make(
            state: .completed(
                imported: 4,
                alreadyImported: 2,
                opaqueDiagnostics: .empty
            ),
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false
        )
        XCTAssertEqual(imported.statusText, "Found 6 assembled recordings.")
    }

    @MainActor
    func testPipelineSnapshotCountsEachReceiptSourceAndPreservesExactFailure() throws {
        let technicalError = String(repeating: "Server response detail; ", count: 24)
            + "account key required"
        let sourceKeys = (0 ..< 5).map { String(repeating: "\($0)", count: 64) }
        let receipt = try makeReceipt(sourceKeys: sourceKeys, disposition: .retained)
        let recordings = [
            makeRecording(id: "waiting", status: "awaiting_upload", isLocalOnly: true),
            makeRecording(id: "uploading", status: "uploading", stage: "audio"),
            makeRecording(id: "processing", status: "processing"),
            makeRecording(id: "ready", status: "ready"),
            makeRecording(
                id: "failed",
                status: "upload_error",
                stage: "create",
                technicalError: technicalError
            ),
        ]
        let sources = zip(sourceKeys, recordings).map {
            PendantSourceEntity(sourceKey: $0.0, recordingID: $0.1.id)
        }

        let snapshot = try XCTUnwrap(PendantImportPipelineSnapshot.make(
            receipt: receipt,
            sources: sources,
            recordings: recordings
        ))

        XCTAssertEqual(snapshot.copiedRecordingCount, 5)
        XCTAssertEqual(snapshot.waitingCount, 1)
        XCTAssertEqual(snapshot.uploadingCount, 1)
        XCTAssertEqual(snapshot.processingCount, 1)
        XCTAssertEqual(snapshot.readyCount, 1)
        XCTAssertEqual(snapshot.uploadFailedCount, 1)
        XCTAssertEqual(snapshot.failedRecordingIDs, ["failed"])
        XCTAssertEqual(snapshot.firstTechnicalError, technicalError)
    }

    @MainActor
    func testPipelineSnapshotTreatsMissingSourceEvidenceAsWaitingAndOrdersFailures() throws {
        let sourceKeys = [
            String(repeating: "a", count: 64),
            String(repeating: "b", count: 64),
            String(repeating: "c", count: 64),
        ]
        let receipt = try makeReceipt(sourceKeys: sourceKeys, disposition: .retained)
        let second = makeRecording(
            id: "failure-two",
            status: "upload_error",
            technicalError: "second exact failure"
        )
        let third = makeRecording(
            id: "failure-three",
            status: "upload_error",
            technicalError: "third exact failure"
        )
        let sources = [
            PendantSourceEntity(sourceKey: sourceKeys[1], recordingID: second.id),
            PendantSourceEntity(sourceKey: sourceKeys[2], recordingID: third.id),
        ]

        let snapshot = try XCTUnwrap(PendantImportPipelineSnapshot.make(
            receipt: receipt,
            sources: sources,
            recordings: [third, second]
        ))

        XCTAssertEqual(snapshot.waitingCount, 1)
        XCTAssertEqual(snapshot.uploadFailedCount, 2)
        XCTAssertEqual(snapshot.failedRecordingIDs, ["failure-two", "failure-three"])
        XCTAssertEqual(snapshot.firstTechnicalError, "second exact failure")
    }

    @MainActor
    func testPipelineKeepsTerminalProcessingFailureOutOfUploadRetryWork() throws {
        let sourceKeys = [
            String(repeating: "a", count: 64),
            String(repeating: "b", count: 64),
        ]
        let receipt = try makeReceipt(sourceKeys: sourceKeys, disposition: .retained)
        let processing = makeRecording(id: "processing", status: "processing")
        let terminal = makeRecording(id: "terminal", status: "error")
        let sources = zip(sourceKeys, [processing, terminal]).map {
            PendantSourceEntity(sourceKey: $0.0, recordingID: $0.1.id)
        }

        let snapshot = try XCTUnwrap(PendantImportPipelineSnapshot.make(
            receipt: receipt,
            sources: sources,
            recordings: [processing, terminal]
        ))
        let presentation = PendantPipelinePresentation.make(
            snapshot: snapshot,
            automaticCleanupEnabled: false
        )

        XCTAssertEqual(snapshot.processingCount, 1)
        XCTAssertEqual(snapshot.processingFailedCount, 1)
        XCTAssertEqual(snapshot.processingFailedRecordingIDs, ["terminal"])
        XCTAssertFalse(snapshot.failedRecordingIDs.contains("terminal"))
        XCTAssertEqual(presentation.copyDetail, "1 processing · 1 processing failed")
        XCTAssertEqual(presentation.copySymbolName, "xmark.circle.fill")
        XCTAssertFalse(presentation.uploadRetryRecordingIDs.contains("terminal"))
    }

    @MainActor
    func testCurrentCardExcludesPriorCleanedReceiptKeepsRetainedReadyReceiptAndKeepsSessionCleanup() throws {
        let launch = Date(timeIntervalSince1970: 1_786_272_000)
        let oldCleanedID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let retainedID = try XCTUnwrap(UUID(uuidString: "BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF"))
        let sessionCleanupID = try XCTUnwrap(UUID(uuidString: "CCCCCCCC-DDDD-EEEE-FFFF-000000000000"))
        let sourceKey = String(repeating: "a", count: 64)

        let oldCleaned = try makeReceipt(
            sourceKeys: [],
            disposition: .cleaned,
            captureID: oldCleanedID,
            now: launch.addingTimeInterval(-120)
        )
        oldCleaned.cleanupCompletedAt = launch.addingTimeInterval(-60)

        let retained = try makeReceipt(
            sourceKeys: [sourceKey],
            disposition: .retained,
            captureID: retainedID,
            now: launch.addingTimeInterval(-30)
        )
        let ready = makeRecording(id: "ready", status: "ready")
        let sources = [PendantSourceEntity(sourceKey: sourceKey, recordingID: ready.id)]

        let selected = PendantImportPipelineSnapshot.currentCard(
            receipts: [oldCleaned, retained],
            sources: sources,
            recordings: [ready],
            sessionCaptureID: nil,
            sessionStartedAt: launch
        )
        XCTAssertEqual(selected?.captureID, retainedID)
        XCTAssertFalse(try XCTUnwrap(selected).hasUnfinishedCopyWork)

        let sessionCleanup = try makeReceipt(
            sourceKeys: [],
            disposition: .cleaned,
            captureID: sessionCleanupID,
            now: launch.addingTimeInterval(60)
        )
        sessionCleanup.cleanupCompletedAt = launch.addingTimeInterval(60)

        XCTAssertEqual(
            PendantImportPipelineSnapshot.currentCard(
                receipts: [oldCleaned, sessionCleanup],
                sources: [],
                recordings: [],
                sessionCaptureID: nil,
                sessionStartedAt: launch
            )?.captureID,
            sessionCleanupID
        )
    }

    @MainActor
    func testHistoryPreservesEvidenceAndResolvesLiveRemapsOrCompletedDeletions() throws {
        let liveKey = String(repeating: "a", count: 64)
        let deletedKey = String(repeating: "b", count: 64)
        let receipt = try makeReceipt(
            sourceKeys: [liveKey, deletedKey],
            disposition: .cleaned
        )
        receipt.recordingRecordedAtMilliseconds = [
            1_765_454_400_000,
            1_765_458_000_000,
        ]
        receipt.recordingDurationMilliseconds = [1234, 5678]
        receipt.submissionCompletedAt = Date(timeIntervalSince1970: 1_786_272_100)

        let liveRecording = makeRecording(id: "server-id", status: "ready")
        let liveSource = PendantSourceEntity(
            sourceKey: liveKey,
            recordingID: "server-id"
        )
        let history = PendantImportHistorySnapshot.make(
            receipt: receipt,
            sources: [liveSource],
            recordings: [liveRecording]
        )

        XCTAssertEqual(history.recordings[0].availability, .linked(recordingID: "server-id"))
        XCTAssertEqual(history.recordings[0].ordinal, 1)
        XCTAssertEqual(
            history.recordings[0].recordedAt,
            Date(timeIntervalSince1970: 1_765_454_400)
        )
        XCTAssertEqual(
            try XCTUnwrap(history.recordings[0].duration),
            1.234,
            accuracy: 0.000_1
        )
        XCTAssertEqual(history.recordings[1].availability, .deleted)
        XCTAssertEqual(history.recordings[1].ordinal, 2)
        XCTAssertEqual(
            history.recordings[1].recordedAt,
            Date(timeIntervalSince1970: 1_765_458_000)
        )
        XCTAssertEqual(
            try XCTUnwrap(history.recordings[1].duration),
            5.678,
            accuracy: 0.000_1
        )
        XCTAssertEqual(history.uploadSummary, "Complete")

        let completedPipeline = try XCTUnwrap(PendantImportPipelineSnapshot.make(
            receipt: receipt,
            sources: [liveSource],
            recordings: [liveRecording]
        ))
        XCTAssertEqual(completedPipeline.waitingCount, 0)
        XCTAssertFalse(completedPipeline.hasUnfinishedCopyWork)
        XCTAssertNil(PendantImportPipelineSnapshot.currentCard(
            receipts: [receipt],
            sources: [liveSource],
            recordings: [liveRecording],
            sessionCaptureID: nil,
            sessionStartedAt: receipt.updatedAt.addingTimeInterval(1)
        ))

        let incompleteLegacyReceipt = try makeReceipt(
            sourceKeys: [liveKey, deletedKey],
            disposition: .retained
        )
        XCTAssertTrue(PendantImportReceiptStore.needsHistoryEvidenceBackfill(
            incompleteLegacyReceipt
        ))
        XCTAssertNil(
            PendantImportReceiptStore.legacySubmissionCompletedAt(
                receipt: incompleteLegacyReceipt,
                allSourceKeysResolveToRecordings: false,
                backendAccepted: false,
                verifiedCompletionState: .clean,
                activeCapture: .none
            )
        )
        XCTAssertEqual(
            PendantImportReceiptStore.legacySubmissionCompletedAt(
                receipt: incompleteLegacyReceipt,
                allSourceKeysResolveToRecordings: true,
                backendAccepted: false,
                verifiedCompletionState: .clean,
                activeCapture: .none
            ),
            incompleteLegacyReceipt.updatedAt
        )
        XCTAssertEqual(
            PendantImportReceiptStore.legacySubmissionCompletedAt(
                receipt: incompleteLegacyReceipt,
                allSourceKeysResolveToRecordings: false,
                backendAccepted: true,
                verifiedCompletionState: .clean,
                activeCapture: .none
            ),
            incompleteLegacyReceipt.updatedAt
        )
        XCTAssertNil(try PendantImportReceiptStore.legacySubmissionCompletedAt(
            receipt: incompleteLegacyReceipt,
            allSourceKeysResolveToRecordings: true,
            backendAccepted: true,
            verifiedCompletionState: .clean,
            activeCapture: .capture(XCTUnwrap(UUID(
                uuidString: incompleteLegacyReceipt.captureID
            )))
        ))
        XCTAssertEqual(
            PendantImportHistorySnapshot.make(
                receipt: incompleteLegacyReceipt,
                sources: [],
                recordings: []
            ).recordings.map(\.availability),
            [.pending, .pending]
        )

        let cleanedLegacyReceipt = try makeReceipt(
            sourceKeys: [liveKey, deletedKey],
            disposition: .cleaned
        )
        XCTAssertEqual(
            PendantImportReceiptStore.legacySubmissionCompletedAt(
                receipt: cleanedLegacyReceipt,
                allSourceKeysResolveToRecordings: false,
                backendAccepted: false,
                verifiedCompletionState: .clean,
                activeCapture: .none
            ),
            cleanedLegacyReceipt.updatedAt
        )

        let zeroRecordingLegacyReceipt = try makeReceipt(
            sourceKeys: [],
            disposition: .retained
        )
        XCTAssertTrue(PendantImportReceiptStore.needsHistoryEvidenceBackfill(
            zeroRecordingLegacyReceipt
        ))
        XCTAssertEqual(PendantImportHistorySnapshot.make(
            receipt: zeroRecordingLegacyReceipt,
            sources: [],
            recordings: []
        ).uploadSummary, "Pending")
        PendantImportReceiptStore.applyHistoryEvidence(
            to: zeroRecordingLegacyReceipt,
            values: PendantHistoryEvidenceValues(
                diagnosticPageCount: 7,
                diagnosticRecordCount: 13,
                recordingRecordedAtMilliseconds: [],
                recordingDurationMilliseconds: []
            ),
            legacySubmissionCompletedAt: nil
        )
        XCTAssertEqual(zeroRecordingLegacyReceipt.diagnosticPageCount, 7)
        XCTAssertEqual(zeroRecordingLegacyReceipt.diagnosticRecordCount, 13)
        XCTAssertEqual(zeroRecordingLegacyReceipt.historyEvidenceVersion, 1)
        XCTAssertFalse(PendantImportReceiptStore.needsHistoryEvidenceBackfill(
            zeroRecordingLegacyReceipt
        ))

        XCTAssertFalse(PendantPipelinePresentation.make(
            snapshot: makePipelineSnapshot(disposition: .cleaned),
            automaticCleanupEnabled: true
        ).showsCopySummary)
    }

    func testPipelinePresentationSeparatesCopyFromPendantStorageAndRetriesBatch() {
        let technicalError = String(repeating: "x", count: 800)
        let snapshot = makePipelineSnapshot(
            disposition: .retained,
            waiting: 2,
            uploading: 1,
            processing: 3,
            ready: 4,
            failedIDs: ["failed-1", "failed-2"],
            technicalError: technicalError
        )

        let presentation = PendantPipelinePresentation.make(
            snapshot: snapshot,
            automaticCleanupEnabled: false
        )

        XCTAssertEqual(presentation.copyTitle, "Copied 12 recordings to this iPhone")
        XCTAssertEqual(
            presentation.copyDetail,
            "2 waiting · 1 uploading · 3 processing · 4 ready · 2 uploads failed"
        )
        XCTAssertEqual(presentation.uploadRetryRecordingIDs, ["failed-1", "failed-2"])
        XCTAssertEqual(presentation.uploadTechnicalError, technicalError)
        XCTAssertEqual(presentation.storageTitle, "Copied pages remain on Pendant")
        XCTAssertEqual(presentation.storageDetail, "Available after upload")
        XCTAssertEqual(presentation.cleanupAction, .cleanup)
        XCTAssertEqual(presentation.cleanupActionTitle, "Free copied space on Pendant")
        XCTAssertFalse(presentation.cleanupActionEnabled)
    }

    func testManualCleanupBecomesAvailableOnlyAfterUpload() {
        let presentation = PendantPipelinePresentation.make(
            snapshot: makePipelineSnapshot(disposition: .eligible),
            automaticCleanupEnabled: false
        )

        XCTAssertEqual(presentation.cleanupAction, .cleanup)
        XCTAssertEqual(presentation.cleanupActionTitle, "Free copied space on Pendant")
        XCTAssertTrue(presentation.cleanupActionEnabled)
        XCTAssertTrue(presentation.storageDetail?.contains("pages 100–102") == true)
    }

    func testAutomaticPolicyHidesManualCleanupAndExplainsRetainedPages() {
        let presentation = PendantPipelinePresentation.make(
            snapshot: makePipelineSnapshot(disposition: .retained),
            automaticCleanupEnabled: true
        )

        XCTAssertNil(presentation.cleanupAction)
        XCTAssertNil(presentation.cleanupActionTitle)
        XCTAssertEqual(
            presentation.storageDetail,
            "Automatic cleanup will free pages 100–102 after upload."
        )
    }

    func testCleanupFailureOffersRetryAndPreservesExactTechnicalError() {
        let technicalError = String(repeating: "cleanup transport detail ", count: 32)
        let presentation = PendantPipelinePresentation.make(
            snapshot: makePipelineSnapshot(
                disposition: .failed,
                cleanupTechnicalError: technicalError
            ),
            automaticCleanupEnabled: true
        )

        XCTAssertEqual(presentation.storageTitle, "Could not free copied space on Pendant")
        XCTAssertEqual(presentation.storageTechnicalError, technicalError)
        XCTAssertEqual(presentation.cleanupAction, .cleanup)
        XCTAssertEqual(presentation.cleanupActionTitle, "Try cleanup again")
        XCTAssertTrue(presentation.cleanupActionEnabled)
    }

    func testUnconfirmedCleanupOffersQueryOnlyStatusCheck() {
        for disposition in [
            PendantCleanupDisposition.awaitingConfirmation,
            .outcomeUncertain,
        ] {
            let presentation = PendantPipelinePresentation.make(
                snapshot: makePipelineSnapshot(disposition: disposition),
                automaticCleanupEnabled: false
            )

            XCTAssertEqual(presentation.cleanupAction, .checkStatus)
            XCTAssertEqual(presentation.cleanupActionTitle, "Check cleanup status")
            XCTAssertTrue(presentation.cleanupActionEnabled)
        }
    }

    func testCleanedPipelineStatesCopiedPageRangeWasFreed() {
        let presentation = PendantPipelinePresentation.make(
            snapshot: makePipelineSnapshot(disposition: .cleaned),
            automaticCleanupEnabled: false
        )

        XCTAssertEqual(presentation.storageTitle, "Copied space freed on Pendant")
        XCTAssertEqual(presentation.storageDetail, "Freed copied pages 100–102.")
        XCTAssertNil(presentation.cleanupAction)
    }

    func testCleanupSettingsExplainExactPolicyAndShowLastResultWithoutDeviceIdentity() {
        let technicalError = "PendantCleanupCoordinatorError.connectionTimedOut"
        let failed = PendantCleanupSettingsPresentation.make(snapshot: makePipelineSnapshot(
            disposition: .failed,
            cleanupTechnicalError: technicalError
        ))

        XCTAssertEqual(
            failed.toggleTitle,
            "Automatically free Pendant storage after upload"
        )
        XCTAssertEqual(
            failed.policyExplanation,
            "When enabled, Limitlesser immediately frees diagnostic-only page ranges and frees recording page ranges after every recording in that range has finished uploading to your Mac. Turning it off leaves future copied pages on the Pendant."
        )
        XCTAssertEqual(failed.lastCleanupResult, "Failed")
        XCTAssertEqual(failed.technicalError, technicalError)
        XCTAssertFalse(failed.lastCleanupResult.contains("11111111"))

        let cleaned = PendantCleanupSettingsPresentation.make(
            snapshot: makePipelineSnapshot(disposition: .cleaned)
        )
        XCTAssertEqual(cleaned.lastCleanupResult, "Freed copied pages 100–102")
        XCTAssertNil(cleaned.technicalError)
    }

    @MainActor
    func testCleanupSettingsKeepNewestActualCleanupHistoryWhenNewerCopyHasNotRunCleanup()
        throws {
        let cleanedCaptureID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let freshCaptureID = try XCTUnwrap(UUID(uuidString: "BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF"))
        let cleanedAt = Date(timeIntervalSince1970: 1_786_272_100)
        let cleaned = try makeReceipt(
            sourceKeys: [],
            disposition: .cleaned,
            captureID: cleanedCaptureID,
            now: Date(timeIntervalSince1970: 1_786_272_000)
        )
        cleaned.cleanupCompletedAt = cleanedAt
        cleaned.updatedAt = cleanedAt
        let fresh = try makeReceipt(
            sourceKeys: [],
            disposition: .retained,
            captureID: freshCaptureID,
            now: Date(timeIntervalSince1970: 1_786_272_200)
        )

        let snapshot = try XCTUnwrap(PendantImportPipelineSnapshot.latestCleanup(
            receipts: [fresh, cleaned],
            sources: [],
            recordings: []
        ))

        XCTAssertEqual(snapshot.captureID, cleanedCaptureID)
        XCTAssertEqual(
            PendantCleanupSettingsPresentation.make(snapshot: snapshot).lastCleanupResult,
            "Freed copied pages 100–102"
        )
    }

    @MainActor
    func testPipelineShowsIndependentSummariesActionsAndFullErrors() {
        let uploadError = String(repeating: "upload detail ", count: 80)
        let cleanupError = String(repeating: "cleanup detail ", count: 80)
        let presentation = PendantPipelinePresentation.make(
            snapshot: makePipelineSnapshot(
                disposition: .failed,
                failedIDs: ["failed-1", "failed-2"],
                technicalError: uploadError,
                cleanupTechnicalError: cleanupError
            ),
            automaticCleanupEnabled: false
        )

        // PendantPipelineSummaryView binds these 1:1: showsCopySummary drives
        // the copy summary, non-empty retry IDs the retry button, the two
        // technical errors their untruncated detail rows, cleanupAction the
        // cleanup button. (SwiftUI accessibility identifiers are not visible
        // to an in-process walk, so the projection is the testable surface.)
        XCTAssertTrue(presentation.showsCopySummary)
        XCTAssertEqual(presentation.uploadRetryRecordingIDs, ["failed-1", "failed-2"])
        XCTAssertEqual(presentation.uploadTechnicalError, uploadError)
        XCTAssertEqual(presentation.cleanupAction, .cleanup)
        XCTAssertEqual(presentation.storageTechnicalError, cleanupError)
    }

    func testCompletedOpaqueDiagnosticsRemainGreenAndUsePluralGrammar() {
        let bundleURL = URL(fileURLWithPath: "/tmp/plural-diagnostics.pendantcapture")
        let presentation = PendantImportPresentation.make(
            state: .completed(
                imported: 2,
                alreadyImported: 1,
                opaqueDiagnostics: OpaqueDiagnosticsSummary(
                    pageCount: 1997,
                    recordCount: 55612,
                    signatures: [
                        .init(fieldNumber: 77, wireType: 5, occurrenceCount: 55612),
                    ]
                )
            ),
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false,
            completedCaptureBundleURL: bundleURL
        )

        XCTAssertEqual(presentation.tone, .success)
        XCTAssertEqual(
            presentation.detailText,
            "Saved 55,612 device diagnostic records across 1,997 pages for inspection."
        )
    }

    func testCompletedOpaqueDiagnosticsUseSingularGrammar() {
        let presentation = PendantImportPresentation.make(
            state: .completed(
                imported: 0,
                alreadyImported: 0,
                opaqueDiagnostics: OpaqueDiagnosticsSummary(
                    pageCount: 1,
                    recordCount: 1,
                    signatures: [.init(fieldNumber: 77, wireType: 5, occurrenceCount: 1)]
                )
            ),
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false,
            completedCaptureBundleURL: URL(fileURLWithPath: "/tmp/singular.pendantcapture")
        )

        XCTAssertEqual(
            presentation.detailText,
            "Saved 1 device diagnostic record across 1 page for inspection."
        )
    }

    func testButtonEvidencePresentationRequiresVerifiedEvidenceBeforeSharingOrBlocking() {
        let reportURL = URL(fileURLWithPath: "/tmp/button-evidence.json")

        let share = PendantButtonEvidenceSharePresentation.make(
            reportURL: reportURL,
            hasVerifiedEvidence: true,
            automaticCleanupEnabled: false,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(share.reportURL, reportURL)
        XCTAssertNil(share.blocker)

        let absent = PendantButtonEvidenceSharePresentation.make(
            reportURL: reportURL,
            hasVerifiedEvidence: false,
            automaticCleanupEnabled: true,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertNil(absent.reportURL)
        XCTAssertNil(absent.blocker)

        let cleanupEnabled = PendantButtonEvidenceSharePresentation.make(
            reportURL: reportURL,
            hasVerifiedEvidence: true,
            automaticCleanupEnabled: true,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertNil(cleanupEnabled.reportURL)
        XCTAssertNotNil(cleanupEnabled.blocker)
    }

    func testButtonEvidenceExportInputsRefreshWhenAutomaticCleanupChanges() {
        let captureID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

        XCTAssertNotEqual(
            PendantButtonEvidenceExportInputs(
                captureID: captureID,
                automaticCleanupEnabled: true
            ),
            PendantButtonEvidenceExportInputs(
                captureID: captureID,
                automaticCleanupEnabled: false
            )
        )
    }

    @MainActor
    func testRenderedCurrentAndHistoryButtonEvidenceUseGeneratedJSONFromConfinedReceipt()
        async throws {
        let fixture = try await makeButtonEvidenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let bundleURL = try XCTUnwrap(try fixture.model.pendantImportReceipts.resolvedBundleURL(
            captureID: fixture.captureID.uuidString
        ))
        let generatedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendantButtonEvidence", isDirectory: true)
            .appendingPathComponent(
                "\(fixture.captureID.uuidString.lowercased())-button-evidence.json"
            )
        XCTAssertEqual(generatedURL.pathExtension, "json")
        XCTAssertNotEqual(generatedURL, bundleURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: generatedURL.path))

        // SwiftUI accessibility identifiers are not visible to an in-process
        // walk, so the rendered ShareLink branch is proven by its observable
        // side effect: the share action's task exports the evidence JSON.
        let currentHost = RenderedAccessibilityHost(
            PendantCurrentButtonEvidenceSection(
                captureID: fixture.captureID.uuidString,
                automaticCleanupEnabled: false
            )
            .environment(fixture.model)
        )
        let currentGenerated = await currentHost.waitUntil {
            FileManager.default.fileExists(atPath: generatedURL.path)
        }
        XCTAssertTrue(currentGenerated, "current section must export the evidence report")
        XCTAssertFalse(
            try String(decoding: Data(contentsOf: generatedURL), as: UTF8.self)
                .contains(bundleURL.lastPathComponent)
        )

        // The history section wraps the same share action; removing the file
        // first proves the export runs through the history wiring too.
        try FileManager.default.removeItem(at: generatedURL)
        let historyHost = RenderedAccessibilityHost(
            PendantHistoryButtonEvidenceSection(
                captureID: fixture.captureID.uuidString,
                automaticCleanupEnabled: false
            )
            .environment(fixture.model)
        )
        let historyGenerated = await historyHost.waitUntil {
            FileManager.default.fileExists(atPath: generatedURL.path)
        }
        XCTAssertTrue(historyGenerated, "history section must export the evidence report")
    }

    @MainActor
    func testRenderedButtonEvidenceHidesAbsentAndUnconfinedReceipts() async throws {
        let fixture = try await makeButtonEvidenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // automaticCleanupEnabled stays false throughout: with it on, the
        // share action never exports, so nothing below would be proven.
        // The negative is observable as the absence of the evidence JSON.
        let evidenceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendantButtonEvidence", isDirectory: true)
        let absentCaptureID = UUID()

        let absentHost = RenderedAccessibilityHost(
            PendantCurrentButtonEvidenceSection(
                captureID: absentCaptureID.uuidString,
                automaticCleanupEnabled: false
            )
            .environment(fixture.model)
        )
        await absentHost.pump()
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: evidenceDirectory
                .appendingPathComponent(
                    "\(absentCaptureID.uuidString.lowercased())-button-evidence.json"
                ).path
        ))

        let context = ModelContext(fixture.model.container)
        let receipt = try XCTUnwrap(
            try context.fetch(FetchDescriptor<PendantImportReceiptEntity>()).first
        )
        receipt.bundleRelativePath = "../outside.pendantcapture"
        try context.save()
        XCTAssertThrowsError(
            try fixture.model.pendantImportReceipts.resolvedBundleURL(
                captureID: fixture.captureID.uuidString
            )
        )

        let fixtureEvidenceURL = evidenceDirectory.appendingPathComponent(
            "\(fixture.captureID.uuidString.lowercased())-button-evidence.json"
        )
        try? FileManager.default.removeItem(at: fixtureEvidenceURL)
        let unconfinedHost = RenderedAccessibilityHost(
            PendantCurrentButtonEvidenceSection(
                captureID: fixture.captureID.uuidString,
                automaticCleanupEnabled: false
            )
            .environment(fixture.model)
        )
        await unconfinedHost.pump()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixtureEvidenceURL.path))
    }

    func testIdleActionUsesResumeOnlyWhenAResumableImportExists() {
        let fresh = PendantImportPresentation.make(
            state: .idle,
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false
        )
        XCTAssertEqual(fresh.primaryAction, .importRecordings)
        XCTAssertEqual(fresh.primaryActionTitle, "Import recordings")

        let resumable = PendantImportPresentation.make(
            state: .idle,
            hasResumableImport: true,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false
        )
        XCTAssertEqual(resumable.primaryAction, .importRecordings)
        XCTAssertEqual(resumable.primaryActionTitle, "Resume Pendant import")
    }

    func testBusyStateOffersCancel() {
        let presentation = PendantImportPresentation.make(
            state: .checking,
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: true
        )
        XCTAssertEqual(presentation.primaryAction, .cancel)
        XCTAssertEqual(presentation.primaryActionTitle, "Cancel")
    }

    func testFailureOffersOnlyAllowedRecoveryActions() {
        let presentation = PendantImportPresentation.make(
            state: .failed(message: "Copy interrupted", canResume: true, canStartFresh: true),
            hasResumableImport: true,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false
        )
        XCTAssertEqual(presentation.statusText, "Import stopped")
        XCTAssertEqual(presentation.detailText, "Copy interrupted")
        XCTAssertEqual(presentation.primaryAction, .importRecordings)
        XCTAssertEqual(presentation.primaryActionTitle, "Try again")
        XCTAssertTrue(presentation.canStartFreshCopy)

        let noRecovery = PendantImportPresentation.make(
            state: .failed(message: "Unavailable", canResume: false, canStartFresh: false),
            hasResumableImport: false,
            isAvailable: true,
            unavailableReason: nil,
            isBusy: false
        )
        XCTAssertNil(noRecovery.primaryAction)
        XCTAssertFalse(noRecovery.canStartFreshCopy)
    }

    func testUnavailableImportShowsReasonWithoutActions() {
        let presentation = PendantImportPresentation.make(
            state: .idle,
            hasResumableImport: true,
            isAvailable: false,
            unavailableReason: "Bluetooth is unavailable.",
            isBusy: false
        )
        XCTAssertEqual(presentation.statusText, "Pendant import unavailable")
        XCTAssertEqual(presentation.detailText, "Bluetooth is unavailable.")
        XCTAssertNil(presentation.primaryAction)
        XCTAssertFalse(presentation.canStartFreshCopy)
    }

    private func failureEntry(
        captureID: UUID,
        stage: PendantImportFinalizationStage,
        timestamp: Date
    ) -> PendantImportFailureHistoryEntry {
        let active = PendantActiveImport(
            bundleName: "\(captureID.uuidString.lowercased()).pendantcapture",
            captureID: captureID
        )
        return PendantImportFailureHistoryEntry(
            active: active,
            failure: PendantImportTechnicalFailure(
                error: NonDestructivePendantImportError.finalizationFailed(
                    stage: stage,
                    error: PendantTechnicalError(
                        typeName: "ExampleError",
                        domain: "ExampleDomain",
                        code: 42,
                        localizedMessage: "Exact localized detail",
                        reflectedMessage: "Exact reflected detail"
                    )
                ),
                timestamp: timestamp
            )
        )
    }

    @MainActor
    private func makeReceipt(
        sourceKeys: [String],
        disposition: PendantCleanupDisposition,
        captureID: UUID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
        now: Date = Date(timeIntervalSince1970: 1_786_272_000)
    ) throws -> PendantImportReceiptEntity {
        let receipt = try PendantImportReceiptEntity(
            captureID: captureID,
            bundleRelativePath: "PendantCaptures/capture.pendantcapture",
            peripheralIdentifier: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            storageState: StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 102,
                currentStorageSession: 7,
                freeCapturePages: 97,
                totalCapturePages: 100
            ),
            resolvedPageRange: StoragePageRange(resolving: StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 102,
                currentStorageSession: 7,
                freeCapturePages: 97,
                totalCapturePages: 100
            )),
            completionState: .clean,
            orderedSourceKeys: sourceKeys,
            now: now
        )
        receipt.cleanupDisposition = disposition
        return receipt
    }

    @MainActor
    private func makeRecording(
        id: String,
        status: String,
        isLocalOnly: Bool = false,
        stage: String? = nil,
        technicalError: String? = nil
    ) -> RecordingEntity {
        let recording = RecordingEntity(
            id: id,
            title: id,
            createdAt: "2025-12-11T12:00:00",
            status: status,
            isLocalOnly: isLocalOnly
        )
        recording.lastUploadStage = stage
        recording.lastUploadError = technicalError
        return recording
    }

    private func makePipelineSnapshot(
        disposition: PendantCleanupDisposition,
        waiting: Int = 0,
        uploading: Int = 0,
        processing: Int = 0,
        processingFailed: Int = 0,
        ready: Int = 1,
        failedIDs: [String] = [],
        technicalError: String? = nil,
        cleanupTechnicalError: String? = nil
    ) -> PendantImportPipelineSnapshot {
        PendantImportPipelineSnapshot(
            captureID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            copiedRecordingCount: waiting + uploading + processing + processingFailed + ready + failedIDs
                .count,
            waitingCount: waiting,
            uploadingCount: uploading,
            processingCount: processing,
            processingFailedCount: processingFailed,
            readyCount: ready,
            uploadFailedCount: failedIDs.count,
            failedRecordingIDs: failedIDs,
            processingFailedRecordingIDs: [],
            firstTechnicalError: technicalError,
            rangeFirstPage: 100,
            rangeLastPage: 102,
            rangeCount: 3,
            cleanupDisposition: disposition,
            cleanupFailureStage: cleanupTechnicalError == nil ? nil : "connection",
            cleanupFailureMessage: cleanupTechnicalError,
            cleanupFailureAt: cleanupTechnicalError == nil
                ? nil
                : Date(timeIntervalSince1970: 1_786_272_000),
            cleanupCompletedAt: disposition == .cleaned
                ? Date(timeIntervalSince1970: 1_786_272_100)
                : nil,
            updatedAt: Date(timeIntervalSince1970: 1_786_272_000)
        )
    }

    @MainActor
    private func makeButtonEvidenceFixture() async throws -> ButtonEvidenceFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "limitlesser-button-evidence-presentation-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let peripheral = try XCTUnwrap(
            UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        )
        let writer = try CaptureBundleWriter(
            parentDirectory: root,
            metadata: CaptureMetadata(
                applicationBuild: "tests",
                platformVersion: "tests",
                peripheralIdentifier: peripheral,
                expectedOldestPage: 100,
                expectedStorageSession: 7
            )
        )
        var envelope = WireWriter()
        try envelope.appendVarint(fieldNumber: 1, value: 2)
        var wrapper = WireWriter()
        try wrapper.appendBytes(fieldNumber: 3, value: envelope.data)
        var pageData = WireWriter()
        try pageData.appendVarint(fieldNumber: 1, value: 123_456)
        try pageData.appendBytes(fieldNumber: 3, value: wrapper.data)
        let page = FlashPage(
            index: 100,
            session: 7,
            sequence: 1,
            timestampMilliseconds: 123_456,
            markers: .init(),
            rawData: pageData.data,
            opusFrames: [],
            classification: .audio
        )
        _ = try await writer.persistFlashPage(page)
        let manifest = try await writer.close(.clean)
        let storageState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 101,
            currentStorageSession: 7,
            freeCapturePages: 99,
            totalCapturePages: 100
        )
        let container = try StoreSupport.container(inMemory: true)
        let defaults = try XCTUnwrap(
            UserDefaults(suiteName: "button-evidence-presentation-\(UUID().uuidString)")
        )
        let model = AppModel(
            defaults: defaults,
            persistentContainerFactory: { container },
            pendantCaptureRoot: root,
            pendantApplicationSupportDirectory: root
        )
        try model.pendantImportReceipts.upsert(
            batch: PendantEncodedImportBatch(
                bundleURL: writer.bundleURL,
                peripheralIdentifier: peripheral,
                opaqueDiagnostics: .empty,
                recordings: [],
                captureID: manifest.captureID,
                storageState: storageState,
                resolvedPageRange: StoragePageRange(resolving: storageState),
                completionState: .clean
            ),
            submissionComplete: true
        )
        return ButtonEvidenceFixture(root: root, model: model, captureID: manifest.captureID)
    }
}

@MainActor
private struct ButtonEvidenceFixture {
    let root: URL
    let model: AppModel
    let captureID: UUID
}

@MainActor
private final class RenderedAccessibilityHost {
    private let controller: UIHostingController<AnyView>
    private let window: UIWindow

    init(_ content: some View) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            preconditionFailure("expected an active test window scene")
        }
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller = UIHostingController(
            rootView: AnyView(content)
        )
        window.rootViewController = controller
        window.isHidden = false
        layout()
    }

    /// Pumps layout while polling for a side effect of the hosted view's
    /// async work (SwiftUI accessibility identifiers are not vended to an
    /// in-process walk, so rendered branches are proven by what they do).
    func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0 ..< 200 {
            if condition() {
                return true
            }
            layout()
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Gives the hosted view's async work a bounded chance to (wrongly)
    /// produce a side effect before a negative assertion.
    func pump(iterations: Int = 50) async {
        for _ in 0 ..< iterations {
            layout()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func layout() {
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
    }
}

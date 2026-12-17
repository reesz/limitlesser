import Foundation
@testable import PendantBLE
@testable import PendantCapture
import PendantProtocol
import XCTest

@MainActor
final class NonDestructivePendantImporterTests: XCTestCase {
    private let peripheralID = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
    private let captureID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    func testSavedMatchingPeripheralReturnsOnlyVerifiedTargetRecordings() async throws {
        let fixture = makeFixture()
        fixture.transport.startSnapshots = [readySnapshot()]
        fixture.transport.drainRuns = [[
            drainSnapshot(phase: .waitingForStatus),
            drainSnapshot(phase: .draining, durableThrough: 101),
            drainSnapshot(
                phase: .safelyStopped(.caughtUp),
                durableThrough: 102,
                recordModeRestored: true,
                transportState: .recordingToFlash(peripheralID)
            ),
        ]]
        let progress = ProgressRecorder()
        fixture.importer.progressHandler = { progress.append($0) }

        let batch = try await fixture.importer.importAll()

        XCTAssertEqual(fixture.order.values, ["activate", "transport"])
        XCTAssertEqual(fixture.transport.startCount, 1)
        XCTAssertEqual(fixture.transport.beginDrainCount, 1)
        XCTAssertEqual(fixture.transport.stopCount, 1)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean])
        XCTAssertEqual(batch.bundleURL.standardizedFileURL, fixture.bundleURL.standardizedFileURL)
        XCTAssertEqual(batch.captureID, captureID)
        XCTAssertEqual(batch.peripheralIdentifier, peripheralID)
        XCTAssertEqual(batch.storageState, storageState())
        XCTAssertEqual(batch.resolvedPageRange.firstPage, 100)
        XCTAssertEqual(batch.resolvedPageRange.lastPage, 102)
        XCTAssertEqual(batch.recordings.count, 1)
        XCTAssertEqual(batch.recordings.first?.packetCount, 3)
        XCTAssertEqual(progress.values, [
            .connecting,
            .checkingStorage,
            .downloading(completed: 2, total: 3),
            .downloading(completed: 3, total: 3),
            .restoringRecordMode,
            .verifying,
        ])
    }

    func testFirstRunDiscoversAndReturnsCommandCapablePeripheralIdentifier() async throws {
        let staleSnapshotID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let fixture = makeFixture(knownPeripheralIdentifier: nil)
        fixture.transport.startSnapshots = [snapshot(
            transportState: .ready(peripheralID),
            peripheralIdentifier: staleSnapshotID
        )]
        fixture.transport.drainRuns = [[drainSnapshot(
            phase: .safelyStopped(.caughtUp),
            durableThrough: 102,
            recordModeRestored: true,
            transportState: .recordingToFlash(peripheralID)
        )]]

        let batch = try await fixture.importer.importAll()

        XCTAssertEqual(batch.peripheralIdentifier, peripheralID)
        XCTAssertEqual(fixture.transport.beginDrainCount, 1)
    }

    func testActivationBoundPeripheralIsUsedBeforeTransportOnFirstResume() async throws {
        let fixture = makeFixture(
            knownPeripheralIdentifier: nil,
            activationBoundPeripheralIdentifier: peripheralID
        )
        fixture.transport.startSnapshots = [readySnapshot()]
        fixture.transport.drainRuns = [[drainSnapshot(
            phase: .safelyStopped(.caughtUp),
            durableThrough: 102,
            recordModeRestored: true,
            transportState: .recordingToFlash(peripheralID)
        )]]

        let batch = try await fixture.importer.importAll()

        XCTAssertEqual(batch.peripheralIdentifier, peripheralID)
        XCTAssertEqual(fixture.order.values, ["activate", "transport"])
    }

    func testActivationAndSavedPeripheralConflictFailsBeforeTransport() async {
        let savedPeripheralID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let fixture = makeFixture(
            knownPeripheralIdentifier: savedPeripheralID,
            activationBoundPeripheralIdentifier: peripheralID
        )
        fixture.transport.startSnapshots = [readySnapshot()]

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(
                error as? NonDestructivePendantImportError,
                .unexpectedPeripheralIdentifier(
                    expected: savedPeripheralID,
                    actual: peripheralID
                )
            )
        }
        XCTAssertEqual(fixture.order.values, ["activate"])
        XCTAssertEqual(fixture.transport.startCount, 0)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testSavedPeripheralMismatchFailsBeforeStartingDrain() async {
        let savedPeripheralID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let fixture = makeFixture(knownPeripheralIdentifier: savedPeripheralID)
        fixture.transport.startSnapshots = [snapshot(
            transportState: .ready(peripheralID),
            peripheralIdentifier: savedPeripheralID
        )]

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(
                error as? NonDestructivePendantImportError,
                .unexpectedPeripheralIdentifier(
                    expected: savedPeripheralID,
                    actual: peripheralID
                )
            )
        }
        XCTAssertEqual(fixture.transport.beginDrainCount, 0)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testEmptyStorageSucceedsWithoutRecordingsOrSecondDrainStart() async throws {
        let state = storageState(oldest: 100, newest: 100, free: 2_000)
        let fixture = makeFixture(storageState: state, pages: [])
        fixture.transport.startSnapshots = [readySnapshot()]
        fixture.transport.drainRuns = [[drainSnapshot(
            state: state,
            phase: .safelyStopped(.caughtUp),
            durableThrough: nil,
            recordModeRestored: true,
            transportState: .recordingToFlash(peripheralID)
        )]]

        let batch = try await fixture.importer.importAll()

        XCTAssertTrue(batch.resolvedPageRange.isEmpty)
        XCTAssertTrue(batch.recordings.isEmpty)
        XCTAssertEqual(fixture.transport.beginDrainCount, 1)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean])
    }

    func testFatalConnectionSnapshotStopsAndClosesInterrupted() async {
        let fixture = makeFixture()
        fixture.transport.startSnapshots = [snapshot(
            transportState: .failed(.fatal(code: "connect", message: "timed out"))
        )]

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(
                error as? NonDestructivePendantImportError,
                .transportFailed(.fatal(code: "connect", message: "timed out"))
            )
        }
        XCTAssertEqual(fixture.transport.beginDrainCount, 0)
        XCTAssertEqual(fixture.transport.stopCount, 1)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testActivationFailureClosesInterruptedWithoutConstructingTransport() async {
        let fixture = makeFixture(activationError: TestError.activation)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? TestError, .activation)
        }

        XCTAssertEqual(fixture.order.values, ["activate"])
        XCTAssertEqual(fixture.transport.startCount, 0)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testCancellationDuringActivationClosesInterruptedWithoutConstructingTransport() async {
        let fixture = makeFixture(activationShouldBlock: true)
        let task = Task { try await fixture.importer.importAll() }
        var activationStarted = false
        for _ in 0 ..< 1_000 {
            if await fixture.store.activationStarted {
                activationStarted = true
                break
            }
            await Task.yield()
        }
        XCTAssertTrue(activationStarted)

        fixture.importer.cancel()
        await XCTAssertThrowsErrorAsync(try await task.value) { error in
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(fixture.order.values, ["activate"])
        XCTAssertEqual(fixture.transport.startCount, 0)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testRecoverableDisconnectRestartsOnlyThroughNonDestructiveDrainBoundary() async throws {
        let fixture = makeFixture()
        fixture.transport.startSnapshots = [readySnapshot()]
        fixture.transport.drainRuns = [
            [drainSnapshot(phase: .draining, durableThrough: 100)],
            [drainSnapshot(
                phase: .safelyStopped(.caughtUp),
                durableThrough: 102,
                recordModeRestored: true,
                transportState: .recordingToFlash(peripheralID)
            )],
        ]
        fixture.transport.afterDrainRun = { transport, run in
            guard run == 1 else { return }
            transport.emit(self.drainSnapshot(
                phase: .disconnected,
                durableThrough: 100,
                transportState: .reconnecting(self.peripheralID, attempt: 1)
            ))
            transport.emit(self.readySnapshot())
        }

        let batch = try await fixture.importer.importAll()

        XCTAssertEqual(batch.recordings.count, 1)
        XCTAssertEqual(fixture.transport.beginDrainCount, 2)
        XCTAssertEqual(fixture.transport.stopCount, 1)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean])
    }

    func testReconnectToDifferentPeripheralFailsBeforeSecondDrain() async {
        let reconnectedPeripheralID = UUID(
            uuidString: "11111111-2222-3333-4444-555555555555"
        )!
        let fixture = makeFixture(knownPeripheralIdentifier: nil)
        fixture.transport.startSnapshots = [readySnapshot()]
        fixture.transport.drainRuns = [
            [drainSnapshot(phase: .draining, durableThrough: 100)],
            [drainSnapshot(
                phase: .safelyStopped(.caughtUp),
                durableThrough: 102,
                recordModeRestored: true,
                transportState: .recordingToFlash(reconnectedPeripheralID)
            )],
        ]
        fixture.transport.afterDrainRun = { transport, run in
            guard run == 1 else { return }
            transport.emit(self.drainSnapshot(
                phase: .disconnected,
                durableThrough: 100,
                transportState: .reconnecting(self.peripheralID, attempt: 1)
            ))
            transport.emit(self.snapshot(transportState: .ready(reconnectedPeripheralID)))
        }

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(
                error as? NonDestructivePendantImportError,
                .unexpectedPeripheralIdentifier(
                    expected: peripheralID,
                    actual: reconnectedPeripheralID
                )
            )
        }
        XCTAssertEqual(fixture.transport.beginDrainCount, 1)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testParseFailurePreservesInterruptedCapture() async {
        await assertDrainFailure(.parseFailure)
    }

    func testRecordModeRestorationIsRequiredBeforeCleanClose() async {
        let fixture = makeFixture()
        fixture.transport.startSnapshots = [readySnapshot()]
        fixture.transport.drainRuns = [[drainSnapshot(
            phase: .safelyStopped(.caughtUp),
            durableThrough: 102,
            recordModeRestored: false
        )]]

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .recordModeNotRestored)
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testVerificationFailureAfterCleanSealPreservesCleanDiagnostic() async {
        let fixture = makeFixture(verifierError: TestError.verification)
        configureSuccessfulDrain(fixture.transport)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? TestError, .verification)
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean])
    }

    func testTransportStopFailurePreservesTypedNSErrorFinalizationDetails() async {
        let fixture = makeFixture(
            stopError: NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileWriteUnknown.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "transport stop failed"]
            )
        )
        configureSuccessfulDrain(fixture.transport)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            guard case let .finalizationFailed(stage, technicalError) =
                error as? NonDestructivePendantImportError
            else {
                return XCTFail("expected a typed transport finalization failure")
            }
            XCTAssertEqual(stage, .stoppingTransport)
            XCTAssertEqual(technicalError.typeName, "NSError")
            XCTAssertEqual(technicalError.domain, NSCocoaErrorDomain)
            XCTAssertEqual(technicalError.code, CocoaError.fileWriteUnknown.rawValue)
            XCTAssertEqual(technicalError.localizedMessage, "transport stop failed")
            XCTAssertTrue(technicalError.reflectedMessage.contains("transport stop failed"))
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testCleanCloseFailurePreservesTypedNSErrorFinalizationDetails() async {
        let fixture = makeFixture(
            closeError: NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileWriteUnknown.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "capture seal failed"]
            )
        )
        configureSuccessfulDrain(fixture.transport)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            guard case let .finalizationFailed(stage, technicalError) =
                error as? NonDestructivePendantImportError
            else {
                return XCTFail("expected a typed capture finalization failure")
            }
            XCTAssertEqual(stage, .sealingCapture)
            XCTAssertEqual(technicalError.typeName, "NSError")
            XCTAssertEqual(technicalError.domain, NSCocoaErrorDomain)
            XCTAssertEqual(technicalError.code, CocoaError.fileWriteUnknown.rawValue)
            XCTAssertEqual(technicalError.localizedMessage, "capture seal failed")
            XCTAssertTrue(technicalError.reflectedMessage.contains("capture seal failed"))
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean, .interrupted])
    }

    func testCaptureIdentityMismatchAfterCleanSealReturnsNoBatch() async {
        let wrongID = UUID(uuidString: "FFFFFFFF-EEEE-DDDD-CCCC-BBBBBBBBBBBB")!
        let fixture = makeFixture(verifiedCaptureID: wrongID)
        configureSuccessfulDrain(fixture.transport)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .captureIdentityMismatch)
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean])
    }

    func testVerifiedManifestPeripheralMismatchActualFailsAfterCleanSeal() async {
        let wrongPeripheralID = UUID(
            uuidString: "11111111-2222-3333-4444-555555555555"
        )!
        let fixture = makeFixture(
            knownPeripheralIdentifier: nil,
            verifiedPeripheralIdentifier: wrongPeripheralID
        )
        configureSuccessfulDrain(fixture.transport)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .captureIdentityMismatch)
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean])
    }

    func testExactResolvedTargetIsRequired() async {
        let fixture = makeFixture(pages: [verifiedPage(100), verifiedPage(101)])
        configureSuccessfulDrain(fixture.transport)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .verifiedTargetMismatch)
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.clean])
    }

    func testHistoricalPageSessionsImportAsDistinctRecordingGroups() async throws {
        let fixture = makeFixture(pages: [
            verifiedPage(100, session: 6),
            verifiedPage(101, session: 6),
            verifiedPage(102, session: 7),
        ])
        configureSuccessfulDrain(fixture.transport)

        let batch = try await fixture.importer.importAll()

        XCTAssertEqual(batch.storageState.currentStorageSession, 7)
        XCTAssertEqual(batch.resolvedPageRange.firstPage, 100)
        XCTAssertEqual(batch.resolvedPageRange.lastPage, 102)
        XCTAssertEqual(batch.recordings.map(\.storageSession), [6, 7])
        XCTAssertEqual(batch.recordings.map(\.firstPage), [100, 102])
        XCTAssertEqual(batch.recordings.map(\.lastPage), [101, 102])
        XCTAssertEqual(batch.recordings.map(\.packetCount), [2, 1])
    }

    func testCompletedDisabledDrainReturnsVerifierDerivedOpaqueDiagnostics() async throws {
        let fixture = makeFixture(pages: [
            verifiedPage(100, opaqueWrapperSiblings: [
                .init(wrapperOrdinal: 0, fieldNumber: 77, wireType: 5, valueByteCount: 4),
            ]),
            verifiedPage(101),
            verifiedPage(102, opaqueWrapperSiblings: [
                .init(wrapperOrdinal: 0, fieldNumber: 10, wireType: 2, valueByteCount: 3),
                .init(wrapperOrdinal: 1, fieldNumber: 10, wireType: 2, valueByteCount: 5),
            ]),
        ])
        configureSuccessfulDrain(fixture.transport)

        let batch = try await fixture.importer.importAll()

        XCTAssertEqual(batch.opaqueDiagnostics, OpaqueDiagnosticsSummary(
            pageCount: 2,
            recordCount: 3,
            signatures: [
                .init(fieldNumber: 10, wireType: 2, occurrenceCount: 2),
                .init(fieldNumber: 77, wireType: 5, occurrenceCount: 1),
            ]
        ))
    }

    func testMissingNegativeAndFuturePageSessionsDoNotMatchCurrentStorageTarget() async {
        for invalidSession: Int? in [nil, -1, 8] {
            let fixture = makeFixture(pages: [
                verifiedPage(100, session: invalidSession),
                verifiedPage(101),
                verifiedPage(102),
            ])
            configureSuccessfulDrain(fixture.transport)

            await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
                XCTAssertEqual(
                    error as? NonDestructivePendantImportError,
                    .verifiedTargetMismatch
                )
            }
        }
    }

    func testOnlyOneImportCanRunAndCancelStopsAndClosesInterrupted() async {
        let fixture = makeFixture()
        fixture.transport.startSnapshots = [readySnapshot()]
        let began = expectation(description: "drain began")
        fixture.transport.onBeginDrain = { began.fulfill() }
        let first = Task { try await fixture.importer.importAll() }
        await fulfillment(of: [began], timeout: 1)

        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .alreadyImporting)
        }
        fixture.importer.cancel()
        await XCTAssertThrowsErrorAsync(try await first.value) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(fixture.transport.stopCount, 1)
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    func testRetryReportsConnectingAgainAfterCancelledAttempt() async throws {
        let fixture = makeFixture()
        let progress = ProgressRecorder()
        let firstConnecting = expectation(description: "first attempt connected progress")
        var didSeeFirstConnecting = false
        fixture.importer.progressHandler = { value in
            progress.append(value)
            if value == .connecting, !didSeeFirstConnecting {
                didSeeFirstConnecting = true
                firstConnecting.fulfill()
            }
        }

        let first = Task { try await fixture.importer.importAll() }
        await fulfillment(of: [firstConnecting], timeout: 1)
        fixture.importer.cancel()
        await XCTAssertThrowsErrorAsync(try await first.value) { error in
            XCTAssertTrue(error is CancellationError)
        }

        configureSuccessfulDrain(fixture.transport)
        _ = try await fixture.importer.importAll()

        XCTAssertEqual(progress.values.filter { $0 == .connecting }.count, 2)
    }

    func testCancellationDuringConnectionCheckingDownloadRestoreAndVerificationIsInterruptedBeforeSeal() async {
        for phase in CancellationPhase.allCases {
            let verifier = BlockingVerifier(
                capture: verifiedCapture(),
                shouldBlock: phase == .verifying
            )
            let fixture = makeFixture(verifier: verifier)
            let reached = expectation(description: "reached \(phase)")
            fixture.importer.progressHandler = { progress in
                if phase.matches(progress) { reached.fulfill() }
            }
            configureCancellationPhase(phase, fixture: fixture)

            let task = Task { try await fixture.importer.importAll() }
            await fulfillment(of: [reached], timeout: 1)
            fixture.importer.cancel()
            await XCTAssertThrowsErrorAsync(try await task.value) { error in
                XCTAssertTrue(error is CancellationError, "unexpected error for \(phase): \(error)")
            }
            let closedStates = await fixture.store.closedStates
            XCTAssertEqual(
                closedStates,
                phase == .verifying ? [.clean] : [.interrupted],
                "phase: \(phase)"
            )
            XCTAssertEqual(fixture.transport.stopCount, 1, "phase: \(phase)")
        }
    }

    func testBridgeForwardsSafeCaptureEventsButNeverGrantsAcknowledgement() async throws {
        let fixture = makeFixture()
        let bridge = NonDestructivePendantEventBridge(store: fixture.store)
        let event = BLEJournalEvent(
            sequence: 4,
            kind: .notification,
            monotonicNanoseconds: 5,
            wallMilliseconds: 6
        )
        let page = FlashPage(
            index: 100,
            session: 7,
            sequence: nil,
            timestampMilliseconds: 8,
            markers: .init(),
            rawData: Data([1]),
            opusFrames: [Data([0xF8, 1])],
            classification: .audio
        )
        try await bridge.journal(event)
        try await bridge.prepareFlashDrain(storageState: storageState())
        _ = try await bridge.persist(page: page)

        let journalled = await fixture.store.journalled
        let prepared = await fixture.store.prepared
        let persisted = await fixture.store.persisted
        XCTAssertEqual(journalled, [event])
        XCTAssertEqual(prepared, [storageState()])
        XCTAssertEqual(persisted.map(\.index), [100])
        let disabledDecision = await bridge.acknowledgementDecision(
            mode: .disabled,
            manualThrough: nil
        )
        XCTAssertEqual(disabledDecision, .none(reason: "acknowledgement disabled"))
        try await bridge.requireAcknowledgementUntouched()
    }

    func testBridgeLatchesAnyForbiddenAcknowledgementPath() async {
        let fixture = makeFixture()
        let manualBridge = NonDestructivePendantEventBridge(store: fixture.store)
        let manualDecision = await manualBridge.acknowledgementDecision(
            mode: .manual,
            manualThrough: 102
        )
        XCTAssertEqual(manualDecision, .none(reason: "acknowledgement disabled"))
        await XCTAssertThrowsErrorAsync(try await manualBridge.requireAcknowledgementUntouched()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .acknowledgementSafetyViolation)
        }

        let markBridge = NonDestructivePendantEventBridge(store: fixture.store)
        await XCTAssertThrowsErrorAsync(try await markBridge.markAcknowledgementSent(upToIndex: 102)) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .acknowledgementSafetyViolation)
        }
        await XCTAssertThrowsErrorAsync(try await markBridge.requireAcknowledgementUntouched()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .acknowledgementSafetyViolation)
        }
    }

    private func assertDrainFailure(_ reason: FlashDrainStopReason) async {
        let fixture = makeFixture()
        fixture.transport.startSnapshots = [readySnapshot()]
        fixture.transport.drainRuns = [[drainSnapshot(
            phase: .safelyStopped(reason),
            durableThrough: nil,
            recordModeRestored: true,
            transportState: .recordingToFlash(peripheralID)
        )]]
        await XCTAssertThrowsErrorAsync(try await fixture.importer.importAll()) { error in
            XCTAssertEqual(error as? NonDestructivePendantImportError, .drainStopped(reason))
        }
        let closedStates = await fixture.store.closedStates
        XCTAssertEqual(closedStates, [.interrupted])
    }

    private func configureSuccessfulDrain(_ transport: FakePendantImportTransport) {
        transport.startSnapshots = [readySnapshot()]
        transport.drainRuns = [[drainSnapshot(
            phase: .safelyStopped(.caughtUp),
            durableThrough: 102,
            recordModeRestored: true,
            transportState: .recordingToFlash(peripheralID)
        )]]
    }

    private func configureCancellationPhase(
        _ phase: CancellationPhase,
        fixture: Fixture
    ) {
        switch phase {
        case .connecting:
            fixture.transport.startSnapshots = []
        case .checking:
            fixture.transport.startSnapshots = [readySnapshot()]
        case .downloading:
            fixture.transport.startSnapshots = [readySnapshot()]
            fixture.transport.drainRuns = [[drainSnapshot(phase: .draining, durableThrough: 100)]]
        case .restoring:
            fixture.transport.startSnapshots = [readySnapshot()]
            fixture.transport.drainRuns = [[drainSnapshot(
                phase: .returningToRecord(.caughtUp),
                durableThrough: 102
            )]]
        case .verifying:
            fixture.transport.startSnapshots = [readySnapshot()]
            fixture.transport.drainRuns = [[drainSnapshot(
                phase: .safelyStopped(.caughtUp),
                durableThrough: 102,
                recordModeRestored: true,
                transportState: .recordingToFlash(peripheralID)
            )]]
        }
    }

    private func makeFixture(
        storageState: StorageState? = nil,
        pages: [VerifiedFlashPage]? = nil,
        verifiedCaptureID: UUID? = nil,
        verifierError: (any Error)? = nil,
        verifier: BlockingVerifier? = nil,
        stopError: (any Error)? = nil,
        closeError: (any Error)? = nil,
        activationError: (any Error)? = nil,
        activationShouldBlock: Bool = false,
        knownPeripheralIdentifier: UUID? = UUID(
            uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"
        )!,
        activationBoundPeripheralIdentifier: UUID? = nil,
        verifiedPeripheralIdentifier: UUID? = nil
    ) -> Fixture {
        let bundleURL = URL(fileURLWithPath: "/private/tmp/\(captureID.uuidString).pendantcapture")
        let order = LockedStrings()
        let store = FakeCaptureStore(
            activation: PendantCaptureActivation(
                bundleURL: bundleURL,
                captureID: captureID,
                nextJournalSequence: 41,
                boundPeripheralIdentifier: activationBoundPeripheralIdentifier
            ),
            order: order,
            activationError: activationError,
            activationShouldBlock: activationShouldBlock,
            closeError: closeError
        )
        let capture = verifiedCapture(
            captureID: verifiedCaptureID ?? captureID,
            state: storageState ?? self.storageState(),
            pages: pages,
            peripheralIdentifier: verifiedPeripheralIdentifier ?? peripheralID
        )
        let selectedVerifier = verifier ?? BlockingVerifier(capture: capture, error: verifierError)
        let transport = FakePendantImportTransport()
        transport.stopError = stopError
        let importer = NonDestructivePendantImporter(
            captureStore: store,
            knownPeripheralIdentifier: knownPeripheralIdentifier,
            transportFactory: { _, identifier, sequence in
                XCTAssertEqual(
                    identifier,
                    activationBoundPeripheralIdentifier ?? knownPeripheralIdentifier
                )
                XCTAssertEqual(sequence, 41)
                order.append("transport")
                return transport
            },
            verifier: selectedVerifier
        )
        return Fixture(
            importer: importer,
            store: store,
            transport: transport,
            verifier: selectedVerifier,
            order: order,
            bundleURL: bundleURL
        )
    }

    private func verifiedCapture(
        captureID: UUID? = nil,
        state: StorageState? = nil,
        pages: [VerifiedFlashPage]? = nil,
        peripheralIdentifier: UUID? = nil
    ) -> VerifiedFlashCapture {
        let state = state ?? storageState()
        let range = try! StoragePageRange(resolving: state)
        let defaultPages: [VerifiedFlashPage]
        if let last = range.lastPage {
            defaultPages = (range.firstPage ... last).map { verifiedPage($0) }
        } else {
            defaultPages = []
        }
        return VerifiedFlashCapture(
            manifest: CaptureManifest(
                captureID: captureID ?? self.captureID,
                completionState: .clean,
                createdAt: Date(timeIntervalSince1970: 0),
                closedAt: Date(timeIntervalSince1970: 1),
                metadata: CaptureMetadata(
                    peripheralIdentifier: peripheralIdentifier ?? peripheralID,
                    expectedOldestPage: range.firstPage,
                    expectedStorageSession: state.currentStorageSession
                )
            ),
            pages: pages ?? defaultPages
        )
    }

    private func verifiedPage(
        _ index: Int,
        session: Int? = 7,
        opaqueWrapperSiblings: [OpaqueWrapperSibling] = []
    ) -> VerifiedFlashPage {
        let raw = Data([UInt8(truncatingIfNeeded: index)])
        return VerifiedFlashPage(
            key: PageKey(session: session, index: index),
            timestampMilliseconds: Int64(index),
            boundaries: [],
            opusPackets: [Data([0xF8, UInt8(truncatingIfNeeded: index)])],
            rawPageDigest: Digest.sha256(raw),
            opaqueWrapperSiblings: opaqueWrapperSiblings
        )
    }

    private func storageState(
        oldest: Int = 100,
        newest: Int = 103,
        free: Int = 1_997
    ) -> StorageState {
        StorageState(
            oldestFlashPage: oldest,
            newestFlashPage: newest,
            currentStorageSession: 7,
            freeCapturePages: free,
            totalCapturePages: 2_000
        )
    }

    private func readySnapshot() -> PendantCentralSnapshot {
        snapshot(transportState: .ready(peripheralID))
    }

    private func snapshot(
        transportState: TransportState,
        peripheralIdentifier: UUID? = UUID(
            uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"
        )!
    ) -> PendantCentralSnapshot {
        PendantCentralSnapshot(
            authorization: .allowed,
            bluetoothState: .poweredOn,
            transportState: transportState,
            peripheralIdentifier: peripheralIdentifier,
            canWriteWithResponse: true,
            canWriteWithoutResponse: true
        )
    }

    private func drainSnapshot(
        state: StorageState? = nil,
        phase: FlashDrainPhase,
        durableThrough: Int? = nil,
        recordModeRestored: Bool = false,
        transportState: TransportState? = nil
    ) -> PendantCentralSnapshot {
        let state = state ?? storageState()
        return PendantCentralSnapshot(
            authorization: .allowed,
            bluetoothState: .poweredOn,
            transportState: transportState ?? .drainingFlash(peripheralID),
            peripheralIdentifier: peripheralID,
            storageState: state,
            drain: FlashDrainSnapshot(
                phase: phase,
                storageState: state,
                resolvedPageRange: try! StoragePageRange(resolving: state),
                durableContiguousThrough: durableThrough,
                lastAcknowledgedThrough: nil,
                isConnected: true,
                acknowledgementMode: .disabled,
                recordModeRestored: recordModeRestored
            ),
            hasActiveDrainAssociation: true,
            canWriteWithResponse: true,
            canWriteWithoutResponse: true
        )
    }
}

private extension NonDestructivePendantImporterTests {
    struct Fixture {
        let importer: NonDestructivePendantImporter
        let store: FakeCaptureStore
        let transport: FakePendantImportTransport
        let verifier: BlockingVerifier
        let order: LockedStrings
        let bundleURL: URL
    }

    enum CancellationPhase: CaseIterable, Equatable {
        case connecting
        case checking
        case downloading
        case restoring
        case verifying

        func matches(_ progress: NonDestructivePendantImportProgress) -> Bool {
            switch (self, progress) {
            case (.connecting, .connecting),
                 (.checking, .checkingStorage),
                 (.downloading, .downloading),
                 (.restoring, .restoringRecordMode),
                 (.verifying, .verifying):
                true
            default:
                false
            }
        }
    }

    enum TestError: Error, Equatable {
        case activation
        case verification
    }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: String) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [NonDestructivePendantImportProgress] = []

    var values: [NonDestructivePendantImportProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: NonDestructivePendantImportProgress) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}

private actor FakeCaptureStore: NonDestructivePendantCaptureStore {
    let activation: PendantCaptureActivation
    let order: LockedStrings
    let activationError: (any Error)?
    let activationShouldBlock: Bool
    let closeError: (any Error)?
    var closeOverride: PendantClosedCapture?
    private(set) var activationStarted = false
    private(set) var journalled: [BLEJournalEvent] = []
    private(set) var prepared: [StorageState] = []
    private(set) var persisted: [FlashPage] = []
    private(set) var closedStates: [CaptureCompletionState] = []

    init(
        activation: PendantCaptureActivation,
        order: LockedStrings,
        activationError: (any Error)?,
        activationShouldBlock: Bool,
        closeError: (any Error)?
    ) {
        self.activation = activation
        self.order = order
        self.activationError = activationError
        self.activationShouldBlock = activationShouldBlock
        self.closeError = closeError
    }

    func activate() async throws -> PendantCaptureActivation {
        activationStarted = true
        order.append("activate")
        if activationShouldBlock {
            try await Task.sleep(for: .seconds(3_600))
        }
        if let activationError { throw activationError }
        return activation
    }

    func journal(_ event: BLEJournalEvent) async throws {
        journalled.append(event)
    }

    func prepareFlashDrain(storageState: StorageState) async throws {
        prepared.append(storageState)
    }

    func persist(page: FlashPage) async throws -> PageCommit {
        persisted.append(page)
        return PageCommit(
            key: .init(session: page.session, index: page.index),
            rawDigest: Digest.sha256(page.rawData),
            pageDigest: Digest.sha256(Data([2])),
            frameDigests: page.opusFrames.map(Digest.sha256),
            isDurable: true
        )
    }

    func close(_ state: CaptureCompletionState) async throws -> PendantClosedCapture {
        closedStates.append(state)
        if state == .clean, let closeError { throw closeError }
        return closeOverride ?? PendantClosedCapture(
            bundleURL: activation.bundleURL,
            captureID: activation.captureID,
            completionState: state
        )
    }
}

@MainActor
private final class FakePendantImportTransport: NonDestructivePendantTransport {
    var snapshot = PendantCentralSnapshot()
    var snapshotHandler: (@MainActor @Sendable (PendantCentralSnapshot) -> Void)?
    var startSnapshots: [PendantCentralSnapshot] = []
    var drainRuns: [[PendantCentralSnapshot]] = []
    var afterDrainRun: (@MainActor (FakePendantImportTransport, Int) -> Void)?
    var onBeginDrain: (@MainActor () -> Void)?
    var stopError: (any Error)?
    private(set) var startCount = 0
    private(set) var beginDrainCount = 0
    private(set) var stopCount = 0

    func start() {
        startCount += 1
        startSnapshots.forEach(emit)
    }

    func beginNonDestructiveFlashDrain() async throws {
        beginDrainCount += 1
        onBeginDrain?()
        let run = beginDrainCount
        if drainRuns.indices.contains(run - 1) {
            drainRuns[run - 1].forEach(emit)
        }
        afterDrainRun?(self, run)
    }

    func stop() async throws {
        stopCount += 1
        if let stopError { throw stopError }
    }

    func emit(_ value: PendantCentralSnapshot) {
        snapshot = value
        snapshotHandler?(value)
    }
}

private actor BlockingVerifier: NonDestructivePendantCaptureVerifying {
    let capture: VerifiedFlashCapture
    let error: (any Error)?
    let shouldBlock: Bool

    init(
        capture: VerifiedFlashCapture,
        error: (any Error)? = nil,
        shouldBlock: Bool = false
    ) {
        self.capture = capture
        self.error = error
        self.shouldBlock = shouldBlock
    }

    func verifiedFlashCapture(_ bundleURL: URL) async throws -> VerifiedFlashCapture {
        if shouldBlock {
            try await Task.sleep(for: .seconds(3_600))
        }
        if let error { throw error }
        return capture
    }
}

@MainActor
private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ handler: (any Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("expected expression to throw")
    } catch {
        handler(error)
    }
}

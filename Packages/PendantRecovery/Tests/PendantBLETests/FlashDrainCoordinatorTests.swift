import Foundation
import PendantCapture
import PendantProtocol
import TestSupport
import XCTest
@testable import PendantBLE

final class FlashDrainCoordinatorTests: XCTestCase {
    private let peripheralID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private let wallMilliseconds: Int64 = 1_750_000_000_000

    func testStartWaitsForGenuineStatusBeforeEnteringDownloadMode() async throws {
        let harness = makeHarness(mode: .safeAutomatic)

        await harness.coordinator.start(statusTimeout: .seconds(8))

        var operations = await harness.log.values
        XCTAssertEqual(
            operations,
            [
                .send(.setCurrentTime(milliseconds: wallMilliseconds), .responsePreferred),
                .send(.getDeviceStatus, .responsePreferred),
            ]
        )
        let statusDelay = await harness.scheduler.delay(for: .statusTimeout)
        XCTAssertEqual(statusDelay, .seconds(8))

        await harness.coordinator.receive(notification: emptyNotification(sequence: 1))
        operations = await harness.log.values
        XCTAssertFalse(operations.contains(.send(.setMode(.downloadFlash), .responsePreferred)))

        await harness.coordinator.receive(
            notification: statusNotification(sequence: 2, oldest: 100, newest: 102)
        )

        operations = await harness.log.values
        assertOrdered(
            [
                .journal(1),
                .journal(2),
                .prepare(StorageState(
                    oldestFlashPage: 100,
                    newestFlashPage: 102,
                    currentStorageSession: 7,
                    freeCapturePages: 1_997,
                    totalCapturePages: 2_000
                )),
                .send(.setMode(.downloadFlash), .responsePreferred),
            ],
            within: operations
        )
        XCTAssertEqual(operations.last, .send(.setMode(.downloadFlash), .responsePreferred))
        let stallDelay = await harness.scheduler.delay(for: .pageStall)
        XCTAssertEqual(stallDelay, .seconds(30))
    }

    func testWaitingForStatusJournalsAndIgnoresIndexlessRequestResponse() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()

        await harness.coordinator.receive(notification: requestResponseNotification(sequence: 1, requestID: 2))

        let snapshot = await harness.coordinator.snapshot
        let operations = await harness.log.values
        let commands = await harness.sender.sent
        XCTAssertEqual(snapshot.phase, .waitingForStatus)
        XCTAssertTrue(operations.contains(.journal(1)))
        XCTAssertFalse(commands.contains(.init(.setMode(.recordToFlash), .responsePreferred)))
    }

    func testDrainingJournalsAndIgnoresIndexlessRequestResponse() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: requestResponseNotification(sequence: 2, requestID: 3))

        let snapshot = await harness.coordinator.snapshot
        let operations = await harness.log.values
        let commands = await harness.sender.sent
        XCTAssertEqual(snapshot.phase, .draining)
        XCTAssertTrue(operations.contains(.journal(2)))
        XCTAssertFalse(commands.contains(.init(.setMode(.recordToFlash), .responsePreferred)))
    }

    func testCapturePreparationFailureReturnsToRecordWithoutDownloadOrAcknowledgement() async {
        let harness = makeHarness(mode: .safeAutomatic, preparationFailure: true)
        await harness.coordinator.start()

        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        let operations = await harness.log.values
        assertOrdered(
            [
                .journal(1),
                .prepare(StorageState(
                    oldestFlashPage: 100,
                    newestFlashPage: 102,
                    currentStorageSession: 7,
                    freeCapturePages: 1_997,
                    totalCapturePages: 2_000
                )),
                .send(.setMode(.recordToFlash), .responsePreferred),
            ],
            within: operations
        )
        XCTAssertFalse(operations.contains(.send(.setMode(.downloadFlash), .responsePreferred)))
        XCTAssertFalse(operations.contains { operation in
            if case .send(.acknowledgeProcessedPages, _) = operation { return true }
            return false
        })
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.capturePreparationFailure))
    }

    func testStopOrDisconnectDuringSuspendedCapturePreparationCannotEnterDownload() async {
        for disconnects in [false, true] {
            let gate = SuspensionGate()
            await gate.arm()
            let harness = makeHarness(
                mode: .safeAutomatic,
                preparationSuspension: gate
            )
            await harness.coordinator.start()
            let notification = statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 102
            )

            let status = Task {
                await harness.coordinator.receive(
                    notification: notification
                )
            }
            await gate.waitForEntries()
            if disconnects {
                await harness.coordinator.handleDisconnect()
            } else {
                await harness.coordinator.stop(reason: .requested)
            }
            await gate.releaseAll()
            await status.value

            let operations = await harness.log.values
            XCTAssertFalse(operations.contains(
                .send(.setMode(.downloadFlash), .responsePreferred)
            ))
            let snapshot = await harness.coordinator.snapshot
            XCTAssertEqual(
                snapshot.phase,
                disconnects ? .disconnected : .safelyStopped(.requested)
            )
        }
    }

    func testOutOfOrderPagesPersistBeforeLedgerDecisionAndAcknowledgeOnlyContiguousData() async throws {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start(statusTimeout: .seconds(8))
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))
        await harness.coordinator.receive(notification: pageNotification(sequence: 3, pageIndex: 102))
        await harness.coordinator.receive(notification: pageNotification(sequence: 4, pageIndex: 101))

        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands,
            [
                .init(.setCurrentTime(milliseconds: wallMilliseconds), .responsePreferred),
                .init(.getDeviceStatus, .responsePreferred),
                .init(.setMode(.downloadFlash), .responsePreferred),
                .init(.acknowledgeProcessedPages(upToIndex: 100), .responseRequired),
                .init(.acknowledgeProcessedPages(upToIndex: 102), .responseRequired),
                .init(.setMode(.recordToFlash), .responsePreferred),
            ]
        )
        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [100, 102, 101])
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100, 102])

        let operations = await harness.log.values
        assertOrdered(
            [
                .journal(2),
                .persist(100),
                .decision(.safeAutomatic, nil),
                .send(.acknowledgeProcessedPages(upToIndex: 100), .responseRequired),
                .markAcknowledged(100),
                .journal(3),
                .persist(102),
                .decision(.safeAutomatic, nil),
                .journal(4),
                .persist(101),
                .decision(.safeAutomatic, nil),
                .send(.acknowledgeProcessedPages(upToIndex: 102), .responseRequired),
                .markAcknowledged(102),
                .send(.setMode(.recordToFlash), .responsePreferred),
            ],
            within: operations
        )
    }

    func testEveryPageInCompletedPayloadPersistsBeforeOneLedgerDecision() async throws {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start(statusTimeout: .seconds(8))
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 101)
        )
        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101])
        )

        let operations = await harness.log.values
        assertOrdered(
            [
                .journal(2),
                .persist(100),
                .persist(101),
                .decision(.safeAutomatic, nil),
                .send(.acknowledgeProcessedPages(upToIndex: 101), .responseRequired),
                .markAcknowledged(101),
                .send(.setMode(.recordToFlash), .responsePreferred),
            ],
            within: operations
        )
    }

    func testPagesAreJournaledButIgnoredUntilStatusAndAfterDisconnect() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()

        await harness.coordinator.receive(notification: pageNotification(sequence: 1, pageIndex: 100))
        var persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])

        await harness.coordinator.receive(
            notification: statusNotification(sequence: 2, oldest: 100, newest: 102)
        )
        await harness.coordinator.handleDisconnect()
        await harness.coordinator.receive(notification: pageNotification(sequence: 3, pageIndex: 100))

        persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])
        let operations = await harness.log.values
        XCTAssertTrue(operations.contains(.journal(1)))
        XCTAssertTrue(operations.contains(.journal(3)))
        XCTAssertFalse(operations.contains { operation in
            if case .send(.acknowledgeProcessedPages, _) = operation { return true }
            return false
        })
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .disconnected)
    }

    func testDelayedStorageStatusDuringDrainIsJournaledAndIgnored() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(
            notification: statusNotification(sequence: 2, oldest: 100, newest: 102)
        )

        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .draining)
        let operations = await harness.log.values
        assertOrdered([.journal(1), .journal(2)], within: operations)
        XCTAssertEqual(
            operations.filter { $0 == .send(.setMode(.recordToFlash), .responsePreferred) }.count,
            0
        )
    }

    func testDirectCoordinatorReceiveKeepsLaterNotificationBehindBlockedEarlierJournal() async {
        let firstJournalGate = SuspensionGate()
        await firstJournalGate.arm()
        let harness = makeHarness(
            mode: .disabled,
            journalSuspensions: [2: firstJournalGate]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        let coordinator = harness.coordinator
        let firstNotification = pageNotification(sequence: 2, pageIndex: 100)
        let secondNotification = pageNotification(sequence: 3, pageIndex: 101)
        let first = Task {
            await coordinator.receive(notification: firstNotification)
        }
        await firstJournalGate.waitForEntries()
        let second = Task {
            await coordinator.receive(notification: secondNotification)
        }
        await harness.coordinator.waitForQueuedNotificationCount(1)

        var operations = await harness.log.values
        XCTAssertTrue(operations.contains(.journal(2)))
        XCTAssertFalse(operations.contains(.journal(3)))
        XCTAssertFalse(operations.contains(.persist(100)))
        XCTAssertFalse(operations.contains(.persist(101)))

        await firstJournalGate.releaseAll()
        await first.value
        await second.value
        operations = await harness.log.values
        assertOrdered(
            [.journal(2), .persist(100), .journal(3), .persist(101)],
            within: operations
        )
    }

    func testGapNeverAcknowledges() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 101))

        let persisted = await harness.sink.persistedIndexes
        let marked = await harness.sink.markedAcknowledgements
        let sentCommands = await harness.sender.sent
        XCTAssertEqual(persisted, [101])
        XCTAssertEqual(marked, [])
        XCTAssertFalse(sentCommands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
    }

    func testDisabledModePersistsCaughtUpRangeWithoutAcknowledging() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101, 102])
        )

        let persisted = await harness.sink.persistedIndexes
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(persisted, [100, 101, 102])
        XCTAssertEqual(marked, [])
        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
    }

    func testDisabledModePersistsHistoricalSessionsWithoutAcknowledging() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 102,
                session: 7
            )
        )

        await harness.coordinator.receive(
            notification: pagesNotification(
                sequence: 2,
                pageIndexes: [100, 101],
                session: 6
            )
        )
        await harness.coordinator.receive(
            notification: pageNotification(sequence: 3, pageIndex: 102, session: 7)
        )

        let persistedKeys = await harness.sink.persistedKeys
        XCTAssertEqual(persistedKeys, [
            PageKey(session: 6, index: 100),
            PageKey(session: 6, index: 101),
            PageKey(session: 7, index: 102),
        ])
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.storageState?.currentStorageSession, 7)
        XCTAssertEqual(snapshot.resolvedPageRange?.firstPage, 100)
        XCTAssertEqual(snapshot.resolvedPageRange?.lastPage, 102)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.caughtUp))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testDisabledModeRejectsPageWithoutSessionBeforePersistenceOrAcknowledgement() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 100,
                session: 7
            )
        )

        await harness.coordinator.receive(
            notification: pageNotificationWithoutSession(sequence: 2, pageIndex: 100)
        )

        let persistedKeys = await harness.sink.persistedKeys
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(persistedKeys, [])
        XCTAssertEqual(marked, [])
        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.pageSessionMismatch))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testOnlyDisabledModeUsesNonDestructiveImportParsing() async {
        let disabled = makeHarness(mode: .disabled)
        await disabled.coordinator.start()
        await disabled.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100)
        )
        await disabled.coordinator.receive(
            notification: opaqueSiblingPageNotification(sequence: 2, pageIndex: 100)
        )
        let disabledPersisted = await disabled.sink.persistedIndexes
        let disabledSnapshot = await disabled.coordinator.snapshot
        XCTAssertEqual(disabledPersisted, [100])
        XCTAssertEqual(disabledSnapshot.phase, .safelyStopped(.caughtUp))

        for mode in [AcknowledgementMode.manual, .safeAutomatic] {
            let ackCapable = makeHarness(mode: mode)
            await ackCapable.coordinator.start()
            await ackCapable.coordinator.receive(
                notification: statusNotification(sequence: 3, oldest: 100, newest: 100)
            )
            await ackCapable.coordinator.receive(
                notification: opaqueSiblingPageNotification(sequence: 4, pageIndex: 100)
            )
            let persisted = await ackCapable.sink.persistedIndexes
            let snapshot = await ackCapable.coordinator.snapshot
            XCTAssertEqual(persisted, [])
            XCTAssertEqual(snapshot.phase, .safelyStopped(.parseFailure))
        }
    }

    func testDisabledDrainPersistsOpaqueDiagnosticsAndOnlyKnownAudioWithoutAcknowledging() async throws {
        let logPage = diagnosticLogRawPage()
        let opaquePage = opaqueFixed32RawPage()
        let audio = ordinaryAudioRawPage()
        let harness = makeHarness(mode: .disabled, expectedStartIndex: 96_620)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 96_620,
                newest: 96_622,
                session: 4_663
            )
        )
        await harness.coordinator.receive(
            notification: rawPageNotification(
                sequence: 2,
                pageIndex: 96_620,
                session: 4_663,
                rawPage: logPage
            )
        )
        await harness.coordinator.receive(
            notification: rawPageNotification(
                sequence: 3,
                pageIndex: 96_621,
                session: 4_663,
                rawPage: opaquePage
            )
        )
        await harness.coordinator.receive(
            notification: rawPageNotification(
                sequence: 4,
                pageIndex: 96_622,
                session: 4_663,
                rawPage: audio.rawPage
            )
        )

        let persisted = await harness.sink.persistedIndexes
        let rawDigests = await harness.sink.persistedRawDigests
        let frameDigests = await harness.sink.persistedFrameDigests
        XCTAssertEqual(persisted, [96_620, 96_621, 96_622])
        XCTAssertEqual(rawDigests, [logPage, opaquePage, audio.rawPage].map(Digest.sha256))
        XCTAssertEqual(frameDigests, [[], [], [Digest.sha256(audio.frame)]])
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.caughtUp))
        XCTAssertTrue(snapshot.recordModeRestored)

        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        let transcript = try encodedPayloadFieldNumbers(commands)
        XCTAssertFalse(transcript.joined().contains(7))
    }

    func testDisabledDrainMalformedKnownFieldTwoStopsBeforePersistenceWithoutAcknowledging() async throws {
        let harness = makeHarness(mode: .disabled, expectedStartIndex: 96_620)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 96_620,
                newest: 96_620,
                session: 4_663
            )
        )
        await harness.coordinator.receive(
            notification: rawPageNotification(
                sequence: 2,
                pageIndex: 96_620,
                session: 4_663,
                rawPage: malformedKnownAudioRawPage()
            )
        )

        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.parseFailure))
        XCTAssertTrue(snapshot.recordModeRestored)
        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        XCTAssertFalse(try encodedPayloadFieldNumbers(commands).joined().contains(7))
    }

    func testDisabledDrainRejectsInvalidDiagnosticRootPagesWithoutAcknowledging() async throws {
        for (offset, testCase) in FixtureBuilder.invalidDiagnosticRootPages().enumerated() {
            let pageIndex = 96_630 + offset
            let harness = makeHarness(mode: .disabled, expectedStartIndex: pageIndex)
            await harness.coordinator.start()
            await harness.coordinator.receive(
                notification: statusNotification(
                    sequence: UInt64(offset * 2 + 1),
                    oldest: UInt64(pageIndex),
                    newest: UInt64(pageIndex),
                    session: 4_663
                )
            )
            await harness.coordinator.receive(
                notification: rawPageNotification(
                    sequence: UInt64(offset * 2 + 2),
                    pageIndex: UInt64(pageIndex),
                    session: 4_663,
                    rawPage: testCase.rawPage
                )
            )

            let persisted = await harness.sink.persistedIndexes
            XCTAssertEqual(persisted, [], testCase.name)
            let snapshot = await harness.coordinator.snapshot
            XCTAssertEqual(snapshot.phase, .safelyStopped(.parseFailure), testCase.name)
            XCTAssertTrue(snapshot.recordModeRestored, testCase.name)
            let commands = await harness.sender.sent
            XCTAssertFalse(commands.contains { sent in
                if case .acknowledgeProcessedPages = sent.command { return true }
                return false
            }, testCase.name)
            XCTAssertFalse(
                try encodedPayloadFieldNumbers(commands).joined().contains(7),
                testCase.name
            )
        }
    }

    func testDisabledDrainEncodedCommandTranscriptsNeverContainMessageSeven() async throws {
        let caughtUp = makeHarness(mode: .disabled)
        await caughtUp.coordinator.start()
        await caughtUp.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100)
        )
        await caughtUp.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 100)
        )

        let parseFailure = makeHarness(mode: .disabled)
        await parseFailure.coordinator.start()
        await parseFailure.coordinator.receive(
            notification: statusNotification(sequence: 3, oldest: 100, newest: 100)
        )
        await parseFailure.coordinator.receive(
            notification: malformedPageNotification(sequence: 4, pageIndex: 100)
        )

        let disconnected = makeHarness(mode: .disabled)
        await disconnected.coordinator.start()
        await disconnected.coordinator.receive(
            notification: statusNotification(sequence: 5, oldest: 100, newest: 100)
        )
        await disconnected.coordinator.handleDisconnect()

        let stopped = makeHarness(mode: .disabled)
        await stopped.coordinator.start()
        await stopped.coordinator.receive(
            notification: statusNotification(sequence: 6, oldest: 100, newest: 100)
        )
        await stopped.coordinator.stop()

        let fourCommandTranscript: [[UInt64]] = [[6, 30], [21, 30], [8, 30], [8, 30]]
        let threeCommandTranscript: [[UInt64]] = [[6, 30], [21, 30], [8, 30]]
        let caughtUpCommands = await caughtUp.sender.sent
        let parseFailureCommands = await parseFailure.sender.sent
        let disconnectedCommands = await disconnected.sender.sent
        let stoppedCommands = await stopped.sender.sent
        let transcripts = try [
            encodedPayloadFieldNumbers(caughtUpCommands),
            encodedPayloadFieldNumbers(parseFailureCommands),
            encodedPayloadFieldNumbers(disconnectedCommands),
            encodedPayloadFieldNumbers(stoppedCommands),
        ]

        XCTAssertEqual(transcripts, [
            fourCommandTranscript,
            fourCommandTranscript,
            threeCommandTranscript,
            fourCommandTranscript,
        ])
        XCTAssertFalse(transcripts.joined().joined().contains(7))
    }

    func testManualConfirmationRequiresExactSinkDecisionAndNeverClampsRequestedIndex() async {
        let harness = makeHarness(mode: .manual)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101, 102])
        )

        var marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let sent = await harness.coordinator.confirmAcknowledgement(through: 101)
        XCTAssertEqual(
            sent,
            .sent(upToIndex: 101, consumedPromotedAuthorization: false)
        )
        marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [101])
        let rejected = await harness.coordinator.confirmAcknowledgement(through: 500)
        XCTAssertEqual(
            rejected,
            .rejected(
                reason: .ledgerDecisionDidNotMatchRequest(eligibleUpToIndex: 102),
                consumedPromotedAuthorization: false
            )
        )
        marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [101])

        let secondSent = await harness.coordinator.confirmAcknowledgement(through: 102)
        XCTAssertEqual(
            secondSent,
            .sent(upToIndex: 102, consumedPromotedAuthorization: false)
        )
        marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [101, 102])
    }

    func testCaughtUpDisabledDrainCanPromoteOnceToManualThenConfirm() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100)
        )
        await harness.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 100)
        )

        let promoted = await harness.coordinator.enableManualAcknowledgement()
        let secondPromotion = await harness.coordinator.enableManualAcknowledgement()
        XCTAssertTrue(promoted)
        XCTAssertFalse(secondPromotion)

        var commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        var marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])

        let outcome = await harness.coordinator.confirmAcknowledgement(through: 100)
        XCTAssertEqual(
            outcome,
            .sent(upToIndex: 100, consumedPromotedAuthorization: true)
        )

        commands = await harness.sender.sent
        XCTAssertEqual(
            commands.filter { sent in
                sent.command == .acknowledgeProcessedPages(upToIndex: 100)
            }.count,
            1
        )
        marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100])
    }

    func testPromotedManualConfirmationCannotAcknowledgeASecondSequentialCandidate() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 101)
        )
        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101])
        )
        let promoted = await harness.coordinator.enableManualAcknowledgement()
        XCTAssertTrue(promoted)

        let first = await harness.coordinator.confirmAcknowledgement(through: 100)
        let second = await harness.coordinator.confirmAcknowledgement(through: 101)
        XCTAssertEqual(
            first,
            .sent(upToIndex: 100, consumedPromotedAuthorization: true)
        )
        XCTAssertEqual(
            second,
            .rejected(
                reason: .promotedAuthorizationAlreadyConsumed,
                consumedPromotedAuthorization: false
            )
        )

        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands.compactMap { sent -> Int? in
                guard case .acknowledgeProcessedPages(let index) = sent.command else { return nil }
                return index
            },
            [100]
        )
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100])
    }

    func testPromotedManualConfirmationIsConsumedByAnIneligibleFirstAttempt() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100)
        )
        await harness.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 100)
        )
        let promoted = await harness.coordinator.enableManualAcknowledgement()
        XCTAssertTrue(promoted)

        let first = await harness.coordinator.confirmAcknowledgement(through: 99)
        let second = await harness.coordinator.confirmAcknowledgement(through: 100)
        XCTAssertEqual(
            first,
            .rejected(reason: .ledgerNotEligible, consumedPromotedAuthorization: true)
        )
        XCTAssertEqual(
            second,
            .rejected(
                reason: .promotedAuthorizationAlreadyConsumed,
                consumedPromotedAuthorization: false
            )
        )

        let operations = await harness.log.values
        XCTAssertEqual(
            operations.filter {
                if case .decision(.manual, _) = $0 { return true }
                return false
            },
            [.decision(.manual, 99)]
        )
        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains {
            if case .acknowledgeProcessedPages = $0.command { return true }
            return false
        })
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
    }

    func testPromotedManualConfirmationIsConsumedBeforeSuspendedAttemptCompletes() async {
        let gate = SuspensionGate()
        let harness = makeHarness(mode: .disabled, decisionSuspension: gate)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 101)
        )
        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101])
        )
        let promoted = await harness.coordinator.enableManualAcknowledgement()
        XCTAssertTrue(promoted)
        await gate.arm()

        let coordinator = harness.coordinator
        let first = Task { await coordinator.confirmAcknowledgement(through: 100) }
        await gate.waitForEntries()
        let overlapping = Task { await coordinator.confirmAcknowledgement(through: 101) }
        let overlappingOutcome = await overlapping.value
        await gate.releaseAll()
        let firstOutcome = await first.value
        let retryOutcome = await coordinator.confirmAcknowledgement(through: 101)

        XCTAssertEqual(
            firstOutcome,
            .sent(upToIndex: 100, consumedPromotedAuthorization: true)
        )
        XCTAssertEqual(
            overlappingOutcome,
            .rejected(
                reason: .promotedAuthorizationAlreadyConsumed,
                consumedPromotedAuthorization: false
            )
        )
        XCTAssertEqual(
            retryOutcome,
            .rejected(
                reason: .promotedAuthorizationAlreadyConsumed,
                consumedPromotedAuthorization: false
            )
        )

        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands.compactMap { sent -> Int? in
                guard case .acknowledgeProcessedPages(let index) = sent.command else { return nil }
                return index
            },
            [100]
        )
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100])
    }

    func testPromotedManualConfirmationFailureIsExplicitlyConsumedAndCannotRetry() async {
        let acknowledgement = PendantCommand.acknowledgeProcessedPages(upToIndex: 100)
        let harness = makeHarness(
            mode: .disabled,
            commandFailures: [acknowledgement]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100)
        )
        await harness.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 100)
        )
        let promoted = await harness.coordinator.enableManualAcknowledgement()
        XCTAssertTrue(promoted)

        let failed = await harness.coordinator.confirmAcknowledgement(through: 100)
        let retry = await harness.coordinator.confirmAcknowledgement(through: 100)

        XCTAssertEqual(
            failed,
            .failed(reason: .commandSendFailed, consumedPromotedAuthorization: true)
        )
        XCTAssertEqual(
            retry,
            .rejected(
                reason: .promotedAuthorizationAlreadyConsumed,
                consumedPromotedAuthorization: false
            )
        )
        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands.filter { $0.command == acknowledgement }.count,
            1
        )
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
    }

    func testManualPromotionRejectsUnsafePhasesAndAutomaticMode() async {
        let draining = makeHarness(mode: .disabled)
        await draining.coordinator.start()
        await draining.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 101)
        )
        await draining.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 100)
        )
        let rejectedWhileDraining = await draining.coordinator.enableManualAcknowledgement()
        XCTAssertFalse(rejectedWhileDraining)

        await draining.coordinator.handleDisconnect()
        let rejectedAfterDisconnect = await draining.coordinator.enableManualAcknowledgement()
        XCTAssertFalse(rejectedAfterDisconnect)

        let automatic = makeHarness(mode: .safeAutomatic)
        await automatic.coordinator.start()
        await automatic.coordinator.receive(
            notification: statusNotification(sequence: 3, oldest: 100, newest: 100)
        )
        await automatic.coordinator.receive(
            notification: pageNotification(sequence: 4, pageIndex: 100)
        )
        let rejectedAutomatic = await automatic.coordinator.enableManualAcknowledgement()
        XCTAssertFalse(rejectedAutomatic)

        let manufactured = makeHarness(mode: .disabled)
        await manufactured.coordinator.start()
        await manufactured.coordinator.stop(reason: .caughtUp)
        let rejectedManufactured = await manufactured.coordinator.enableManualAcknowledgement()
        XCTAssertFalse(rejectedManufactured)
    }

    func testReturningToRecordIsNonterminalUntilRestorativeWriteCompletes() async {
        let gate = SuspensionGate()
        await gate.arm()
        let record = PendantCommand.setMode(.recordToFlash)
        let harness = makeHarness(
            mode: .disabled,
            commandSuspensions: [.init(record, gate: gate)]
        )
        await harness.coordinator.start()

        let stopping = Task {
            await harness.coordinator.stop(reason: .requested)
        }
        await gate.waitForEntries()

        var snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .returningToRecord(.requested))

        await gate.releaseAll()
        await stopping.value

        snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.requested))
    }

    func testReturningToRecordPublishesCommandFailureOnlyAfterRestorativeWriteFails() async {
        let gate = SuspensionGate()
        await gate.arm()
        let record = PendantCommand.setMode(.recordToFlash)
        let harness = makeHarness(
            mode: .disabled,
            commandFailures: [record],
            commandSuspensions: [.init(record, gate: gate)]
        )
        await harness.coordinator.start()

        let stopping = Task {
            await harness.coordinator.stop(reason: .requested)
        }
        await gate.waitForEntries()

        var snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .returningToRecord(.requested))

        await gate.releaseAll()
        await stopping.value

        snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.commandFailure))
    }

    func testDisconnectWinsOverSuspendedRestorativeWriteSuccessOrFailure() async {
        for fails in [false, true] {
            let gate = SuspensionGate()
            await gate.arm()
            let record = PendantCommand.setMode(.recordToFlash)
            let harness = makeHarness(
                mode: .disabled,
                commandFailures: fails ? [record] : [],
                commandSuspensions: [.init(record, gate: gate)]
            )
            await harness.coordinator.start()

            let stopping = Task {
                await harness.coordinator.stop(reason: .requested)
            }
            await gate.waitForEntries()
            var snapshot = await harness.coordinator.snapshot
            XCTAssertEqual(snapshot.phase, .returningToRecord(.requested))

            await harness.coordinator.handleDisconnect()
            snapshot = await harness.coordinator.snapshot
            XCTAssertEqual(snapshot.phase, .disconnected)

            await gate.releaseAll()
            await stopping.value
            await harness.coordinator.stop(reason: .requested)

            snapshot = await harness.coordinator.snapshot
            XCTAssertEqual(snapshot.phase, .disconnected)
        }
    }

    func testConcurrentStopsShareOneRestorativeWriteAndTerminalResult() async {
        let gate = SuspensionGate()
        await gate.arm()
        let record = PendantCommand.setMode(.recordToFlash)
        let harness = makeHarness(
            mode: .disabled,
            commandSuspensions: [.init(record, gate: gate)]
        )
        await harness.coordinator.start()

        let first = Task { await harness.coordinator.stop(reason: .requested) }
        await gate.waitForEntries()
        let second = Task { await harness.coordinator.stop(reason: .pageStall) }
        await harness.coordinator.waitForReturningStopWaiterCount(1)

        await gate.releaseAll()
        await first.value
        await second.value

        let commands = await harness.sender.sent
        XCTAssertEqual(commands.filter { $0.command == record }.count, 1)
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.requested))
    }

    func testDisconnectResumesConcurrentStopWaiterAndStartCannotSupersedeReturn() async {
        let gate = SuspensionGate()
        await gate.arm()
        let record = PendantCommand.setMode(.recordToFlash)
        let harness = makeHarness(
            mode: .disabled,
            commandSuspensions: [.init(record, gate: gate)]
        )
        await harness.coordinator.start()

        let first = Task { await harness.coordinator.stop(reason: .requested) }
        await gate.waitForEntries()
        let second = Task { await harness.coordinator.stop(reason: .pageStall) }
        await harness.coordinator.waitForReturningStopWaiterCount(1)

        await harness.coordinator.start()
        var snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .returningToRecord(.requested))
        var commands = await harness.sender.sent
        XCTAssertEqual(commands.filter { $0.command == .getDeviceStatus }.count, 1)

        await harness.coordinator.handleDisconnect()
        await second.value
        snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .disconnected)

        await gate.releaseAll()
        await first.value
        snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .disconnected)
        commands = await harness.sender.sent
        XCTAssertEqual(commands.filter { $0.command == record }.count, 1)
    }

    func testManualConfirmationIsIgnoredAfterDisconnect() async {
        let harness = makeHarness(mode: .manual)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100)
        )
        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))
        await harness.coordinator.handleDisconnect()

        await harness.coordinator.confirmAcknowledgement(through: 100)

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
    }

    func testAcknowledgementRequiresWriteWithResponse() async {
        let harness = makeHarness(mode: .safeAutomatic, canSendWithResponse: false)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.acknowledgementRequiresResponse))
    }

    func testPageFromDifferentStorageSessionStopsBeforePersistence() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100, session: 7)
        )

        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100], session: 8)
        )

        let persisted = await harness.sink.persistedIndexes
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(persisted, [])
        XCTAssertEqual(marked, [])
        let operations = await harness.log.values
        assertOrdered(
            [.journal(2), .send(.setMode(.recordToFlash), .responsePreferred)],
            within: operations
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.pageSessionMismatch))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testStatusAndPageAtIntMaxDoNotOverflowRangeWalk() async {
        let boundary = UInt64(Int.max)
        let harness = makeHarness(mode: .safeAutomatic, expectedStartIndex: Int.max)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: boundary,
                newest: boundary
            )
        )

        await harness.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: boundary)
        )

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [Int.max])
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.durableContiguousThrough, Int.max)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.caughtUp))
    }

    func testExclusiveCursorStopsCaughtUpAtActualLastPage() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 103,
                freePages: 1_997
            )
        )

        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101, 102])
        )

        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.resolvedPageRange?.firstPage, 100)
        XCTAssertEqual(snapshot.resolvedPageRange?.lastPage, 102)
        XCTAssertEqual(snapshot.resolvedPageRange?.count, 3)
        XCTAssertEqual(snapshot.durableContiguousThrough, 102)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.caughtUp))
        XCTAssertTrue(snapshot.recordModeRestored)
        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
    }

    func testExclusiveCursorBoundsAutomaticAcknowledgementAtActualLastPage() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 103,
                freePages: 1_997
            )
        )

        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101, 102])
        )

        let commands = await harness.sender.sent
        XCTAssertTrue(commands.contains(
            .init(.acknowledgeProcessedPages(upToIndex: 102), .responseRequired)
        ))
        XCTAssertFalse(commands.contains(
            .init(.acknowledgeProcessedPages(upToIndex: 103), .responseRequired)
        ))
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [102])
    }

    func testExclusiveCursorPageIsRejectedBeforePersistence() async {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 103,
                freePages: 1_997
            )
        )

        await harness.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 103)
        )

        let persistedIndexes = await harness.sink.persistedIndexes
        XCTAssertEqual(persistedIndexes, [])
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.resolvedPageRange?.lastPage, 102)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.pageOutsideStorageRange))
    }

    func testEmptyStoragePreparesAndRestoresWithoutDownloadOrAcknowledgement() async throws {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 100,
                freePages: 2_000
            )
        )

        let expectedState = StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 100,
            currentStorageSession: 7,
            freeCapturePages: 2_000,
            totalCapturePages: 2_000
        )
        let operations = await harness.log.values
        assertOrdered(
            [
                .prepare(expectedState),
                .send(.setMode(.recordToFlash), .responsePreferred),
            ],
            within: operations
        )
        XCTAssertFalse(operations.contains(.send(.setMode(.downloadFlash), .responsePreferred)))

        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.storageState, expectedState)
        XCTAssertEqual(snapshot.resolvedPageRange?.count, 0)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.caughtUp))
        XCTAssertTrue(snapshot.recordModeRestored)
        XCTAssertNil(snapshot.durableContiguousThrough)
        let promoted = await harness.coordinator.enableManualAcknowledgement()
        XCTAssertFalse(promoted)

        let commands = await harness.sender.sent
        let transcript = try encodedPayloadFieldNumbers(commands)
        XCTAssertEqual(transcript, [[6, 30], [21, 30], [8, 30]])
        XCTAssertFalse(transcript.joined().contains(7))
    }

    func testInconsistentAccountingRestoresWithoutPreparationDownloadOrAcknowledgement() async throws {
        let harness = makeHarness(mode: .disabled)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(
                sequence: 1,
                oldest: 100,
                newest: 103,
                freePages: 1_998
            )
        )

        let operations = await harness.log.values
        XCTAssertFalse(operations.contains { operation in
            if case .prepare = operation { return true }
            return false
        })
        XCTAssertFalse(operations.contains(.send(.setMode(.downloadFlash), .responsePreferred)))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.storageState, StorageState(
            oldestFlashPage: 100,
            newestFlashPage: 103,
            currentStorageSession: 7,
            freeCapturePages: 1_998,
            totalCapturePages: 2_000
        ))
        XCTAssertNil(snapshot.resolvedPageRange)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.invalidStorageRange))
        XCTAssertTrue(snapshot.recordModeRestored)

        let commands = await harness.sender.sent
        let transcript = try encodedPayloadFieldNumbers(commands)
        XCTAssertEqual(transcript, [[6, 30], [21, 30], [8, 30]])
        XCTAssertFalse(transcript.joined().contains(7))
    }

    func testReversedStatusRangeNeverEntersDownloadMode() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()

        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 102, newest: 100)
        )

        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains(.init(.setMode(.downloadFlash), .responsePreferred)))
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.invalidStorageRange))
    }

    func testClockSyncFailureStopsBeforeStatusRequestAndReturnsToRecordMode() async {
        let failingCommand = PendantCommand.setCurrentTime(milliseconds: wallMilliseconds)
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandFailures: [failingCommand]
        )

        await harness.coordinator.start()

        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands,
            [
                .init(failingCommand, .responsePreferred),
                .init(.setMode(.recordToFlash), .responsePreferred),
            ]
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.commandFailure))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testStatusTimeoutIsDeterministicAndReturnsToRecordMode() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start(statusTimeout: .seconds(8))

        await harness.scheduler.fire(.statusTimeout)

        let commands = await harness.sender.sent
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.statusTimeout))
    }

    func testThirtySecondPageStallReturnsToRecordMode() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let delay = await harness.scheduler.delay(for: .pageStall)
        XCTAssertEqual(delay, .seconds(30))

        await harness.scheduler.fire(.pageStall)

        let commands = await harness.sender.sent
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.pageStall))
    }

    func testNonNotificationIsJournaledBeforeRejection() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        let event = BLEJournalEvent(
            sequence: 9,
            kind: .transportError,
            monotonicNanoseconds: 9,
            wallMilliseconds: wallMilliseconds,
            payload: Data([0xFF])
        )

        await harness.coordinator.receive(notification: event)

        assertOrdered(
            [
                .journal(9),
                .send(.setMode(.recordToFlash), .responsePreferred),
            ],
            within: await harness.log.values
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.invalidNotification))
    }

    func testMissingPayloadIsJournaledBeforeRejection() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        let event = BLEJournalEvent(
            sequence: 10,
            kind: .notification,
            monotonicNanoseconds: 10,
            wallMilliseconds: wallMilliseconds,
            payload: nil
        )

        await harness.coordinator.receive(notification: event)

        assertOrdered(
            [
                .journal(10),
                .send(.setMode(.recordToFlash), .responsePreferred),
            ],
            within: await harness.log.values
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.missingNotificationPayload))
    }

    func testJournalFailurePreventsDecodePersistAndAcknowledgement() async {
        let harness = makeHarness(mode: .safeAutomatic, journalFailures: [2])
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))

        let persisted = await harness.sink.persistedIndexes
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(persisted, [])
        XCTAssertEqual(marked, [])
        let operations = await harness.log.values
        assertOrdered(
            [.journal(2), .send(.setMode(.recordToFlash), .responsePreferred)],
            within: operations
        )
    }

    func testParseFailureNeverPersistsOrAcknowledges() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()

        await harness.coordinator.receive(
            notification: notification(sequence: 1, payload: Data([0x08]))
        )

        let persisted = await harness.sink.persistedIndexes
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(persisted, [])
        XCTAssertEqual(marked, [])
        let operations = await harness.log.values
        assertOrdered(
            [.journal(1), .send(.setMode(.recordToFlash), .responsePreferred)],
            within: operations
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.parseFailure))
    }

    func testPersistenceFailureNeverQueriesLedgerOrAcknowledges() async {
        let harness = makeHarness(mode: .safeAutomatic, persistenceFailures: [100])
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))

        let operations = await harness.log.values
        XCTAssertFalse(operations.contains(.decision(.safeAutomatic, nil)))
        XCTAssertFalse(operations.contains { operation in
            if case .send(.acknowledgeProcessedPages, _) = operation { return true }
            return false
        })
        XCTAssertEqual(operations.last, .send(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.persistenceFailure))
    }

    func testConflictingDuplicateStopsWithoutASecondAcknowledgement() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        await harness.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 100, timestampSeed: 1_000)
        )

        await harness.coordinator.receive(
            notification: pageNotification(sequence: 3, pageIndex: 100, timestampSeed: 2_000)
        )

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100])
        let commands = await harness.sender.sent
        let acknowledgements = commands.filter { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        }
        XCTAssertEqual(acknowledgements.count, 1)
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.persistenceFailure))
    }

    func testDisconnectDiscardsPartialAssemblyAndSameSessionResumeUsesDurableProgress() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))

        let partials = fragmentedPageNotifications(
            eventSequences: [3, 5],
            messageIndex: 99,
            pageIndex: 101
        )
        await harness.coordinator.receive(notification: partials[0])
        await harness.coordinator.handleDisconnect()
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 4, oldest: 101, newest: 102)
        )
        await harness.coordinator.receive(notification: partials[1])

        var persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [100])
        await harness.coordinator.receive(notification: pageNotification(sequence: 6, pageIndex: 101))
        await harness.coordinator.receive(notification: pageNotification(sequence: 7, pageIndex: 102))

        persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [100, 101, 102])
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100, 101, 102])
    }

    func testChangedStorageSessionCannotReuseOldDurability() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102, session: 7)
        )
        await harness.coordinator.receive(
            notification: pageNotification(sequence: 2, pageIndex: 100, session: 7)
        )
        await harness.coordinator.handleDisconnect()
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 3, oldest: 100, newest: 102, session: 8)
        )

        await harness.coordinator.receive(
            notification: pageNotification(sequence: 4, pageIndex: 101, session: 8)
        )

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100])
        let snapshot = await harness.coordinator.snapshot
        XCTAssertNil(snapshot.durableContiguousThrough)
    }

    func testCallerCannotManufactureManualCaughtUpEligibility() async {
        let harness = makeHarness(mode: .manual)
        await harness.coordinator.start()
        await harness.coordinator.stop(reason: .caughtUp)

        await harness.coordinator.confirmAcknowledgement(through: 100)

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let operations = await harness.log.values
        XCTAssertFalse(operations.contains(.decision(.manual, 100)))
    }

    func testDisconnectWhileClockSyncIsSuspendedPreventsLaterStatusRequest() async {
        let gate = SuspensionGate()
        await gate.arm()
        let sync = PendantCommand.setCurrentTime(milliseconds: wallMilliseconds)
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandSuspensions: [.init(sync, gate: gate)]
        )
        let coordinator = harness.coordinator
        let start = Task { await coordinator.start() }
        await gate.waitForEntries()

        await coordinator.handleDisconnect()
        await gate.releaseAll()
        await start.value

        let commands = await harness.sender.sent
        XCTAssertEqual(commands, [.init(sync, .responsePreferred)])
        let timeout = await harness.scheduler.delay(for: .statusTimeout)
        XCTAssertNil(timeout)
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .disconnected)
    }

    func testStatusDuringSuspendedClockSyncCannotEnterDownloadOrReplaceRequestedStatus() async {
        let gate = SuspensionGate()
        await gate.arm()
        let sync = PendantCommand.setCurrentTime(milliseconds: wallMilliseconds)
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandSuspensions: [.init(sync, gate: gate)]
        )
        let coordinator = harness.coordinator
        let start = Task { await coordinator.start() }
        await gate.waitForEntries()

        await coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 900, newest: 999)
        )
        var commands = await harness.sender.sent
        XCTAssertFalse(commands.contains(.init(.setMode(.downloadFlash), .responsePreferred)))

        await gate.releaseAll()
        await start.value
        commands = await harness.sender.sent
        XCTAssertTrue(commands.contains(.init(.getDeviceStatus, .responsePreferred)))
        XCTAssertFalse(commands.contains(.init(.setMode(.downloadFlash), .responsePreferred)))

        await coordinator.receive(
            notification: statusNotification(sequence: 2, oldest: 100, newest: 102)
        )
        commands = await harness.sender.sent
        XCTAssertEqual(commands.last, .init(.setMode(.downloadFlash), .responsePreferred))
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.storageState?.oldestFlashPage, 100)
    }

    func testDuplicateStartDuringActiveRunCannotOrphanFirstRun() async {
        let gate = SuspensionGate()
        await gate.arm()
        let sync = PendantCommand.setCurrentTime(milliseconds: wallMilliseconds)
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandSuspensions: [.init(sync, gate: gate)]
        )
        let coordinator = harness.coordinator
        let firstStart = Task { await coordinator.start() }
        await gate.waitForEntries()

        await coordinator.start()
        await gate.releaseAll()
        await firstStart.value

        let commands = await harness.sender.sent
        XCTAssertEqual(commands.filter { $0.command == sync }.count, 1)
        XCTAssertEqual(commands.filter { $0.command == .getDeviceStatus }.count, 1)
        let timeout = await harness.scheduler.delay(for: .statusTimeout)
        XCTAssertEqual(timeout, .seconds(8))
    }

    func testDisconnectWhileDownloadModeIsSuspendedPreventsDrainStateAndTimer() async {
        let gate = SuspensionGate()
        await gate.arm()
        let download = PendantCommand.setMode(.downloadFlash)
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandSuspensions: [.init(download, gate: gate)]
        )
        await harness.coordinator.start()
        let coordinator = harness.coordinator
        let status = statusNotification(sequence: 1, oldest: 100, newest: 102)
        let receive = Task { await coordinator.receive(notification: status) }
        await gate.waitForEntries()

        await coordinator.handleDisconnect()
        await gate.releaseAll()
        await receive.value

        let stall = await harness.scheduler.delay(for: .pageStall)
        XCTAssertNil(stall)
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .disconnected)
    }

    func testStopWhileJournalIsSuspendedPreventsDecodeAndPersistence() async {
        let gate = SuspensionGate()
        await gate.arm()
        let harness = makeHarness(
            mode: .safeAutomatic,
            journalSuspensions: [2: gate]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let coordinator = harness.coordinator
        let page = pageNotification(sequence: 2, pageIndex: 100)
        let receive = Task { await coordinator.receive(notification: page) }
        await gate.waitForEntries()

        await coordinator.stop(reason: .requested)
        await gate.releaseAll()
        await receive.value

        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.requested))
    }

    func testQueuedOldRunStatusIsJournalOnlyAfterStopAndRestart() async {
        let gate = SuspensionGate()
        await gate.arm()
        let harness = makeHarness(
            mode: .safeAutomatic,
            journalSuspensions: [2: gate]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let coordinator = harness.coordinator
        let blockedPage = pageNotification(sequence: 2, pageIndex: 100)
        let staleQueuedStatus = statusNotification(sequence: 3, oldest: 900, newest: 999)
        let first = Task { await coordinator.receive(notification: blockedPage) }
        await gate.waitForEntries()
        let second = Task { await coordinator.receive(notification: staleQueuedStatus) }
        await coordinator.waitForQueuedNotificationCount(1)

        await coordinator.stop(reason: .requested)
        await coordinator.start()
        await gate.releaseAll()
        await first.value
        await second.value

        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])
        let operations = await harness.log.values
        assertOrdered([.journal(2), .journal(3)], within: operations)
        XCTAssertFalse(operations.contains { operation in
            if case .send(.acknowledgeProcessedPages, _) = operation { return true }
            return false
        })
        XCTAssertEqual(
            operations.filter {
                $0 == .send(.setMode(.downloadFlash), .responsePreferred)
            }.count,
            1
        )
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .waitingForStatus)
        XCTAssertNil(snapshot.storageState)
    }

    func testDisconnectWhilePersistenceIsSuspendedPreventsDecisionAndAcknowledgement() async {
        let gate = SuspensionGate()
        await gate.arm()
        let harness = makeHarness(
            mode: .safeAutomatic,
            persistenceSuspensions: [100: gate]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let coordinator = harness.coordinator
        let page = pageNotification(sequence: 2, pageIndex: 100)
        let receive = Task { await coordinator.receive(notification: page) }
        await gate.waitForEntries()

        await coordinator.handleDisconnect()
        await gate.releaseAll()
        await receive.value

        let operations = await harness.log.values
        XCTAssertFalse(operations.contains(.decision(.safeAutomatic, nil)))
        XCTAssertFalse(operations.contains { operation in
            if case .send(.acknowledgeProcessedPages, _) = operation { return true }
            return false
        })
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .disconnected)
    }

    func testStopWhileLedgerDecisionIsSuspendedPreventsAcknowledgement() async {
        let gate = SuspensionGate()
        await gate.arm()
        let harness = makeHarness(
            mode: .safeAutomatic,
            decisionSuspension: gate
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let coordinator = harness.coordinator
        let page = pageNotification(sequence: 2, pageIndex: 100)
        let receive = Task { await coordinator.receive(notification: page) }
        await gate.waitForEntries()

        await coordinator.stop(reason: .requested)
        await gate.releaseAll()
        await receive.value

        let commands = await harness.sender.sent
        XCTAssertFalse(commands.contains { sent in
            if case .acknowledgeProcessedPages = sent.command { return true }
            return false
        })
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.requested))
    }

    func testDisconnectWhileAcknowledgementWriteIsSuspendedPreventsLedgerMark() async {
        let gate = SuspensionGate()
        await gate.arm()
        let acknowledgement = PendantCommand.acknowledgeProcessedPages(upToIndex: 100)
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandSuspensions: [.init(acknowledgement, gate: gate)]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let coordinator = harness.coordinator
        let page = pageNotification(sequence: 2, pageIndex: 100)
        let receive = Task { await coordinator.receive(notification: page) }
        await gate.waitForEntries()

        await coordinator.handleDisconnect()
        await gate.releaseAll()
        await receive.value

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .disconnected)
    }

    func testStopWhileAcknowledgementMarkIsSuspendedCannotReverseStoppedState() async {
        let gate = SuspensionGate()
        await gate.arm()
        let harness = makeHarness(
            mode: .safeAutomatic,
            acknowledgementMarkSuspensions: [100: gate]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let coordinator = harness.coordinator
        let page = pageNotification(sequence: 2, pageIndex: 100)
        let receive = Task { await coordinator.receive(notification: page) }
        await gate.waitForEntries()

        await coordinator.stop(reason: .requested)
        await gate.releaseAll()
        await receive.value

        let snapshot = await coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.requested))
        XCTAssertNil(snapshot.lastAcknowledgedThrough)
    }

    func testConcurrentManualConfirmationsCannotSendDuplicateAcknowledgements() async {
        let gate = SuspensionGate()
        let harness = makeHarness(mode: .manual, decisionSuspension: gate)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 100)
        )
        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))
        await gate.arm()
        let coordinator = harness.coordinator
        let first = Task { await coordinator.confirmAcknowledgement(through: 100) }
        await gate.waitForEntries()

        let second = Task { await coordinator.confirmAcknowledgement(through: 100) }
        let secondOutcome = await second.value
        await gate.releaseAll()
        let firstOutcome = await first.value

        XCTAssertEqual(
            firstOutcome,
            .sent(upToIndex: 100, consumedPromotedAuthorization: false)
        )
        XCTAssertEqual(
            secondOutcome,
            .rejected(
                reason: .acknowledgementAlreadyInFlight,
                consumedPromotedAuthorization: false
            )
        )

        let operations = await harness.log.values
        XCTAssertEqual(
            operations.filter { $0 == .decision(.manual, 100) }.count,
            1
        )
        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands.filter { $0.command == .acknowledgeProcessedPages(upToIndex: 100) }.count,
            1
        )
    }

    func testStatusRequestFailureReturnsToRecordMode() async {
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandFailures: [.getDeviceStatus]
        )

        await harness.coordinator.start()

        let commands = await harness.sender.sent
        XCTAssertEqual(
            Array(commands.suffix(2)),
            [
                .init(.getDeviceStatus, .responsePreferred),
                .init(.setMode(.recordToFlash), .responsePreferred),
            ]
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.commandFailure))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testDownloadModeFailureReturnsToRecordMode() async {
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandFailures: [.setMode(.downloadFlash)]
        )
        await harness.coordinator.start()

        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        let commands = await harness.sender.sent
        XCTAssertEqual(
            Array(commands.suffix(2)),
            [
                .init(.setMode(.downloadFlash), .responsePreferred),
                .init(.setMode(.recordToFlash), .responsePreferred),
            ]
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.commandFailure))
    }

    func testAcknowledgementWriteFailureNeverMarksLedgerAndReturnsToRecordMode() async {
        let acknowledgement = PendantCommand.acknowledgeProcessedPages(upToIndex: 100)
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandFailures: [acknowledgement]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))

        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let commands = await harness.sender.sent
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.commandFailure))
    }

    func testInvalidPersistenceReceiptsNeverReachAcknowledgement() async {
        let faults: [ReceiptFault] = [
            .wrongKey,
            .notDurable,
            .wrongRawDigest,
            .wrongFrameDigests,
        ]

        for fault in faults {
            let harness = makeHarness(
                mode: .safeAutomatic,
                receiptFaults: [100: fault]
            )
            await harness.coordinator.start()
            await harness.coordinator.receive(
                notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
            )
            await harness.coordinator.receive(
                notification: pageNotification(sequence: 2, pageIndex: 100)
            )

            let marked = await harness.sink.markedAcknowledgements
            XCTAssertEqual(marked, [])
            let commands = await harness.sender.sent
            XCTAssertFalse(commands.contains { sent in
                if case .acknowledgeProcessedPages = sent.command { return true }
                return false
            })
            let snapshot = await harness.coordinator.snapshot
            XCTAssertEqual(snapshot.phase, .safelyStopped(.invalidPersistenceReceipt))
        }
    }

    func testAcknowledgementMarkFailureStopsAndPreventsAnyLaterAck() async {
        let harness = makeHarness(
            mode: .safeAutomatic,
            acknowledgementMarkFailures: [100]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 100))

        await harness.coordinator.receive(notification: pageNotification(sequence: 3, pageIndex: 101))

        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands.filter { sent in
                if case .acknowledgeProcessedPages = sent.command { return true }
                return false
            }.count,
            1
        )
        XCTAssertEqual(commands.last, .init(.setMode(.recordToFlash), .responsePreferred))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.acknowledgementCommitFailure))
    }

    func testRecordToFlashFailureIsReportedWithoutRetryLoop() async {
        let harness = makeHarness(
            mode: .safeAutomatic,
            commandFailures: [.setMode(.recordToFlash)]
        )
        await harness.coordinator.start()

        await harness.scheduler.fire(.statusTimeout)

        let commands = await harness.sender.sent
        XCTAssertEqual(
            commands.filter { $0.command == .setMode(.recordToFlash) }.count,
            1
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.commandFailure))
        XCTAssertFalse(snapshot.recordModeRestored)
    }

    func testMatchingDuplicateNotificationIsJournaledButNotRepersistedOrReacknowledged() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )
        let page = pageNotification(sequence: 2, pageIndex: 100)

        await harness.coordinator.receive(notification: page)
        await harness.coordinator.receive(
            notification: notification(sequence: 3, payload: page.payload!)
        )

        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [100])
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [100])
        let operations = await harness.log.values
        assertOrdered([.journal(2), .journal(3)], within: operations)
    }

    func testWrongCharacteristicIsJournaledThenRejectedWithoutParsing() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        let validStatus = statusNotification(sequence: 1, oldest: 100, newest: 102)
        let wrongCharacteristic = BLEJournalEvent(
            sequence: 1,
            kind: .notification,
            monotonicNanoseconds: validStatus.monotonicNanoseconds,
            wallMilliseconds: validStatus.wallMilliseconds,
            peripheralIdentifier: validStatus.peripheralIdentifier,
            characteristicUUID: PendantUUIDs.tx,
            payload: validStatus.payload
        )

        await harness.coordinator.receive(notification: wrongCharacteristic)

        let operations = await harness.log.values
        assertOrdered(
            [.journal(1), .send(.setMode(.recordToFlash), .responsePreferred)],
            within: operations
        )
        XCTAssertFalse(operations.contains(.send(.setMode(.downloadFlash), .responsePreferred)))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .safelyStopped(.unexpectedNotificationCharacteristic))
    }

    func testIdleStatusIsOnlyJournaledBecauseNoStatusRequestExists() async {
        let harness = makeHarness(mode: .safeAutomatic)

        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        let operations = await harness.log.values
        XCTAssertEqual(operations, [.journal(1)])
        let snapshot = await harness.coordinator.snapshot
        XCTAssertEqual(snapshot.phase, .idle)
        XCTAssertNil(snapshot.storageState)
    }

    func testPageBelowParsedStatusRangeStopsBeforePersistence() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 99))

        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let operations = await harness.log.values
        assertOrdered(
            [.journal(2), .send(.setMode(.recordToFlash), .responsePreferred)],
            within: operations
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertNil(snapshot.durableContiguousThrough)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.pageOutsideStorageRange))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testPageAboveParsedStatusRangeStopsBeforePersistence() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(notification: pageNotification(sequence: 2, pageIndex: 103))

        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let operations = await harness.log.values
        assertOrdered(
            [.journal(2), .send(.setMode(.recordToFlash), .responsePreferred)],
            within: operations
        )
        let snapshot = await harness.coordinator.snapshot
        XCTAssertNil(snapshot.durableContiguousThrough)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.pageOutsideStorageRange))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testInvalidLaterPageRejectsWholeDecodedBatchBeforeAnyPersistence() async {
        let harness = makeHarness(mode: .safeAutomatic)
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 103])
        )

        let persisted = await harness.sink.persistedIndexes
        XCTAssertEqual(persisted, [])
        let marked = await harness.sink.markedAcknowledgements
        XCTAssertEqual(marked, [])
        let operations = await harness.log.values
        assertOrdered(
            [.journal(2), .send(.setMode(.recordToFlash), .responsePreferred)],
            within: operations
        )
        XCTAssertFalse(operations.contains(.persist(100)))
        XCTAssertFalse(operations.contains(.persist(103)))
        XCTAssertFalse(operations.contains(.decision(.safeAutomatic, nil)))
        let snapshot = await harness.coordinator.snapshot
        XCTAssertNil(snapshot.durableContiguousThrough)
        XCTAssertEqual(snapshot.phase, .safelyStopped(.pageOutsideStorageRange))
        XCTAssertTrue(snapshot.recordModeRestored)
    }

    func testFailureOnLaterPageInPayloadPreventsAnyLedgerDecisionForThatPayload() async {
        let harness = makeHarness(
            mode: .safeAutomatic,
            persistenceFailures: [101]
        )
        await harness.coordinator.start()
        await harness.coordinator.receive(
            notification: statusNotification(sequence: 1, oldest: 100, newest: 102)
        )

        await harness.coordinator.receive(
            notification: pagesNotification(sequence: 2, pageIndexes: [100, 101])
        )

        let operations = await harness.log.values
        assertOrdered([.persist(100), .persist(101)], within: operations)
        XCTAssertFalse(operations.contains(.decision(.safeAutomatic, nil)))
        XCTAssertFalse(operations.contains { operation in
            if case .send(.acknowledgeProcessedPages, _) = operation { return true }
            return false
        })
        XCTAssertEqual(operations.last, .send(.setMode(.recordToFlash), .responsePreferred))
    }

    private func makeHarness(
        mode: AcknowledgementMode,
        canSendWithResponse: Bool = true,
        commandFailures: [PendantCommand] = [],
        commandSuspensions: [CommandSuspension] = [],
        journalFailures: Set<UInt64> = [],
        journalSuspensions: [UInt64: SuspensionGate] = [:],
        preparationFailure: Bool = false,
        preparationSuspension: SuspensionGate? = nil,
        persistenceFailures: Set<Int> = [],
        persistenceSuspensions: [Int: SuspensionGate] = [:],
        receiptFaults: [Int: ReceiptFault] = [:],
        decisionSuspension: SuspensionGate? = nil,
        acknowledgementMarkFailures: Set<Int> = [],
        acknowledgementMarkSuspensions: [Int: SuspensionGate] = [:],
        expectedStartIndex: Int = 100
    ) -> CoordinatorHarness {
        let log = OperationLog()
        let sender = RecordingCommandSender(
            log: log,
            canSendWithResponse: canSendWithResponse,
            failures: commandFailures,
            suspensions: commandSuspensions
        )
        let sink = LedgerEventSink(
            log: log,
            expectedStartIndex: expectedStartIndex,
            journalFailures: journalFailures,
            journalSuspensions: journalSuspensions,
            preparationFailure: preparationFailure,
            preparationSuspension: preparationSuspension,
            persistenceFailures: persistenceFailures,
            persistenceSuspensions: persistenceSuspensions,
            receiptFaults: receiptFaults,
            decisionSuspension: decisionSuspension,
            acknowledgementMarkFailures: acknowledgementMarkFailures,
            acknowledgementMarkSuspensions: acknowledgementMarkSuspensions
        )
        let scheduler = ManualFlashDrainScheduler()
        let coordinator = FlashDrainCoordinator(
            acknowledgementMode: mode,
            commandSender: sender,
            eventSink: sink,
            timeSource: FixedPendantTimeSource(
                instant: PendantTimeInstant(
                    wallMilliseconds: wallMilliseconds,
                    monotonicNanoseconds: 123_456
                )
            ),
            scheduler: scheduler
        )
        return CoordinatorHarness(
            coordinator: coordinator,
            sender: sender,
            sink: sink,
            scheduler: scheduler,
            log: log
        )
    }

    private func emptyNotification(sequence: UInt64) -> BLEJournalEvent {
        let raw = FixtureBuilder.notification(
            BLEFragment(messageIndex: sequence, sequence: 0, fragmentCount: 1, payload: Data())
        )
        return notification(sequence: sequence, payload: raw)
    }

    private func statusNotification(
        sequence: UInt64,
        oldest: UInt64,
        newest: UInt64,
        session: UInt64 = 7,
        freePages: UInt64? = nil,
        totalPages: UInt64 = 2_000
    ) -> BLEJournalEvent {
        // Existing coordinator fixtures model the upstream inclusive endpoint unless a test
        // explicitly supplies owned-device-style exclusive accounting.
        let inclusiveUsedPages = newest >= oldest ? newest - oldest + 1 : 0
        let resolvedFreePages = freePages ?? totalPages - inclusiveUsedPages
        var storage = WireWriter()
        try! storage.appendVarint(fieldNumber: 1, value: oldest)
        try! storage.appendVarint(fieldNumber: 2, value: newest)
        try! storage.appendVarint(fieldNumber: 3, value: session)
        try! storage.appendVarint(fieldNumber: 4, value: resolvedFreePages)
        try! storage.appendVarint(fieldNumber: 5, value: totalPages)

        var status = WireWriter()
        try! status.appendBytes(fieldNumber: 5, value: storage.data)
        var payload = WireWriter()
        try! payload.appendBytes(fieldNumber: 5, value: status.data)
        let raw = FixtureBuilder.notification(
            BLEFragment(
                messageIndex: sequence,
                sequence: 0,
                fragmentCount: 1,
                payload: payload.data
            )
        )
        return notification(sequence: sequence, payload: raw)
    }

    private func requestResponseNotification(sequence: UInt64, requestID: UInt8) -> BLEJournalEvent {
        notification(
            sequence: sequence,
            payload: Data([0x18, 0x01, 0x22, 0x04, 0x32, 0x02, 0x08, requestID])
        )
    }

    private func pageNotification(
        sequence: UInt64,
        pageIndex: UInt64,
        session: UInt64 = 7,
        timestampSeed: UInt64 = 1_750_000_000_000
    ) -> BLEJournalEvent {
        pagesNotification(
            sequence: sequence,
            pageIndexes: [pageIndex],
            session: session,
            timestampSeed: timestampSeed
        )
    }

    private func pageNotificationWithoutSession(
        sequence: UInt64,
        pageIndex: UInt64
    ) -> BLEJournalEvent {
        var storage = WireWriter()
        try! storage.appendVarint(fieldNumber: 4, value: 0)
        try! storage.appendVarint(fieldNumber: 5, value: pageIndex)
        try! storage.appendBytes(
            fieldNumber: 6,
            value: FixtureBuilder.flashPage(
                timestampMilliseconds: 1_750_000_000_000,
                audioContainers: nil
            )
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [storage.data])
        return notification(
            sequence: sequence,
            payload: FixtureBuilder.notification(BLEFragment(
                messageIndex: sequence,
                sequence: 0,
                fragmentCount: 1,
                payload: payload
            ))
        )
    }

    private func opaqueSiblingPageNotification(
        sequence: UInt64,
        pageIndex: UInt64,
        session: UInt64 = 7
    ) -> BLEJournalEvent {
        let frame = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x4A)
        var opaqueValue = WireWriter()
        try! opaqueValue.appendVarint(fieldNumber: 1, value: 2)
        try! opaqueValue.appendVarint(fieldNumber: 2, value: 1)
        var opaqueWrapper = WireWriter()
        try! opaqueWrapper.appendVarint(fieldNumber: 1, value: 1)
        try! opaqueWrapper.appendBytes(fieldNumber: 3, value: opaqueValue.data)
        var audioValue = WireWriter()
        try! audioValue.appendBytes(fieldNumber: 4, value: frame)
        var audioWrapper = WireWriter()
        try! audioWrapper.appendVarint(fieldNumber: 1, value: 2)
        try! audioWrapper.appendBytes(fieldNumber: 2, value: audioValue.data)
        var rawPage = WireWriter()
        try! rawPage.appendVarint(fieldNumber: 1, value: 1_750_000_000_000)
        try! rawPage.appendVarint(fieldNumber: 2, value: 1)
        try! rawPage.appendBytes(fieldNumber: 3, value: opaqueWrapper.data)
        try! rawPage.appendBytes(fieldNumber: 3, value: audioWrapper.data)

        return rawPageNotification(
            sequence: sequence,
            pageIndex: pageIndex,
            session: session,
            rawPage: rawPage.data
        )
    }

    private func diagnosticLogRawPage() -> Data {
        var wrapper = WireWriter()
        try! wrapper.appendVarint(fieldNumber: 1, value: 1)
        try! wrapper.appendBytes(
            fieldNumber: 10,
            value: Data("5 messages dropped ---\r\n".utf8)
        )
        var rawPage = WireWriter()
        try! rawPage.appendVarint(fieldNumber: 1, value: 1_750_000_000_000)
        try! rawPage.appendVarint(fieldNumber: 2, value: 1)
        try! rawPage.appendBytes(fieldNumber: 3, value: wrapper.data)
        return rawPage.data
    }

    private func opaqueFixed32RawPage() -> Data {
        var wrapper = WireWriter()
        try! wrapper.appendVarint(fieldNumber: 1, value: 1)
        try! wrapper.appendFixed32(fieldNumber: 77, value: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        var rawPage = WireWriter()
        try! rawPage.appendVarint(fieldNumber: 1, value: 1_750_000_000_001)
        try! rawPage.appendVarint(fieldNumber: 2, value: 1)
        try! rawPage.appendBytes(fieldNumber: 3, value: wrapper.data)
        return rawPage.data
    }

    private func ordinaryAudioRawPage() -> (rawPage: Data, frame: Data) {
        let frame = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x4A)
        var audio = WireWriter()
        try! audio.appendBytes(fieldNumber: 4, value: frame)
        var wrapper = WireWriter()
        try! wrapper.appendVarint(fieldNumber: 1, value: 1)
        try! wrapper.appendBytes(fieldNumber: 2, value: audio.data)
        var rawPage = WireWriter()
        try! rawPage.appendVarint(fieldNumber: 1, value: 1_750_000_000_002)
        try! rawPage.appendVarint(fieldNumber: 2, value: 1)
        try! rawPage.appendBytes(fieldNumber: 3, value: wrapper.data)
        return (rawPage.data, frame)
    }

    private func malformedKnownAudioRawPage() -> Data {
        var wrapper = WireWriter()
        try! wrapper.appendVarint(fieldNumber: 1, value: 1)
        try! wrapper.appendBytes(fieldNumber: 2, value: Data([0x22, 0x05, 0xB8]))
        var rawPage = WireWriter()
        try! rawPage.appendVarint(fieldNumber: 1, value: 1_750_000_000_000)
        try! rawPage.appendVarint(fieldNumber: 2, value: 1)
        try! rawPage.appendBytes(fieldNumber: 3, value: wrapper.data)
        return rawPage.data
    }

    private func malformedPageNotification(
        sequence: UInt64,
        pageIndex: UInt64,
        session: UInt64 = 7
    ) -> BLEJournalEvent {
        rawPageNotification(
            sequence: sequence,
            pageIndex: pageIndex,
            session: session,
            rawPage: Data([0x08, 0x01, 0x1A, 0x05, 0x12])
        )
    }

    private func rawPageNotification(
        sequence: UInt64,
        pageIndex: UInt64,
        session: UInt64,
        rawPage: Data
    ) -> BLEJournalEvent {
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(
                index: pageIndex,
                session: session,
                sequence: 0,
                pageData: rawPage
            ),
        ])
        return notification(
            sequence: sequence,
            payload: FixtureBuilder.notification(BLEFragment(
                messageIndex: sequence,
                sequence: 0,
                fragmentCount: 1,
                payload: payload
            ))
        )
    }

    private func pagesNotification(
        sequence: UInt64,
        pageIndexes: [UInt64],
        session: UInt64 = 7,
        timestampSeed: UInt64 = 1_750_000_000_000
    ) -> BLEJournalEvent {
        let payload = pagesPayload(
            pageIndexes: pageIndexes,
            session: session,
            timestampSeed: timestampSeed
        )
        let raw = FixtureBuilder.notification(
            BLEFragment(
                messageIndex: sequence,
                sequence: 0,
                fragmentCount: 1,
                payload: payload
            )
        )
        return notification(sequence: sequence, payload: raw)
    }

    private func pagesPayload(
        pageIndexes: [UInt64],
        session: UInt64 = 7,
        timestampSeed: UInt64 = 1_750_000_000_000
    ) -> Data {
        let buffers = pageIndexes.enumerated().map { offset, index in
            FixtureBuilder.storageBuffer(
                index: index,
                session: session,
                sequence: UInt64(offset),
                pageData: FixtureBuilder.flashPage(
                    timestampMilliseconds: timestampSeed + UInt64(offset),
                    audioContainers: nil,
                    didStopSession: index.isMultiple(of: 2)
                )
            )
        }
        return FixtureBuilder.pendantPayload(storageBuffers: buffers)
    }

    private func fragmentedPageNotifications(
        eventSequences: [UInt64],
        messageIndex: UInt64,
        pageIndex: UInt64
    ) -> [BLEJournalEvent] {
        let payload = pagesPayload(pageIndexes: [pageIndex])
        let cut = max(1, payload.count / 2)
        return FixtureBuilder.notifications(
            messageIndex: messageIndex,
            payload: payload,
            cuts: [cut]
        ).enumerated().map { offset, raw in
            notification(sequence: eventSequences[offset], payload: raw)
        }
    }

    private func notification(sequence: UInt64, payload: Data) -> BLEJournalEvent {
        BLEJournalEvent(
            sequence: sequence,
            kind: .notification,
            monotonicNanoseconds: 1_000 + sequence,
            wallMilliseconds: wallMilliseconds + Int64(sequence),
            peripheralIdentifier: peripheralID,
            characteristicUUID: PendantUUIDs.rx,
            payload: payload
        )
    }

    private func assertOrdered(
        _ expected: [RecordedOperation],
        within actual: [RecordedOperation],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var searchStart = actual.startIndex
        for operation in expected {
            guard let index = actual[searchStart...].firstIndex(of: operation) else {
                XCTFail("missing ordered operation \(operation) in \(actual)", file: file, line: line)
                return
            }
            searchStart = actual.index(after: index)
        }
    }

    private func encodedPayloadFieldNumbers(_ sent: [SentCommand]) throws -> [[UInt64]] {
        var encoder = CommandEncoder(messageIndex: 41, requestID: 73)
        return try sent.map { sentCommand in
            let encoded = try encoder.encode(sentCommand.command)
            let envelopeReader = WireReader(encoded)
            var payload: Data?
            while let field = try envelopeReader.readField() {
                if field.number == 4 {
                    XCTAssertEqual(field.wireType, 2)
                    payload = field.rawValue
                }
            }
            let payloadReader = WireReader(try XCTUnwrap(payload))
            var fieldNumbers: [UInt64] = []
            while let field = try payloadReader.readField() {
                fieldNumbers.append(field.number)
            }
            return fieldNumbers
        }
    }
}

private struct CoordinatorHarness {
    let coordinator: FlashDrainCoordinator
    let sender: RecordingCommandSender
    let sink: LedgerEventSink
    let scheduler: ManualFlashDrainScheduler
    let log: OperationLog
}

private struct SentCommand: Sendable, Equatable {
    let command: PendantCommand
    let requirement: PendantWriteRequirement

    init(_ command: PendantCommand, _ requirement: PendantWriteRequirement) {
        self.command = command
        self.requirement = requirement
    }
}

private struct CommandSuspension: Sendable {
    let command: PendantCommand
    let gate: SuspensionGate

    init(_ command: PendantCommand, gate: SuspensionGate) {
        self.command = command
        self.gate = gate
    }
}

private enum ReceiptFault: Sendable {
    case wrongKey
    case notDurable
    case wrongRawDigest
    case wrongFrameDigests
}

private enum RecordedOperation: Sendable, Equatable {
    case journal(UInt64)
    case prepare(StorageState)
    case send(PendantCommand, PendantWriteRequirement)
    case persist(Int)
    case decision(AcknowledgementMode, Int?)
    case markAcknowledged(Int)
}

private actor OperationLog {
    private(set) var values: [RecordedOperation] = []

    func append(_ operation: RecordedOperation) {
        values.append(operation)
    }
}

private enum TestBoundaryError: Error {
    case injected
}

private actor RecordingCommandSender: PendantCommandSending {
    private let log: OperationLog
    let canSendWithResponse: Bool
    private(set) var sent: [SentCommand] = []
    private var failures: [PendantCommand]
    private let suspensions: [CommandSuspension]

    init(
        log: OperationLog,
        canSendWithResponse: Bool,
        failures: [PendantCommand] = [],
        suspensions: [CommandSuspension] = []
    ) {
        self.log = log
        self.canSendWithResponse = canSendWithResponse
        self.failures = failures
        self.suspensions = suspensions
    }

    func send(
        _ command: PendantCommand,
        requiring requirement: PendantWriteRequirement
    ) async throws {
        sent.append(.init(command, requirement))
        await log.append(.send(command, requirement))
        if let suspension = suspensions.first(where: { $0.command == command }) {
            await suspension.gate.suspendIfArmed()
        }
        if let index = failures.firstIndex(of: command) {
            failures.remove(at: index)
            throw TestBoundaryError.injected
        }
    }
}

private actor LedgerEventSink: BLEEventSink {
    private let log: OperationLog
    private var ledger: PageLedger
    private var journalFailures: Set<UInt64>
    private let journalSuspensions: [UInt64: SuspensionGate]
    private let preparationFailure: Bool
    private let preparationSuspension: SuspensionGate?
    private var persistenceFailures: Set<Int>
    private let persistenceSuspensions: [Int: SuspensionGate]
    private let receiptFaults: [Int: ReceiptFault]
    private let decisionSuspension: SuspensionGate?
    private var acknowledgementMarkFailures: Set<Int>
    private let acknowledgementMarkSuspensions: [Int: SuspensionGate]
    private(set) var persistedIndexes: [Int] = []
    private(set) var persistedKeys: [PageKey] = []
    private(set) var persistedRawDigests: [SHA256Digest] = []
    private(set) var persistedFrameDigests: [[SHA256Digest]] = []
    private(set) var markedAcknowledgements: [Int] = []

    init(
        log: OperationLog,
        expectedStartIndex: Int?,
        journalFailures: Set<UInt64> = [],
        journalSuspensions: [UInt64: SuspensionGate] = [:],
        preparationFailure: Bool = false,
        preparationSuspension: SuspensionGate? = nil,
        persistenceFailures: Set<Int> = [],
        persistenceSuspensions: [Int: SuspensionGate] = [:],
        receiptFaults: [Int: ReceiptFault] = [:],
        decisionSuspension: SuspensionGate? = nil,
        acknowledgementMarkFailures: Set<Int> = [],
        acknowledgementMarkSuspensions: [Int: SuspensionGate] = [:]
    ) {
        self.log = log
        ledger = PageLedger(expectedStartIndex: expectedStartIndex)
        self.journalFailures = journalFailures
        self.journalSuspensions = journalSuspensions
        self.preparationFailure = preparationFailure
        self.preparationSuspension = preparationSuspension
        self.persistenceFailures = persistenceFailures
        self.persistenceSuspensions = persistenceSuspensions
        self.receiptFaults = receiptFaults
        self.decisionSuspension = decisionSuspension
        self.acknowledgementMarkFailures = acknowledgementMarkFailures
        self.acknowledgementMarkSuspensions = acknowledgementMarkSuspensions
    }

    func journal(_ event: BLEJournalEvent) async throws {
        await log.append(.journal(event.sequence))
        if let suspension = journalSuspensions[event.sequence] {
            await suspension.suspendIfArmed()
        }
        if journalFailures.remove(event.sequence) != nil {
            throw TestBoundaryError.injected
        }
    }

    func prepareFlashDrain(storageState: StorageState) async throws {
        await log.append(.prepare(storageState))
        if let preparationSuspension {
            await preparationSuspension.suspendIfArmed()
        }
        if preparationFailure { throw TestBoundaryError.injected }
    }

    func persist(page: FlashPage) async throws -> PageCommit {
        persistedIndexes.append(page.index)
        persistedKeys.append(PageKey(session: page.session, index: page.index))
        await log.append(.persist(page.index))
        if let suspension = persistenceSuspensions[page.index] {
            await suspension.suspendIfArmed()
        }
        if persistenceFailures.remove(page.index) != nil {
            throw TestBoundaryError.injected
        }
        let normalCommit = PageCommit(
            key: PageKey(session: page.session, index: page.index),
            rawDigest: Digest.sha256(page.rawData),
            pageDigest: Digest.sha256(page.rawData + Data([0x01])),
            frameDigests: page.opusFrames.map(Digest.sha256),
            isDurable: true
        )
        let commit: PageCommit
        switch receiptFaults[page.index] {
        case .wrongKey:
            commit = PageCommit(
                key: PageKey(session: page.session, index: page.index == Int.max ? Int.min : page.index + 1),
                rawDigest: normalCommit.rawDigest,
                pageDigest: normalCommit.pageDigest,
                frameDigests: normalCommit.frameDigests,
                isDurable: true
            )
        case .notDurable:
            commit = PageCommit(
                key: normalCommit.key,
                rawDigest: normalCommit.rawDigest,
                pageDigest: normalCommit.pageDigest,
                frameDigests: normalCommit.frameDigests,
                isDurable: false
            )
        case .wrongRawDigest:
            commit = PageCommit(
                key: normalCommit.key,
                rawDigest: Digest.sha256(Data("wrong raw digest".utf8)),
                pageDigest: normalCommit.pageDigest,
                frameDigests: normalCommit.frameDigests,
                isDurable: true
            )
        case .wrongFrameDigests:
            commit = PageCommit(
                key: normalCommit.key,
                rawDigest: normalCommit.rawDigest,
                pageDigest: normalCommit.pageDigest,
                frameDigests: [Digest.sha256(Data("wrong frame digest".utf8))],
                isDurable: true
            )
        case nil:
            commit = normalCommit
        }
        try ledger.record(commit)
        persistedRawDigests.append(commit.rawDigest)
        persistedFrameDigests.append(commit.frameDigests)
        return commit
    }

    func acknowledgementDecision(
        mode: AcknowledgementMode,
        manualThrough: Int?
    ) async -> AcknowledgementDecision {
        await log.append(.decision(mode, manualThrough))
        if let decisionSuspension {
            await decisionSuspension.suspendIfArmed()
        }
        return ledger.decision(mode: mode, manualThrough: manualThrough)
    }

    func markAcknowledgementSent(upToIndex: Int) async throws {
        markedAcknowledgements.append(upToIndex)
        await log.append(.markAcknowledged(upToIndex))
        if let suspension = acknowledgementMarkSuspensions[upToIndex] {
            await suspension.suspendIfArmed()
        }
        if acknowledgementMarkFailures.remove(upToIndex) != nil {
            throw TestBoundaryError.injected
        }
        try ledger.markAcknowledged(upToIndex: upToIndex)
    }
}

private actor SuspensionGate {
    private var isArmed = false
    private var entryCount = 0
    private var blocked: [CheckedContinuation<Void, Never>] = []
    private var entryWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func arm() {
        precondition(!isArmed && blocked.isEmpty)
        isArmed = true
    }

    func suspendIfArmed() async {
        guard isArmed else { return }
        entryCount += 1
        let ready = entryWaiters.filter { entryCount >= $0.count }
        entryWaiters.removeAll { entryCount >= $0.count }
        for waiter in ready {
            waiter.continuation.resume()
        }
        await withCheckedContinuation { continuation in
            blocked.append(continuation)
        }
    }

    func waitForEntries(_ count: Int = 1) async {
        guard entryCount < count else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append((count, continuation))
        }
    }

    func releaseAll() {
        isArmed = false
        let continuations = blocked
        blocked.removeAll(keepingCapacity: true)
        for continuation in continuations {
            continuation.resume()
        }
    }
}

private struct FixedPendantTimeSource: PendantTimeProviding {
    let instant: PendantTimeInstant

    func now() -> PendantTimeInstant {
        instant
    }
}

private actor ManualFlashDrainScheduler: FlashDrainScheduling {
    private struct Entry: Sendable {
        let delay: Duration
        let token: UUID
        let operation: @Sendable () async -> Void
    }

    private var entries: [FlashDrainTimer: Entry] = [:]

    func schedule(
        _ timer: FlashDrainTimer,
        after delay: Duration,
        token: UUID,
        operation: @escaping @Sendable () async -> Void
    ) {
        entries[timer] = Entry(delay: delay, token: token, operation: operation)
    }

    func cancel(_ timer: FlashDrainTimer) {
        entries.removeValue(forKey: timer)
    }

    func delay(for timer: FlashDrainTimer) -> Duration? {
        entries[timer]?.delay
    }

    func fire(_ timer: FlashDrainTimer) async {
        guard let entry = entries.removeValue(forKey: timer) else { return }
        await entry.operation()
    }
}

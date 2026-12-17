import Foundation
import XCTest
@testable import PendantBLE

final class PendantConnectionDeadlineTests: XCTestCase {
    @MainActor
    func testRearmingDeadlinePreventsOldSleepingAttemptFromFiring() async {
        let sleeper = SequencedConnectionDeadlineSleeper()
        let boundary = PendantConnectionDeadlineBoundary(sleeper: sleeper)
        let recorder = ConnectionDeadlineRecorder()
        let peripheralID = UUID()
        let first = boundary.arm(
            peripheralIdentifier: peripheralID,
            phase: .connecting,
            timeout: .seconds(30)
        ) { attempt in
            recorder.append(attempt)
        }
        await sleeper.waitUntilSleepCount(1)
        let second = boundary.arm(
            peripheralIdentifier: peripheralID,
            phase: .cancelling,
            timeout: .seconds(30)
        ) { attempt in
            recorder.append(attempt)
        }
        await sleeper.waitUntilSleepCount(2)

        await sleeper.finishSleep(0)
        await sleeper.finishSleep(1)
        await recorder.waitUntilCount(1)

        XCTAssertNotEqual(first.token, second.token)
        XCTAssertEqual(recorder.attempts, [second])
    }

    @MainActor
    func testCancellingDeadlinePreventsItsCallbackFromFiring() async {
        let sleeper = SequencedConnectionDeadlineSleeper()
        let boundary = PendantConnectionDeadlineBoundary(sleeper: sleeper)
        let recorder = ConnectionDeadlineRecorder()
        _ = boundary.arm(
            peripheralIdentifier: UUID(),
            phase: .connecting,
            timeout: .seconds(30)
        ) { attempt in
            recorder.append(attempt)
        }
        await sleeper.waitUntilSleepCount(1)

        boundary.cancel()
        await sleeper.finishSleep(0)
        for _ in 0 ..< 4 { await Task.yield() }

        XCTAssertEqual(recorder.attempts, [])
    }

    @MainActor
    func testCurrentAttemptRemainsVisibleWhileTimeoutHandlerRoutesIt() async {
        let sleeper = SequencedConnectionDeadlineSleeper()
        let boundary = PendantConnectionDeadlineBoundary(sleeper: sleeper)
        let recorder = ConnectionDeadlineRecorder()
        let attempt = boundary.arm(
            peripheralIdentifier: UUID(),
            phase: .connecting,
            timeout: .seconds(30)
        ) { timedOut in
            recorder.appendCurrent(boundary.currentAttempt)
            recorder.append(timedOut)
        }
        await sleeper.waitUntilSleepCount(1)

        await sleeper.finishSleep(0)
        await recorder.waitUntilCount(1)

        XCTAssertEqual(recorder.currentAttempts, [attempt])
        XCTAssertNil(boundary.currentAttempt)
    }

    @MainActor
    func testTimeoutHandlerCanRearmCancellationDeadlineWithoutBeingClobbered() async {
        let sleeper = SequencedConnectionDeadlineSleeper()
        let boundary = PendantConnectionDeadlineBoundary(sleeper: sleeper)
        let recorder = ConnectionDeadlineRecorder()
        _ = boundary.arm(
            peripheralIdentifier: UUID(),
            phase: .connecting,
            timeout: .seconds(30)
        ) { first in
            let cancellation = boundary.arm(
                peripheralIdentifier: first.peripheralIdentifier,
                phase: .cancelling,
                timeout: .seconds(30)
            ) { timedOut in
                recorder.append(timedOut)
            }
            recorder.appendRearmed(cancellation)
        }
        await sleeper.waitUntilSleepCount(1)

        await sleeper.finishSleep(0)
        await sleeper.waitUntilSleepCount(2)

        XCTAssertEqual(boundary.currentAttempt, recorder.rearmedAttempts.first)
        boundary.cancel()
        await sleeper.finishSleep(1)
    }

    func testDeadlineRouterRequiresCurrentAttemptObjectAndTransportPhase() {
        let peripheralID = UUID()
        let connecting = PendantConnectionDeadlineAttempt(
            token: UUID(),
            peripheralIdentifier: peripheralID,
            phase: .connecting
        )
        let cancelling = PendantConnectionDeadlineAttempt(
            token: UUID(),
            peripheralIdentifier: peripheralID,
            phase: .cancelling
        )

        XCTAssertEqual(
            PendantConnectionDeadlineRouter.event(
                for: connecting,
                currentAttempt: connecting,
                isCurrentPeripheralObject: true,
                transportState: .connecting(peripheralID),
                shouldReconnect: true,
                acceptsNewWork: true
            ),
            .connectionTimedOut(peripheralID)
        )
        XCTAssertEqual(
            PendantConnectionDeadlineRouter.event(
                for: cancelling,
                currentAttempt: cancelling,
                isCurrentPeripheralObject: true,
                transportState: .disconnecting(peripheralID),
                shouldReconnect: true,
                acceptsNewWork: true
            ),
            .connectionCancellationTimedOut(peripheralID)
        )

        let rejectedInputs: [(PendantConnectionDeadlineAttempt?, Bool, TransportState, Bool, Bool)] = [
            (nil, true, .connecting(peripheralID), true, true),
            (connecting, false, .connecting(peripheralID), true, true),
            (connecting, true, .disconnecting(peripheralID), true, true),
            (connecting, true, .connecting(peripheralID), false, true),
            (connecting, true, .connecting(peripheralID), true, false),
        ]
        for input in rejectedInputs {
            XCTAssertNil(PendantConnectionDeadlineRouter.event(
                for: connecting,
                currentAttempt: input.0,
                isCurrentPeripheralObject: input.1,
                transportState: input.2,
                shouldReconnect: input.3,
                acceptsNewWork: input.4
            ))
        }
    }

    func testPendingConnectionCancellationRecoversOnlyWhileReconnectIsRequested() {
        XCTAssertEqual(
            PendantCentralManagerCallbackGate.didFailToConnectCancellationAction(
                isCurrentObject: true,
                isExpectedDisconnectingState: true,
                shouldReconnect: true
            ),
            .complete(recoverable: true)
        )
        XCTAssertEqual(
            PendantCentralManagerCallbackGate.didFailToConnectCancellationAction(
                isCurrentObject: true,
                isExpectedDisconnectingState: true,
                shouldReconnect: false
            ),
            .complete(recoverable: false)
        )
        XCTAssertEqual(
            PendantCentralManagerCallbackGate.didFailToConnectCancellationAction(
                isCurrentObject: false,
                isExpectedDisconnectingState: true,
                shouldReconnect: true
            ),
            .reject
        )
    }

    func testOnlyTerminalCancellationDeadlineSurfacesStickyError() {
        XCTAssertNil(PendantConnectionDeadlineReporting.error(for: .connecting))
        XCTAssertEqual(
            PendantConnectionDeadlineReporting.error(for: .cancelling),
            .connectionCancellationTimedOut
        )
    }

    @MainActor
    func testBoundaryDeinitCancelsSleepingDeadlineTask() async {
        let cancelled = expectation(description: "deadline sleep cancelled")
        let sleeper = CancellationObservingConnectionDeadlineSleeper(
            cancellationExpectation: SendableExpectation(cancelled)
        )
        var boundary: PendantConnectionDeadlineBoundary? = PendantConnectionDeadlineBoundary(
            sleeper: sleeper
        )
        boundary?.arm(
            peripheralIdentifier: UUID(),
            phase: .connecting,
            timeout: .seconds(30)
        ) { _ in }
        await sleeper.waitUntilSleeping()
        weak let weakBoundary = boundary

        boundary = nil

        XCTAssertNil(weakBoundary)
        await fulfillment(of: [cancelled], timeout: 1)
    }
}

@MainActor
private final class ConnectionDeadlineRecorder {
    private(set) var attempts: [PendantConnectionDeadlineAttempt] = []
    private(set) var currentAttempts: [PendantConnectionDeadlineAttempt?] = []
    private(set) var rearmedAttempts: [PendantConnectionDeadlineAttempt] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func append(_ attempt: PendantConnectionDeadlineAttempt) {
        attempts.append(attempt)
        let completed = waiters.filter { attempts.count >= $0.0 }
        waiters.removeAll { attempts.count >= $0.0 }
        for waiter in completed { waiter.1.resume() }
    }

    func appendCurrent(_ attempt: PendantConnectionDeadlineAttempt?) {
        currentAttempts.append(attempt)
    }

    func appendRearmed(_ attempt: PendantConnectionDeadlineAttempt) {
        rearmedAttempts.append(attempt)
    }

    func waitUntilCount(_ count: Int) async {
        if attempts.count >= count { return }
        await withCheckedContinuation { continuation in
            waiters.append((count, continuation))
        }
    }
}

private actor SequencedConnectionDeadlineSleeper: PendantShutdownSleeping {
    private var nextSleep = 0
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]
    private var entryWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func sleep(for _: Duration) async throws {
        let sleep = nextSleep
        nextSleep += 1
        let completed = entryWaiters.filter { nextSleep >= $0.0 }
        entryWaiters.removeAll { nextSleep >= $0.0 }
        for waiter in completed { waiter.1.resume() }
        await withCheckedContinuation { continuation in
            continuations[sleep] = continuation
        }
    }

    func waitUntilSleepCount(_ count: Int) async {
        if nextSleep >= count { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append((count, continuation))
        }
    }

    func finishSleep(_ sleep: Int) {
        continuations.removeValue(forKey: sleep)?.resume()
    }
}

private final class SendableExpectation: @unchecked Sendable {
    let expectation: XCTestExpectation

    init(_ expectation: XCTestExpectation) {
        self.expectation = expectation
    }
}

private actor CancellationObservingConnectionDeadlineSleeper: PendantShutdownSleeping {
    private let cancellationExpectation: SendableExpectation
    private var isSleeping = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    init(cancellationExpectation: SendableExpectation) {
        self.cancellationExpectation = cancellationExpectation
    }

    func sleep(for interval: Duration) async throws {
        isSleeping = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        let cancellationExpectation = cancellationExpectation
        try await withTaskCancellationHandler {
            try await Task.sleep(for: interval)
        } onCancel: {
            cancellationExpectation.expectation.fulfill()
        }
    }

    func waitUntilSleeping() async {
        if isSleeping { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }
}

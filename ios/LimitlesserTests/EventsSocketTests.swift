@testable import Limitlesser
import XCTest

final class EventsSocketTests: XCTestCase {
    @MainActor
    func testCurrentSuccessDeliversEventAndRearmsReceive() async throws {
        let task = ControllableEventsSocketTask()
        let socket = try EventsSocket(
            url: XCTUnwrap(URL(string: "ws://example.local/v1/events")),
            taskFactory: { _ in task }
        )
        let eventDelivered = expectation(description: "current event delivered")
        var eventCount = 0
        socket.onEvent = { _ in
            eventCount += 1
            eventDelivered.fulfill()
        }

        socket.connect()
        XCTAssertEqual(task.receiveCount, 1)
        task.succeedReceive(#"{"recording_id":"current"}"#)
        await fulfillment(of: [eventDelivered], timeout: 1)
        await actorBarrier()

        XCTAssertEqual(eventCount, 1)
        XCTAssertEqual(task.receiveCount, 2)
    }

    @MainActor
    func testStaleSuccessDoesNotDeliverOrRearm() async throws {
        let firstTask = ControllableEventsSocketTask()
        let replacementTask = ControllableEventsSocketTask()
        let taskQueue = EventsSocketTaskQueue(tasks: [firstTask, replacementTask])
        let socket = try EventsSocket(
            url: XCTUnwrap(URL(string: "ws://example.local/v1/events")),
            taskFactory: taskQueue.next
        )
        var eventCount = 0
        socket.onEvent = { _ in eventCount += 1 }

        socket.connect()
        socket.connect()
        firstTask.succeedReceive(#"{"recording_id":"stale"}"#)
        await actorBarrier()

        XCTAssertEqual(eventCount, 0)
        XCTAssertEqual(firstTask.receiveCount, 1)
        XCTAssertEqual(replacementTask.receiveCount, 1)
    }

    @MainActor
    func testReentrantEventReplacementDoesNotRearmOldTask() async throws {
        let firstTask = ControllableEventsSocketTask()
        let replacementTask = ControllableEventsSocketTask()
        let taskQueue = EventsSocketTaskQueue(tasks: [firstTask, replacementTask])
        let socket = try EventsSocket(
            url: XCTUnwrap(URL(string: "ws://example.local/v1/events")),
            taskFactory: taskQueue.next
        )
        let eventDelivered = expectation(description: "event replaces connection")
        socket.onEvent = { _ in
            socket.connect()
            eventDelivered.fulfill()
        }

        socket.connect()
        firstTask.succeedReceive(#"{"recording_id":"replace"}"#)
        await fulfillment(of: [eventDelivered], timeout: 1)
        await actorBarrier()

        XCTAssertEqual(firstTask.receiveCount, 1)
        XCTAssertEqual(replacementTask.receiveCount, 1)
    }

    @MainActor
    func testExplicitCloseDetachesBeforeCancellationCanFailOrReplacementCanConnect() async throws {
        let firstTask = ControllableEventsSocketTask()
        let replacementTask = ControllableEventsSocketTask()
        let taskQueue = EventsSocketTaskQueue(tasks: [firstTask, replacementTask])
        let socket = try EventsSocket(
            url: XCTUnwrap(URL(string: "ws://example.local/v1/events")),
            taskFactory: taskQueue.next
        )
        let closeCount = LockedCounter()
        let currentFailureClosed = expectation(description: "replacement failure closed")
        currentFailureClosed.assertForOverFulfill = true
        socket.onClose = {
            if closeCount.increment() == 1 {
                currentFailureClosed.fulfill()
            }
        }
        firstTask.onCancel = {
            firstTask.failReceive()
            MainActor.assumeIsolated {
                socket.connect()
            }
        }

        socket.connect()
        socket.close()

        XCTAssertEqual(closeCount.value, 0)

        replacementTask.failReceive()
        await fulfillment(of: [currentFailureClosed], timeout: 2)

        XCTAssertEqual(closeCount.value, 1)
    }

    @MainActor
    func testFailureHandlingSerializesWithReplacementInstallation() async throws {
        let firstTask = ControllableEventsSocketTask()
        let replacementTask = ControllableEventsSocketTask()
        let taskQueue = EventsSocketTaskQueue(tasks: [firstTask, replacementTask])
        let socket = try EventsSocket(
            url: XCTUnwrap(URL(string: "ws://example.local/v1/events")),
            taskFactory: taskQueue.next
        )
        let closeCount = LockedCounter()
        let currentFailureClosed = expectation(description: "current failure closed")
        socket.onClose = {
            if closeCount.increment() == 1 {
                currentFailureClosed.fulfill()
            }
        }

        socket.connect()
        firstTask.failReceive()
        socket.connect()
        replacementTask.failReceive()

        XCTAssertEqual(closeCount.value, 0)

        await fulfillment(of: [currentFailureClosed], timeout: 2)
        XCTAssertEqual(closeCount.value, 1)
    }

    @MainActor
    func testReceiveFailureClosesOnlyCurrentConnectionGenerationOnce() async throws {
        let firstTask = ControllableEventsSocketTask()
        let secondTask = ControllableEventsSocketTask()
        let taskQueue = EventsSocketTaskQueue(tasks: [firstTask, secondTask])
        let socket = try EventsSocket(
            url: XCTUnwrap(URL(string: "ws://example.local/v1/events")),
            taskFactory: taskQueue.next
        )
        let closeCount = LockedCounter()
        let currentFailureClosed = expectation(description: "current failure closed")
        currentFailureClosed.assertForOverFulfill = true
        socket.onClose = {
            if closeCount.increment() == 1 {
                currentFailureClosed.fulfill()
            }
        }

        socket.connect()
        socket.connect()
        firstTask.failReceive()

        XCTAssertEqual(closeCount.value, 0)

        secondTask.failReceive(repetitions: 2)
        await fulfillment(of: [currentFailureClosed], timeout: 2)

        XCTAssertEqual(closeCount.value, 1)
    }

    @MainActor
    private func actorBarrier() async {
        let barrier = expectation(description: "main actor event barrier")
        Task { @MainActor in barrier.fulfill() }
        await fulfillment(of: [barrier], timeout: 1)
    }
}

final class SyncEngineEventsSocketOwnerTests: XCTestCase {
    @MainActor
    func testProductionOwnerReplacesSocketWhenEndpointChangesAtSameServerIndex() async throws {
        let suiteName = "events-socket-owner-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let config = ServerConfig(defaults: defaults)
        try config.setPrimary(XCTUnwrap(URL(string: "http://example.local:8420")))
        let firstTask = ControllableEventsSocketTask()
        let secondTask = ControllableEventsSocketTask()
        let thirdTask = ControllableEventsSocketTask()
        let taskQueue = EventsSocketTaskQueue(tasks: [firstTask, secondTask, thirdTask])
        var createdURLs: [URL] = []
        var sockets: [EventsSocket] = []
        let sync = SyncEngine(
            api: APIClient(config: config),
            eventsSocketFactory: { url in
                createdURLs.append(url)
                let socket = EventsSocket(url: url, taskFactory: taskQueue.next)
                sockets.append(socket)
                return socket
            }
        )

        sync.connectEventsIfNeeded()
        XCTAssertEqual(createdURLs.map(\.scheme), ["ws"])
        let delayedFirstClose = try XCTUnwrap(sockets.first?.onClose)

        // The server identity is deliberately unchanged; only the endpoint changes.
        try config.setPrimary(XCTUnwrap(URL(string: "https://example.local:8420")))
        sync.connectEventsIfNeeded()

        XCTAssertEqual(createdURLs.map(\.scheme), ["ws", "wss"])
        XCTAssertEqual(firstTask.cancelCount, 1)

        // A close from the replaced socket must not evict the replacement.
        delayedFirstClose()
        await actorBarrier()
        sync.connectEventsIfNeeded()
        XCTAssertEqual(sockets.count, 2)

        // The production onClose wiring for the current socket must clear its owner.
        sockets[1].onClose?()
        await actorBarrier()
        sync.connectEventsIfNeeded()
        XCTAssertEqual(sockets.count, 3)
    }

    @MainActor
    func testOwnerClearsOnlySocketThatDeliveredClose() throws {
        let url = try XCTUnwrap(URL(string: "ws://example.local/v1/events"))
        let firstSocket = EventsSocket(url: url)
        let replacementSocket = EventsSocket(url: url)
        let owner = EventsSocketOwner()
        let endpoint = EventsSocketEndpoint(serverKey: "example.local:80", url: url)

        owner.install(firstSocket, endpoint: endpoint)
        let delayedFirstClose = {
            owner.handleClose(from: firstSocket)
        }

        owner.install(replacementSocket, endpoint: endpoint)
        delayedFirstClose()

        XCTAssertTrue(owner.current === replacementSocket)

        owner.handleClose(from: replacementSocket)

        XCTAssertNil(owner.current)
    }

    @MainActor
    private func actorBarrier() async {
        let barrier = expectation(description: "main actor owner barrier")
        Task { @MainActor in barrier.fulfill() }
        await fulfillment(of: [barrier], timeout: 1)
    }
}

private final class EventsSocketTaskQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [any EventsSocketTask]

    init(tasks: [any EventsSocketTask]) {
        self.tasks = tasks
    }

    func next(_: URLRequest) -> any EventsSocketTask {
        lock.withLock {
            precondition(!tasks.isEmpty)
            return tasks.removeFirst()
        }
    }
}

private final class ControllableEventsSocketTask: EventsSocketTask, @unchecked Sendable {
    private let lock = NSLock()
    private var receiveHandler: (@Sendable (EventsSocketReceiveResult) -> Void)?
    private var receiveCallCount = 0
    private var cancellationCount = 0
    var onCancel: (@Sendable () -> Void)?

    var receiveCount: Int {
        lock.withLock { receiveCallCount }
    }

    var cancelCount: Int {
        lock.withLock { cancellationCount }
    }

    func resume() {}

    func receive(completionHandler: @escaping @Sendable (EventsSocketReceiveResult) -> Void) {
        lock.withLock {
            receiveCallCount += 1
            receiveHandler = completionHandler
        }
    }

    func cancel(with _: URLSessionWebSocketTask.CloseCode, reason _: Data?) {
        lock.withLock { cancellationCount += 1 }
        onCancel?()
    }

    func failReceive(repetitions: Int = 1) {
        let handler = lock.withLock { receiveHandler }
        for _ in 0 ..< repetitions {
            handler?(.failure(ReceiveFailure()))
        }
    }

    func succeedReceive(_ text: String) {
        let handler = lock.withLock { receiveHandler }
        handler?(.success(.string(text)))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private struct ReceiveFailure: Error {}

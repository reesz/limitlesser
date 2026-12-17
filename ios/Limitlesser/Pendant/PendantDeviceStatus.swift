import Foundation
import Observation
import PendantBLE
import PendantCapture
import PendantProtocol

enum PendantDeviceStatusState: Equatable, Sendable {
    case unidentified
    case idle
    case checking
    case connected
    case reachable
    case failed(String)
}

struct PendantDeviceStatusSnapshot: Equatable, Sendable {
    let state: PendantDeviceStatusState
    let batteryLevel: Int?
    let sampledAt: Date?
    let wasReachable: Bool?
    let pageCount: PendantStatusPageCount?
    let pageStatusError: String?
    let operationIsBusy: Bool

    init(
        state: PendantDeviceStatusState,
        batteryLevel: Int?,
        sampledAt: Date?,
        wasReachable: Bool?,
        pageCount: PendantStatusPageCount? = nil,
        pageStatusError: String? = nil,
        operationIsBusy: Bool = false
    ) {
        self.state = state
        self.batteryLevel = batteryLevel
        self.sampledAt = sampledAt
        self.wasReachable = wasReachable
        self.pageCount = pageCount
        self.pageStatusError = pageStatusError
        self.operationIsBusy = operationIsBusy
    }
}

struct PendantDeviceStatusPresentation: Equatable {
    enum Tone: Equatable {
        case neutral
        case active
        case success
        case warning
    }

    let statusText: String
    let technicalDetail: String?
    let symbolName: String
    let tone: Tone
    let canCheck: Bool
    let batteryLevel: Int?
    let state: PendantDeviceStatusState
    let sampledAt: Date?
    let pageCount: PendantStatusPageCount?

    static func make(
        status: PendantDeviceStatusSnapshot,
        knownPeripheralIdentifier: UUID?,
        locale: Locale = .autoupdatingCurrent
    ) -> Self {
        let canCheck = !status.operationIsBusy && status.state != .checking
        if knownPeripheralIdentifier == nil,
           status.state == .unidentified || status.state == .idle {
            return Self(
                statusText: String(
                    localized: "Check to identify your Pendant",
                    locale: locale
                ),
                technicalDetail: nil,
                symbolName: "questionmark.circle",
                tone: .neutral,
                canCheck: canCheck,
                batteryLevel: nil,
                state: status.state,
                sampledAt: status.sampledAt,
                pageCount: status.pageCount
            )
        }

        switch status.state {
        case .checking:
            return Self(
                statusText: String(localized: "Checking Pendant…", locale: locale),
                technicalDetail: nil,
                symbolName: "antenna.radiowaves.left.and.right",
                tone: .active,
                canCheck: false,
                batteryLevel: status.batteryLevel,
                state: status.state,
                sampledAt: status.sampledAt,
                pageCount: status.pageCount
            )
        case .connected:
            return Self(
                statusText: joinedStatus(
                    String(localized: "Connected", locale: locale),
                    batteryLevel: status.batteryLevel,
                    pageCount: status.pageCount,
                    pagesUnavailable: status.pageStatusError != nil,
                    locale: locale
                ),
                technicalDetail: nil,
                symbolName: "antenna.radiowaves.left.and.right",
                tone: .active,
                canCheck: false,
                batteryLevel: status.batteryLevel,
                state: status.state,
                sampledAt: status.sampledAt,
                pageCount: status.pageCount
            )
        case .reachable:
            return Self(
                statusText: joinedStatus(
                    String(localized: "Reachable", locale: locale),
                    batteryLevel: status.batteryLevel,
                    pageCount: status.pageCount,
                    pagesUnavailable: status.pageStatusError != nil,
                    locale: locale
                ),
                technicalDetail: status.pageStatusError,
                symbolName: "checkmark.circle.fill",
                tone: .success,
                canCheck: canCheck,
                batteryLevel: status.batteryLevel,
                state: status.state,
                sampledAt: status.sampledAt,
                pageCount: status.pageCount
            )
        case let .failed(message):
            return Self(
                statusText: String(localized: "Could not reach Pendant", locale: locale),
                technicalDetail: message,
                symbolName: "exclamationmark.triangle.fill",
                tone: .warning,
                canCheck: canCheck,
                batteryLevel: nil,
                state: status.state,
                sampledAt: status.sampledAt,
                pageCount: status.pageCount
            )
        case .unidentified, .idle:
            if let sampledAt = status.sampledAt {
                let date = sampledAt.formatted(
                    Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
                )
                let prefix =
                    status.wasReachable == false
                        ? String(localized: "Last check failed \(date)", locale: locale)
                        : String(localized: "Last checked \(date)", locale: locale)
                return Self(
                    statusText: joinedStatus(
                        prefix,
                        batteryLevel: status.batteryLevel,
                        pageCount: status.pageCount,
                        pagesUnavailable: status.pageStatusError != nil,
                        locale: locale
                    ),
                    technicalDetail: status.pageStatusError,
                    symbolName: status.wasReachable == false
                        ? "exclamationmark.triangle.fill"
                        : "clock",
                    tone: status.wasReachable == false ? .warning : .neutral,
                    canCheck: canCheck,
                    batteryLevel: status.batteryLevel,
                    state: status.state,
                    sampledAt: status.sampledAt,
                    pageCount: status.pageCount
                )
            }
            return Self(
                statusText: String(localized: "Not checked", locale: locale),
                technicalDetail: nil,
                symbolName: "antenna.radiowaves.left.and.right.slash",
                tone: .neutral,
                canCheck: canCheck,
                batteryLevel: nil,
                state: status.state,
                sampledAt: status.sampledAt,
                pageCount: status.pageCount
            )
        }
    }

    private static func joinedStatus(
        _ prefix: String,
        batteryLevel: Int?,
        pageCount: PendantStatusPageCount?,
        pagesUnavailable: Bool,
        locale: Locale
    ) -> String {
        let battery =
            batteryLevel.map {
                batteryLevelText($0, locale: locale)
            } ?? String(localized: "Battery unavailable", locale: locale)
        let pages: String? =
            if let pageCount {
                pageCountText(pageCount, locale: locale)
            } else if pagesUnavailable {
                String(localized: "Pages unavailable", locale: locale)
            } else {
                nil
            }
        return [prefix, battery, pages].compactMap(\.self).joined(separator: " · ")
    }

    static func batteryLevelText(_ level: Int, locale: Locale) -> String {
        level.formatted(.percent.scale(1).locale(locale))
    }

    private static func pageCountText(
        _ count: PendantStatusPageCount,
        locale: Locale
    ) -> String {
        guard count.total > 0 else { return String(localized: "No pages", locale: locale) }
        let total = String(localized: "\(count.total) pages", locale: locale)
        guard let new = count.new, new != count.total else { return total }
        return String(localized: "\(new) new · \(count.total) total", locale: locale)
    }
}

enum PendantStatusPageCountResolver {
    static func resolve(
        storageState: StorageState,
        peripheralIdentifier: UUID,
        watermark: PendantSuccessfulImportWatermark?
    ) throws -> PendantStatusPageCount {
        let currentRange = try StoragePageRange(resolving: storageState)
        guard let watermark,
              watermark.peripheralIdentifier == peripheralIdentifier,
              storageState.currentStorageSession >= watermark.storageState.currentStorageSession,
              watermark.storageState.totalCapturePages == storageState.totalCapturePages,
              storageState.oldestFlashPage >= watermark.storageState.oldestFlashPage,
              storageState.newestFlashPage >= watermark.storageState.newestFlashPage,
              let importedRange = try? StoragePageRange(resolving: watermark.storageState),
              let importedNextPage = exclusiveEnd(of: importedRange),
              importedNextPage == watermark.nextPageIndex,
              let currentNextPage = exclusiveEnd(of: currentRange),
              watermark.nextPageIndex >= currentRange.firstPage,
              watermark.nextPageIndex <= currentNextPage
        else {
            return PendantStatusPageCount(new: nil, total: currentRange.count)
        }
        let (newCount, overflow) = currentNextPage.subtractingReportingOverflow(
            watermark.nextPageIndex
        )
        guard !overflow, newCount >= 0, newCount <= currentRange.count else {
            return PendantStatusPageCount(new: nil, total: currentRange.count)
        }
        return PendantStatusPageCount(new: newCount, total: currentRange.count)
    }

    private static func exclusiveEnd(of range: StoragePageRange) -> Int? {
        let (value, overflow) = range.firstPage.addingReportingOverflow(range.count)
        return overflow ? nil : value
    }
}

enum PendantDeviceStatusError: Error, LocalizedError {
    case connectionTimedOut
    case wrongPeripheral
    case unverifiedPeripheral
    case transportFailed(String)
    case teardownFailed(check: String, teardown: String)

    var errorDescription: String? {
        switch self {
        case .connectionTimedOut:
            String(localized: "Timed out waiting for the verified Pendant.")
        case .wrongPeripheral:
            String(localized: "A different Bluetooth device connected.")
        case .unverifiedPeripheral:
            String(localized: "The device did not return a valid Pendant status response.")
        case let .transportFailed(message):
            String(localized: "The Pendant connection failed: \(message)")
        case let .teardownFailed(check, teardown):
            String(
                localized: "The Pendant check failed (\(check)) and its connection could not be closed (\(teardown))."
            )
        }
    }
}

struct PendantDeviceStatusProbeResult: Sendable {
    let peripheralIdentifier: UUID
    let batteryLevel: Int?
    let storageState: StorageState?
    let storageError: String?
    let statusResponseWasValidated: Bool
}

typealias PendantDeviceStatusProbe = @MainActor (
    _ requiredPeripheralIdentifier: UUID?
) async throws -> PendantDeviceStatusProbeResult

@Observable @MainActor
final class PendantDeviceStatus {
    private let preferences: PendantPreferences
    private let operationGate: PendantBLEOperationGate
    private let now: () -> Date
    private let statusProbe: PendantDeviceStatusProbe?

    private(set) var state: PendantDeviceStatusState
    private(set) var batteryLevel: Int?
    private(set) var sampledAt: Date?
    private(set) var wasReachable: Bool?
    private(set) var pageCount: PendantStatusPageCount?
    private(set) var pageStatusError: String?

    init(
        preferences: PendantPreferences,
        operationGate: PendantBLEOperationGate,
        now: @escaping () -> Date = Date.init,
        statusProbe: PendantDeviceStatusProbe? = nil
    ) {
        self.preferences = preferences
        self.operationGate = operationGate
        self.now = now
        self.statusProbe = statusProbe
        state = preferences.knownPeripheralIdentifier == nil ? .unidentified : .idle
        batteryLevel = preferences.lastPendantBatteryLevel
        sampledAt = preferences.lastPendantStatusCheckedAt
        wasReachable = preferences.lastPendantStatusReachable
        pageCount = preferences.lastPendantPageCount
        pageStatusError = preferences.lastPendantPageStatusError
    }

    var snapshot: PendantDeviceStatusSnapshot {
        PendantDeviceStatusSnapshot(
            state: state,
            batteryLevel: batteryLevel,
            sampledAt: sampledAt,
            wasReachable: wasReachable,
            pageCount: pageCount,
            pageStatusError: pageStatusError,
            operationIsBusy: operationGate.isBusy
        )
    }

    func check() async {
        let requiredIdentifier = preferences.knownPeripheralIdentifier

        let token: UUID
        do {
            token = try operationGate.acquire()
        } catch PendantBLEOperationGateError.busy {
            return
        } catch {
            state = .failed(Self.technicalMessage(for: error))
            return
        }
        defer { operationGate.release(token) }

        state = .checking
        do {
            let sample = if let statusProbe {
                try await statusProbe(requiredIdentifier)
            } else {
                try await readStatus(from: requiredIdentifier)
            }
            let identifier: UUID
            if let requiredIdentifier {
                guard sample.peripheralIdentifier == requiredIdentifier else {
                    throw PendantDeviceStatusError.wrongPeripheral
                }
                identifier = requiredIdentifier
            } else {
                guard sample.statusResponseWasValidated else {
                    throw PendantDeviceStatusError.unverifiedPeripheral
                }
                if let concurrentlyRemembered = preferences.knownPeripheralIdentifier {
                    guard concurrentlyRemembered == sample.peripheralIdentifier else {
                        throw PendantDeviceStatusError.wrongPeripheral
                    }
                    identifier = concurrentlyRemembered
                } else {
                    preferences.rememberVerifiedPeripheral(sample.peripheralIdentifier)
                    identifier = sample.peripheralIdentifier
                }
            }
            let checkedAt = now()
            batteryLevel = sample.batteryLevel.map { min(100, max(0, $0)) }
            if let storageState = sample.storageState {
                do {
                    pageCount = try PendantStatusPageCountResolver.resolve(
                        storageState: storageState,
                        peripheralIdentifier: identifier,
                        watermark: preferences.successfulImportWatermark
                    )
                    pageStatusError = nil
                } catch {
                    pageCount = nil
                    pageStatusError = Self.technicalMessage(for: error)
                }
            } else {
                pageCount = nil
                pageStatusError = sample.storageError
            }
            sampledAt = checkedAt
            wasReachable = true
            preferences.recordPendantStatusCheck(
                reachable: true,
                batteryLevel: batteryLevel,
                pageCount: pageCount,
                pageStatusError: pageStatusError,
                at: checkedAt
            )
            state = .reachable
        } catch {
            let checkedAt = now()
            batteryLevel = nil
            pageCount = nil
            pageStatusError = nil
            sampledAt = checkedAt
            wasReachable = false
            preferences.recordPendantStatusCheck(
                reachable: false,
                batteryLevel: nil,
                at: checkedAt
            )
            state = .failed(Self.technicalMessage(for: error))
        }
    }

    func observeActiveOperation(_ central: PendantCentralSnapshot) {
        if let level = central.batteryLevel {
            batteryLevel = min(100, max(0, level))
        }
        switch central.transportState {
        case .ready, .live, .recordingToFlash, .drainingFlash:
            state = .connected
        case .idle, .failed:
            restorePersistedStatus()
        case .waitingForBluetooth, .scanning, .connecting, .discovering,
             .subscribing, .reconnecting, .disconnecting:
            break
        }
    }

    func observeConfirmedCleanupStorage(
        _ storageState: StorageState,
        peripheralIdentifier: UUID
    ) {
        guard preferences.knownPeripheralIdentifier == peripheralIdentifier else { return }
        let checkedAt = now()
        do {
            pageCount = try PendantStatusPageCountResolver.resolve(
                storageState: storageState,
                peripheralIdentifier: peripheralIdentifier,
                watermark: preferences.successfulImportWatermark
            )
            pageStatusError = nil
        } catch {
            pageCount = nil
            pageStatusError = Self.technicalMessage(for: error)
        }
        sampledAt = checkedAt
        wasReachable = true
        state = .reachable
        preferences.recordPendantStatusCheck(
            reachable: true,
            batteryLevel: batteryLevel,
            pageCount: pageCount,
            pageStatusError: pageStatusError,
            at: checkedAt
        )
    }

    private func readStatus(from identifier: UUID?) async throws -> PendantDeviceStatusProbeResult {
        let central = PendantCentral(
            eventSink: PendantStatusProbeEventSink(),
            knownPeripheralIdentifier: identifier,
            mode: .statusProbe
        )
        central.start()

        do {
            let connectedIdentifier = try await awaitStatusProbeReady(
                from: central,
                requiredIdentifier: identifier
            )
            let result: PendantDeviceStatusProbeResult
            do {
                let storageState = try await central.requestStorageStatus()
                let snapshot = try await awaitBatteryGracePeriodIfNeeded(
                    central: central,
                    identifier: connectedIdentifier
                )
                result = PendantDeviceStatusProbeResult(
                    peripheralIdentifier: connectedIdentifier,
                    batteryLevel: snapshot.batteryLevel,
                    storageState: storageState,
                    storageError: nil,
                    statusResponseWasValidated: true
                )
            } catch {
                try Task.checkCancellation()
                let snapshot = try await awaitBatteryGracePeriodIfNeeded(
                    central: central,
                    identifier: connectedIdentifier
                )
                result = PendantDeviceStatusProbeResult(
                    peripheralIdentifier: connectedIdentifier,
                    batteryLevel: snapshot.batteryLevel,
                    storageState: nil,
                    storageError: Self.technicalMessage(for: error),
                    statusResponseWasValidated: false
                )
            }
            try await shutdownStatusProbe(central, identifier: connectedIdentifier)
            return result
        } catch {
            let checkFailure = error
            do {
                try await shutdownStatusProbe(
                    central,
                    identifier: identifier ?? central.knownPeripheralIdentifier
                )
            } catch {
                throw PendantDeviceStatusError.teardownFailed(
                    check: String(reflecting: checkFailure),
                    teardown: String(reflecting: error)
                )
            }
            throw checkFailure
        }
    }

    private func awaitStatusProbeReady(
        from central: PendantCentral,
        requiredIdentifier: UUID?
    ) async throws -> UUID {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let current = central.snapshot
            if case let .failed(failure) = current.transportState {
                throw PendantDeviceStatusError.transportFailed(String(reflecting: failure))
            }
            if case let .ready(connectedIdentifier) = current.transportState {
                guard requiredIdentifier.map({ $0 == connectedIdentifier }) ?? true,
                      current.peripheralIdentifier == connectedIdentifier
                else {
                    throw PendantDeviceStatusError.wrongPeripheral
                }
                return connectedIdentifier
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PendantDeviceStatusError.connectionTimedOut
    }

    private func awaitBatteryGracePeriodIfNeeded(
        central: PendantCentral,
        identifier: UUID
    ) async throws -> PendantCentralSnapshot {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        while central.snapshot.batteryLevel == nil, ContinuousClock.now < deadline {
            guard Self.isReady(central.snapshot.transportState, identifier: identifier) else {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return central.snapshot
    }

    private func shutdownStatusProbe(
        _ central: PendantCentral,
        identifier: UUID?
    ) async throws {
        let shutdown = Task { @MainActor in
            try await central.shutdownStatusProbe(
                expectedPeripheralIdentifier: identifier
            )
        }
        try await shutdown.value
    }

    private func restorePersistedStatus() {
        batteryLevel = preferences.lastPendantBatteryLevel
        sampledAt = preferences.lastPendantStatusCheckedAt
        wasReachable = preferences.lastPendantStatusReachable
        pageCount = preferences.lastPendantPageCount
        pageStatusError = preferences.lastPendantPageStatusError
        state = preferences.knownPeripheralIdentifier == nil ? .unidentified : .idle
    }

    private static func isReady(_ state: TransportState, identifier: UUID) -> Bool {
        guard case let .ready(current) = state else { return false }
        return current == identifier
    }

    private static func technicalMessage(for error: any Error) -> String {
        let reflected = String(reflecting: error)
        guard let localized = (error as? LocalizedError)?.errorDescription,
              !localized.isEmpty,
              localized != reflected
        else { return reflected }
        return "\(reflected): \(localized)"
    }
}

private enum PendantStatusProbeEventSinkError: Error {
    case unsupportedOperation
}

private actor PendantStatusProbeEventSink: BLEEventSink {
    func journal(_: BLEJournalEvent) async throws {}

    func prepareFlashDrain(storageState _: StorageState) async throws {
        throw PendantStatusProbeEventSinkError.unsupportedOperation
    }

    func persist(page _: FlashPage) async throws -> PageCommit {
        throw PendantStatusProbeEventSinkError.unsupportedOperation
    }

    func acknowledgementDecision(
        mode _: AcknowledgementMode,
        manualThrough _: Int?
    ) async -> AcknowledgementDecision {
        .none(reason: "status probe") // i18n-exempt
    }

    func markAcknowledgementSent(upToIndex _: Int) async throws {
        throw PendantStatusProbeEventSinkError.unsupportedOperation
    }
}

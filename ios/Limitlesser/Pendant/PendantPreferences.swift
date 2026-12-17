import Foundation
import Observation
import PendantProtocol

struct PendantSuccessfulImportWatermark: Codable, Equatable, Sendable {
    let peripheralIdentifier: UUID
    let storageState: StorageState
    let nextPageIndex: Int
}

struct PendantStatusPageCount: Codable, Equatable, Sendable {
    let new: Int?
    let total: Int
}

struct PendantStatusSample: Codable, Equatable, Sendable {
    let checkedAt: Date
    let reachable: Bool
    let batteryLevel: Int?
    let pageCount: PendantStatusPageCount?
    let pageStatusError: String?
}

@Observable @MainActor
final class PendantPreferences {
    private enum Key {
        static let knownPeripheralIdentifier = "pendant.knownPeripheralIdentifier"
        static let lastSuccessfulImportAt = "pendant.lastSuccessfulImportAt"
        static let lastImportedCount = "pendant.lastImportedCount"
        static let lastAlreadyImportedCount = "pendant.lastAlreadyImportedCount"
        static let automaticCleanupEnabled = "pendant.automaticCleanupEnabled"
        static let lastPendantStatusCheckedAt = "pendant.lastStatusCheckedAt"
        static let lastPendantBatteryLevel = "pendant.lastBatteryLevel"
        static let lastPendantStatusReachable = "pendant.lastStatusReachable"
        static let successfulImportWatermark = "pendant.successfulImportWatermark"
        static let pendantStatusSample = "pendant.statusSample"
        static let importHistoryClearedBefore = "pendant.importHistoryClearedBefore"
    }

    private let defaults: UserDefaults

    @ObservationIgnored
    var automaticCleanupEnabledHandler: (@MainActor () -> Void)?

    private(set) var knownPeripheralIdentifier: UUID?
    private(set) var lastSuccessfulImportAt: Date?
    private(set) var lastImportedCount: Int
    private(set) var lastAlreadyImportedCount: Int
    private(set) var automaticCleanupEnabled: Bool
    private(set) var lastPendantStatusCheckedAt: Date?
    private(set) var lastPendantBatteryLevel: Int?
    private(set) var lastPendantStatusReachable: Bool?
    private(set) var successfulImportWatermark: PendantSuccessfulImportWatermark?
    private(set) var lastPendantPageCount: PendantStatusPageCount?
    private(set) var lastPendantPageStatusError: String?
    private(set) var importHistoryClearedBefore: Date?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        knownPeripheralIdentifier = defaults.string(forKey: Key.knownPeripheralIdentifier)
            .flatMap(UUID.init(uuidString:))
        lastSuccessfulImportAt = defaults.object(forKey: Key.lastSuccessfulImportAt) as? Date
        lastImportedCount = defaults.integer(forKey: Key.lastImportedCount)
        lastAlreadyImportedCount = defaults.integer(forKey: Key.lastAlreadyImportedCount)
        automaticCleanupEnabled = defaults.bool(forKey: Key.automaticCleanupEnabled)
        successfulImportWatermark = Self.decode(
            PendantSuccessfulImportWatermark.self,
            from: defaults.data(forKey: Key.successfulImportWatermark)
        )
        let statusSample = Self.decode(
            PendantStatusSample.self,
            from: defaults.data(forKey: Key.pendantStatusSample)
        )
        let sampledBatteryLevel = statusSample.flatMap(\.batteryLevel)
        lastPendantStatusCheckedAt = statusSample?.checkedAt ?? defaults.object(
            forKey: Key.lastPendantStatusCheckedAt
        ) as? Date
        lastPendantBatteryLevel = sampledBatteryLevel.map {
            min(100, max(0, $0))
        } ?? (defaults.object(
            forKey: Key.lastPendantBatteryLevel
        ) as? NSNumber).map { min(100, max(0, $0.intValue)) }
        lastPendantStatusReachable = statusSample?.reachable ?? (defaults.object(
            forKey: Key.lastPendantStatusReachable
        ) as? NSNumber)?.boolValue
        lastPendantPageCount = statusSample?.pageCount
        lastPendantPageStatusError = statusSample?.pageStatusError
        importHistoryClearedBefore = defaults.object(
            forKey: Key.importHistoryClearedBefore
        ) as? Date
    }

    func rememberVerifiedPeripheral(_ identifier: UUID) {
        knownPeripheralIdentifier = identifier
        defaults.set(identifier.uuidString, forKey: Key.knownPeripheralIdentifier)
    }

    func recordSuccessfulImport(
        imported: Int,
        alreadyImported: Int,
        peripheralIdentifier: UUID? = nil,
        storageState: StorageState? = nil,
        resolvedPageRange: StoragePageRange? = nil,
        at date: Date = Date()
    ) {
        precondition(imported >= 0 && alreadyImported >= 0)
        lastSuccessfulImportAt = date
        lastImportedCount = imported
        lastAlreadyImportedCount = alreadyImported
        defaults.set(date, forKey: Key.lastSuccessfulImportAt)
        defaults.set(imported, forKey: Key.lastImportedCount)
        defaults.set(alreadyImported, forKey: Key.lastAlreadyImportedCount)

        guard let peripheralIdentifier,
              let storageState,
              let resolvedPageRange,
              (try? StoragePageRange(resolving: storageState)) == resolvedPageRange
        else {
            successfulImportWatermark = nil
            defaults.removeObject(forKey: Key.successfulImportWatermark)
            return
        }
        let (nextPageIndex, overflow) = resolvedPageRange.firstPage
            .addingReportingOverflow(resolvedPageRange.count)
        guard !overflow else {
            successfulImportWatermark = nil
            defaults.removeObject(forKey: Key.successfulImportWatermark)
            return
        }
        let watermark = PendantSuccessfulImportWatermark(
            peripheralIdentifier: peripheralIdentifier,
            storageState: storageState,
            nextPageIndex: nextPageIndex
        )
        guard let encoded = try? JSONEncoder().encode(watermark) else {
            successfulImportWatermark = nil
            defaults.removeObject(forKey: Key.successfulImportWatermark)
            return
        }
        successfulImportWatermark = watermark
        defaults.set(encoded, forKey: Key.successfulImportWatermark)
    }

    func setAutomaticCleanupEnabled(_ enabled: Bool) {
        let changed = automaticCleanupEnabled != enabled
        automaticCleanupEnabled = enabled
        defaults.set(enabled, forKey: Key.automaticCleanupEnabled)
        if changed, enabled {
            automaticCleanupEnabledHandler?()
        }
    }

    func recordPendantStatusCheck(
        reachable: Bool,
        batteryLevel: Int?,
        pageCount: PendantStatusPageCount? = nil,
        pageStatusError: String? = nil,
        at date: Date = Date()
    ) {
        let clampedBattery = batteryLevel.map { min(100, max(0, $0)) }
        let sample = PendantStatusSample(
            checkedAt: date,
            reachable: reachable,
            batteryLevel: clampedBattery,
            pageCount: pageCount,
            pageStatusError: pageStatusError
        )
        guard let encoded = try? JSONEncoder().encode(sample) else { return }
        lastPendantStatusCheckedAt = date
        lastPendantBatteryLevel = clampedBattery
        lastPendantStatusReachable = reachable
        lastPendantPageCount = pageCount
        lastPendantPageStatusError = pageStatusError
        defaults.set(encoded, forKey: Key.pendantStatusSample)
    }

    func clearImportHistory(at date: Date = Date()) {
        importHistoryClearedBefore = date
        defaults.set(date, forKey: Key.importHistoryClearedBefore)
    }

    private static func decode<Value: Decodable>(
        _: Value.Type,
        from data: Data?
    ) -> Value? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }
}

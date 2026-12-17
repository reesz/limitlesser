import Foundation
@testable import PendantBLE
import XCTest

final class PendantCentralTests: XCTestCase {
    func testReadOnlyBatteryPlanLimitsGATTAndAwaitsPhysicalTeardown() {
        XCTAssertEqual(PendantReadOnlyBatteryDiscoveryPlan.serviceUUIDs, ["180F"])
        XCTAssertEqual(
            PendantReadOnlyBatteryDiscoveryPlan.characteristicUUIDs(serviceUUID: "180F"),
            ["2A19"]
        )
        XCTAssertEqual(
            PendantReadOnlyBatteryDiscoveryPlan.characteristicUUIDs(
                serviceUUID: "34A30000-3A28-4F7D-8F4C-6B2F4B1A0000"
            ),
            []
        )
        XCTAssertFalse(PendantReadOnlyBatteryDiscoveryPlan.discoversDescriptors)
        XCTAssertFalse(PendantReadOnlyBatteryDiscoveryPlan.enablesNotifications)
        XCTAssertFalse(PendantReadOnlyBatteryDiscoveryPlan.allowsWrites)

        XCTAssertEqual(
            PendantReadOnlyBatteryShutdownPlan.plan(hasPhysicalConnection: true),
            [
                .stopScan,
                .cancelReconnect,
                .stopTransport,
                .cancelConnection,
                .awaitDisconnect,
                .flushAcceptedWork,
            ]
        )
        XCTAssertEqual(
            PendantReadOnlyBatteryShutdownPlan.plan(hasPhysicalConnection: false),
            [.stopScan, .cancelReconnect, .stopTransport, .flushAcceptedWork]
        )
    }
}

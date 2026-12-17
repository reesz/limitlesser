import Foundation
@testable import PendantCapture
import XCTest

final class PendantButtonEvidenceTests: XCTestCase {
    func testBindingMarkerKeyPinsVersionedCanonicalBytesAndDigest() throws {
        let event = try observation(
            identity: .bindingID(XCTUnwrap(UUID(uuidString: "10203040-5060-7080-90A0-B0C0D0E0F000"))),
        )

        XCTAssertEqual(
            event.markerKeyCanonicalBytes.hexString,
            "6c696d69746c65737365722e70656e64616e742e686967686c696768742e763100"
                + "01102030405060708090a0b0c0d0e0f000000000000000000701000000000000001d"
                + "0000018bcfe5687b000102030405060708090a0b0c0d0e0f10111213141516171819"
                + "1a1b1c1d1e1f",
        )
        XCTAssertEqual(event.markerKey, "ph-f6bbe77de3ad77d68cad0b42c7890a0111ff4c9ec2f9166a4258c0cbb0e4c859")
    }

    func testLegacyPeripheralMarkerKeyUsesNormalizedUUIDAndExcludesDerivedPosition() throws {
        let identity = try PendantButtonCaptureIdentity.peripheralUUID(
            XCTUnwrap(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")),
        )
        let first = try observation(identity: identity)
        let copied = try observation(
            identity: identity,
            pageIndex: 999,
            wrapperOrdinal: 81,
            frameOffset: 123,
        )

        XCTAssertEqual(
            first.markerKeyCanonicalBytes.hexString,
            "6c696d69746c65737365722e70656e64616e742e686967686c696768742e763100"
                + "0200112233445566778899aabbccddeeff000000000000000701000000000000001d"
                + "0000018bcfe5687b000102030405060708090a0b0c0d0e0f10111213141516171819"
                + "1a1b1c1d1e1f",
        )
        XCTAssertEqual(first.markerKey, "ph-a7ec6383c9be61ab2b1f3ee6af287a6b176b5ca6e0f7aec9a094d992525cdd42")
        XCTAssertEqual(copied.markerKey, first.markerKey)

        let projected = VerifiedPendantHighlight(
            markerKey: first.markerKey,
            timeMilliseconds: 73000,
            projection: .compressedSilenceSeam,
            evidence: first,
        )
        XCTAssertEqual(projected.markerKey, first.markerKey)
    }

    func testRepeatedStoredObservationsCoalesceAndRetainEveryEvidenceLocation() throws {
        let identity = try PendantButtonCaptureIdentity.peripheralUUID(
            XCTUnwrap(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")),
        )
        let first = try observation(identity: identity, pageIndex: 10, wrapperOrdinal: 2)
        let copied = try observation(identity: identity, pageIndex: 11, wrapperOrdinal: 0)
        let distinct = try observation(
            identity: identity,
            pageIndex: 11,
            wrapperOrdinal: 1,
            eventOrdinal: 30,
        )

        let coalesced = VerifiedPendantButtonEvent.coalescing([copied, distinct, first])

        XCTAssertEqual(coalesced.count, 2)
        XCTAssertEqual(coalesced[0].markerKey, first.markerKey)
        XCTAssertEqual(coalesced[0].evidenceLocations, [
            first.evidenceLocations[0],
            copied.evidenceLocations[0],
        ])
        XCTAssertEqual(coalesced[1].markerKey, distinct.markerKey)
    }

    func testDecodedRepeatedObservationsStillCoalesceDeterministically() throws {
        let identity = try PendantButtonCaptureIdentity.peripheralUUID(
            XCTUnwrap(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")),
        )
        let first = try observation(identity: identity, pageIndex: 10, wrapperOrdinal: 2)
        let copied = try observation(identity: identity, pageIndex: 11, wrapperOrdinal: 0)
        let encoded = try JSONEncoder().encode([copied, first])
        let decoded = try JSONDecoder().decode([VerifiedPendantButtonEvent].self, from: encoded)

        let coalesced = VerifiedPendantButtonEvent.coalescing(decoded)

        XCTAssertEqual(coalesced.count, 1)
        XCTAssertEqual(coalesced[0].markerKey, first.markerKey)
        XCTAssertEqual(coalesced[0].evidenceLocations, [
            first.evidenceLocations[0],
            copied.evidenceLocations[0],
        ])
    }

    func testBindingIdentityTakesPrecedenceOverDifferentLegacyPeripheralUUIDs() throws {
        let bindingID = try XCTUnwrap(UUID(uuidString: "10203040-5060-7080-90A0-B0C0D0E0F000"))
        let first = try PendantButtonCaptureIdentity(
            bindingID: bindingID,
            peripheralIdentifier: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
        )
        let second = try PendantButtonCaptureIdentity(
            bindingID: bindingID,
            peripheralIdentifier: XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")),
        )

        XCTAssertEqual(try observation(identity: first).markerKey, try observation(identity: second).markerKey)
    }

    private func observation(
        identity: PendantButtonCaptureIdentity,
        pageIndex: Int = 10,
        wrapperOrdinal: Int = 2,
        frameOffset: Int = 3,
        eventOrdinal: UInt64 = 29,
    ) throws -> VerifiedPendantButtonEvent {
        try VerifiedPendantButtonEvent(
            captureIdentity: identity,
            storageSession: 7,
            kind: .shortPress,
            eventOrdinal: eventOrdinal,
            deviceTimestampMilliseconds: 1_700_000_000_123,
            envelopeDigest: SHA256Digest(bytes: Data((0 ..< 32).map(UInt8.init)))!,
            evidenceLocations: [
                .init(
                    pageKey: PageKey(session: 7, index: pageIndex),
                    pageDigest: Digest.sha256(Data([UInt8(truncatingIfNeeded: pageIndex)])),
                    wrapperOrdinal: wrapperOrdinal,
                    frameOffset: frameOffset,
                ),
            ],
        )
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

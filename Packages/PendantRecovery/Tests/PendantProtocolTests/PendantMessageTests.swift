import CryptoKit
import Foundation
import TestSupport
import XCTest
@testable import PendantProtocol

final class PendantMessageTests: XCTestCase {
    private let validTOCs: [UInt8] = [0xB8, 0x78, 0xF8, 0xB0, 0x70, 0xF0]

    func testDecodesCapturedStorageStateNotification() throws {
        let notification = try XCTUnwrap(Data(hex: "080f10001801221708552a1308552a0f086410c413180320c0a9072890b00a"))

        XCTAssertEqual(
            try PendantPayloadDecoder.storageState(from: notification, limits: .init()),
            StorageState(
                oldestFlashPage: 100,
                newestFlashPage: 2_500,
                currentStorageSession: 3,
                freeCapturePages: 120_000,
                totalCapturePages: 170_000
            )
        )
    }

    func testDecodesOwnedStorageStateWhenZeroSequenceIsElided() throws {
        let notification = try XCTUnwrap(Data(
            hex: "0805180122192a172a1308c0f20510e9fd0518ba2420d7dc052880e8053a00"
        ))

        XCTAssertEqual(
            try PendantPayloadDecoder.storageState(from: notification, limits: .init()),
            StorageState(
                oldestFlashPage: 96_576,
                newestFlashPage: 98_025,
                currentStorageSession: 4_666,
                freeCapturePages: 93_783,
                totalCapturePages: 95_232
            )
        )
    }

    func testRecognizesOnlyIndexlessRequestResponseShape() throws {
        let indexless = Data([0x18, 0x01, 0x22, 0x04, 0x32, 0x02, 0x08, 0x07])
        let indexed = Data([0x08, 0x09, 0x18, 0x01, 0x22, 0x04, 0x32, 0x02, 0x08, 0x07])

        XCTAssertEqual(
            try PendantPayloadDecoder.requestResponseID(from: indexless, limits: .init()),
            7
        )
        XCTAssertNil(try PendantPayloadDecoder.requestResponseID(from: indexed, limits: .init()))
    }

    func testDecodesEightFrameAudioPageAndAllMarkers() throws {
        let frames = (0 ..< 8).map { FixtureBuilder.opusFrame(fill: UInt8($0)) }
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_750_000_000_123,
            audioContainers: [FixtureBuilder.frameContainer(frames)],
            didStartSession: true,
            didStopSession: false,
            didStartRecording: true,
            didStopRecording: true
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 42, session: 3, sequence: 17, pageData: pageData),
        ])

        let page = try XCTUnwrap(PendantPayloadDecoder.flashPages(from: payload, limits: .init()).first)
        XCTAssertEqual(page.index, 42)
        XCTAssertEqual(page.session, 3)
        XCTAssertEqual(page.sequence, 17)
        XCTAssertEqual(page.timestampMilliseconds, 1_750_000_000_123)
        XCTAssertEqual(page.markers, SessionMarkers(
            didStartSession: true,
            didStopSession: false,
            didStartRecording: true,
            didStopRecording: true
        ))
        XCTAssertEqual(page.rawData, pageData)
        XCTAssertEqual(page.opusFrames, frames)
        XCTAssertEqual(page.classification, .audio)
    }

    func testReassemblesTwentyFourFramePageFromThreeOutOfOrderNotifications() throws {
        let frames = (0 ..< 24).map { FixtureBuilder.opusFrame(toc: validTOCs[$0 % validTOCs.count], fill: UInt8($0)) }
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_750_000_500_000,
            audioContainers: [FixtureBuilder.frameContainer(frames)]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 91, session: 4, sequence: 22, pageData: pageData),
        ])
        let notifications = FixtureBuilder.notifications(messageIndex: 4_294_967_311, payload: payload, cuts: [350, 700])
        var reassembler = FragmentReassembler()
        var completePayload: Data?

        for position in [2, 0, 1] {
            let fragment = try BLEFragment.decode(notifications[position], limits: .init())
            if case .complete(_, let completed) = try reassembler.ingest(fragment) {
                completePayload = completed
            }
        }

        let decoded = try PendantPayloadDecoder.flashPages(from: XCTUnwrap(completePayload), limits: .init())
        XCTAssertEqual(decoded.map(\.opusFrames), [frames])
        XCTAssertEqual(decoded.map(\.sequence), [22])
    }

    func testDiagnosticPageSurfacesWithoutFrames() throws {
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_750_001_000_000,
            audioContainers: nil,
            didStopSession: true
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 92, session: 4, sequence: 23, pageData: pageData),
        ])

        let page = try XCTUnwrap(PendantPayloadDecoder.flashPages(from: payload, limits: .init()).first)
        XCTAssertEqual(page.classification, .diagnostic)
        XCTAssertTrue(page.opusFrames.isEmpty)
        XCTAssertTrue(page.markers.didStopSession)
    }

    func testExtractsDirectAndNestedFrameContainers() throws {
        let direct = FixtureBuilder.opusFrame(toc: 0x78, fill: 1)
        let nested = FixtureBuilder.opusFrame(toc: 0xF8, fill: 2)
        let nestedContainer = FixtureBuilder.frameContainer([
            FixtureBuilder.frameContainer([nested], fieldNumber: 3),
        ], fieldNumber: 2)
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 123,
            audioContainers: [FixtureBuilder.frameContainer([direct, nestedContainer])]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 4, session: 1, sequence: 2, pageData: pageData),
        ])

        XCTAssertEqual(try PendantPayloadDecoder.flashPages(from: payload, limits: .init()).first?.opusFrames, [direct, nested])
    }

    func testAcceptsOnlyPinnedTOCsAtLengthsTenThroughTwoHundred() throws {
        let accepted = validTOCs.enumerated().flatMap { offset, toc in
            [
                FixtureBuilder.opusFrame(toc: toc, length: 10, fill: UInt8(offset)),
                FixtureBuilder.opusFrame(toc: toc, length: 200, fill: UInt8(offset)),
            ]
        }
        let rejected = [
            FixtureBuilder.opusFrame(toc: 0xB8, length: 9),
            FixtureBuilder.opusFrame(toc: 0xB8, length: 201),
            FixtureBuilder.opusFrame(toc: 0xBC, length: 40),
            FixtureBuilder.opusFrame(toc: 0x00, length: 40),
        ]
        let interleaved = zip(accepted, rejected + rejected + rejected).flatMap { [$0.0, $0.1] }
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 456,
            audioContainers: [FixtureBuilder.frameContainer(interleaved)]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 5, session: 1, sequence: 3, pageData: pageData),
        ])

        XCTAssertEqual(try PendantPayloadDecoder.flashPages(from: payload, limits: .init()).first?.opusFrames, accepted)
    }

    func testAudioBearingPageWithZeroValidFramesThrowsAndRetainsRawPayload() throws {
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 789,
            audioContainers: [FixtureBuilder.frameContainer([
                FixtureBuilder.opusFrame(toc: 0xBC),
                FixtureBuilder.opusFrame(toc: 0xB8, length: 9),
            ])]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 77, session: 1, sequence: 4, pageData: pageData),
        ])

        try assertUnsafeAudio(payload: payload, index: 77, rawPage: pageData)
    }

    func testMalformedAudioPagesFailClosedWhileFixed64BeforeAudioParses() throws {
        let frame = FixtureBuilder.opusFrame()
        let validFixed64Page = FixtureBuilder.flashPage(
            timestampMilliseconds: 900,
            audioContainers: [FixtureBuilder.frameContainer([frame])],
            fixed64Prefix: true
        )
        let validPayload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 80, session: 2, sequence: 5, pageData: validFixed64Page),
        ])
        XCTAssertEqual(try PendantPayloadDecoder.flashPages(from: validPayload, limits: .init()).first?.opusFrames, [frame])

        let overflowLength = Data([0x08, 0x01, 0x1A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02])
        let unknownWire = FixtureBuilder.flashPage(
            timestampMilliseconds: 901,
            audioContainers: [FixtureBuilder.frameContainer([frame])]
        ) + Data([0x0B])
        let truncatedTail = FixtureBuilder.flashPage(
            timestampMilliseconds: 902,
            audioContainers: [FixtureBuilder.frameContainer([frame])]
        ) + Data([0x2A, 0x05, 0x01])

        for (index, page) in [(81, overflowLength), (82, unknownWire), (83, truncatedTail)] {
            let payload = FixtureBuilder.pendantPayload(storageBuffers: [
                FixtureBuilder.storageBuffer(index: UInt64(index), session: 2, sequence: 6, pageData: page),
            ])
            try assertUnsafeAudio(payload: payload, index: index, rawPage: page)
        }
    }

    func testSupportedButUnknownAudioStructuresFailClosed() throws {
        let frame = FixtureBuilder.opusFrame()
        var unknownVarint = WireWriter()
        try unknownVarint.appendVarint(fieldNumber: 7, value: 1)
        var unknownFixed64 = WireWriter()
        try unknownFixed64.appendFixed64(fieldNumber: 6, value: Data(repeating: 0xA6, count: 8))

        let unknownPageField = FixtureBuilder.flashPage(
            timestampMilliseconds: 910,
            audioContainers: [FixtureBuilder.frameContainer([frame])]
        ) + unknownVarint.data
        let unknownWrapperField = FixtureBuilder.flashPage(
            timestampMilliseconds: 911,
            audioContainers: [FixtureBuilder.frameContainer([frame])],
            wrapperExtraFields: unknownVarint.data
        )
        let unknownAudioField = FixtureBuilder.flashPage(
            timestampMilliseconds: 912,
            audioContainers: [FixtureBuilder.frameContainer([frame])],
            audioExtraFields: unknownVarint.data
        )
        let unknownFixed64PageField = FixtureBuilder.flashPage(
            timestampMilliseconds: 913,
            audioContainers: [FixtureBuilder.frameContainer([frame])]
        ) + unknownFixed64.data

        for (index, page) in [
            (87, unknownPageField),
            (88, unknownWrapperField),
            (89, unknownAudioField),
            (93, unknownFixed64PageField),
        ] {
            let payload = FixtureBuilder.pendantPayload(storageBuffers: [
                FixtureBuilder.storageBuffer(index: UInt64(index), session: 2, sequence: 10, pageData: page),
            ])
            try assertUnsafeAudio(payload: payload, index: index, rawPage: page)
        }
    }

    func testUnknownOnlyAudioWrapperFailsClosedAndRetainsRawPage() throws {
        let hiddenFrame = FixtureBuilder.opusFrame(toc: 0x78, fill: 0x44)
        var unknownAudioField = WireWriter()
        try unknownAudioField.appendBytes(fieldNumber: 4, value: hiddenFrame)
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 914,
            audioContainers: nil,
            wrapperExtraFields: unknownAudioField.data
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 94, session: 2, sequence: 12, pageData: pageData),
        ])

        try assertUnsafeAudio(payload: payload, index: 94, rawPage: pageData)
    }

    func testExtractsMetadataFirstNestedContainerWithoutDroppingFrames() throws {
        let direct = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x11)
        let nested = FixtureBuilder.opusFrame(toc: 0xF0, fill: 0x22)
        var metadataFirst = WireWriter()
        try metadataFirst.appendVarint(fieldNumber: 1, value: 99)
        try metadataFirst.appendBytes(fieldNumber: 2, value: nested)
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 915,
            audioContainers: [FixtureBuilder.frameContainer([direct, metadataFirst.data])]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 95, session: 2, sequence: 13, pageData: pageData),
        ])

        XCTAssertEqual(
            try PendantPayloadDecoder.flashPages(from: payload, limits: .init()).first?.opusFrames,
            [direct, nested]
        )
    }

    func testExtractsRecordingMetadataFirstNestedContainers() throws {
        let startFrame = FixtureBuilder.opusFrame(toc: 0x70, fill: 0x31)
        let stopFrame = FixtureBuilder.opusFrame(toc: 0xF8, fill: 0x32)
        var startMetadataFirst = WireWriter()
        try startMetadataFirst.appendVarint(fieldNumber: 8, value: 1)
        try startMetadataFirst.appendBytes(fieldNumber: 2, value: startFrame)
        var stopMetadataFirst = WireWriter()
        try stopMetadataFirst.appendVarint(fieldNumber: 9, value: 1)
        try stopMetadataFirst.appendBytes(fieldNumber: 2, value: stopFrame)
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 916,
            audioContainers: [FixtureBuilder.frameContainer([
                startMetadataFirst.data,
                stopMetadataFirst.data,
            ])]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 98, session: 2, sequence: 16, pageData: pageData),
        ])

        XCTAssertEqual(
            try PendantPayloadDecoder.flashPages(from: payload, limits: .init()).first?.opusFrames,
            [startFrame, stopFrame]
        )
    }

    func testAudioPageWithoutTimestampFailsClosed() throws {
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 0,
            audioContainers: [FixtureBuilder.frameContainer([FixtureBuilder.opusFrame()])],
            includeTimestamp: false
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 90, session: 2, sequence: 11, pageData: pageData),
        ])

        try assertUnsafeAudio(payload: payload, index: 90, rawPage: pageData)
    }

    func testEnforcesFrameCountLimit() throws {
        let frames = [FixtureBuilder.opusFrame(fill: 1), FixtureBuilder.opusFrame(fill: 2)]
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_000,
            audioContainers: [FixtureBuilder.frameContainer(frames)]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 84, session: 2, sequence: 7, pageData: pageData),
        ])

        try assertUnsafeAudio(
            payload: payload,
            index: 84,
            rawPage: pageData,
            limits: .init(maximumFramesPerPage: 1)
        )
    }

    func testExcessiveAudioContainerNestingFailsClosed() throws {
        var nested = FixtureBuilder.opusFrame()
        for _ in 0 ... 64 {
            nested = FixtureBuilder.frameContainer([nested])
        }
        let pageData = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_000,
            audioContainers: [nested]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 86, session: 2, sequence: 9, pageData: pageData),
        ])

        try assertUnsafeAudio(payload: payload, index: 86, rawPage: pageData)
    }

    func testLiveFramesUsesFieldFourFallbackButMalformedFlashAudioStillThrows() throws {
        let direct = FixtureBuilder.opusFrame(toc: 0x70, fill: 7)
        let nested = FixtureBuilder.opusFrame(toc: 0xF0, fill: 8)
        let live = FixtureBuilder.livePayload(field4Values: [
            direct,
            FixtureBuilder.frameContainer([nested]),
            FixtureBuilder.opusFrame(toc: 0x11),
        ])
        XCTAssertEqual(try PendantPayloadDecoder.liveFrames(from: live, limits: .init()), [direct, nested])

        let unsafePage = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_001,
            audioContainers: [FixtureBuilder.frameContainer([FixtureBuilder.opusFrame(toc: 0x11)])]
        )
        let unsafePayload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 85, session: 2, sequence: 8, pageData: unsafePage),
        ])
        XCTAssertThrowsError(try PendantPayloadDecoder.liveFrames(from: unsafePayload, limits: .init()))
    }

    func testLiveFramesRecursivelyExtractsCompleteFlashLikePayloadBeforeFallback() throws {
        let frame = FixtureBuilder.opusFrame(toc: 0xF8, fill: 9)
        var completePayload = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_002,
            audioContainers: [FixtureBuilder.frameContainer([frame])]
        )
        var pageMetadata = WireWriter()
        try pageMetadata.appendVarint(fieldNumber: 2, value: 12)
        completePayload.append(pageMetadata.data)

        XCTAssertEqual(try PendantPayloadDecoder.liveFrames(from: completePayload, limits: .init()), [frame])
    }

    func testLiveStorageFramesSkipsObservedOpaqueWrapperSiblingsWhileStrictFlashParsingRejectsThem() throws {
        let frame = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x2A)
        var audio = WireWriter()
        try audio.appendBytes(fieldNumber: 4, value: frame)
        var wrappers = try observedOpaquePageWrappers()
        wrappers.append(try pageWrapper(fieldNumber: 2, value: audio.data, offset: 6))
        let page = try physicalShapedPage(wrappers: wrappers)
        let payload = try physicalShapedStoragePayload(page: page, index: 98_027)

        XCTAssertEqual(try PendantPayloadDecoder.liveFrames(from: payload, limits: .init()), [frame])
        try assertUnsafeAudio(payload: payload, index: 98_027, rawPage: page)
    }

    func testNonDestructiveImportPreservesArbitraryOpaqueSiblingBytes() throws {
        let log = Data("5 messages dropped ---\r\n".utf8)
        let opusLooking = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x55)
        let rawPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 10, value: log, offset: 1),
            pageWrapper(fieldNumber: 77, value: opusLooking, offset: 2),
        ])

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_620,
            session: 4_663,
            sequence: 96_620,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(page.classification, .diagnostic)
        XCTAssertEqual(page.opusFrames, [])
        XCTAssertEqual(page.rawData, rawPage)
        XCTAssertEqual(page.opaqueWrapperSiblings.map(\.fieldNumber), [10, 77])
        XCTAssertEqual(page.opaqueWrapperSiblings.map(\.wrapperOrdinal), [0, 1])
    }

    func testNonDestructiveImportDescribesCompleteOpaqueWireTypesAndDuplicateOrder() throws {
        var first = WireWriter()
        try first.appendVarint(fieldNumber: 1, value: 1)
        try first.appendVarint(fieldNumber: 77, value: 300)
        try first.appendFixed64(fieldNumber: 78, value: Data(repeating: 0xA1, count: 8))
        try first.appendBytes(fieldNumber: 77, value: Data([0x12, 0x80, 0x01]))
        try first.appendFixed32(fieldNumber: 79, value: Data(repeating: 0xA5, count: 4))
        var second = WireWriter()
        try second.appendVarint(fieldNumber: 1, value: 2)
        try second.appendBytes(fieldNumber: 77, value: Data())
        let rawPage = try physicalShapedPage(wrappers: [first.data, second.data])

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_621,
            session: 4_663,
            sequence: 96_621,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(page.opaqueWrapperSiblings, [
            OpaqueWrapperSibling(wrapperOrdinal: 0, fieldNumber: 77, wireType: 0, valueByteCount: 2),
            OpaqueWrapperSibling(wrapperOrdinal: 0, fieldNumber: 78, wireType: 1, valueByteCount: 8),
            OpaqueWrapperSibling(wrapperOrdinal: 0, fieldNumber: 77, wireType: 2, valueByteCount: 3),
            OpaqueWrapperSibling(wrapperOrdinal: 0, fieldNumber: 79, wireType: 5, valueByteCount: 4),
            OpaqueWrapperSibling(wrapperOrdinal: 1, fieldNumber: 77, wireType: 2, valueByteCount: 0),
        ])
    }

    func testButtonEnvelopeCandidatesPreserveWrapperThreeScalarEvidence() throws {
        let frame = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x5A)
        var audio = WireWriter()
        try audio.appendBytes(fieldNumber: 4, value: frame)

        var envelope = WireWriter()
        try envelope.appendVarint(fieldNumber: 1, value: 2)
        try envelope.appendFixed32(fieldNumber: 77, value: Data([0x78, 0x56, 0x34, 0x12]))
        try envelope.appendVarint(fieldNumber: 1, value: 300)
        try envelope.appendFixed64(
            fieldNumber: 78,
            value: Data([0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
        )

        var wrapper = WireWriter()
        try wrapper.appendBytes(fieldNumber: 2, value: audio.data)
        try wrapper.appendBytes(fieldNumber: 3, value: envelope.data)
        let rawPage = try physicalShapedPage(wrappers: [wrapper.data])

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_620,
            session: 4_663,
            sequence: 96_620,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(page.opusFrames, [frame])
        XCTAssertEqual(page.boundaries, [])
        XCTAssertEqual(page.buttonEnvelopeCandidates, [
            PendantButtonEnvelopeCandidate(
                wrapperOrdinal: 0,
                frameOffset: 1,
                scalars: [
                    .init(fieldNumber: 1, wireType: 0, unsignedValue: 2),
                    .init(fieldNumber: 77, wireType: 5, unsignedValue: 0x1234_5678),
                    .init(fieldNumber: 1, wireType: 0, unsignedValue: 300),
                    .init(fieldNumber: 78, wireType: 1, unsignedValue: 0x0102_0304_0506_0708),
                ],
                rawEnvelope: envelope.data
            ),
        ])
    }

    func testMalformedButtonEnvelopeDoesNotBlockAudioOrBoundaryParsing() throws {
        let frame = FixtureBuilder.opusFrame(toc: 0x78, fill: 0x63)
        let malformedRawEnvelope = Data([0x08])

        var wrapperExtraFields = WireWriter()
        try wrapperExtraFields.appendBytes(fieldNumber: 3, value: malformedRawEnvelope)
        let rawPage = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_750_000_000_123,
            audioContainers: [FixtureBuilder.frameContainer([frame])],
            didStartSession: true,
            didStartRecording: true,
            wrapperExtraFields: wrapperExtraFields.data
        )

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_621,
            session: 4_663,
            sequence: 96_621,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(page.classification, .audio)
        XCTAssertEqual(page.opusFrames, [frame])
        XCTAssertEqual(page.boundaries, [
            RecordingBoundary(kind: .startSession, frameOffset: 0),
            RecordingBoundary(kind: .startRecording, frameOffset: 1),
        ])
        XCTAssertEqual(page.buttonEnvelopeCandidates, [
            PendantButtonEnvelopeCandidate(
                wrapperOrdinal: 0,
                frameOffset: 0,
                scalars: [],
                rawEnvelope: malformedRawEnvelope
            ),
        ])
    }

    func testSyntheticButtonFixtureDecodesExactlyThreeDistinctShortPresses() throws {
        let fixture = try syntheticButtonFixture()
        XCTAssertEqual(fixture.formatVersion, 1)
        XCTAssertEqual(fixture.source.captureID, "00000000-0000-0000-0000-000000000001")
        XCTAssertEqual(fixture.source.completionState, "clean")
        XCTAssertEqual(fixture.source.manifestSHA256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(fixture.source.pagesSHA256, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        XCTAssertEqual(fixture.source.pageRange, "100...107")
        XCTAssertEqual(fixture.source.opusFrameCount, 100)
        XCTAssertFalse(fixture.source.derivationCommand.isEmpty)

        let eventGroups = try fixture.records.compactMap { record -> [DecodedPendantButtonEvent]? in
            guard let envelope = try record.envelopeData else { return nil }
            XCTAssertEqual(sha256Hex(envelope), record.envelopeDigest)
            return PendantButtonEventDecoder.decode(
                candidates: [record.candidate(rawEnvelope: envelope)],
                pageIndex: record.pageIndex
            )
        }
        let events = eventGroups.flatMap { $0 }

        XCTAssertEqual(events, [
            DecodedPendantButtonEvent(
                kind: .shortPress,
                pageIndex: 101,
                wrapperOrdinal: 7,
                frameOffset: 6,
                eventOrdinal: 29,
                deviceTimestampMilliseconds: 1_700_000_010_000,
                rawEnvelope: try XCTUnwrap(fixture.records.first { $0.pageIndex == 101 }?.envelopeData)
            ),
            DecodedPendantButtonEvent(
                kind: .shortPress,
                pageIndex: 102,
                wrapperOrdinal: 5,
                frameOffset: 4,
                eventOrdinal: 29,
                deviceTimestampMilliseconds: 1_700_000_020_000,
                rawEnvelope: try XCTUnwrap(fixture.records.first { $0.pageIndex == 102 }?.envelopeData)
            ),
            DecodedPendantButtonEvent(
                kind: .shortPress,
                pageIndex: 106,
                wrapperOrdinal: 3,
                frameOffset: 2,
                eventOrdinal: 31,
                deviceTimestampMilliseconds: 1_700_000_060_000,
                rawEnvelope: try XCTUnwrap(fixture.records.first { $0.pageIndex == 106 }?.envelopeData)
            ),
        ])
        XCTAssertEqual(events.map(\.eventOrdinal), [29, 29, 31])
        XCTAssertEqual(Set(events.compactMap(\.deviceTimestampMilliseconds)).count, 3)
    }

    func testSyntheticLongAndAdjacentControlEvidenceNeverDecodeAsShortPresses() throws {
        let fixture = try syntheticButtonFixture()
        let nonShortRecords = fixture.records.filter { $0.role != "short" }
        var decoded: [DecodedPendantButtonEvent] = []
        var physicalBoundaries: [RecordingBoundary] = []

        for record in nonShortRecords {
            if let envelope = try record.envelopeData {
                decoded.append(contentsOf: PendantButtonEventDecoder.decode(
                    candidates: [record.candidate(rawEnvelope: envelope)],
                    pageIndex: record.pageIndex
                ))
                let page = try physicalShapedPage(wrappers: [
                    pageWrapper(fieldNumber: 3, value: envelope, offset: 1),
                ])
                let parsed = try PendantPayloadDecoder.persistedFlashPage(
                    from: page,
                    index: record.pageIndex,
                    session: record.storageSession,
                    sequence: record.pageIndex,
                    profile: .nonDestructiveImport
                )
                physicalBoundaries.append(contentsOf: parsed.boundaries)
            } else {
                let wrapper = try XCTUnwrap(record.wrapperData)
                let page = try physicalShapedPage(wrappers: [wrapper])
                let parsed = try PendantPayloadDecoder.persistedFlashPage(
                    from: page,
                    index: record.pageIndex,
                    session: record.storageSession,
                    sequence: record.pageIndex,
                    profile: .nonDestructiveImport
                )
                decoded.append(contentsOf: parsed.buttonEvents)
                XCTAssertTrue(parsed.buttonEnvelopeCandidates.isEmpty)
            }
        }

        XCTAssertEqual(nonShortRecords.filter { $0.role == "long" }.count, 4)
        XCTAssertTrue(decoded.isEmpty)
        XCTAssertEqual(physicalBoundaries.map(\.kind), [
            .startPhysicalRecording,
            .stopPhysicalRecording,
            .startPhysicalRecording,
            .stopPhysicalRecording,
        ])
        XCTAssertEqual(physicalBoundaries.compactMap(\.timestampMilliseconds), [
            1_700_000_000_000,
            1_700_000_040_000,
            1_700_000_050_000,
            1_700_000_070_000,
        ])
    }

    func testShortPressDecoderRejectsEveryAdjacentMalformedMutation() throws {
        let fields: [(UInt64, UInt64)] = [
            (1, 1), (2, 1), (3, 3), (4, 29), (6, 1_700_000_010_000), (7, 900),
        ]
        var mutations: [(String, Data)] = []

        for missingField in fields.map(\.0) {
            mutations.append(("missing field \(missingField)", try buttonEnvelope(
                fields: fields.filter { $0.0 != missingField }
            )))
        }
        for duplicateField in fields.map(\.0) {
            mutations.append(("duplicate field \(duplicateField)", try buttonEnvelope(
                fields: fields + [try XCTUnwrap(fields.first { $0.0 == duplicateField })]
            )))
        }
        for wrongWireField in fields.map(\.0) {
            mutations.append(("wrong wire field \(wrongWireField)", try buttonEnvelope(
                fields: fields.filter { $0.0 != wrongWireField },
                fixed32Field: wrongWireField
            )))
        }
        mutations.append(("extra field", try buttonEnvelope(fields: fields + [(5, 1)])))
        mutations.append(("released status", try buttonEnvelope(fields: replacing(1, with: 0, in: fields))))
        mutations.append(("long status", try buttonEnvelope(fields: replacing(1, with: 2, in: fields))))
        mutations.append(("double status", try buttonEnvelope(fields: replacing(1, with: 3, in: fields))))
        mutations.append(("unsupported status", try buttonEnvelope(fields: replacing(1, with: 4, in: fields))))
        mutations.append(("wrong family", try buttonEnvelope(fields: replacing(2, with: 2, in: fields))))
        mutations.append(("zero sequence", try buttonEnvelope(fields: replacing(3, with: 0, in: fields))))
        mutations.append(("zero ordinal", try buttonEnvelope(fields: replacing(4, with: 0, in: fields))))
        mutations.append(("timestamp out of range", try buttonEnvelope(fields: replacing(6, with: UInt64.max, in: fields))))
        mutations.append(("wrong discriminator", try buttonEnvelope(fields: replacing(7, with: 899, in: fields))))
        mutations.append(("malformed submessage", Data([0x08])))

        for (name, mutation) in mutations {
            let page = try physicalShapedPage(wrappers: [
                pageWrapper(fieldNumber: 3, value: mutation, offset: 1),
            ])
            let parsed = try PendantPayloadDecoder.persistedFlashPage(
                from: page,
                index: 101,
                session: 5,
                sequence: 101,
                profile: .nonDestructiveImport
            )
            XCTAssertTrue(parsed.buttonEvents.isEmpty, name)
            XCTAssertEqual(parsed.buttonEnvelopeCandidates.count, 1, name)
            XCTAssertEqual(parsed.buttonEnvelopeCandidates.first?.rawEnvelope, mutation, name)
            XCTAssertEqual(parsed.opaqueWrapperSiblings.count, 1, name)
        }
    }

    func testCompanionSuppressionUsesExactOrdinalAndTimestampPairOnly() throws {
        let timestamp: UInt64 = 1_700_000_010_000
        let long = try buttonEnvelope(fields: [
            (1, 2), (2, 1), (3, 3), (4, 29), (6, timestamp), (8, 800),
        ])
        let exactCompanion = try buttonEnvelope(fields: [
            (1, 1), (2, 1), (3, 3), (4, 29), (6, timestamp), (7, 900),
        ])
        let distinctTimestamp = try buttonEnvelope(fields: [
            (1, 1), (2, 1), (3, 3), (4, 29), (6, timestamp + 1), (7, 900),
        ])
        let distinctOrdinal = try buttonEnvelope(fields: [
            (1, 1), (2, 1), (3, 3), (4, 31), (6, timestamp), (7, 900),
        ])

        let events = PendantButtonEventDecoder.decode(
            candidates: [long, exactCompanion, distinctTimestamp, distinctOrdinal].enumerated().map {
                buttonCandidate(rawEnvelope: $0.element, wrapperOrdinal: $0.offset)
            },
            pageIndex: 101
        )

        XCTAssertEqual(events.map(\.eventOrdinal), [29, 31])
        XCTAssertEqual(events.compactMap(\.deviceTimestampMilliseconds), [
            Int64(timestamp + 1), Int64(timestamp),
        ])
    }

    func testShortPressDoesNotChangePhysicalLongStartStopParity() throws {
        let fixture = try syntheticButtonFixture()
        let envelopes = try [100, 101, 104].map { index in
            try XCTUnwrap(fixture.records.first { $0.pageIndex == index }?.envelopeData)
        }
        let page = try physicalShapedPage(wrappers: try envelopes.enumerated().map {
            try pageWrapper(fieldNumber: 3, value: $0.element, offset: UInt64($0.offset + 1))
        })

        let parsed = try PendantPayloadDecoder.persistedFlashPage(
            from: page,
            index: 101,
            session: 5,
            sequence: 101,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(parsed.boundaries, [
            RecordingBoundary(
                kind: .startPhysicalRecording,
                frameOffset: 0,
                timestampMilliseconds: 1_700_000_000_000
            ),
            RecordingBoundary(
                kind: .stopPhysicalRecording,
                frameOffset: 0,
                wrapperOrdinal: 2,
                timestampMilliseconds: 1_700_000_040_000
            ),
        ])
        XCTAssertEqual(parsed.buttonEvents.map(\.eventOrdinal), [29])
    }

    func testNonDestructiveImportParsesOnlyKnownFieldTwoAudioAlongsideOpaqueSiblings() throws {
        let hidden = FixtureBuilder.opusFrame(toc: 0x78, fill: 0x44)
        let known = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x2A)
        var audio = WireWriter()
        try audio.appendBytes(fieldNumber: 4, value: known)
        let rawPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 77, value: hidden, offset: 1),
            pageWrapper(fieldNumber: 2, value: audio.data, offset: 2),
            pageWrapper(fieldNumber: 77, value: hidden, offset: 3),
        ])

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_622,
            session: 4_663,
            sequence: 96_622,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(page.classification, .audio)
        XCTAssertEqual(page.opusFrames, [known])
        XCTAssertEqual(page.opaqueWrapperSiblings.map(\.wrapperOrdinal), [0, 2])
        XCTAssertEqual(page.opaqueWrapperSiblings.map(\.valueByteCount), [hidden.count, hidden.count])
    }

    func testNonDestructiveImportKnownFieldTwoAndTwelveRemainFailClosed() throws {
        let malformedAudioPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 2, value: Data([0x22, 0x05, 0xB8]), offset: 1),
        ])
        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: malformedAudioPage,
            index: 96_623,
            session: 4_663,
            sequence: 96_623,
            profile: .nonDestructiveImport
        )) { error in
            XCTAssertEqual(
                error as? ProtocolError,
                ProtocolError(
                    code: .audioPageUnparsed(index: 96_623),
                    classification: .unsafeAudioParse,
                    rawPayload: malformedAudioPage
                )
            )
        }

        let malformedBoundaryPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 12, value: Data([0x08]), offset: 1),
        ])
        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: malformedBoundaryPage,
            index: 96_624,
            session: 4_663,
            sequence: 96_624,
            profile: .nonDestructiveImport
        )) { error in
            XCTAssertEqual(error as? WireCodecError, .truncated)
        }
    }

    func testNonDestructiveImportRejectsTruncatedWrapperAndRootData() throws {
        let truncatedWrapper = try physicalShapedPage(wrappers: [Data([0x80])])
        for (index, rawPage) in [(96_625, truncatedWrapper), (96_626, Data([0x08]))] {
            XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
                from: rawPage,
                index: index,
                session: 4_663,
                sequence: index,
                profile: .nonDestructiveImport
            )) { error in
                XCTAssertEqual(error as? WireCodecError, .truncated)
            }
        }
    }

    func testNonDestructiveImportRejectsInvalidDiagnosticPageRootGrammar() throws {
        for (offset, testCase) in FixtureBuilder.invalidDiagnosticRootPages().enumerated() {
            XCTAssertThrowsError(
                try PendantPayloadDecoder.persistedFlashPage(
                    from: testCase.rawPage,
                    index: 96_630 + offset,
                    session: 4_663,
                    sequence: 96_630 + offset,
                    profile: .nonDestructiveImport
                ),
                testCase.name
            )
        }
    }

    func testKnownAudioFailureMapsOnlyForNonDestructiveImport() throws {
        let rawPage = Data([
            0x08, 0x01,
            0x9A, 0x00, 0x06,
            0x08, 0x01,
            0x92, 0x00, 0x01, 0x3B,
        ])
        XCTAssertFalse(rawPage.contains(0x12))
        XCTAssertFalse(rawPage.contains(0x1A))

        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_634,
            session: 4_663,
            sequence: 96_634,
            profile: .strict
        )) { error in
            XCTAssertEqual(error as? WireCodecError, .unsupportedWireType(3))
        }

        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_634,
            session: 4_663,
            sequence: 96_634,
            profile: .nonDestructiveImport
        )) { error in
            XCTAssertEqual(
                error as? ProtocolError,
                ProtocolError(
                    code: .audioPageUnparsed(index: 96_634),
                    classification: .unsafeAudioParse,
                    rawPayload: rawPage
                )
            )
        }
    }

    func testZeroFrameKnownAudioMapsOnlyForNonDestructiveImport() throws {
        let rawPage = Data([
            0x08, 0x01,
            0x9A, 0x00, 0x05,
            0x08, 0x01,
            0x92, 0x00, 0x00,
        ])
        XCTAssertFalse(rawPage.contains(0x12))
        XCTAssertFalse(rawPage.contains(0x1A))

        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_635,
            session: 4_663,
            sequence: 96_635,
            profile: .strict
        )) { error in
            XCTAssertNil(error as? ProtocolError)
            XCTAssertEqual(String(describing: error), "audioContainedNoFrames")
        }

        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_635,
            session: 4_663,
            sequence: 96_635,
            profile: .nonDestructiveImport
        )) { error in
            XCTAssertEqual(
                error as? ProtocolError,
                ProtocolError(
                    code: .audioPageUnparsed(index: 96_635),
                    classification: .unsafeAudioParse,
                    rawPayload: rawPage
                )
            )
        }
    }

    func testNonDestructiveImportStillAcceptsObservedOpaqueMetadataWithoutAudio() throws {
        let rawPage = try physicalShapedPage(wrappers: observedOpaquePageWrappers())

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 98_039,
            session: 4_667,
            sequence: 6,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(page.classification, .diagnostic)
        XCTAssertEqual(page.opusFrames, [])
        XCTAssertEqual(page.rawData, rawPage)
    }

    func testNonDestructiveImportAcceptsObservedRTOSAndEmptyMarkerDiagnostics() throws {
        let rtos = try rtosThreadTelemetry(taskName: "poll_thread_han")
        let rawPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 11, value: rtos, offset: 1),
            pageWrapper(fieldNumber: 13, value: Data(), offset: 2),
        ])
        let payload = try physicalShapedStoragePayload(page: rawPage, index: 96_576)

        let page = try XCTUnwrap(PendantPayloadDecoder.flashPages(
            from: payload,
            profile: .nonDestructiveImport
        ).first)

        XCTAssertEqual(page.classification, .diagnostic)
        XCTAssertEqual(page.opusFrames, [])
        XCTAssertEqual(page.rawData, rawPage)

    }

    func testNonDestructiveImportAcceptsObservedFieldFiveDiagnostics() throws {
        let values: [(UInt64, UInt64?)] = [(2, nil), (3, 8), (6, nil), (6, 9), (3, 61)]
        let wrappers = try values.enumerated().map { offset, value in
            var diagnostic = WireWriter()
            try diagnostic.appendVarint(fieldNumber: 1, value: value.0)
            if let reason = value.1 {
                try diagnostic.appendVarint(fieldNumber: 4, value: reason)
            }
            return try pageWrapper(fieldNumber: 5, value: diagnostic.data, offset: UInt64(offset + 1))
        }
        let rawPage = try physicalShapedPage(wrappers: wrappers)

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 96_605,
            session: 4_663,
            sequence: 96_605,
            profile: .nonDestructiveImport
        )

        XCTAssertEqual(page.classification, .diagnostic)
        XCTAssertEqual(page.opusFrames, [])
        XCTAssertEqual(page.rawData, rawPage)

        var strictDiagnostic = WireWriter()
        try strictDiagnostic.appendVarint(fieldNumber: 1, value: 2)
        let strictPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 5, value: strictDiagnostic.data, offset: 1),
        ])
        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: strictPage,
            index: 96_605,
            session: 4_663,
            sequence: 96_605,
            profile: .strict
        ))
    }

    func testNonDestructiveImportAcceptsFieldFiveAlongsideAudioAndStillRejectsMalformedAudio() throws {
        var diagnostic = WireWriter()
        try diagnostic.appendVarint(fieldNumber: 1, value: 3)
        try diagnostic.appendVarint(fieldNumber: 4, value: 8)
        let frame = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x54)
        var audio = WireWriter()
        try audio.appendBytes(fieldNumber: 4, value: frame)

        let audioPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 5, value: diagnostic.data, offset: 1),
            pageWrapper(fieldNumber: 2, value: audio.data, offset: 2),
        ])
        let imported = try PendantPayloadDecoder.persistedFlashPage(
            from: audioPage,
            index: 96_619,
            session: 4_663,
            sequence: 96_619,
            profile: .nonDestructiveImport
        )
        XCTAssertEqual(imported.classification, .audio)
        XCTAssertEqual(imported.opusFrames, [frame])

        let malformedAudioPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 5, value: diagnostic.data, offset: 1),
            pageWrapper(fieldNumber: 2, value: Data([0x22, 0x05, 0xB8]), offset: 2),
        ])
        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: malformedAudioPage,
            index: 96_620,
            session: 4_663,
            sequence: 96_620,
            profile: .nonDestructiveImport
        ))

        XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
            from: audioPage,
            index: 96_619,
            session: 4_663,
            sequence: 96_619,
            profile: .strict
        ))
    }

    func testStrictProfileOutcomesRemainUnchangedForOpaqueAndHiddenOpusSiblings() throws {
        let hiddenFrame = FixtureBuilder.opusFrame(toc: 0x78, fill: 0x44)
        let values: [(UInt64, Data)] = [
            (5, Data([0x08, 0x02])),
            (11, try rtosThreadTelemetry(taskName: "poll_thread_han")),
            (13, Data()),
            (77, hiddenFrame),
        ]

        for (offset, value) in values.enumerated() {
            let index = 96_580 + offset
            let rawPage = try physicalShapedPage(wrappers: [
                pageWrapper(fieldNumber: value.0, value: value.1, offset: 1),
            ])
            XCTAssertThrowsError(try PendantPayloadDecoder.persistedFlashPage(
                from: rawPage,
                index: index,
                session: 4_663,
                sequence: index,
                profile: .strict
            )) { error in
                XCTAssertEqual((error as? ProtocolError)?.code, .audioPageUnparsed(index: index))
            }
        }
    }

    func testOrderedBoundariesTrackMarkersBeforeBetweenAndAfterFrames() throws {
        let first = FixtureBuilder.opusFrame(toc: 0xB8, fill: 0x51)
        let second = FixtureBuilder.opusFrame(toc: 0x78, fill: 0x52)

        var startSession = WireWriter()
        try startSession.appendVarint(fieldNumber: 1, value: 1)
        var falseSessionMarkers = WireWriter()
        try falseSessionMarkers.appendVarint(fieldNumber: 1, value: 0)
        try falseSessionMarkers.appendVarint(fieldNumber: 2, value: 0)
        var stopSession = WireWriter()
        try stopSession.appendVarint(fieldNumber: 2, value: 1)

        var firstAudio = WireWriter()
        try firstAudio.appendBytes(fieldNumber: 2, value: first)
        var boundedSecondAudio = WireWriter()
        try boundedSecondAudio.appendVarint(fieldNumber: 8, value: 0)
        try boundedSecondAudio.appendVarint(fieldNumber: 8, value: 1)
        try boundedSecondAudio.appendBytes(fieldNumber: 2, value: second)
        try boundedSecondAudio.appendVarint(fieldNumber: 9, value: 0)
        try boundedSecondAudio.appendVarint(fieldNumber: 9, value: 1)

        let rawPage = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 12, value: startSession.data, offset: 1),
            pageWrapper(fieldNumber: 2, value: firstAudio.data, offset: 2),
            pageWrapper(fieldNumber: 12, value: falseSessionMarkers.data, offset: 3),
            pageWrapper(fieldNumber: 2, value: boundedSecondAudio.data, offset: 4),
            pageWrapper(fieldNumber: 12, value: stopSession.data, offset: 5),
        ])

        let page = try PendantPayloadDecoder.persistedFlashPage(
            from: rawPage,
            index: 98_034,
            session: 4_667,
            sequence: 6
        )

        XCTAssertEqual(page.opusFrames, [first, second])
        XCTAssertEqual(page.boundaries, [
            RecordingBoundary(kind: .startSession, frameOffset: 0),
            RecordingBoundary(kind: .startRecording, frameOffset: 1, wrapperOrdinal: 3),
            RecordingBoundary(kind: .stopRecording, frameOffset: 2, wrapperOrdinal: 3),
            RecordingBoundary(kind: .stopSession, frameOffset: 2, wrapperOrdinal: 4),
        ])
        XCTAssertEqual(page.markers, SessionMarkers(
            didStartSession: true,
            didStopSession: true,
            didStartRecording: true,
            didStopRecording: true
        ))
    }

    func testFlashPageCodableDefaultsLegacyMissingFieldsAndEncodesCurrentFields() throws {
        let frame = FixtureBuilder.opusFrame(toc: 0xF8, fill: 0x61)
        let rawPage = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_750_000_000_123,
            audioContainers: [FixtureBuilder.frameContainer([frame])]
        )
        let legacyJSON = try JSONSerialization.data(withJSONObject: [
            "index": 42,
            "session": 3,
            "sequence": 17,
            "timestampMilliseconds": 1_750_000_000_123,
            "markers": [
                "didStartSession": false,
                "didStopSession": false,
                "didStartRecording": true,
                "didStopRecording": false,
            ],
            "rawData": rawPage.base64EncodedString(),
            "opusFrames": [frame.base64EncodedString()],
            "classification": "audio",
        ])

        let decoded = try JSONDecoder().decode(FlashPage.self, from: legacyJSON)
        XCTAssertEqual(decoded.boundaries, [])
        XCTAssertEqual(decoded.opaqueWrapperSiblings, [])
        XCTAssertTrue(decoded.markers.didStartRecording)

        let currentJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
        let currentObject = try XCTUnwrap(currentJSON as? [String: Any])
        XCTAssertNotNil(currentObject["boundaries"])
        XCTAssertNotNil(currentObject["opaqueWrapperSiblings"])
    }

    func testLiveStorageFramesTreatsObservedOpaqueWrappersWithoutFieldTwoAsDiagnostic() throws {
        let page = try physicalShapedPage(wrappers: observedOpaquePageWrappers())
        let payload = try physicalShapedStoragePayload(page: page, index: 98_028)

        XCTAssertEqual(try PendantPayloadDecoder.liveFrames(from: payload, limits: .init()), [])
    }

    func testLiveStorageFramesRejectsMalformedKnownAudioSubtree() throws {
        let malformedAudio = Data([0x22, 0x05, 0xB8])
        let page = try physicalShapedPage(wrappers: [
            pageWrapper(fieldNumber: 2, value: malformedAudio, offset: 1),
        ])
        let payload = try physicalShapedStoragePayload(page: page, index: 98_029)

        XCTAssertThrowsError(try PendantPayloadDecoder.liveFrames(from: payload, limits: .init())) {
            XCTAssertEqual($0 as? WireCodecError, .truncated)
        }
    }

    func testLiveFramesRejectsOversizedFlashLikePayloadBeforeParsing() throws {
        let payload = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_003,
            audioContainers: [FixtureBuilder.frameContainer([FixtureBuilder.opusFrame()])]
        )

        XCTAssertThrowsError(try PendantPayloadDecoder.liveFrames(
            from: payload,
            limits: .init(maximumAssemblyBytes: payload.count - 1)
        )) {
            XCTAssertEqual($0 as? WireCodecError, .assemblyTooLarge)
        }
    }

    func testLiveFramesEnforcesAggregateFrameLimitAcrossWrappedPages() throws {
        let first = FixtureBuilder.opusFrame(toc: 0xB8, fill: 1)
        let second = FixtureBuilder.opusFrame(toc: 0x78, fill: 2)
        let firstPage = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_004,
            audioContainers: [FixtureBuilder.frameContainer([first])]
        )
        let secondPage = FixtureBuilder.flashPage(
            timestampMilliseconds: 1_005,
            audioContainers: [FixtureBuilder.frameContainer([second])]
        )
        let payload = FixtureBuilder.pendantPayload(storageBuffers: [
            FixtureBuilder.storageBuffer(index: 96, session: 2, sequence: 14, pageData: firstPage),
            FixtureBuilder.storageBuffer(index: 97, session: 2, sequence: 15, pageData: secondPage),
        ])

        XCTAssertThrowsError(try PendantPayloadDecoder.liveFrames(
            from: payload,
            limits: .init(maximumFramesPerPage: 1)
        )) {
            XCTAssertEqual($0 as? OpusExtractionError, .frameLimitExceeded)
        }
    }

    private func syntheticButtonFixture() throws -> SyntheticButtonFixture {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/limitless/synthetic_button_events.json")
        return try JSONDecoder().decode(
            SyntheticButtonFixture.self,
            from: Data(contentsOf: fixtureURL)
        )
    }

    private func buttonCandidate(
        rawEnvelope: Data,
        wrapperOrdinal: Int = 0,
        frameOffset: Int = 0
    ) -> PendantButtonEnvelopeCandidate {
        PendantButtonEnvelopeCandidate(
            wrapperOrdinal: wrapperOrdinal,
            frameOffset: frameOffset,
            scalars: [],
            rawEnvelope: rawEnvelope
        )
    }

    private func buttonEnvelope(
        fields: [(UInt64, UInt64)],
        fixed32Field: UInt64? = nil
    ) throws -> Data {
        var writer = WireWriter()
        for (fieldNumber, value) in fields {
            try writer.appendVarint(fieldNumber: fieldNumber, value: value)
        }
        if let fixed32Field {
            try writer.appendFixed32(fieldNumber: fixed32Field, value: Data(repeating: 1, count: 4))
        }
        return writer.data
    }

    private func replacing(
        _ fieldNumber: UInt64,
        with value: UInt64,
        in fields: [(UInt64, UInt64)]
    ) -> [(UInt64, UInt64)] {
        fields.map { $0.0 == fieldNumber ? (fieldNumber, value) : $0 }
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func assertUnsafeAudio(
        payload: Data,
        index: Int,
        rawPage: Data,
        limits: ProtocolLimits = .init(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        do {
            _ = try PendantPayloadDecoder.flashPages(from: payload, limits: limits)
            XCTFail("Expected unsafe audio parse failure", file: file, line: line)
        } catch let error as ProtocolError {
            XCTAssertEqual(error.code, .audioPageUnparsed(index: index), file: file, line: line)
            XCTAssertEqual(error.classification, .unsafeAudioParse, file: file, line: line)
            XCTAssertEqual(error.rawPayload, rawPage, file: file, line: line)
        }
    }

    private func observedOpaquePageWrappers() throws -> [Data] {
        var controlMetadata = WireWriter()
        try controlMetadata.appendVarint(fieldNumber: 1, value: 2)
        try controlMetadata.appendVarint(fieldNumber: 2, value: 1)
        try controlMetadata.appendVarint(fieldNumber: 3, value: 1)
        try controlMetadata.appendVarint(fieldNumber: 4, value: 3)
        try controlMetadata.appendVarint(fieldNumber: 6, value: 1_765_451_958_616)
        try controlMetadata.appendVarint(fieldNumber: 8, value: 800)

        var telemetry = WireWriter()
        try telemetry.appendVarint(fieldNumber: 2, value: 4_222)
        try telemetry.appendVarint(fieldNumber: 4, value: 26)
        try telemetry.appendVarint(fieldNumber: 5, value: 100)

        var fixed32Triple = WireWriter()
        try fixed32Triple.appendFixed32(fieldNumber: 1, value: Data([1, 2, 3, 4]))
        try fixed32Triple.appendFixed32(fieldNumber: 2, value: Data([5, 6, 7, 8]))
        try fixed32Triple.appendFixed32(fieldNumber: 3, value: Data([9, 10, 11, 12]))
        var sensorTelemetry = WireWriter()
        try sensorTelemetry.appendBytes(fieldNumber: 1, value: fixed32Triple.data)

        var stateMarker = WireWriter()
        try stateMarker.appendVarint(fieldNumber: 1, value: 1)

        var firmwareLog = WireWriter()
        try firmwareLog.appendBytes(fieldNumber: 1, value: Data("diagnostic event".utf8))

        return try [
            pageWrapper(fieldNumber: 3, value: controlMetadata.data, offset: 1),
            pageWrapper(fieldNumber: 6, value: telemetry.data, offset: 2),
            pageWrapper(fieldNumber: 8, value: sensorTelemetry.data, offset: 3),
            pageWrapper(fieldNumber: 9, value: stateMarker.data, offset: 4),
            pageWrapper(fieldNumber: 10, value: firmwareLog.data, offset: 5),
        ]
    }

    private func rtosThreadTelemetry(
        taskName: String,
        includeStackSize: Bool = true,
        taskSuffix: Data = Data(),
        topLevelSuffix: Data = Data()
    ) throws -> Data {
        var task = WireWriter()
        try task.appendBytes(fieldNumber: 1, value: Data(taskName.utf8))
        try task.appendVarint(fieldNumber: 2, value: 2_804)
        if includeStackSize {
            try task.appendVarint(fieldNumber: 3, value: 2_048)
        }

        var telemetry = WireWriter()
        try telemetry.appendVarint(fieldNumber: 5, value: 20_000)
        try telemetry.appendVarint(fieldNumber: 6, value: 632)
        try telemetry.appendVarint(fieldNumber: 7, value: 632)
        try telemetry.appendBytes(fieldNumber: 9, value: task.data + taskSuffix)
        return telemetry.data + topLevelSuffix
    }

    private func pageWrapper(fieldNumber: UInt64, value: Data, offset: UInt64) throws -> Data {
        var wrapper = WireWriter()
        try wrapper.appendVarint(fieldNumber: 1, value: offset)
        try wrapper.appendBytes(fieldNumber: fieldNumber, value: value)
        return wrapper.data
    }

    private func physicalShapedPage(wrappers: [Data]) throws -> Data {
        var page = WireWriter()
        try page.appendVarint(fieldNumber: 1, value: 1_765_451_960_990)
        try page.appendVarint(fieldNumber: 2, value: 1)
        for wrapper in wrappers {
            try page.appendBytes(fieldNumber: 3, value: wrapper)
        }
        return page.data
    }

    private func physicalShapedStoragePayload(page: Data, index: UInt64) throws -> Data {
        var storage = WireWriter()
        try storage.appendVarint(fieldNumber: 1, value: 1)
        try storage.appendVarint(fieldNumber: 2, value: 4_667)
        try storage.appendVarint(fieldNumber: 3, value: 6)
        try storage.appendVarint(fieldNumber: 4, value: index)
        try storage.appendVarint(fieldNumber: 5, value: index)
        try storage.appendBytes(fieldNumber: 6, value: page)

        var payload = WireWriter()
        try payload.appendBytes(fieldNumber: 2, value: storage.data)
        return payload.data
    }
}

private struct SyntheticButtonFixture: Decodable {
    struct Source: Decodable {
        let captureID: String
        let completionState: String
        let manifestSHA256: String
        let pagesSHA256: String
        let pageRange: String
        let opusFrameCount: Int
        let derivationCommand: String
    }

    struct Record: Decodable {
        let role: String
        let pageIndex: Int
        let storageSession: Int
        let wrapperOrdinal: Int
        let frameOffset: Int
        let envelopeDigest: String?
        let envelopeHex: String?
        let wrapperHex: String?

        var envelopeData: Data? {
            get throws {
                guard let envelopeHex else { return nil }
                return Data(hex: envelopeHex)
            }
        }

        var wrapperData: Data? {
            guard let wrapperHex else { return nil }
            return Data(hex: wrapperHex)
        }

        func candidate(rawEnvelope: Data) -> PendantButtonEnvelopeCandidate {
            PendantButtonEnvelopeCandidate(
                wrapperOrdinal: wrapperOrdinal,
                frameOffset: frameOffset,
                scalars: [],
                rawEnvelope: rawEnvelope
            )
        }
    }

    let formatVersion: Int
    let source: Source
    let records: [Record]
}

private extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}

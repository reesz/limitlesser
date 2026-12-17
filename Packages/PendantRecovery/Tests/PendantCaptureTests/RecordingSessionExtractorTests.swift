import Foundation
@testable import PendantCapture
import PendantProtocol
import TestSupport
import XCTest

final class RecordingSessionExtractorTests: XCTestCase {
    private let peripheral = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!

    func testRecordingMarkersMaterializeOnlyCompleteRangesWithRawOrdinalAndOriginalStartTime() throws {
        let capture = makeCapture(pages: [
            page(100, frames: [0x10]),
            page(
                101,
                frames: [0x11, 0x12, 0x13, 0x21, 0x22],
                boundaries: [
                    .init(kind: .startRecording, frameOffset: 3),
                    .init(kind: .stopRecording, frameOffset: 5),
                ],
                timestampMilliseconds: 1_700_000_100_000
            ),
        ])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.count, 1)
        let recording = try XCTUnwrap(recordings.first)
        XCTAssertEqual(recording.opusPackets, frames([0x21, 0x22]))
        XCTAssertEqual(recording.ordinal, 1)
        XCTAssertEqual(recording.sourceKey, "c98a9bd628d60dab4a8e3eb94fb8e334b293d21d83acda9eb913770dbb52dc95")
        XCTAssertEqual(recording.recordedAtMilliseconds, 1_700_000_100_060)
    }

    func testCompleteRecordingSlicesAtOrderedBoundaryOffsetsAndKeepsBoundaryPageEvidence() throws {
        let capture = makeCapture(pages: [
            page(10, frames: [0x10, 0x11, 0x12], boundaries: [
                .init(kind: .startRecording, frameOffset: 1),
            ]),
            page(11, frames: [0x20, 0x21], boundaries: [
                .init(kind: .stopRecording, frameOffset: 1),
            ]),
        ])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.count, 1)
        XCTAssertEqual(recordings.map(\.packetCount), [3])
        XCTAssertEqual(recordings.map(\.firstPage), [10])
        XCTAssertEqual(recordings.map(\.lastPage), [11])
        XCTAssertEqual(recordings.map(\.warnings), [[]])
        XCTAssertEqual(recordings.flatMap(\.opusPackets), frames([0x11, 0x12, 0x20]))
        XCTAssertEqual(recordings[0].pageEvidence.map(\.pageIndex), [10, 11])
        XCTAssertEqual(recordings[0].pageEvidence.map(\.firstFrame), [1, 0])
        XCTAssertEqual(recordings[0].pageEvidence.map(\.lastFrameExclusive), [3, 1])
    }

    func testTwoRecordingsAndSamePageStopStartSplitWithoutDroppingOrDuplicatingFrames() throws {
        let capture = makeCapture(pages: [
            page(20, frames: [1, 2, 3, 4], boundaries: [
                .init(kind: .startRecording, frameOffset: 0),
                .init(kind: .stopRecording, frameOffset: 2),
                .init(kind: .startRecording, frameOffset: 2),
                .init(kind: .stopRecording, frameOffset: 4),
            ]),
        ])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.count, 2)
        XCTAssertEqual(recordings.map(\.opusPackets), [frames([1, 2]), frames([3, 4])])
        XCTAssertTrue(recordings.allSatisfy { $0.firstPage == 20 && $0.lastPage == 20 })
        XCTAssertTrue(recordings.allSatisfy { $0.warnings.isEmpty })
    }

    func testPhysicalToggleEnvelopeGroupsVoiceChunksAcrossStorageSessions() throws {
        let capture = try makeCapture(pages: [
            parsedPage(100, session: 7, physicalToggleOrdinal: 17),
            parsedPage(101, session: 8, frames: [1, 2], wrapsFramesInRecordingMarkers: true),
            parsedPage(102, session: 9, frames: [0xEE]),
            parsedPage(
                103,
                session: 10,
                frames: [3, 4],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 18
            ),
        ])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.count, 1)
        XCTAssertEqual(recordings[0].opusPackets, parsedFrames([1, 2, 3, 4]))
        XCTAssertEqual(recordings[0].durationMilliseconds, 80)
        XCTAssertEqual(recordings[0].firstPage, 101)
        XCTAssertEqual(recordings[0].lastPage, 103)
    }

    func testPhysicalRecordingUsesExactToggleStartTimestampInsteadOfFirstVADTimestamp() throws {
        let capture = try makeCapture(pages: [
            parsedPage(
                100,
                session: 7,
                physicalToggleOrdinal: 17,
                physicalToggleTimestampMilliseconds: 1_786_391_070_588
            ),
            parsedPage(
                101,
                session: 8,
                frames: [1, 2],
                wrapsFramesInRecordingMarkers: true,
                timestampMilliseconds: 1_786_391_070_591
            ),
            parsedPage(
                102,
                session: 9,
                frames: [3, 4],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 18,
                physicalToggleTimestampMilliseconds: 1_786_391_098_000
            ),
        ])

        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture).first)

        XCTAssertEqual(recording.recordedAtMilliseconds, 1_786_391_070_588)
    }

    func testProjectsExactVariableDurationPrefixAcrossPagesAndRemovedSilenceSeams() throws {
        let exact = try buttonEvent(pageIndex: 102, wrapperOrdinal: 2, frameOffset: 1, ordinal: 29)
        let silent = try buttonEvent(pageIndex: 103, wrapperOrdinal: 0, frameOffset: 0, ordinal: 30)
        let sameTime = try buttonEvent(pageIndex: 104, wrapperOrdinal: 2, frameOffset: 0, ordinal: 31)
        let capture = makeCapture(pages: [
            page(100, packets: [packet(0xB0, 1), packet(0xF8, 2)], boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0, wrapperOrdinal: 0),
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 1),
                .init(kind: .stopRecording, frameOffset: 2, wrapperOrdinal: 2),
            ]),
            page(101, packets: [], classification: .diagnostic),
            page(102, packets: [packet(0xB8, 3), packet(0xB0, 4)], boundaries: [
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 0),
                .init(kind: .stopRecording, frameOffset: 2, wrapperOrdinal: 3),
            ], buttonEvents: [exact]),
            page(103, packets: [], classification: .diagnostic, buttonEvents: [silent]),
            page(104, packets: [packet(0xF8, 5)], boundaries: [
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 1),
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 3),
                .init(kind: .stopPhysicalRecording, frameOffset: 1, wrapperOrdinal: 4),
            ], buttonEvents: [sameTime]),
        ])

        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture).first)

        XCTAssertEqual(recording.durationMilliseconds, 80)
        XCTAssertEqual(recording.highlights.map(\.timeMilliseconds), [50, 60, 60])
        XCTAssertEqual(recording.highlights.map(\.projection), [
            .exactAudioPosition,
            .compressedSilenceSeam,
            .exactAudioPosition,
        ])
        XCTAssertEqual(Set(recording.highlights.map(\.markerKey)).count, 3)
    }

    func testEventOnZeroLengthPageEvidenceProjectsToCompressedSeam() throws {
        let silent = try buttonEvent(pageIndex: 111, wrapperOrdinal: 0, frameOffset: 0, ordinal: 32)
        let capture = makeCapture(pages: [
            page(110, packets: [packet(0xF8, 1)], boundaries: [
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 0),
            ]),
            page(111, packets: [], buttonEvents: [silent]),
            page(112, packets: [packet(0xF8, 2)], boundaries: [
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 1),
            ]),
        ])

        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture).first)

        XCTAssertEqual(recording.durationMilliseconds, 40)
        XCTAssertEqual(recording.highlights.map(\.timeMilliseconds), [20])
        XCTAssertEqual(recording.highlights.map(\.projection), [.compressedSilenceSeam])
    }

    func testProjectsLeadingAndTrailingEventsAtCompressedEdges() throws {
        let leading = try buttonEvent(pageIndex: 200, wrapperOrdinal: 2, frameOffset: 0, ordinal: 41)
        let trailing = try buttonEvent(pageIndex: 202, wrapperOrdinal: 2, frameOffset: 0, ordinal: 42)
        let capture = makeCapture(pages: [
            page(200, packets: [], boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0, wrapperOrdinal: 1),
            ], classification: .diagnostic, buttonEvents: [leading]),
            page(201, packets: [packet(0xB8, 1)], boundaries: [
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 0),
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 1),
            ]),
            page(202, packets: [], boundaries: [
                .init(kind: .stopPhysicalRecording, frameOffset: 0, wrapperOrdinal: 3),
            ], classification: .diagnostic, buttonEvents: [trailing]),
        ])

        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture).first)

        XCTAssertEqual(recording.highlights.map(\.timeMilliseconds), [0, 20])
        XCTAssertEqual(recording.highlights.map(\.projection), [.leadingSeam, .trailingSeam])
    }

    func testWrapperOrderExcludesSameFrameEventBeforePhysicalStartAndReportsIt() throws {
        let outside = try buttonEvent(pageIndex: 300, wrapperOrdinal: 1, frameOffset: 0, ordinal: 51)
        let inside = try buttonEvent(pageIndex: 300, wrapperOrdinal: 3, frameOffset: 0, ordinal: 52)
        let capture = makeCapture(pages: [
            page(300, packets: [packet(0xF8, 1)], boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0, wrapperOrdinal: 2),
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 4),
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 5),
                .init(kind: .stopPhysicalRecording, frameOffset: 1, wrapperOrdinal: 6),
            ], buttonEvents: [outside, inside]),
        ])

        let result = try RecordingSessionExtractor().extractWithDiagnostics(capture)

        XCTAssertEqual(result.recordings.flatMap(\.highlights).map(\.markerKey), [inside.markerKey])
        XCTAssertEqual(result.diagnostics, [.buttonEventOutsideRecording(markerKey: outside.markerKey)])
    }

    func testSameFrameWrapperOrderControlsRetainedSliceSeams() throws {
        let leading = try buttonEvent(pageIndex: 350, wrapperOrdinal: 1, frameOffset: 0, ordinal: 53)
        let exact = try buttonEvent(pageIndex: 350, wrapperOrdinal: 3, frameOffset: 0, ordinal: 54)
        let trailing = try buttonEvent(pageIndex: 350, wrapperOrdinal: 5, frameOffset: 2, ordinal: 55)
        let capture = makeCapture(pages: [page(
            350,
            packets: [packet(0xF8, 1), packet(0xF8, 2)],
            boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0, wrapperOrdinal: 0),
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 2),
                .init(kind: .stopRecording, frameOffset: 2, wrapperOrdinal: 4),
                .init(kind: .stopPhysicalRecording, frameOffset: 2, wrapperOrdinal: 6),
            ],
            buttonEvents: [leading, exact, trailing]
        )])

        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture).first)

        XCTAssertEqual(recording.highlights.map(\.timeMilliseconds), [0, 0, 40])
        XCTAssertEqual(recording.highlights.map(\.projection), [
            .leadingSeam,
            .exactAudioPosition,
            .trailingSeam,
        ])
    }

    func testNonPhysicalRangeUsesExactWrapperBoundsForAssociation() throws {
        let before = try buttonEvent(pageIndex: 360, wrapperOrdinal: 1, frameOffset: 0, ordinal: 56)
        let inside = try buttonEvent(pageIndex: 360, wrapperOrdinal: 3, frameOffset: 0, ordinal: 57)
        let after = try buttonEvent(pageIndex: 360, wrapperOrdinal: 5, frameOffset: 1, ordinal: 58)
        let capture = makeCapture(pages: [page(
            360,
            packets: [packet(0xF8, 1)],
            boundaries: [
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 2),
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 4),
            ],
            buttonEvents: [before, inside, after]
        )])

        let result = try RecordingSessionExtractor().extractWithDiagnostics(capture)

        XCTAssertEqual(result.recordings.flatMap(\.highlights).map(\.markerKey), [inside.markerKey])
        XCTAssertEqual(result.diagnostics, [
            .buttonEventOutsideRecording(markerKey: before.markerKey),
            .buttonEventOutsideRecording(markerKey: after.markerKey),
        ])
    }

    func testMultiplePhysicalRangesOnOnePageAssociateWithExactRange() throws {
        let second = try buttonEvent(pageIndex: 370, wrapperOrdinal: 6, frameOffset: 3, ordinal: 59)
        let capture = makeCapture(pages: [page(
            370,
            packets: [packet(0xF8, 1), packet(0xF8, 2), packet(0xF8, 3), packet(0xF8, 4)],
            boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0, wrapperOrdinal: 0),
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 1),
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 2),
                .init(kind: .stopPhysicalRecording, frameOffset: 1, wrapperOrdinal: 3),
                .init(kind: .startPhysicalRecording, frameOffset: 2, wrapperOrdinal: 4),
                .init(kind: .startRecording, frameOffset: 2, wrapperOrdinal: 5),
                .init(kind: .stopRecording, frameOffset: 4, wrapperOrdinal: 7),
                .init(kind: .stopPhysicalRecording, frameOffset: 4, wrapperOrdinal: 8),
            ],
            buttonEvents: [second]
        )])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.count, 2)
        XCTAssertEqual(recordings.map { $0.highlights.count }, [0, 1])
        XCTAssertEqual(recordings[1].highlights.map(\.timeMilliseconds), [20])
    }

    func testPhysicalRecordingCanSpanRepeatedPageIndexAcrossStorageSessions() throws {
        let event = try buttonEvent(
            pageIndex: 1,
            wrapperOrdinal: 1,
            frameOffset: 1,
            ordinal: 60,
            storageSession: 8
        )
        let capture = makeCapture(pages: [
            page(1, session: 7, packets: [packet(0xF8, 1)], boundaries: [
                .init(kind: .startPhysicalRecording, frameOffset: 0, wrapperOrdinal: 0),
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 1),
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 2),
            ]),
            page(1, session: 8, packets: [packet(0xF8, 2)], boundaries: [
                .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 0),
                .init(kind: .stopRecording, frameOffset: 1, wrapperOrdinal: 2),
                .init(kind: .stopPhysicalRecording, frameOffset: 1, wrapperOrdinal: 3),
            ], buttonEvents: [event]),
        ])

        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture).first)

        XCTAssertEqual(recording.packetCount, 2)
        XCTAssertEqual(recording.highlights.map(\.timeMilliseconds), [40])
    }

    func testLegacyGroupingProjectsWithoutChangingAnySourceKeyOrAudioPacket() throws {
        let event = try buttonEvent(pageIndex: 400, wrapperOrdinal: 2, frameOffset: 1, ordinal: 61)
        let withoutMarker = makeCapture(pages: [page(400, packets: [
            packet(0xB0, 1), packet(0xB8, 2),
        ], boundaries: [
            .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 0),
            .init(kind: .stopRecording, frameOffset: 2, wrapperOrdinal: 3),
        ])])
        let withMarker = makeCapture(pages: [page(400, packets: [
            packet(0xB0, 1), packet(0xB8, 2),
        ], boundaries: [
            .init(kind: .startRecording, frameOffset: 0, wrapperOrdinal: 0),
            .init(kind: .stopRecording, frameOffset: 2, wrapperOrdinal: 3),
        ], buttonEvents: [event])])

        let plain = try RecordingSessionExtractor().extract(withoutMarker, grouping: .completedVADChunksV1)
        let marked = try RecordingSessionExtractor().extract(withMarker, grouping: .completedVADChunksV1)

        XCTAssertEqual(marked.map(\.sourceKey), plain.map(\.sourceKey))
        XCTAssertEqual(marked.map(\.opusPackets), plain.map(\.opusPackets))
        XCTAssertEqual(marked[0].highlights.map(\.timeMilliseconds), [10])
    }

    func testVersionedGroupingFreezesNineLegacyChunksAndThreePhysicalSessions() throws {
        let capture = try nineChunkThreePhysicalSessionCapture()
        let extractor = RecordingSessionExtractor()
        let legacy = try extractor.extract(capture, grouping: .completedVADChunksV1)
        let current = try extractor.extract(capture, grouping: .physicalSessionsV2)

        XCTAssertEqual(PendantRecordingGroupingVersion.completedVADChunksV1.rawValue, 1)
        XCTAssertEqual(PendantRecordingGroupingVersion.physicalSessionsV2.rawValue, 2)
        XCTAssertEqual(PendantRecordingGroupingVersion.current, .physicalSessionsV2)
        XCTAssertEqual(legacy.map(\.sourceKey), Self.legacyNineSourceKeys)
        XCTAssertEqual(current.map(\.sourceKey), Self.currentThreeSourceKeys)
        XCTAssertEqual(try extractor.extract(capture).map(\.sourceKey), Self.currentThreeSourceKeys)
        XCTAssertEqual(current.map(\.opusPackets), [
            parsedFrames(Array(1 ... 6)),
            parsedFrames(Array(7 ... 12)),
            parsedFrames(Array(13 ... 18)),
        ])
        XCTAssertEqual(current.map { $0.pageEvidence.map(\.pageIndex) }, [
            [10, 11, 12],
            [13, 14, 15],
            [16, 17, 18],
        ])
        XCTAssertEqual(current.map { $0.pageEvidence.map(\.firstFrame) }, [
            [0, 0, 0],
            [0, 0, 0],
            [0, 0, 0],
        ])
        XCTAssertEqual(current.map { $0.pageEvidence.map(\.lastFrameExclusive) }, [
            [2, 2, 2],
            [2, 2, 2],
            [2, 2, 2],
        ])
    }

    func testVersionedGroupingFreezesSanitizedElevenLegacyChunksAndSevenPhysicalSessions() throws {
        let capture = try elevenChunkSevenPhysicalSessionCapture()
        let extractor = RecordingSessionExtractor()
        let legacy = try extractor.extract(capture, grouping: .completedVADChunksV1)
        let current = try extractor.extract(capture, grouping: .physicalSessionsV2)

        XCTAssertEqual(legacy.map(\.sourceKey), Self.legacyElevenSourceKeys)
        XCTAssertEqual(current.map(\.sourceKey), Self.currentSevenSourceKeys)
        XCTAssertEqual(current.map(\.packetCount), [4, 4, 4, 4, 2, 2, 2])
        XCTAssertEqual(current.map { $0.pageEvidence.map(\.pageIndex) }, [
            [200, 201],
            [202, 203],
            [204, 205],
            [206, 207],
            [209],
            [211],
            [213],
        ])
    }

    func testMatchingOrderedSourceKeysReturnsOnlyExactCurrentOrLegacyGrouping() throws {
        let capture = try nineChunkThreePhysicalSessionCapture()
        let extractor = RecordingSessionExtractor()

        let current = try extractor.extract(
            capture,
            matchingOrderedSourceKeys: Self.currentThreeSourceKeys
        )
        let legacy = try extractor.extract(
            capture,
            matchingOrderedSourceKeys: Self.legacyNineSourceKeys
        )

        XCTAssertEqual(current.version, .physicalSessionsV2)
        XCTAssertEqual(current.orderedSourceKeys, Self.currentThreeSourceKeys)
        XCTAssertEqual(legacy.version, .completedVADChunksV1)
        XCTAssertEqual(legacy.orderedSourceKeys, Self.legacyNineSourceKeys)
    }

    func testMatchingOrderedSourceKeysRejectsChangedOrderShapeDuplicatesAndForeignKeys() throws {
        let capture = try nineChunkThreePhysicalSessionCapture()
        let extractor = RecordingSessionExtractor()
        var reordered = Self.legacyNineSourceKeys
        reordered.swapAt(0, 1)
        var replaced = Self.legacyNineSourceKeys
        replaced[4] = String(repeating: "0", count: 64)
        var appended = Self.legacyNineSourceKeys
        appended.append(String(repeating: "f", count: 64))
        var duplicated = Self.legacyNineSourceKeys
        duplicated[4] = duplicated[3]
        let invalidLists = [
            reordered,
            Array(Self.legacyNineSourceKeys.dropLast()),
            appended,
            duplicated,
            replaced,
            [String(repeating: "a", count: 64)],
        ]

        for invalid in invalidLists {
            XCTAssertThrowsError(try extractor.extract(
                capture,
                matchingOrderedSourceKeys: invalid
            )) { error in
                XCTAssertEqual(
                    error as? RecordingSessionExtractionError,
                    .sourceKeyEvidenceMismatch
                )
            }
        }
    }

    func testMatchingEmptyKeysAcceptsOnlyZeroOpusCapture() throws {
        let extractor = RecordingSessionExtractor()
        let emptyCapture = makeCapture(pages: [page(1, frames: [], classification: .diagnostic)])

        let empty = try extractor.extract(emptyCapture, matchingOrderedSourceKeys: [])

        XCTAssertEqual(empty.version, .physicalSessionsV2)
        XCTAssertTrue(empty.recordings.isEmpty)
        XCTAssertThrowsError(try extractor.extract(
            try nineChunkThreePhysicalSessionCapture(),
            matchingOrderedSourceKeys: []
        )) { error in
            XCTAssertEqual(
                error as? RecordingSessionExtractionError,
                .sourceKeyEvidenceMismatch
            )
        }
    }

    func testIncompleteRecordingMarkersAreNotMaterialized() throws {
        let missingStart = makeCapture(pages: [page(30, frames: [1, 2], boundaries: [
            .init(kind: .stopRecording, frameOffset: 2),
        ])])
        let missingStop = makeCapture(pages: [page(31, frames: [3, 4], boundaries: [
            .init(kind: .startRecording, frameOffset: 0),
        ])])

        XCTAssertTrue(try RecordingSessionExtractor().extract(missingStart).isEmpty)
        XCTAssertTrue(try RecordingSessionExtractor().extract(missingStop).isEmpty)
    }

    func testStartAndStopAtSameOffsetNeverEmitEmptyRecording() throws {
        let capture = makeCapture(pages: [page(40, frames: [1, 2], boundaries: [
            .init(kind: .startRecording, frameOffset: 1),
            .init(kind: .stopRecording, frameOffset: 1),
        ])])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertTrue(recordings.isEmpty)
    }

    func testDiagnosticPagesRemainOrderedEvidenceButDoNotCreateEmptyRecordings() throws {
        let capture = makeCapture(pages: [
            page(50, frames: [1], boundaries: [.init(kind: .startRecording, frameOffset: 0)]),
            page(51, frames: [], classification: .diagnostic),
            page(52, frames: [2], boundaries: [.init(kind: .stopRecording, frameOffset: 1)]),
            page(53, frames: [], classification: .diagnostic),
        ])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.count, 1)
        XCTAssertEqual(recordings[0].pageEvidence.map(\.pageIndex), [50, 51, 52])
        XCTAssertEqual(recordings[0].packetCount, 2)
    }

    func testOpaqueDescriptorsDoNotChangeRecordingExtractionOrSourceKeys() throws {
        let plainPages = [
            page(54, frames: [1], boundaries: [.init(kind: .startRecording, frameOffset: 0)]),
            page(55, frames: [], classification: .diagnostic),
            page(56, frames: [2], boundaries: [.init(kind: .stopRecording, frameOffset: 1)]),
        ]
        let opaquePages = [
            plainPages[0],
            page(
                55,
                frames: [],
                classification: .diagnostic,
                opaqueWrapperSiblings: [
                    .init(wrapperOrdinal: 0, fieldNumber: 10, wireType: 2, valueByteCount: 3),
                    .init(wrapperOrdinal: 1, fieldNumber: 77, wireType: 5, valueByteCount: 4),
                ]
            ),
            plainPages[2],
        ]

        let plain = try RecordingSessionExtractor().extract(makeCapture(pages: plainPages))
        let opaque = try RecordingSessionExtractor().extract(makeCapture(pages: opaquePages))

        XCTAssertEqual(opaque.count, plain.count)
        XCTAssertEqual(opaque.map(\.opusPackets), plain.map(\.opusPackets))
        XCTAssertEqual(opaque.map(\.boundaryFamily), plain.map(\.boundaryFamily))
        XCTAssertEqual(opaque.map(\.warnings), plain.map(\.warnings))
        XCTAssertEqual(opaque.map(\.sourceKey), plain.map(\.sourceKey))
    }

    func testRecordingMarkersAreGloballyAuthoritativeOverSessionMarkers() throws {
        let capture = makeCapture(pages: [page(60, frames: [1, 2, 3], boundaries: [
            .init(kind: .startSession, frameOffset: 0),
            .init(kind: .startRecording, frameOffset: 1),
            .init(kind: .stopRecording, frameOffset: 2),
            .init(kind: .stopSession, frameOffset: 3),
        ])])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.map(\.packetCount), [1])
        XCTAssertEqual(recordings[0].warnings, [])
        XCTAssertEqual(recordings.map(\.boundaryFamily), [.recording])
    }

    func testSessionMarkersAreFallbackWhenNoRecordingMarkerExistsAnywhere() throws {
        let capture = makeCapture(pages: [page(70, frames: [1, 2, 3], boundaries: [
            .init(kind: .startSession, frameOffset: 1),
            .init(kind: .stopSession, frameOffset: 3),
        ])])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.map(\.packetCount), [1, 2])
        XCTAssertEqual(recordings[1].warnings, [])
        XCTAssertTrue(recordings.allSatisfy { $0.boundaryFamily == .session })
    }

    func testMarkerFreeAudioIsOneWarningBearingFallback() throws {
        let recordings = try RecordingSessionExtractor().extract(makeCapture(pages: [
            page(80, frames: [1]), page(81, frames: [2]),
        ]))

        XCTAssertEqual(recordings.count, 1)
        XCTAssertEqual(recordings[0].boundaryFamily, .unmarked)
        XCTAssertEqual(recordings[0].warnings, ["missing_start_boundary", "missing_stop_boundary"])
    }

    func testStorageSessionChangeSeparatesIdentityAndRestartsOrdinal() throws {
        let capture = makeCapture(pages: [
            page(90, session: 7, frames: [1]),
            page(1, session: 8, frames: [2]),
        ])

        let recordings = try RecordingSessionExtractor().extract(capture)

        XCTAssertEqual(recordings.map(\.storageSession), [7, 8])
        XCTAssertEqual(recordings.map(\.ordinal), [0, 0])
        XCTAssertNotEqual(recordings[0].sourceKey, recordings[1].sourceKey)
    }

    func testRejectsDuplicatePagesUnboundIdentityInvalidOffsetsAndContradictoryBoundaries() throws {
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(pages: [
            page(1, frames: [1]), page(1, frames: [1]),
        ]))) { XCTAssertEqual($0 as? RecordingSessionExtractionError, .duplicatePage(.init(session: 7, index: 1))) }
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(peripheral: nil, pages: [page(1, frames: [1])]))) {
            XCTAssertEqual($0 as? RecordingSessionExtractionError, .missingPeripheralIdentifier)
        }
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(pages: [page(1, session: nil, frames: [1])]))) {
            XCTAssertEqual($0 as? RecordingSessionExtractionError, .missingStorageSession(page: 1))
        }
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(pages: [page(1, frames: [1], boundaries: [
            .init(kind: .startRecording, frameOffset: 2),
        ])]))) {
            XCTAssertEqual($0 as? RecordingSessionExtractionError, .invalidBoundaryOffset(page: 1, offset: 2, packetCount: 1))
        }
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(pages: [page(1, frames: [1], boundaries: [
            .init(kind: .startRecording, frameOffset: 0),
            .init(kind: .startRecording, frameOffset: 1),
        ])]))) {
            XCTAssertEqual($0 as? RecordingSessionExtractionError, .contradictoryBoundary(page: 1, frameOffset: 1))
        }
    }

    func testSourceKeyUsesCanonicalV1BinaryEncodingAndAudioDigest() throws {
        let capture = makeCapture(pages: [page(10, frames: [0x10, 0x11], boundaries: [
            .init(kind: .startRecording, frameOffset: 0),
            .init(kind: .stopRecording, frameOffset: 2),
        ], raw: Data([0xAA, 0xBB]))])

        let recording = try XCTUnwrap(RecordingSessionExtractor().extract(capture).first)

        XCTAssertEqual(
            recording.sourceKey,
            "424bbebcf795b21eb0fc9221ac9718b02e316f5cac6a7d539c44d6d2cdaa29a0"
        )
        XCTAssertEqual(recording.durationMilliseconds, 40)
    }

    func testRejectsNonMonotonicOffsetsRecurringSessionsAndNonIncreasingPages() throws {
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(pages: [
            page(1, frames: [1, 2], boundaries: [
                .init(kind: .startRecording, frameOffset: 1),
                .init(kind: .stopRecording, frameOffset: 0),
            ]),
        ]))) {
            XCTAssertEqual(
                $0 as? RecordingSessionExtractionError,
                .nonMonotonicBoundaryOffset(page: 1, previous: 1, incoming: 0)
            )
        }
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(pages: [
            page(1, session: 7, frames: [1]),
            page(1, session: 8, frames: [2]),
            page(2, session: 7, frames: [3]),
        ]))) {
            XCTAssertEqual($0 as? RecordingSessionExtractionError, .recurringStorageSession(7))
        }
        XCTAssertThrowsError(try RecordingSessionExtractor().extract(makeCapture(pages: [
            page(2, frames: [1]), page(1, frames: [2]),
        ]))) {
            XCTAssertEqual(
                $0 as? RecordingSessionExtractionError,
                .nonIncreasingPageIndex(session: 7, previous: 2, incoming: 1)
            )
        }
    }

    func testRepeatedSameOffsetBoundariesAndCrossSessionBoundariesConserveEveryFrame() throws {
        let repeated = try RecordingSessionExtractor().extract(makeCapture(pages: [page(
            1,
            frames: [1, 2, 3],
            boundaries: [
                .init(kind: .startRecording, frameOffset: 0),
                .init(kind: .stopRecording, frameOffset: 1),
                .init(kind: .startRecording, frameOffset: 1),
                .init(kind: .stopRecording, frameOffset: 1),
                .init(kind: .startRecording, frameOffset: 1),
                .init(kind: .stopRecording, frameOffset: 3),
            ]
        )]))
        XCTAssertEqual(repeated.count, 2)
        XCTAssertEqual(repeated.flatMap(\.opusPackets), frames([1, 2, 3]))

        let crossSession = try RecordingSessionExtractor().extract(makeCapture(pages: [
            page(10, session: 7, frames: [4], boundaries: [
                .init(kind: .startRecording, frameOffset: 0),
            ]),
            page(1, session: 8, frames: [5], boundaries: [
                .init(kind: .stopRecording, frameOffset: 1),
            ]),
        ]))
        XCTAssertTrue(crossSession.isEmpty)
    }

    func testCanonicalSourceKeyBindsEveryEvidenceAndBoundaryField() throws {
        let digestA = Digest.sha256(Data([0xA1]))
        let digestB = Digest.sha256(Data([0xB2]))
        let evidence = [
            PendantRecordingPageEvidence(
                pageIndex: 10,
                firstFrame: 1,
                lastFrameExclusive: 3,
                rawPageDigest: digestA
            ),
            PendantRecordingPageEvidence(
                pageIndex: 11,
                firstFrame: 0,
                lastFrameExclusive: 1,
                rawPageDigest: digestB
            ),
        ]
        let packets = [Data([0xF8, 1, 2]), Data([0xF8, 3])]
        let base = try sourceKey(evidence: evidence, packets: packets)

        var changedDigest = evidence
        changedDigest[1] = PendantRecordingPageEvidence(
            pageIndex: 11,
            firstFrame: 0,
            lastFrameExclusive: 1,
            rawPageDigest: Digest.sha256(Data([0xB3]))
        )
        var changedSlice = evidence
        changedSlice[0] = PendantRecordingPageEvidence(
            pageIndex: 10,
            firstFrame: 0,
            lastFrameExclusive: 3,
            rawPageDigest: digestA
        )

        XCTAssertNotEqual(try sourceKey(evidence: changedDigest, packets: packets), base)
        XCTAssertNotEqual(try sourceKey(evidence: changedSlice, packets: packets), base)
        XCTAssertNotEqual(try sourceKey(evidence: evidence, packets: packets, hasStop: false), base)
        XCTAssertNotEqual(try sourceKey(evidence: evidence, packets: packets, ordinal: 1), base)
        XCTAssertNotEqual(
            try sourceKey(
                evidence: evidence,
                packets: [Data([0xF8, 1]), Data([2, 0xF8, 3])]
            ),
            base,
            "equal concatenated packet bytes must differ when length prefixes differ"
        )
    }

    func testCanonicalSourceKeyRejectsNegativeFixedWidthIntegersExactly() throws {
        let digest = Digest.sha256(Data([1]))
        let evidence = [PendantRecordingPageEvidence(
            pageIndex: 1,
            firstFrame: 0,
            lastFrameExclusive: 1,
            rawPageDigest: digest
        )]
        XCTAssertThrowsError(try sourceKey(
            evidence: evidence,
            packets: [Data([0xF8, 1])],
            storageSession: -1
        )) {
            XCTAssertEqual($0 as? RecordingSessionExtractionError, .sourceIdentityOverflow)
        }
        let negativePage = [PendantRecordingPageEvidence(
            pageIndex: -1,
            firstFrame: 0,
            lastFrameExclusive: 1,
            rawPageDigest: digest
        )]
        XCTAssertThrowsError(try sourceKey(
            evidence: negativePage,
            packets: [Data([0xF8, 1])]
        )) {
            XCTAssertEqual($0 as? RecordingSessionExtractionError, .sourceIdentityOverflow)
        }
    }

    private func sourceKey(
        evidence: [PendantRecordingPageEvidence],
        packets: [Data],
        storageSession: Int = 7,
        hasStop: Bool = true,
        ordinal: UInt32 = 0
    ) throws -> String {
        try RecordingSessionExtractor.sourceKey(
            peripheral: peripheral,
            storageSession: storageSession,
            family: .recording,
            hasStart: true,
            hasStop: hasStop,
            ordinal: ordinal,
            evidence: evidence,
            packets: packets
        )
    }

    private func makeCapture(
        peripheral: UUID? = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"),
        pages: [VerifiedFlashPage]
    ) -> VerifiedFlashCapture {
        VerifiedFlashCapture(
            manifest: CaptureManifest(
                completionState: .clean,
                createdAt: Date(timeIntervalSince1970: 0),
                closedAt: Date(timeIntervalSince1970: 1),
                metadata: CaptureMetadata(
                    peripheralIdentifier: peripheral,
                    expectedStorageSession: 7
                )
            ),
            pages: pages
        )
    }

    private func nineChunkThreePhysicalSessionCapture() throws -> VerifiedFlashCapture {
        try makeCapture(pages: [
            parsedPage(
                10,
                session: 7,
                frames: [1, 2],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 17,
                physicalToggleTimestampMilliseconds: 1_700_000_010_000
            ),
            parsedPage(11, session: 7, frames: [3, 4], wrapsFramesInRecordingMarkers: true),
            parsedPage(
                12,
                session: 7,
                frames: [5, 6],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 18
            ),
            parsedPage(
                13,
                session: 7,
                frames: [7, 8],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 19,
                physicalToggleTimestampMilliseconds: 1_700_000_013_000
            ),
            parsedPage(14, session: 7, frames: [9, 10], wrapsFramesInRecordingMarkers: true),
            parsedPage(
                15,
                session: 7,
                frames: [11, 12],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 20
            ),
            parsedPage(
                16,
                session: 7,
                frames: [13, 14],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 21,
                physicalToggleTimestampMilliseconds: 1_700_000_016_000
            ),
            parsedPage(17, session: 7, frames: [15, 16], wrapsFramesInRecordingMarkers: true),
            parsedPage(
                18,
                session: 7,
                frames: [17, 18],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 22
            ),
        ])
    }

    private func elevenChunkSevenPhysicalSessionCapture() throws -> VerifiedFlashCapture {
        try makeCapture(pages: [
            parsedPage(
                200,
                session: 7,
                frames: [31, 32],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 101
            ),
            parsedPage(
                201,
                session: 7,
                frames: [33, 34],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 102
            ),
            parsedPage(
                202,
                session: 7,
                frames: [35, 36],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 103
            ),
            parsedPage(
                203,
                session: 7,
                frames: [37, 38],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 104
            ),
            parsedPage(
                204,
                session: 7,
                frames: [39, 40],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 105
            ),
            parsedPage(
                205,
                session: 7,
                frames: [41, 42],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 106
            ),
            parsedPage(
                206,
                session: 7,
                frames: [43, 44],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 107
            ),
            parsedPage(
                207,
                session: 7,
                frames: [45, 46],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 108
            ),
            parsedPage(208, session: 7, physicalToggleOrdinal: 109),
            parsedPage(
                209,
                session: 7,
                frames: [47, 48],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 110
            ),
            parsedPage(210, session: 7, physicalToggleOrdinal: 111),
            parsedPage(
                211,
                session: 7,
                frames: [49, 50],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 112
            ),
            parsedPage(212, session: 7, physicalToggleOrdinal: 113),
            parsedPage(
                213,
                session: 7,
                frames: [51, 52],
                wrapsFramesInRecordingMarkers: true,
                physicalToggleOrdinal: 114
            ),
        ])
    }

    private func page(
        _ index: Int,
        session: Int? = 7,
        frames bytes: [UInt8],
        boundaries: [RecordingBoundary] = [],
        classification: PageClassification = .audio,
        raw: Data? = nil,
        opaqueWrapperSiblings: [OpaqueWrapperSibling] = [],
        timestampMilliseconds: Int64? = nil
    ) -> VerifiedFlashPage {
        let packets = frames(bytes)
        let rawData = raw ?? Data([UInt8(truncatingIfNeeded: index), UInt8(truncatingIfNeeded: session ?? 0)])
        return VerifiedFlashPage(
            key: PageKey(session: session, index: index),
            timestampMilliseconds: timestampMilliseconds ?? Int64(index),
            boundaries: boundaries,
            opusPackets: packets,
            rawPageDigest: Digest.sha256(rawData),
            opaqueWrapperSiblings: opaqueWrapperSiblings
        )
    }

    private func page(
        _ index: Int,
        session: Int? = 7,
        packets: [Data],
        boundaries: [RecordingBoundary] = [],
        classification: PageClassification = .audio,
        buttonEvents: [VerifiedPendantButtonEvent] = []
    ) -> VerifiedFlashPage {
        VerifiedFlashPage(
            key: PageKey(session: session, index: index),
            timestampMilliseconds: Int64(index),
            boundaries: boundaries,
            opusPackets: packets,
            rawPageDigest: Digest.sha256(Data([UInt8(truncatingIfNeeded: index)])),
            buttonEvents: buttonEvents
        )
    }

    private func packet(_ toc: UInt8, _ fill: UInt8) -> Data {
        Data([toc, fill])
    }

    private func buttonEvent(
        pageIndex: Int,
        wrapperOrdinal: Int,
        frameOffset: Int,
        ordinal: UInt64,
        storageSession: Int = 7
    ) throws -> VerifiedPendantButtonEvent {
        try VerifiedPendantButtonEvent(
            captureIdentity: .peripheralUUID(peripheral),
            storageSession: storageSession,
            kind: .shortPress,
            eventOrdinal: ordinal,
            deviceTimestampMilliseconds: 1_700_000_000_000 + Int64(ordinal),
            envelopeDigest: Digest.sha256(Data([UInt8(truncatingIfNeeded: ordinal)])),
            evidenceLocations: [
                .init(
                    pageKey: PageKey(session: storageSession, index: pageIndex),
                    pageDigest: Digest.sha256(Data([UInt8(truncatingIfNeeded: pageIndex)])),
                    wrapperOrdinal: wrapperOrdinal,
                    frameOffset: frameOffset
                ),
            ]
        )
    }

    private func parsedPage(
        _ index: Int,
        session: Int,
        frames bytes: [UInt8] = [],
        wrapsFramesInRecordingMarkers: Bool = false,
        physicalToggleOrdinal: UInt64? = nil,
        physicalToggleTimestampMilliseconds: UInt64? = nil,
        timestampMilliseconds: UInt64? = nil
    ) throws -> VerifiedFlashPage {
        var page = WireWriter()
        try page.appendVarint(
            fieldNumber: 1,
            value: timestampMilliseconds ?? UInt64(1_700_000_000_000 + index * 1000)
        )
        try page.appendVarint(fieldNumber: 2, value: 1)

        if let physicalToggleOrdinal, physicalToggleOrdinal.isMultiple(of: 2) == false {
            try page.appendBytes(
                fieldNumber: 3,
                value: physicalToggleWrapper(
                    ordinal: physicalToggleOrdinal,
                    timestampMilliseconds: physicalToggleTimestampMilliseconds
                )
            )
        }

        if let physicalToggleOrdinal,
           physicalToggleOrdinal.isMultiple(of: 2),
           wrapsFramesInRecordingMarkers,
           let trailingByte = bytes.last {
            var orderedAudio = WireWriter()
            try orderedAudio.appendVarint(fieldNumber: 8, value: 1)
            for packet in parsedFrames(Array(bytes.dropLast())) {
                try orderedAudio.appendBytes(fieldNumber: 4, value: packet)
            }
            var wrapper = WireWriter()
            try wrapper.appendVarint(fieldNumber: 1, value: 1)
            try wrapper.appendBytes(fieldNumber: 2, value: orderedAudio.data)
            try page.appendBytes(fieldNumber: 3, value: wrapper.data)
            try page.appendBytes(
                fieldNumber: 3,
                value: physicalToggleWrapper(
                    ordinal: physicalToggleOrdinal,
                    timestampMilliseconds: physicalToggleTimestampMilliseconds
                )
            )

            var trailingAudio = WireWriter()
            try trailingAudio.appendBytes(
                fieldNumber: 4,
                value: FixtureBuilder.opusFrame(toc: 0xB8, fill: trailingByte)
            )
            try trailingAudio.appendVarint(fieldNumber: 9, value: 1)
            var trailingWrapper = WireWriter()
            try trailingWrapper.appendVarint(fieldNumber: 1, value: 2)
            try trailingWrapper.appendBytes(fieldNumber: 2, value: trailingAudio.data)
            try page.appendBytes(fieldNumber: 3, value: trailingWrapper.data)
        } else {
            if !bytes.isEmpty {
                var orderedAudio = WireWriter()
                if wrapsFramesInRecordingMarkers {
                    try orderedAudio.appendVarint(fieldNumber: 8, value: 1)
                }
                for packet in parsedFrames(bytes) {
                    try orderedAudio.appendBytes(fieldNumber: 4, value: packet)
                }
                if wrapsFramesInRecordingMarkers {
                    try orderedAudio.appendVarint(fieldNumber: 9, value: 1)
                }

                var wrapper = WireWriter()
                try wrapper.appendVarint(fieldNumber: 1, value: 1)
                try wrapper.appendBytes(fieldNumber: 2, value: orderedAudio.data)
                try page.appendBytes(fieldNumber: 3, value: wrapper.data)
            }

            if let physicalToggleOrdinal, physicalToggleOrdinal.isMultiple(of: 2) {
                try page.appendBytes(
                    fieldNumber: 3,
                    value: physicalToggleWrapper(
                        ordinal: physicalToggleOrdinal,
                        timestampMilliseconds: physicalToggleTimestampMilliseconds
                    )
                )
            }
        }

        let parsed = try PendantPayloadDecoder.persistedFlashPage(
            from: page.data,
            index: index,
            session: session,
            sequence: index,
            profile: .nonDestructiveImport
        )
        return VerifiedFlashPage(
            key: PageKey(session: session, index: index),
            timestampMilliseconds: parsed.timestampMilliseconds,
            boundaries: parsed.boundaries,
            opusPackets: parsed.opusFrames,
            rawPageDigest: Digest.sha256(page.data),
            opaqueWrapperSiblings: parsed.opaqueWrapperSiblings
        )
    }

    private func physicalToggleWrapper(
        ordinal: UInt64,
        timestampMilliseconds: UInt64? = nil
    ) throws -> Data {
        var toggle = WireWriter()
        try toggle.appendVarint(fieldNumber: 1, value: 2)
        try toggle.appendVarint(fieldNumber: 2, value: 1)
        try toggle.appendVarint(fieldNumber: 3, value: 2)
        try toggle.appendVarint(fieldNumber: 4, value: ordinal)
        try toggle.appendVarint(
            fieldNumber: 6,
            value: timestampMilliseconds ?? 1_000_000 + ordinal
        )
        try toggle.appendVarint(fieldNumber: 8, value: 800)

        var wrapper = WireWriter()
        try wrapper.appendVarint(fieldNumber: 1, value: ordinal)
        try wrapper.appendBytes(fieldNumber: 3, value: toggle.data)
        return wrapper.data
    }

    private func frames(_ bytes: [UInt8]) -> [Data] {
        bytes.map { Data([0xF8, $0]) }
    }

    private func parsedFrames(_ bytes: [UInt8]) -> [Data] {
        bytes.map { FixtureBuilder.opusFrame(toc: 0xB8, fill: $0) }
    }

    private static let legacyNineSourceKeys = [
        "9698b0522275dc4c556458104325054c49d237e36e586845b7f797cc9d8c7a38",
        "f640755e6232609c35a89559ce7f0a18366615268c769c0b9525eb4172921913",
        "919f11671106dc52ab5d0b20a24967c3e8794c4c7baf7f48495bf0f7269bdbaa",
        "0fbe516afa541ae870eab056db823b5db138d2949fe3cd66ae81294705cd7758",
        "02611940ecc00fe3ef369b7bc518e1208e94e433c792a70965eafa1d7e636433",
        "576c015f5183e29986c755d9750d5af18a4e3ebf0d7f15c85daa32c7bc5c437a",
        "60bf571105735d0d8e187db19fec1dbf2e9f5ca20782d13a3f5568b8c9794909",
        "b35bc4dcbd012877733b075c90d45cb9b98327a814c8867c2bfeb561469c706c",
        "4a84fb9d8820a318acb7e261354ca80e1c2276a8a7a313530a7313e667e5b1ae",
    ]

    private static let currentThreeSourceKeys = [
        "3508a2be7366a092691a8e0a1ed82d0281da91fd8b8c8e115c683e7fa64892d3",
        "95685c4ba47136e89509987fd0e2bf64a6a69fb9ce50fbef18550aec48308fc4",
        "4931ee42176a4da3c454f510fc1b4fbe968187a33546e3a1d901efaf8389c09e",
    ]

    private static let legacyElevenSourceKeys = [
        "2bcb1c61f5dc78b56d35b110dc6f65ec420c48409e5a6e9018b69d4398632e73",
        "97bd4cde247035275fd29761e613fef8b04ed1f58058c4adc1e33cfd223354df",
        "89d414501fd35d8960b87ee7da468cdf45c11ce73646fbdc7f0b2d9b0a12a17e",
        "5153d4926bc08d03c53b7c3e544d0076aaa0cc023cd099fae9a3cc2a4280fe2b",
        "6ddfef3838fb527ab6ac81bad9dbba1cd905b4ddb5b3e7b0653f226624e486bf",
        "cb50d966732ae92e7a5eff938fb06179770d2fab1d224096eeda882df41987c7",
        "529c3735bbcae6ec07ec8263648b1e731007608197b2c645b07945530c4cfb28",
        "666fbb966aefca556102eb3702690cdb11ca3470e058dacf5ca6cf95cff851ba",
        "e716758a23b12f8a1f677229067636d94c10d05126bd5ec191c34aa95680c4a2",
        "3c117b2dab4fff8c74700c9f50280a19efcf9a4d425e060c1c3253b94d167024",
        "08c4fc4995470c5dd117e23d990bc4cb6538232428cec6bc7d07f74ffb7674fa",
    ]

    private static let currentSevenSourceKeys = [
        "a54eb2f41bb5f81b7441d12c00054d2d64b4b18dbbdb839b4f8382d99682329f",
        "a5092264603f084a6b9cf8575ca98548c30df38f4e602462e64f55eb4e5176e2",
        "cce4333232f7840503e41cabf71cf98805fd4988a9b633db993849a01863d64e",
        "c6bc91bfd68546df77e49570bd60b2006c57f356a05b8cc3e5e2afe739bf48bb",
        "e716758a23b12f8a1f677229067636d94c10d05126bd5ec191c34aa95680c4a2",
        "3c117b2dab4fff8c74700c9f50280a19efcf9a4d425e060c1c3253b94d167024",
        "08c4fc4995470c5dd117e23d990bc4cb6538232428cec6bc7d07f74ffb7674fa",
    ]
}

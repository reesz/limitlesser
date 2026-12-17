import Foundation
import PendantProtocol

public enum FixtureBuilder {
    public static func fragments(messageIndex: UInt64, payload: Data, cuts: [Int]) -> [BLEFragment] {
        let boundaries = [0] + cuts + [payload.count]
        let count = boundaries.count - 1

        return (0 ..< count).map { sequence in
            BLEFragment(
                messageIndex: messageIndex,
                sequence: sequence,
                fragmentCount: count,
                payload: Data(payload[boundaries[sequence] ..< boundaries[sequence + 1]])
            )
        }
    }

    public static func conflictingDuplicate(of fragment: BLEFragment) -> BLEFragment {
        var payload = fragment.payload
        if payload.isEmpty {
            payload.append(0xFF)
        } else {
            payload[0] ^= 0xFF
        }
        return BLEFragment(
            messageIndex: fragment.messageIndex,
            sequence: fragment.sequence,
            fragmentCount: fragment.fragmentCount,
            payload: payload
        )
    }

    public static func opusFrame(toc: UInt8 = 0xB8, length: Int = 40, fill: UInt8 = 0x33) -> Data {
        precondition(length > 0)
        return Data([toc]) + Data(repeating: fill, count: length - 1)
    }

    public static func frameContainer(_ leaves: [Data], fieldNumber: UInt64 = 1) -> Data {
        var writer = WireWriter()
        for leaf in leaves {
            try! writer.appendBytes(fieldNumber: fieldNumber, value: leaf)
        }
        return writer.data
    }

    public static func flashPage(
        timestampMilliseconds: UInt64,
        audioContainers: [Data]?,
        didStartSession: Bool = false,
        didStopSession: Bool = false,
        didStartRecording: Bool = false,
        didStopRecording: Bool = false,
        fixed64Prefix: Bool = false,
        includeTimestamp: Bool = true,
        wrapperExtraFields: Data = Data(),
        audioExtraFields: Data = Data()
    ) -> Data {
        var page = WireWriter()
        if includeTimestamp {
            try! page.appendVarint(fieldNumber: 1, value: timestampMilliseconds)
        }
        if fixed64Prefix {
            try! page.appendFixed64(fieldNumber: 7, value: Data(repeating: 0xA5, count: 8))
        }

        var wrapper = WireWriter()
        var sessionStatus = WireWriter()
        try! sessionStatus.appendVarint(fieldNumber: 1, value: didStartSession ? 1 : 0)
        try! sessionStatus.appendVarint(fieldNumber: 2, value: didStopSession ? 1 : 0)
        try! wrapper.appendBytes(fieldNumber: 12, value: sessionStatus.data)
        var wrapperData = wrapper.data
        wrapperData.append(wrapperExtraFields)

        if let audioContainers {
            for container in audioContainers {
                var audio = Data(container)
                var recordingMarkers = WireWriter()
                try! recordingMarkers.appendVarint(fieldNumber: 8, value: didStartRecording ? 1 : 0)
                try! recordingMarkers.appendVarint(fieldNumber: 9, value: didStopRecording ? 1 : 0)
                audio.append(recordingMarkers.data)
                audio.append(audioExtraFields)
                var audioField = WireWriter()
                try! audioField.appendBytes(fieldNumber: 2, value: audio)
                wrapperData.append(audioField.data)
            }
        }

        try! page.appendBytes(fieldNumber: 3, value: wrapperData)
        return page.data
    }

    public static func invalidDiagnosticRootPages() -> [(
        name: String,
        rawPage: Data,
        wallMilliseconds: Int64
    )] {
        let timestamp: UInt64 = 1_765_451_960_990
        var wrapper = WireWriter()
        try! wrapper.appendVarint(fieldNumber: 1, value: 1)
        try! wrapper.appendBytes(fieldNumber: 10, value: Data("diagnostic".utf8))

        var unknownRoot = WireWriter()
        try! unknownRoot.appendVarint(fieldNumber: 1, value: timestamp)
        try! unknownRoot.appendVarint(fieldNumber: 2, value: 1)
        try! unknownRoot.appendBytes(fieldNumber: 3, value: wrapper.data)
        try! unknownRoot.appendFixed32(
            fieldNumber: 77,
            value: Data([0xDE, 0xAD, 0xBE, 0xEF])
        )

        var wrongFieldTwo = WireWriter()
        try! wrongFieldTwo.appendVarint(fieldNumber: 1, value: timestamp)
        try! wrongFieldTwo.appendFixed32(
            fieldNumber: 2,
            value: Data([0x01, 0x00, 0x00, 0x00])
        )
        try! wrongFieldTwo.appendBytes(fieldNumber: 3, value: wrapper.data)

        var wrongFieldSeven = WireWriter()
        try! wrongFieldSeven.appendVarint(fieldNumber: 1, value: timestamp)
        try! wrongFieldSeven.appendVarint(fieldNumber: 2, value: 1)
        try! wrongFieldSeven.appendBytes(fieldNumber: 3, value: wrapper.data)
        try! wrongFieldSeven.appendFixed32(
            fieldNumber: 7,
            value: Data([0xA5, 0xA5, 0xA5, 0xA5])
        )

        var missingTimestamp = WireWriter()
        try! missingTimestamp.appendVarint(fieldNumber: 2, value: 1)
        try! missingTimestamp.appendBytes(fieldNumber: 3, value: wrapper.data)

        return [
            ("complete unknown root field", unknownRoot.data, Int64(timestamp)),
            ("wrong-wire root field 2", wrongFieldTwo.data, Int64(timestamp)),
            ("wrong-wire root field 7", wrongFieldSeven.data, Int64(timestamp)),
            ("missing timestamp", missingTimestamp.data, 0),
        ]
    }

    public static func storageBuffer(
        index: UInt64,
        session: UInt64,
        sequence: UInt64,
        pageData: Data
    ) -> Data {
        var storage = WireWriter()
        try! storage.appendVarint(fieldNumber: 2, value: session)
        try! storage.appendVarint(fieldNumber: 4, value: sequence)
        try! storage.appendVarint(fieldNumber: 5, value: index)
        try! storage.appendBytes(fieldNumber: 6, value: pageData)
        return storage.data
    }

    public static func pendantPayload(storageBuffers: [Data]) -> Data {
        var message = WireWriter()
        for storage in storageBuffers {
            try! message.appendBytes(fieldNumber: 2, value: storage)
        }
        return message.data
    }

    public static func notifications(messageIndex: UInt64, payload: Data, cuts: [Int]) -> [Data] {
        fragments(messageIndex: messageIndex, payload: payload, cuts: cuts).map(notification)
    }

    public static func notification(_ fragment: BLEFragment) -> Data {
        var writer = WireWriter()
        try! writer.appendVarint(fieldNumber: 1, value: fragment.messageIndex)
        try! writer.appendVarint(fieldNumber: 2, value: UInt64(fragment.sequence))
        try! writer.appendVarint(fieldNumber: 3, value: UInt64(fragment.fragmentCount))
        try! writer.appendBytes(fieldNumber: 4, value: fragment.payload)
        return writer.data
    }

    public static func livePayload(field4Values: [Data]) -> Data {
        var writer = WireWriter()
        for value in field4Values {
            try! writer.appendBytes(fieldNumber: 4, value: value)
        }
        return writer.data
    }
}

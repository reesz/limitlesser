import Foundation

public enum PendantMode: String, Codable, Sendable {
    case downloadFlash
    case liveStream
    case recordToFlash
}

public enum PendantCommand: Sendable, Equatable {
    case setCurrentTime(milliseconds: Int64)
    case setMode(PendantMode)
    case acknowledgeProcessedPages(upToIndex: Int)
    case getDeviceStatus
}

public enum CommandEncodingError: Error, Equatable, Sendable {
    case invalidPageIndex
    case counterOverflow
}

public struct CommandEncoder: Sendable {
    public private(set) var messageIndex: UInt64
    public private(set) var requestID: UInt64

    public init(messageIndex: UInt64 = 0, requestID: UInt64 = 0) {
        self.messageIndex = messageIndex
        self.requestID = requestID
    }

    public mutating func encode(_ command: PendantCommand) throws -> Data {
        guard messageIndex < UInt64.max, requestID < UInt64.max else {
            throw CommandEncodingError.counterOverflow
        }
        let nextRequestID = requestID + 1

        var payload = try commandPayload(for: command)
        var requestData = WireWriter()
        try requestData.appendVarint(fieldNumber: 1, value: nextRequestID)
        try requestData.appendVarint(fieldNumber: 2, value: 0)
        try payload.appendBytes(fieldNumber: 30, value: requestData.data)

        var wrapper = WireWriter()
        try wrapper.appendVarint(fieldNumber: 1, value: messageIndex)
        try wrapper.appendVarint(fieldNumber: 2, value: 0)
        try wrapper.appendVarint(fieldNumber: 3, value: 1)
        try wrapper.appendBytes(fieldNumber: 4, value: payload.data)

        messageIndex += 1
        requestID = nextRequestID
        return wrapper.data
    }

    private func commandPayload(for command: PendantCommand) throws -> WireWriter {
        var payload = WireWriter()

        switch command {
        case .setCurrentTime(let milliseconds):
            var time = WireWriter()
            try time.appendVarint(fieldNumber: 1, value: UInt64(bitPattern: milliseconds))
            try payload.appendBytes(fieldNumber: 6, value: time.data)
        case .setMode(let mode):
            var modePayload = WireWriter()
            let values = modeValues(for: mode)
            try modePayload.appendVarint(fieldNumber: 1, value: values.downloadFlash)
            try modePayload.appendVarint(fieldNumber: 2, value: values.liveStream)
            try payload.appendBytes(fieldNumber: 8, value: modePayload.data)
        case .acknowledgeProcessedPages(let index):
            guard let unsignedIndex = UInt64(exactly: index) else {
                throw CommandEncodingError.invalidPageIndex
            }
            var acknowledgement = WireWriter()
            try acknowledgement.appendVarint(fieldNumber: 1, value: unsignedIndex)
            try payload.appendBytes(fieldNumber: 7, value: acknowledgement.data)
        case .getDeviceStatus:
            try payload.appendBytes(fieldNumber: 21, value: Data())
        }

        return payload
    }

    private func modeValues(for mode: PendantMode) -> (downloadFlash: UInt64, liveStream: UInt64) {
        switch mode {
        case .downloadFlash:
            (1, 0)
        case .liveStream:
            (0, 1)
        case .recordToFlash:
            (0, 0)
        }
    }
}

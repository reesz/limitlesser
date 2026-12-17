import Foundation

enum OpusExtractionError: Error, Equatable, Sendable {
    case frameLimitExceeded
    case nestingTooDeep
    case unknownStructure
}

enum OpusFrameExtractor {
    private static let validTOCs: Set<UInt8> = [0xB8, 0x78, 0xF8, 0xB0, 0x70, 0xF0]
    private static let maximumNestingDepth = 64

    static func extract(from data: Data, limits: ProtocolLimits, startingCount: Int = 0) throws -> [Data] {
        var frames: [Data] = []
        try extractWireContainer(
            data,
            limits: limits,
            totalFrameCount: startingCount,
            depth: 0,
            frames: &frames
        )
        return frames
    }

    static func extractLiveField4Payload(
        _ data: Data,
        limits: ProtocolLimits,
        startingCount: Int
    ) throws -> [Data] {
        if isFrame(data) {
            guard startingCount < limits.maximumFramesPerPage else {
                throw OpusExtractionError.frameLimitExceeded
            }
            return [data]
        }
        guard looksLikeNestedWireContainer(data) else { return [] }
        return try extract(from: data, limits: limits, startingCount: startingCount)
    }

    static func isFrame(_ data: Data) -> Bool {
        guard (10 ... 200).contains(data.count), let toc = data.first else { return false }
        return validTOCs.contains(toc)
    }

    private static func extractWireContainer(
        _ data: Data,
        limits: ProtocolLimits,
        totalFrameCount: Int,
        depth: Int,
        frames: inout [Data]
    ) throws {
        guard depth < maximumNestingDepth else {
            throw OpusExtractionError.nestingTooDeep
        }
        let reader = WireReader(data, limits: limits)
        while let field = try reader.readField() {
            switch field.wireType {
            case 2:
                if isFrame(field.rawValue) {
                    guard totalFrameCount + frames.count < limits.maximumFramesPerPage else {
                        throw OpusExtractionError.frameLimitExceeded
                    }
                    frames.append(field.rawValue)
                } else if looksLikeNestedWireContainer(field.rawValue) {
                    try extractWireContainer(
                        field.rawValue,
                        limits: limits,
                        totalFrameCount: totalFrameCount,
                        depth: depth + 1,
                        frames: &frames
                    )
                }
            case 0 where field.number == 1 || field.number == 8 || field.number == 9:
                continue
            default:
                throw OpusExtractionError.unknownStructure
            }
        }
    }

    private static func looksLikeNestedWireContainer(_ data: Data) -> Bool {
        guard let first = data.first else { return false }
        let wireType = first & 0x07
        let fieldNumber = first >> 3
        return (wireType == 2 && fieldNumber != 0)
            || (wireType == 0 && (fieldNumber == 1 || fieldNumber == 8 || fieldNumber == 9))
    }
}

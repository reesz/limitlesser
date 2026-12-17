public struct PageKey: Codable, Hashable, Sendable {
    public let session: Int?
    public let index: Int

    public init(session: Int?, index: Int) {
        self.session = session
        self.index = index
    }
}

public struct PageCommit: Codable, Equatable, Sendable {
    public let key: PageKey
    public let rawDigest: SHA256Digest
    public let pageDigest: SHA256Digest
    public let frameDigests: [SHA256Digest]
    public let isDurable: Bool

    public init(
        key: PageKey,
        rawDigest: SHA256Digest,
        pageDigest: SHA256Digest,
        frameDigests: [SHA256Digest],
        isDurable: Bool
    ) {
        self.key = key
        self.rawDigest = rawDigest
        self.pageDigest = pageDigest
        self.frameDigests = frameDigests
        self.isDurable = isDurable
    }

    fileprivate var identityDigests: IdentityDigests {
        IdentityDigests(
            raw: rawDigest,
            page: pageDigest,
            frames: frameDigests
        )
    }

    fileprivate func markingDurable() -> Self {
        Self(
            key: key,
            rawDigest: rawDigest,
            pageDigest: pageDigest,
            frameDigests: frameDigests,
            isDurable: true
        )
    }
}

private struct IdentityDigests: Equatable {
    let raw: SHA256Digest
    let page: SHA256Digest
    let frames: [SHA256Digest]
}

public enum AcknowledgementMode: String, Codable, Sendable {
    case disabled
    case manual
    case safeAutomatic
}

public enum AcknowledgementDecision: Sendable, Equatable {
    case none(reason: String)
    case eligible(upToIndex: Int)
}

public enum PageLedgerError: Error, Codable, Equatable, Sendable {
    case conflictingDuplicate
    case conflictingPageIdentity(index: Int, existingSession: Int?, incomingSession: Int?)
    case pageNotRecorded(PageKey)
    case acknowledgementRegression(previous: Int, requested: Int)
    case acknowledgementPrecedesExpectedStart(requested: Int, expectedStart: Int)
    case acknowledgementExceedsDurableWatermark(requested: Int, durableThrough: Int?)
}

public enum PageLedgerRecord: Codable, Equatable, Sendable {
    case pageCommit(PageCommit)
    case acknowledgedThrough(Int)
    case halted(PageLedgerError)
}

public struct PageLedger: Sendable {
    public let expectedStartIndex: Int?
    public private(set) var acknowledgedThrough: Int?
    public private(set) var recordedTransitions: [PageLedgerRecord]

    private var commitsByKey: [PageKey: PageCommit]
    private var keyByIndex: [Int: PageKey]
    private var haltedError: PageLedgerError?

    public init(expectedStartIndex: Int?) {
        self.expectedStartIndex = expectedStartIndex
        self.acknowledgedThrough = nil
        self.recordedTransitions = []
        self.commitsByKey = [:]
        self.keyByIndex = [:]
        self.haltedError = nil
    }

    public init(
        expectedStartIndex: Int?,
        recordedTransitions: [PageLedgerRecord]
    ) throws {
        self.init(expectedStartIndex: expectedStartIndex)
        for transition in recordedTransitions {
            switch transition {
            case .pageCommit(let commit):
                try record(commit)
            case .acknowledgedThrough(let index):
                try markAcknowledged(upToIndex: index)
            case .halted(let error):
                try requireOperational()
                haltedError = error
                self.recordedTransitions.append(.halted(error))
            }
        }
        self.recordedTransitions = recordedTransitions
    }

    public var durableContiguousWatermark: Int? {
        guard haltedError == nil, let expectedStartIndex else { return nil }

        var index = expectedStartIndex
        var watermark: Int?
        while let key = keyByIndex[index], commitsByKey[key]?.isDurable == true {
            watermark = index
            guard index < Int.max else { break }
            index += 1
        }
        return watermark
    }

    public mutating func record(_ commit: PageCommit) throws {
        try requireOperational()

        if let existingKey = keyByIndex[commit.key.index], existingKey != commit.key {
            let error = PageLedgerError.conflictingPageIdentity(
                index: commit.key.index,
                existingSession: existingKey.session,
                incomingSession: commit.key.session
            )
            haltedError = error
            recordedTransitions.append(.halted(error))
            throw error
        }

        if let existing = commitsByKey[commit.key] {
            guard existing.identityDigests == commit.identityDigests else {
                haltedError = .conflictingDuplicate
                recordedTransitions.append(.halted(.conflictingDuplicate))
                throw PageLedgerError.conflictingDuplicate
            }
            if commit.isDurable, !existing.isDurable {
                let durableCommit = existing.markingDurable()
                commitsByKey[commit.key] = durableCommit
                recordedTransitions.append(.pageCommit(durableCommit))
            }
            return
        }

        commitsByKey[commit.key] = commit
        keyByIndex[commit.key.index] = commit.key
        recordedTransitions.append(.pageCommit(commit))
    }

    public mutating func markDurable(_ key: PageKey) throws {
        try requireOperational()
        guard let commit = commitsByKey[key] else {
            throw PageLedgerError.pageNotRecorded(key)
        }
        guard !commit.isDurable else { return }
        let durableCommit = commit.markingDurable()
        commitsByKey[key] = durableCommit
        recordedTransitions.append(.pageCommit(durableCommit))
    }

    public func decision(
        mode: AcknowledgementMode,
        manualThrough: Int?
    ) -> AcknowledgementDecision {
        guard haltedError == nil else {
            return .none(reason: "page ledger integrity conflict")
        }
        guard mode != .disabled else {
            return .none(reason: "acknowledgement is disabled")
        }
        guard let expectedStartIndex else {
            return .none(reason: "expected oldest page is unknown")
        }
        guard let durableThrough = durableContiguousWatermark else {
            return .none(reason: "no durable contiguous page is available")
        }

        let eligibleThrough: Int
        switch mode {
        case .disabled:
            return .none(reason: "acknowledgement is disabled")
        case .manual:
            guard let manualThrough else {
                return .none(reason: "manual acknowledgement is not confirmed")
            }
            eligibleThrough = min(durableThrough, manualThrough)
        case .safeAutomatic:
            eligibleThrough = durableThrough
        }

        guard eligibleThrough >= expectedStartIndex else {
            return .none(reason: "confirmed page precedes the expected oldest page")
        }
        guard acknowledgedThrough.map({ eligibleThrough > $0 }) ?? true else {
            return .none(reason: "durable pages are already acknowledged")
        }
        return .eligible(upToIndex: eligibleThrough)
    }

    public mutating func markAcknowledged(upToIndex index: Int) throws {
        try requireOperational()
        if let acknowledgedThrough, index < acknowledgedThrough {
            throw PageLedgerError.acknowledgementRegression(
                previous: acknowledgedThrough,
                requested: index
            )
        }
        if let expectedStartIndex, index < expectedStartIndex {
            throw PageLedgerError.acknowledgementPrecedesExpectedStart(
                requested: index,
                expectedStart: expectedStartIndex
            )
        }
        guard let durableThrough = durableContiguousWatermark, index <= durableThrough else {
            throw PageLedgerError.acknowledgementExceedsDurableWatermark(
                requested: index,
                durableThrough: durableContiguousWatermark
            )
        }
        guard acknowledgedThrough != index else { return }
        acknowledgedThrough = index
        recordedTransitions.append(.acknowledgedThrough(index))
    }

    private func requireOperational() throws {
        if let haltedError {
            throw haltedError
        }
    }
}

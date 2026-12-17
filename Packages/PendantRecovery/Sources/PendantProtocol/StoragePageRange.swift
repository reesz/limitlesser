public enum StoragePageRangeError: Error, Sendable, Equatable {
    case negativeValue
    case freePagesExceedTotal
    case cursorBeforeOldestPage
    case inconsistentAccounting
}

/// The actual retained flash pages resolved from the device's raw cursor and capacity fields.
public struct StoragePageRange: Sendable, Equatable {
    public let firstPage: Int
    public let lastPage: Int?
    public let count: Int

    public var isEmpty: Bool {
        lastPage == nil
    }

    public init(resolving state: StorageState) throws {
        guard state.oldestFlashPage >= 0,
              state.newestFlashPage >= 0,
              state.currentStorageSession >= 0,
              state.freeCapturePages >= 0,
              state.totalCapturePages >= 0
        else { throw StoragePageRangeError.negativeValue }
        guard state.freeCapturePages <= state.totalCapturePages else {
            throw StoragePageRangeError.freePagesExceedTotal
        }
        guard state.newestFlashPage >= state.oldestFlashPage else {
            throw StoragePageRangeError.cursorBeforeOldestPage
        }

        let (usedPages, usedOverflow) = state.totalCapturePages.subtractingReportingOverflow(
            state.freeCapturePages
        )
        let (cursorDelta, cursorOverflow) = state.newestFlashPage.subtractingReportingOverflow(
            state.oldestFlashPage
        )
        guard !usedOverflow, !cursorOverflow else {
            throw StoragePageRangeError.inconsistentAccounting
        }

        firstPage = state.oldestFlashPage
        count = usedPages
        if usedPages == 0 {
            guard cursorDelta == 0 else {
                throw StoragePageRangeError.inconsistentAccounting
            }
            lastPage = nil
        } else if cursorDelta == usedPages {
            lastPage = state.newestFlashPage - 1
        } else if cursorDelta == usedPages - 1 {
            lastPage = state.newestFlashPage
        } else {
            throw StoragePageRangeError.inconsistentAccounting
        }
    }

    public func contains(_ page: Int) -> Bool {
        guard let lastPage else { return false }
        return page >= firstPage && page <= lastPage
    }
}

import Foundation
import Observation

enum PendantBLEOperationGateError: Error, Equatable, LocalizedError {
    case busy

    var errorDescription: String? {
        String(localized: "Another Pendant operation is already running.")
    }
}

/// One app-wide admission gate for operations that construct or drive a Pendant central.
/// The token prevents an unrelated or stale caller from releasing the active operation.
@Observable @MainActor
final class PendantBLEOperationGate {
    private var owner: UUID?

    private(set) var isBusy = false

    func acquire() throws -> UUID {
        guard owner == nil else { throw PendantBLEOperationGateError.busy }
        let token = UUID()
        owner = token
        isBusy = true
        return token
    }

    func release(_ token: UUID) {
        guard owner == token else { return }
        owner = nil
        isBusy = false
    }
}

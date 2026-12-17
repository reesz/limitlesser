import ActivityKit
import Foundation

/// App-owned observation survives closing the recording sheet and starting a new take.
/// APNs owns updates while suspended; sync retries token registration after offline creation.
@MainActor
final class ProcessingActivityController {
    private let api: APIClient
    private var observers: [String: Task<Void, Never>] = [:]
    private var registrations: [String: String] = [:]
    private var pushEnabled: [String: Bool] = [:]
    private var refreshing = false
    private let registrationQueue = ActivityUpdateQueue()

    init(api: APIClient) {
        self.api = api
    }

    func observe(_ activity: Activity<RecordingActivityAttributes>) {
        guard observers[activity.id] == nil else { return }
        nonisolated(unsafe) let observed = activity
        observers[activity.id] = Task { [weak self] in
            for await _ in observed.pushTokenUpdates {
                guard let self, !Task.isCancelled else { return }
                await register(observed)
            }
        }
        Task { [weak self] in await self?.register(observed) }
    }

    private func register(_ activity: Activity<RecordingActivityAttributes>) async {
        guard let id = activity.attributes.recordingID, let token = activity.pushToken else { return }
        let hex = token.map { String(format: "%02x", $0) }.joined()
        let registrationKey = "\(api.config.activeServerKey):\(id):\(hex)"
        guard registrations[activity.id] != registrationKey else { return }
        await registrationQueue.submit(id: activity.id) { [self] in
            // Check again after waiting behind an earlier token registration.
            guard registrations[activity.id] != registrationKey else { return }
            do {
                let enabled = try await api.registerLiveActivity(
                    recordingID: id, activityID: activity.id, token: hex
                )
                // Retry disabled servers so enabling APNs takes effect without relaunch.
                if enabled {
                    registrations[activity.id] = registrationKey
                }
                pushEnabled[activity.id] = enabled
            } catch {
                // The next sync retries offline recordings after their remote creation.
            }
        }
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let activities = Activity<RecordingActivityAttributes>.activities
        let activeIDs = Set(activities.map(\.id))
        for id in Array(observers.keys) where !activeIDs.contains(id) {
            observers.removeValue(forKey: id)?.cancel()
            registrations.removeValue(forKey: id)
            pushEnabled.removeValue(forKey: id)
        }
        for activity in activities {
            observe(activity)
            await register(activity)
            guard activity.content.state.isProcessing,
                  pushEnabled[activity.id] != true,
                  let id = activity.attributes.recordingID,
                  let timeline = try? await api.timeline(id: id)
            else { continue }
            var state = activity.content.state
            state.title = timeline.recording.title
            state.durationSeconds = timeline.recording.durationS.map { max(0, Int($0)) }
                ?? state.durationSeconds
            let chapters = timeline.topics.flatMap(\.chapters)
            state.chapterCount = chapters.count
            state.chapterTitle = chapters.last?.title
            state.stages = timeline.stages.map {
                .init(id: $0.stage, state: $0.state, estimatedSeconds: $0.etaS)
            }
            switch timeline.recording.status {
            case "ready": state.phase = "completed"
            case "error": state.phase = "failed"
            default: state.phase = "processing"
            }
            nonisolated(unsafe) let updating = activity
            let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(180))
            if state.isTerminal {
                await updating.end(content, dismissalPolicy: .after(Date().addingTimeInterval(300)))
            } else {
                await updating.update(content)
            }
        }
    }
}

/// One in-flight request per activity. Rotation coalesces to the newest pending
/// token; separate recordings can register independently.
@MainActor
final class ActivityUpdateQueue {
    private var running = Set<String>()
    private var pending: [String: @MainActor () async -> Void] = [:]

    func submit(id: String, operation: @escaping @MainActor () async -> Void) async {
        pending[id] = operation
        guard running.insert(id).inserted else { return }
        defer { running.remove(id) }
        while let next = pending.removeValue(forKey: id) {
            await next()
        }
    }
}

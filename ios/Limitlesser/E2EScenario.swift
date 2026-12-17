#if DEBUG
    import Foundation

    /// Scripted end-to-end scenario for autonomous simulator verification:
    /// launch with LIMITLESSER_E2E=record and the app records the bundled
    /// German fixture through the full real path (capture → m4a + PCM →
    /// session WS → server pipeline), then stops. The driving script verifies
    /// the server side and takes screenshots.
    enum E2EScenario {
        @MainActor
        static func runIfRequested(model: AppModel) async {
            guard let scenario = ProcessInfo.processInfo.environment["LIMITLESSER_E2E"] else { return }
            guard scenario == "record" else { return }

            let coordinator = RecordingCoordinator(
                api: model.api, sync: model.sync, config: model.serverConfig
            )
            guard let url = Bundle.main.url(forResource: "de-10s", withExtension: "m4a"),
                  let source = try? FileSource(fileURL: url, pace: 1.0) else {
                print("E2E: fixture missing")
                return
            }
            coordinator.audioSourceOverride = source

            try? await Task.sleep(for: .seconds(2)) // allow first sync tick
            print("E2E: starting recording (server reachable: \(model.sync.serverReachable))")
            await coordinator.start(engineChoice: .macBatch)
            try? await Task.sleep(for: .seconds(13)) // fixture is 10 s
            print("E2E: stopping recording \(coordinator.currentRecordingID ?? "?")")
            await coordinator.stop()
            print("E2E: done — recording \(coordinator.currentRecordingID ?? "?")")
        }
    }
#endif

#if DEBUG
    import SwiftUI

    /// Debug-only controls: simulated microphone (bundled fixture through the real
    /// capture path) and simulated network loss. This is how the app is verified
    /// end-to-end on the simulator, where SpeechTranscriber and the mic fall short.
    struct DebugMenu: View {
        @Environment(AppModel.self) private var model
        let coordinator: RecordingCoordinator?

        var body: some View {
            Menu {
                Section("Audio source") {
                    Button("Real microphone") {
                        coordinator?.audioSourceOverride = nil
                    }
                    ForEach(["de-10s", "de-120s"], id: \.self) { name in
                        Button("Simulated: \(name)") {
                            if let url = Bundle.main.url(forResource: name, withExtension: "m4a"),
                               let source = try? FileSource(fileURL: url, pace: 1.0) {
                                coordinator?.audioSourceOverride = source
                            }
                        }
                    }
                    ForEach([("de-10s ×4", "de-10s", 4.0), ("de-120s ×4", "de-120s", 4.0)], id: \.0) { item in
                        Button("Simulated: \(item.0)") {
                            if let url = Bundle.main.url(forResource: item.1, withExtension: "m4a"),
                               let source = try? FileSource(fileURL: url, pace: item.2) {
                                coordinator?.audioSourceOverride = source
                            }
                        }
                    }
                }
                Section("Network") {
                    Toggle(
                        "Simulate offline",
                        isOn: Binding(
                            get: { model.sync.simulateOffline },
                            set: { model.sync.simulateOffline = $0 }
                        )
                    )
                }
            } label: {
                Label("Debug", systemImage: "ladybug")
            }
            .accessibilityIdentifier("debugMenu")
        }
    }
#endif

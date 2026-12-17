import AVFoundation
@testable import Limitlesser
import SwiftUI
import XCTest

final class SmokeTests: XCTestCase {
    func testAutomaticTextOutputLanguageUsesDeviceLanguageFallback() {
        XCTAssertEqual(
            TextOutputLanguage.automatic.resolvedLocaleIdentifier(
                preferredLanguages: ["de-DE"]
            ),
            "de-DE"
        )
        XCTAssertEqual(
            TextOutputLanguage.automatic.resolvedLocaleIdentifier(
                preferredLanguages: ["en-US"]
            ),
            "en-US"
        )
        XCTAssertEqual(
            TextOutputLanguage.automatic.resolvedLocaleIdentifier(
                preferredLanguages: ["fr-FR"]
            ),
            "en-US"
        )
    }

    func testExplicitTextOutputLanguageResolvesToItsLocale() {
        XCTAssertEqual(
            TextOutputLanguage.english.resolvedLocaleIdentifier(preferredLanguages: ["de-DE"]),
            "en-US"
        )
        XCTAssertEqual(
            TextOutputLanguage.german.resolvedLocaleIdentifier(preferredLanguages: ["en-US"]),
            "de-DE"
        )
    }

    func testTextOutputLanguageDefaultsAndInvalidValuesToAutomatic() throws {
        let suiteName = "text-output-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(ServerConfig(defaults: defaults).textOutputLanguage, .automatic)
        XCTAssertEqual(defaults.string(forKey: "onDeviceLocale"), "automatic")

        defaults.set("fr-FR", forKey: "onDeviceLocale")
        XCTAssertEqual(ServerConfig(defaults: defaults).textOutputLanguage, .automatic)
        XCTAssertEqual(defaults.string(forKey: "onDeviceLocale"), "automatic")
    }

    func testTextOutputLanguageMigratesLegacyLocaleValues() throws {
        let suiteName = "text-output-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("de-DE", forKey: "onDeviceLocale")
        XCTAssertEqual(ServerConfig(defaults: defaults).textOutputLanguage, .german)
        XCTAssertEqual(defaults.string(forKey: "onDeviceLocale"), "de")

        defaults.set("en-US", forKey: "onDeviceLocale")
        XCTAssertEqual(ServerConfig(defaults: defaults).textOutputLanguage, .english)
        XCTAssertEqual(defaults.string(forKey: "onDeviceLocale"), "en")
    }

    @MainActor
    func testRecordingStartSnapshotsTextLocaleForEngineAndContext() async throws {
        let suiteName = "recording-locale-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let config = ServerConfig(defaults: defaults)
        config.textOutputLanguage = .german
        let api = APIClient(config: config)
        let engine = LocaleCapturingLiveEngine()
        let coordinator = RecordingCoordinator(
            api: api,
            sync: SyncEngine(api: api),
            config: config,
            liveEngineFactory: { locale in
                engine.factoryLocaleIdentifier = locale.identifier
                return engine
            }
        )
        coordinator.audioSourceOverride = IdleAudioSource()

        await coordinator.start(engineChoice: .onDevice)
        let recordingID = try XCTUnwrap(coordinator.currentRecordingID)
        defer {
            try? FileManager.default.removeItem(
                at: StoreSupport.audioDirectory().appendingPathComponent("\(recordingID).m4a")
            )
        }

        config.textOutputLanguage = .english

        XCTAssertEqual(engine.factoryLocaleIdentifier, Locale(identifier: "de-DE").identifier)
        XCTAssertEqual(engine.contextLocaleIdentifier, Locale(identifier: "de-DE").identifier)

        await coordinator.stop()
    }

    func testSystemGeneratedOutputLanguageResolvesToSupportedDeviceLanguage() {
        XCTAssertEqual(
            GeneratedOutputLanguage.system.resolved(preferredLanguages: ["de-DE"]),
            "de"
        )
        XCTAssertEqual(
            GeneratedOutputLanguage.system.resolved(preferredLanguages: ["en-US"]),
            "en"
        )
        XCTAssertEqual(
            GeneratedOutputLanguage.system.resolved(preferredLanguages: ["fr-FR"]),
            "en"
        )
        XCTAssertEqual(
            GeneratedOutputLanguage.system.resolved(preferredLanguages: []),
            "en"
        )
    }

    func testExplicitGeneratedOutputLanguagePersists() throws {
        let suiteName = "generated-output-language-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let config = ServerConfig(defaults: defaults)
        XCTAssertEqual(config.generatedOutputLanguage, .system)
        config.generatedOutputLanguage = .german

        XCTAssertEqual(defaults.string(forKey: "generatedOutputLanguage"), "de")
        XCTAssertEqual(ServerConfig(defaults: defaults).generatedOutputLanguage, .german)
        XCTAssertEqual(
            GeneratedOutputLanguage.english.resolved(preferredLanguages: ["de-DE"]),
            "en"
        )
    }

    func testRecordingDTOOutputLanguageIsOptionalForLegacyResponses() throws {
        let modern = try JSONDecoder().decode(
            RecordingDTO.self,
            from: Data(
                #"{"id":"r1","title":"T","created_at":"2026-08-11T12:00:00Z","status":"ready","output_language":"de"}"#
                    .utf8
            )
        )
        let legacy = try JSONDecoder().decode(
            RecordingDTO.self,
            from: Data(
                #"{"id":"r2","title":"T","created_at":"2026-08-11T12:00:00Z","status":"ready"}"#.utf8
            )
        )

        XCTAssertEqual(modern.outputLanguage, "de")
        XCTAssertNil(legacy.outputLanguage)
    }

    func testServerConfigDefaultURL() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-\(UUID().uuidString)"))
        let config = ServerConfig(defaults: defaults)
        XCTAssertEqual(config.baseURL.absoluteString, "http://limitlesser.local:8420")
        XCTAssertEqual(config.wsURL(path: "/v1/events").scheme, "ws")
    }

    func testServerConfigNormalizesLooseInput() {
        XCTAssertEqual(
            ServerConfig.normalize("100.101.102.103")?.absoluteString,
            "http://100.101.102.103:8420"
        )
        XCTAssertEqual(
            ServerConfig.normalize(" mac.tail1234.ts.net ")?.absoluteString,
            "http://mac.tail1234.ts.net:8420"
        )
        XCTAssertEqual(
            ServerConfig.normalize("mac.tail1234.ts.net:9000")?.absoluteString,
            "http://mac.tail1234.ts.net:9000"
        )
        XCTAssertEqual(
            ServerConfig.normalize("http://mac.local:8420")?.absoluteString,
            "http://mac.local:8420"
        )
        // https keeps its implicit 443 — e.g. Tailscale Serve.
        XCTAssertEqual(
            ServerConfig.normalize("https://mac.tail1234.ts.net")?.absoluteString,
            "https://mac.tail1234.ts.net"
        )
        XCTAssertNil(ServerConfig.normalize(""))
        XCTAssertNil(ServerConfig.normalize("   "))
        XCTAssertNil(ServerConfig.normalize("not a url"))
    }

    func testTimelineSpeakersDecodeAndResolveNames() throws {
        let json = """
        {
          "recording": {"id": "r1", "title": "T", "created_at": "2026-08-08T12:00:00", "status": "ready"},
          "stages": [], "topics": [], "blocks": {}, "live_segments": [], "merged_segments": [],
          "speakers": [
            {"label": "SPEAKER_01", "speaker_id": "sp-1", "name": "Alex",
             "similarity": 0.87, "duration_s": 12.5},
            {"label": "SPEAKER_02", "speaker_id": null, "name": null,
             "similarity": null, "duration_s": 3.0}
          ]
        }
        """
        let timeline = try JSONDecoder().decode(TimelineDTO.self, from: Data(json.utf8))
        let model = TimelineModel(timeline: timeline)
        XCTAssertEqual(model.speakerLabel("SPEAKER_01"), "Alex")
        XCTAssertEqual(model.speakerLabel("SPEAKER_02"), "Speaker 2")
        XCTAssertEqual(timeline.speakers?.first?.similarity, 0.87)
        // Named voice gets a stable label color; unnamed stays colorless.
        XCTAssertEqual(model.speakerHex("SPEAKER_01"), SpeakerPalette.defaultHex(for: "sp-1"))
        XCTAssertNil(model.speakerHex("SPEAKER_02"))
    }

    func testSpeakerPaletteDeterministicAndHexParsing() {
        XCTAssertEqual(SpeakerPalette.defaultHex(for: "sp-abc"), SpeakerPalette.defaultHex(for: "sp-abc"))
        XCTAssertTrue(SpeakerPalette.hexes.contains(SpeakerPalette.defaultHex(for: "sp-abc")))
        XCTAssertNotNil(Color(hexString: "#3D9FE8"))
        XCTAssertNotNil(Color(hexString: "3D9FE8"))
        XCTAssertNil(Color(hexString: "blue"))
        XCTAssertNil(SpeakerPalette.color(explicit: nil, speakerID: nil))
        XCTAssertNotNil(SpeakerPalette.color(explicit: "#E4573D", speakerID: nil))
    }

    func testTimelineOverviewAndSemanticSearchDecode() throws {
        let timelineJSON = """
        {
          "recording": {"id": "r1", "title": "T", "created_at": "2026-08-08T12:00:00", "status": "ready"},
          "stages": [], "topics": [], "blocks": {}, "live_segments": [], "merged_segments": [],
          "overview": {"summary": "Worum es ging.", "highlights": ["Punkt eins", "Punkt zwei"]}
        }
        """
        let timeline = try JSONDecoder().decode(TimelineDTO.self, from: Data(timelineJSON.utf8))
        XCTAssertEqual(timeline.overview?.summary, "Worum es ging.")
        XCTAssertEqual(timeline.overview?.highlights.count, 2)

        let groupJSON = """
        {
          "recording": {"id": "r1", "title": "T", "created_at": "2026-08-08T12:00:00", "status": "ready"},
          "title_match": false, "chapters": [], "semantic": true, "score": 0.62,
          "snippet": "Worum es ging."
        }
        """
        let group = try JSONDecoder().decode(SearchGroupDTO.self, from: Data(groupJSON.utf8))
        XCTAssertEqual(group.semantic, true)
        XCTAssertEqual(group.snippet, "Worum es ging.")
    }

    func testHighlightsDecodeAndResolve() throws {
        let json = """
        {
          "recording": {"id": "r1", "title": "T", "created_at": "2026-08-08T12:00:00", "status": "ready"},
          "stages": [], "topics": [], "blocks": {}, "live_segments": [],
          "merged_segments": [
            {"id": "ms-0", "t0": 0.0, "t1": 9.0, "speaker": "SPEAKER_01", "text": "Erste Zeile"},
            {"id": "ms-1", "t0": 9.0, "t1": 20.0, "speaker": "SPEAKER_01", "text": "Zweite Zeile"}
          ],
          "highlights": [{"id": "hl-1", "t": 12.5}]
        }
        """
        let timeline = try JSONDecoder().decode(TimelineDTO.self, from: Data(json.utf8))
        let model = TimelineModel(timeline: timeline)
        XCTAssertTrue(model.hasHighlight(between: 9.0, and: 20.0))
        XCTAssertFalse(model.hasHighlight(between: 0.0, and: 9.0))
        let items = model.highlightItems
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.lineText, "Zweite Zeile")
    }

    func testVoiceSamplesSpreadAcrossRecording() throws {
        let segments = (0 ..< 12).map { index -> String in
            let isLong = index == 3 || index == 7 || index == 11
            let t0 = Double(index) * 10
            let t1 = t0 + (isLong ? 8.0 : 2.0)
            let speaker = index % 2 == 0 ? "SPEAKER_01" : "SPEAKER_02"
            return """
            {"id": "ms-\(index)", "t0": \(t0), "t1": \(t1), \
            "speaker": "\(speaker)", "text": "Zeile \(index)"}
            """
        }.joined(separator: ",")
        let json = """
        {
          "recording": {"id": "r1", "title": "T", "created_at": "2026-08-08T12:00:00",
                        "status": "ready", "duration_s": 120.0},
          "stages": [], "topics": [], "blocks": {}, "live_segments": [],
          "merged_segments": [\(segments)]
        }
        """
        let timeline = try JSONDecoder().decode(TimelineDTO.self, from: Data(json.utf8))
        let model = TimelineModel(timeline: timeline)

        let samples = model.voiceSamples(for: "SPEAKER_02")
        XCTAssertEqual(samples.count, 3)
        XCTAssertTrue(samples.allSatisfy { $0.speaker == "SPEAKER_02" })
        // One per third of the recording, longest utterance wins, ordered.
        XCTAssertEqual(samples.map(\.id), ["ms-3", "ms-7", "ms-11"])
        XCTAssertTrue(model.voiceSamples(for: "SPEAKER_99").isEmpty)
    }

    func testServerConfigMigratesLegacySingleURL() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-\(UUID().uuidString)"))
        defaults.set("http://old.local:8420", forKey: "serverBaseURL")
        let config = ServerConfig(defaults: defaults)
        XCTAssertEqual(config.serverURLStrings, ["http://old.local:8420"])
        XCTAssertEqual(config.baseURL.absoluteString, "http://old.local:8420")
    }

    func testServerConfigFallbackOrderingAndActivation() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test-\(UUID().uuidString)"))
        let config = ServerConfig(defaults: defaults)
        try config.setPrimary(XCTUnwrap(URL(string: "http://lan.local:8420")))
        try config.addFallback(XCTUnwrap(URL(string: "http://mac.tail1234.ts.net:8420")))
        try config.addFallback(XCTUnwrap(URL(string: "http://mac.tail1234.ts.net:8420"))) // duplicate ignored
        XCTAssertEqual(config.serverURLStrings.count, 2)

        config.activeServerIndex = 1
        XCTAssertEqual(config.baseURL.host, "mac.tail1234.ts.net")
        XCTAssertEqual(config.wsURL(path: "/v1/events").host, "mac.tail1234.ts.net")

        // Changing the primary keeps fallbacks and returns to slot 0.
        try config.setPrimary(XCTUnwrap(URL(string: "http://new-lan.local:8420")))
        XCTAssertEqual(config.activeServerIndex, 0)
        XCTAssertEqual(
            config.serverURLStrings,
            ["http://new-lan.local:8420", "http://mac.tail1234.ts.net:8420"]
        )

        // The ordered list persists across launches.
        let reloaded = ServerConfig(defaults: defaults)
        XCTAssertEqual(reloaded.serverURLStrings, config.serverURLStrings)

        // Removing the active fallback falls back to the primary; the last
        // remaining server can never be removed.
        reloaded.activeServerIndex = 1
        reloaded.removeServer(at: 1)
        XCTAssertEqual(reloaded.activeServerIndex, 0)
        reloaded.removeServer(at: 0)
        XCTAssertEqual(reloaded.serverURLStrings, ["http://new-lan.local:8420"])
    }
}

private final class IdleAudioSource: AudioSource {
    let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48000,
        channels: 1,
        interleaved: false
    )!

    func prepare() throws {}

    func start(
        bufferHandler _: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws {}

    func stop() {}
}

private final class LocaleCapturingLiveEngine: LiveTranscriptionEngine, @unchecked Sendable {
    let results: AsyncStream<LiveSegmentDTO> = AsyncStream { continuation in
        continuation.finish()
    }

    var factoryLocaleIdentifier: String?
    private(set) var contextLocaleIdentifier: String?

    func start(context: LiveContext) async throws {
        contextLocaleIdentifier = context.locale.identifier
    }

    func stop() async {}
}

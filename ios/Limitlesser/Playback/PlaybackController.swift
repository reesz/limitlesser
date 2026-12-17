import AVFoundation
import Foundation
import Observation

/// Streams a recording from the Mac (AVPlayer issues HTTP range requests, so
/// multi-hour audio is never fully downloaded) and drives playback state for
/// the session player bar and chapter highlighting.
@Observable @MainActor
final class PlaybackController {
    enum State: Equatable {
        case idle
        case playing
        case paused
    }

    private(set) var state: State = .idle
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    /// Position under the user's finger while scrubbing (nil otherwise) —
    /// drives live chapter highlighting before the seek is committed.
    var previewTime: Double?

    /// The time the timeline should highlight right now.
    var highlightTime: Double? {
        if let previewTime {
            return previewTime
        }
        return state == .idle ? nil : currentTime
    }

    var rate: Double = 1.0 {
        didSet {
            if state == .playing {
                player?.rate = Float(rate)
            }
        }
    }

    static let availableRates: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    /// In-flight voice-sample snippet (speaker naming): playback auto-pauses
    /// at `snippetEndAt`. Any manual transport action cancels the bound.
    private(set) var snippetID: String?
    private var snippetEndAt: Double?

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var url: URL?
    /// Bumped on stop/teardown so late-arriving observer ticks (already queued
    /// on the main actor) can't resurrect stale positions after a reset.
    private var generation = 0

    func configure(url: URL, durationHint: Double?) {
        if self.url != url {
            teardown()
            self.url = url
        }
        if let durationHint, duration == 0 {
            duration = durationHint
        }
    }

    /// Play a bounded excerpt (e.g. a voice sample of one speaker); calling
    /// again with the same id while playing toggles it off.
    func playSnippet(id: String, from t0: Double, to t1: Double) {
        if snippetID == id, state == .playing {
            stopSnippet()
            return
        }
        playFrom(t0)
        snippetID = id
        snippetEndAt = t1
    }

    func stopSnippet() {
        guard snippetID != nil else { return }
        snippetID = nil
        snippetEndAt = nil
        if state == .playing {
            player?.pause()
            state = .paused
        }
    }

    private func clearSnippetBound() {
        snippetID = nil
        snippetEndAt = nil
    }

    func playPause() {
        clearSnippetBound()
        switch state {
        case .playing:
            player?.pause()
            state = .paused
        case .paused:
            if duration > 0, currentTime >= duration {
                seek(to: 0)
            }
            player?.rate = Float(rate)
            state = .playing
        case .idle:
            startPlayer(at: currentTime)
        }
    }

    func stop() {
        // Reset the UI state first and synchronously — teardown work that can
        // block (audio-session deactivation) happens off the main thread.
        teardown()
        currentTime = 0
        previewTime = nil
        state = .idle
    }

    func skip(_ delta: Double) {
        seek(to: currentTime + delta)
    }

    func seek(to time: Double) {
        clearSnippetBound()
        let target = min(max(0, time), duration > 0 ? duration : .greatestFiniteMagnitude)
        currentTime = target
        guard let player else { return }
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .init(seconds: 0.5, preferredTimescale: 600),
            toleranceAfter: .init(seconds: 0.5, preferredTimescale: 600)
        )
    }

    func playFrom(_ time: Double) {
        if player == nil {
            startPlayer(at: time)
        } else {
            seek(to: time)
            if state != .playing {
                player?.rate = Float(rate)
                state = .playing
            }
        }
    }

    // MARK: - Internals

    /// AVPlayer doesn't route through URLSession, so it never picks up
    /// `URLRequest.authorize()` — the account key has to ride along as an
    /// HTTP header option instead. Range-request streaming/scrubbing still
    /// works through this path. Only attach it for http(s) server URLs.
    private func makeAsset(for url: URL) -> AVURLAsset {
        guard let scheme = url.scheme, scheme == "http" || scheme == "https" else {
            return AVURLAsset(url: url)
        }
        return AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": "Bearer \(AccountKey.token)"]]
        )
    }

    private func startPlayer(at time: Double) {
        guard let url else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)

        let item = AVPlayerItem(asset: makeAsset(for: url))
        let player = AVPlayer(playerItem: item)
        self.player = player

        generation += 1
        let startedGeneration = generation
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, generation == startedGeneration else { return }
                currentTime = time.seconds
                if let snippetEnd = snippetEndAt, currentTime >= snippetEnd, state == .playing {
                    self.player?.pause()
                    state = .paused
                    snippetID = nil
                    snippetEndAt = nil
                }
                if let itemDuration = self.player?.currentItem?.duration.seconds,
                   itemDuration.isFinite, itemDuration > 0 {
                    duration = itemDuration
                }
                if let item = self.player?.currentItem, item.currentTime() >= item.duration,
                   state == .playing {
                    state = .paused
                }
            }
        }

        if time > 0 {
            seek(to: time)
        }
        player.rate = Float(rate)
        state = .playing
    }

    private func teardown() {
        generation += 1
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player?.pause()
        player = nil
        // setActive(false) can block for hundreds of ms — never on the main thread.
        Task.detached(priority: .utility) {
            try? AVAudioSession.sharedInstance().setActive(
                false, options: .notifyOthersOnDeactivation
            )
        }
    }
}

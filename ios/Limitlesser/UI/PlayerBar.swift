import SwiftUI

/// Floating liquid-glass playback bar for a recording session: title, scrubber,
/// transport controls, ±10 s jumps and playback speed.
struct PlayerBar: View {
    @Environment(\.locale) private var locale
    let playback: PlaybackController
    let title: String
    @State private var scrubValue: Double = 0
    @State private var isScrubbing = false

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
            scrubber
            HStack(spacing: 12) {
                controlButton("gobackward.10", label: "Back 10 seconds") {
                    playback.skip(-10)
                }
                controlButton(
                    playback.state == .playing ? "pause.fill" : "play.fill",
                    label: playback.state == .playing ? "Pause" : "Play",
                    prominent: true
                ) {
                    playback.playPause()
                }
                controlButton("goforward.10", label: "Forward 10 seconds") {
                    playback.skip(10)
                }
                controlButton("stop.fill", label: "Stop", disabled: playback.state == .idle) {
                    playback.stop()
                }
                speedMenu
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26))
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    // MARK: - Controls

    private func controlButton(
        _ systemImage: String,
        label: LocalizedStringKey,
        prominent: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(prominent ? .title2 : .body)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(
                    prominent ? AnyShapeStyle(.tint.opacity(0.22)) : AnyShapeStyle(.fill.tertiary),
                    in: RoundedRectangle(cornerRadius: 14)
                )
                .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .accessibilityLabel(Text(label))
    }

    private var speedMenu: some View {
        Menu {
            ForEach(PlaybackController.availableRates, id: \.self) { rate in
                Button {
                    playback.rate = rate
                } label: {
                    if rate == playback.rate {
                        Label(rateLabel(rate), systemImage: "checkmark")
                    } else {
                        Text(rateLabel(rate))
                    }
                }
            }
        } label: {
            Text(rateLabel(playback.rate))
                .font(.footnote.weight(.semibold).monospacedDigit())
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 14))
                .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .accessibilityLabel("Playback speed")
    }

    private var scrubber: some View {
        HStack(spacing: 8) {
            Text(TimelineModel.timeText(isScrubbing ? scrubValue : playback.currentTime))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: {
                        isScrubbing ? scrubValue : min(playback.currentTime, max(playback.duration, 1))
                    },
                    set: {
                        scrubValue = $0
                        // Live-highlight the chapter under the finger while dragging.
                        if isScrubbing {
                            playback.previewTime = $0
                        }
                    }
                ),
                in: 0 ... max(playback.duration, 1)
            ) { editing in
                isScrubbing = editing
                if editing {
                    playback.previewTime = scrubValue
                } else {
                    playback.previewTime = nil
                    // Seek only — playback keeps whatever state it had
                    // (playing stays playing, paused stays paused, idle stays idle).
                    playback.seek(to: scrubValue)
                }
            }
            .disabled(playback.duration == 0)
            Text(TimelineModel.timeText(playback.duration))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func rateLabel(_ rate: Double) -> String {
        if rate == rate.rounded() {
            return "\(Int(rate))×"
        }
        return rate.formatted(
            .number.precision(.significantDigits(1 ... 2)).locale(locale)
        ) + "×"
    }
}

import SwiftUI

/// Slim player docked at the bottom (Voice Memos style): scrubber with chapter ticks, times,
/// −15 / play / +15, speed.
struct PlayerBar: View {
    let player: PlayerModel
    var fallbackDuration: Double = 0
    var chapters: [Chapter] = []
    @State private var scrubbing: Double?

    private var duration: Double { player.duration > 0 ? player.duration : fallbackDuration }
    private var position: Double { scrubbing ?? player.current }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                GeometryReader { geo in
                    ForEach(chapters, id: \.self) { ch in
                        if let s = Transcript.seconds(ch.time), duration > 0, s > 0 {
                            Rectangle().fill(Color.secondary.opacity(0.45)).frame(width: 1.5, height: 8)
                                .position(x: geo.size.width * s / duration, y: geo.size.height / 2)
                        }
                    }
                }
                .allowsHitTesting(false)
                Slider(value: .init(get: { position }, set: { scrubbing = $0 }), in: 0...max(duration, 1)) { editing in
                    if !editing, let s = scrubbing { player.seek(s); scrubbing = nil }
                }
                .controlSize(.mini)
                .accessibilityLabel("Position")
                .accessibilityValue(Format.clock(position))
            }
            .frame(height: 20)
            HStack {
                Text(Format.clock(position))
                Spacer()
                Text("−" + Format.clock(max(0, duration - position)))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

            HStack {
                Menu {
                    Picker("Tempo", selection: Binding(get: { Double(player.rate) }, set: { player.rate = Float($0) })) {
                        ForEach([1.0, 1.25, 1.5, 2.0], id: \.self) { r in Text(r == 1 ? "Normal" : "\(r.formatted())×").tag(r) }
                    }
                } label: {
                    Text(player.rate == 1 ? "1×" : "\(Double(player.rate).formatted())×")
                        .font(.subheadline.monospacedDigit()).frame(width: 44, alignment: .leading)
                }
                .foregroundStyle(.secondary)
                .accessibilityLabel("Wiedergabetempo")
                Spacer()
                Button { player.skip(-15) } label: { Image(systemName: "gobackward.15").font(.title2) }
                    .accessibilityLabel("15 Sekunden zurück")
                Spacer().frame(width: 36)
                Button { player.toggle() } label: {
                    ZStack {
                        if player.loading { ProgressView() }
                        else {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 30))
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .frame(width: 44, height: 44)
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Abspielen")
                Spacer().frame(width: 36)
                Button { player.skip(15) } label: { Image(systemName: "goforward.15").font(.title2) }
                    .accessibilityLabel("15 Sekunden vor")
                Spacer()
                Color.clear.frame(width: 44, height: 1)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.primary)
            if let error = player.error {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

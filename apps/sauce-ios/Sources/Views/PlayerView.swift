import SwiftUI

struct PlayerView: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var clock: PlaybackClock
    @State private var showLyrics = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ScreenHeading(title: "Player")
                if let track = store.current, let snapshot = clock.snapshot {
                    Artwork(image: store.cover, radius: 26)
                        .shadow(color: .black.opacity(0.55), radius: 18, y: 12)
                        .frame(maxWidth: 350)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity)
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.displayTitle).font(.title2.bold()).tracking(-0.5).lineLimit(2)
                            Text(track.displayArtist).foregroundStyle(Ink.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { showLyrics = true } label: {
                            Image(systemName: "quote.bubble").font(.title3)
                                .frame(width: 46, height: 46).obsidianPanel(radius: 14)
                        }
                        .accessibilityLabel("Lyrics")
                    }
                    if let newer = store.assets.first(where: { $0.sauceId == track.sauceId }),
                       newer.version > track.version || newer.blake3Hash != track.blake3Hash {
                        Button("Play updated track · v\(newer.version)") { store.select(newer) }
                            .buttonStyle(ActionStyle())
                    }
                    Scrubber(snapshot: snapshot)
                        .id(track.blake3Hash)
                    Transport()
                    LiveMix(state: snapshot)
                } else {
                    ContentUnavailableView {
                        Label("Ready to play", systemImage: "waveform")
                    } description: {
                        Text("Choose a song or beat from your library.")
                    } actions: {
                        Button("Open Library") { store.tab = .library }
                            .buttonStyle(ActionStyle(light: true))
                    }
                    .padding(.top, 120)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 28)
        }
        .background(Ink.canvas)
        .sheet(isPresented: $showLyrics) {
            LyricsSheet()
                .presentationDetents([.large])
                .presentationBackground(.ultraThinMaterial)
                .presentationDragIndicator(.visible)
        }
    }
}

private struct Scrubber: View {
    @EnvironmentObject private var store: SauceAppStore
    @State private var preview: Double?
    let snapshot: FfiPlaybackSnapshot

    var body: some View {
        let duration = snapshot.durationSecs
        let position = preview ?? snapshot.positionSecs
        VStack(spacing: 0) {
            Slider(value: Binding(get: { min(position, duration) }, set: { preview = $0 }),
                   in: 0...max(duration, 0.01), onEditingChanged: { editing in
                if !editing, let target = preview {
                    store.send(.seek(target))
                    preview = nil
                }
            })
            .accessibilityLabel("Playback position")
            .disabled(duration <= 0)
            HStack {
                Text(playbackTime(position))
                Spacer()
                Text(playbackTime(duration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
        }
    }
}

private struct Transport: View {
    @EnvironmentObject private var store: SauceAppStore

    var body: some View {
        HStack(spacing: 40) {
            Button { store.send(.previous) } label: {
                Image(systemName: "backward.fill").frame(width: 48, height: 48)
            }.accessibilityLabel("Previous track")
            Button { store.send(.toggle) } label: {
                Image(systemName: store.playing ? "pause.fill" : "play.fill")
                    .offset(x: store.playing ? 0 : 2)
                    .frame(width: 72, height: 72).foregroundStyle(Ink.canvas)
                    .background(Ink.primary, in: Circle())
            }.accessibilityLabel(store.playing ? "Pause" : "Play")
            Button { store.send(.next) } label: {
                Image(systemName: "forward.fill").frame(width: 48, height: 48)
            }.accessibilityLabel("Next track")
        }
        .font(.title2.bold()).buttonStyle(.plain)
        .disabled(store.loadingID != nil)
        .frame(maxWidth: .infinity).padding(.bottom, 8)
    }
}

private struct LiveMix: View {
    @EnvironmentObject private var store: SauceAppStore
    let state: FfiPlaybackSnapshot

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Live mix").font(.headline)
                VStack(spacing: 3) {
                    meter(state.masterPeakL)
                    meter(state.masterPeakR)
                }.frame(width: 54)
                Spacer()
                Button("Reset") { store.resetMix() }.font(.subheadline.weight(.medium))
            }
            Divider()
            Toggle("DSP", isOn: Binding(get: { state.dsp.enabled }, set: { enabled in
                store.editDSP { $0.enabled = enabled }
            }))
            Group {
                ControlSlider("Bass · 60 Hz", state.dsp.eqGainsDb[0], -12...12, "%+.1f dB") { value in
                    store.editDSP { $0.eqGainsDb[0] = value }
                }
                ControlSlider("Treble · 12 kHz", state.dsp.eqGainsDb[4], -12...12, "%+.1f dB") { value in
                    store.editDSP { $0.eqGainsDb[4] = value }
                }
                ControlSlider("Reverb", state.dsp.reverbMix * 100, 0...100, "%.0f%%") { value in
                    store.editDSP { $0.reverbMix = value / 100 }
                }
            }.disabled(!state.dsp.enabled)
            Divider()
            Toggle("Vinyl Link", isOn: Binding(get: { state.timePitch.vinylLink }, set: { linked in
                store.editSpeed { $0.vinylLink = linked }
            }))
            ControlSlider("Tempo", state.timePitch.tempo, 0.5...2, "%.2f×") { value in
                store.editSpeed { $0.tempo = value }
            }
            ControlSlider("Pitch", state.timePitch.pitchSemitones, -12...12, "%+.1f ST") { value in
                store.editSpeed { $0.pitchSemitones = value }
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(18).obsidianPanel()
    }

    private func meter(_ peak: Float) -> some View {
        GeometryReader { proxy in
            Capsule().fill(Ink.stroke)
            Capsule().fill(Ink.primary)
                .frame(width: proxy.size.width * CGFloat(min(1, max(0, peak))))
        }
        .frame(height: 3).accessibilityHidden(true)
    }
}

private struct ControlSlider: View {
    let label: String
    let value: Float
    let limits: ClosedRange<Float>
    let format: String
    let change: (Float) -> Void

    init(_ label: String, _ value: Float, _ limits: ClosedRange<Float>, _ format: String,
         change: @escaping (Float) -> Void) {
        self.label = label
        self.value = value
        self.limits = limits
        self.format = format
        self.change = change
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text(label)
                Spacer()
                Text(String(format: format, Double(value))).monospacedDigit().foregroundStyle(Ink.secondary)
            }
            Slider(value: Binding(get: { value }, set: change), in: limits)
                .accessibilityLabel(label)
        }
    }
}

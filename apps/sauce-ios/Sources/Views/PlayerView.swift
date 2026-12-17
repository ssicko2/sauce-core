import SwiftUI
import UIKit

struct PlayerView: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var clock: PlaybackClock
    @Environment(\.signature) private var signature
    @State private var showLyrics = false
    @State private var showDSP = false

    var body: some View {
        ZStack {
            Ink.canvas.ignoresSafeArea()
            if let track = store.current, let state = clock.snapshot {
                GeometryReader { proxy in
                    let compact = proxy.size.height < 705
                    let controls: CGFloat = compact ? 344 : 382
                    let side = max(200, min(proxy.size.width - 56, proxy.size.height - controls, 460))
                    ScrollView {
                        VStack(spacing: 0) {
                            header(track)
                            Spacer(minLength: compact ? 12 : 20)
                            Artwork(image: store.cover, radius: 18)
                                .frame(width: side, height: side)
                                .shadow(color: .black.opacity(0.42), radius: 24, y: 16)
                                .background { EdgeBacklight(image: store.cover, palette: store.palette) }
                                .animation(.easeInOut(duration: 0.6), value: store.cover.map { ObjectIdentifier($0) })
                                .contentShape(Rectangle())
                                .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
                                    if drag.translation.height < -46 && abs(drag.translation.width) < -drag.translation.height {
                                        showLyrics = true
                                    }
                                })
                            Spacer(minLength: compact ? 14 : 28)
                            trackInfo(track)
                            Scrubber(snapshot: state).id(track.sauceId).padding(.top, 8)
                            Transport().padding(.vertical, compact ? 8 : 16)
                            Button { showLyrics = true } label: {
                                Label("LYRICS", systemImage: "quote.bubble.fill")
                                    .font(.system(size: 12, weight: .bold)).tracking(1.4)
                                    .padding(.horizontal, 22).frame(height: 44)
                                    .background(.thinMaterial, in: Capsule())
                                    .overlay(Capsule().strokeBorder(signature.accent.opacity(0.28)))
                            }.buttonStyle(.plain)
                        }
                        .padding(.horizontal, 24).padding(.vertical, 12)
                        .frame(minHeight: proxy.size.height)
                    }
                    .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
                }
                .allowsHitTesting(!showLyrics)
                .accessibilityHidden(showLyrics)
                if showLyrics {
                    LyricsOverlayView(isPresented: $showLyrics)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            } else {
                ContentUnavailableView {
                    Label("Ready to play", systemImage: "waveform")
                } description: {
                    Text("Choose a song or beat from your library.")
                } actions: {
                    Button("Open Library") { store.tab = .library }.buttonStyle(ActionStyle(light: true))
                }
            }
        }
        .animation(.easeInOut(duration: 0.32), value: showLyrics)
        .onChange(of: store.tab) { _, tab in if tab != .player { showLyrics = false } }
        .sheet(isPresented: $showDSP) {
            ScrollView {
                if let state = clock.snapshot { LiveMix(state: state).padding(20).padding(.top, 12) }
            }
            .background(Ink.canvas)
            .presentationDetents([.fraction(0.82), .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func header(_ track: FfiSauceAsset) -> some View {
        HStack(spacing: 8) {
            Text("sauce.").font(.system(size: 25, weight: .black, design: .rounded).italic()).tracking(-1.3)
            Spacer()
            Button { store.openEditor(track) } label: { Label("Edit Track", systemImage: "pencil") }
            Button { showDSP = true } label: { Label("DSP", systemImage: "slider.horizontal.3") }
        }
        .buttonStyle(SmallPill())
    }

    private func trackInfo(_ track: FfiSauceAsset) -> some View {
        let details = [track.displayArtist, track.album, track.formatLabel].filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 7) {
            Text(track.displayTitle).font(.system(size: 32, weight: .heavy))
                .tracking(-1.15).lineLimit(2).minimumScaleFactor(0.78)
            Text(details.joined(separator: "  •  ").uppercased())
                .smallLabel().lineLimit(2)
            if let newer = store.assets.first(where: { $0.sauceId == track.sauceId }),
               newer.version > track.version || newer.blake3Hash != track.blake3Hash {
                Button("Play updated track · v\(newer.version)") { store.select(newer) }
                    .buttonStyle(SmallPill())
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SmallPill: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.bold)).lineLimit(1).minimumScaleFactor(0.75)
            .padding(.horizontal, 13).frame(minHeight: 38)
            .background(Ink.recessed.opacity(configuration.isPressed ? 0.5 : 1), in: Capsule())
            .contentShape(Capsule())
    }
}

private struct EdgeBacklight: View {
    let image: UIImage?
    let palette: CoverPalette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        let identity = image.map { ObjectIdentifier($0) }
        return ZStack {
            GeometryReader { proxy in
                let radius = proxy.size.width * 0.42
                ZStack {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill().clipped()
                            .scaleEffect(0.84).blur(radius: 42).opacity(0.48)
                    }
                    glow(palette.top, at: UnitPoint(x: 0.50, y: 0.17), radius: radius)
                    glow(palette.right, at: UnitPoint(x: 0.83, y: 0.50), radius: radius)
                    glow(palette.bottom, at: UnitPoint(x: 0.50, y: 0.83), radius: radius)
                    glow(palette.left, at: UnitPoint(x: 0.17, y: 0.50), radius: radius)
                }
                .compositingGroup()
                .blur(radius: 22)
                .opacity(image == nil ? 0.14 : (scheme == .dark ? 0.76 : 0.48))
            }
            .scaleEffect(1.52)
            .id(identity)
            .transition(.opacity)
        }
        .animation(reducedMotion ? nil : .easeInOut(duration: 0.6), value: identity)
        .allowsHitTesting(false)
    }

    private func glow(_ color: Color, at point: UnitPoint, radius: CGFloat) -> some View {
        RadialGradient(colors: [color, color.opacity(0.35), color.opacity(0)],
                       center: point, startRadius: 0, endRadius: radius)
    }
}

private struct Scrubber: View {
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature
    @State private var preview: Double?
    let snapshot: FfiPlaybackSnapshot

    var body: some View {
        let duration = max(0.01, snapshot.durationSecs)
        let position = min(duration, max(0, preview ?? snapshot.positionSecs))
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let offset = width * CGFloat(position / duration)
                ZStack(alignment: .leading) {
                    Capsule().fill(Ink.secondary.opacity(0.28))
                    Capsule().fill(signature.accent).frame(width: offset)
                    Circle().fill(signature.accent).frame(width: 12, height: 12).offset(x: offset - 6)
                }
                .frame(height: preview == nil ? 4 : 7)
                .frame(height: 34)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { preview = duration * Double(min(1, max(0, $0.location.x / width))) }
                    .onEnded { drag in
                        let target = duration * Double(min(1, max(0, drag.location.x / width)))
                        store.send(.seek(target))
                        preview = nil
                    })
            }.frame(height: 34)
            HStack {
                Text(playbackTime(position))
                Spacer()
                Text("−" + playbackTime(duration - position))
            }.font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
        }
        .transaction { $0.animation = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue(playbackTime(position))
        .accessibilityAdjustableAction { direction in
            store.send(.seek(max(0, min(duration, position + (direction == .increment ? 10 : -10)))))
        }
    }
}

private struct Transport: View {
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature

    var body: some View {
        HStack(spacing: 0) {
            Button { store.toggleShuffle() } label: {
                Image(systemName: "shuffle").frame(width: 42, height: 44)
                    .foregroundStyle(store.shuffle ? signature.accent : Ink.secondary)
                    .background(store.shuffle ? signature.accent.opacity(0.12) : .clear, in: Circle())
            }.accessibilityLabel(store.shuffle ? "Disable shuffle" : "Enable shuffle")
            Spacer()
            Button { store.send(.previous) } label: {
                Image(systemName: "backward.fill").font(.title2).frame(width: 46, height: 48)
            }.accessibilityLabel("Previous track")
            Spacer()
            Button { store.send(.toggle) } label: {
                Image(systemName: store.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .bold))
                    .offset(x: store.playing ? 0 : 2)
                    .frame(width: 76, height: 76).foregroundStyle(signature.onAccentText)
                    .background(signature.accent, in: Circle())
                    .shadow(color: signature.accent.opacity(0.19), radius: 12, y: 6)
            }.accessibilityLabel(store.playing ? "Pause" : "Play")
            Spacer()
            Button { store.send(.next) } label: {
                Image(systemName: "forward.fill").font(.title2).frame(width: 46, height: 48)
            }.accessibilityLabel("Next track")
            Spacer()
            Button { store.repeatOne.toggle() } label: {
                Image(systemName: store.repeatOne ? "repeat.1" : "repeat").frame(width: 42, height: 44)
                    .foregroundStyle(store.repeatOne ? signature.accent : Ink.secondary)
                    .background(store.repeatOne ? signature.accent.opacity(0.12) : .clear, in: Circle())
            }.accessibilityLabel(store.repeatOne ? "Disable repeat one" : "Repeat one")
        }
        .font(.body.bold()).buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: store.shuffle)
        .sensoryFeedback(.selection, trigger: store.repeatOne)
        .sensoryFeedback(.impact(weight: .light), trigger: store.playing)
        .disabled(store.loadingID != nil)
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

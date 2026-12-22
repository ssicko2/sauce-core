import SwiftUI

struct MixStudioView: View {
    let track: FfiSauceAsset
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var clock: PlaybackClock
    @Environment(\.signature) private var signature
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        GeometryReader { bounds in
            if let state = clock.snapshot {
                Group {
                    if sizeClass == .regular {
                        studio(state, size: bounds.size)
                    } else {
                        ScrollView {
                            VStack(spacing: 16) {
                                modeControls
                                compactDeck
                                effects(state)
                                WaveformTimelineView(track: track, snapshot: state)
                                rack(state)
                            }
                            .padding(.horizontal, 16).padding(.bottom, 28).padding(.top, 12)
                        }.scrollIndicators(.hidden)
                    }
                }
                .disabled(store.loadingID != nil)
                .id(track.sauceId)
            }
        }
        .clipped()
    }

    private func studio(_ state: FfiPlaybackSnapshot, size: CGSize) -> some View {
        let inset: CGFloat = size.width < 720 ? 12 : 20
        let available = max(0, size.width - 3 * inset)
        let deckWidth = max(250, available * 0.42)
        let record = min(deckWidth - 12, max(188, size.height - 580), 360)
        return HStack(alignment: .top, spacing: inset) {
            ScrollView {
                VStack(spacing: 14) {
                    modeControls
                    VinylDiscView().frame(width: record, height: record)
                        .background { EdgeBacklight() }
                    VStack(spacing: 4) {
                        Text(track.displayTitle).font(.title3.bold()).lineLimit(1)
                        Text(track.displayArtist).font(.subheadline).foregroundStyle(Ink.secondary).lineLimit(1)
                    }
                    Transport(condensed: true)
                    WaveformTimelineView(track: track, snapshot: state)
                }.padding(.vertical, 16)
            }
            .frame(width: deckWidth)
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            ScrollView {
                VStack(spacing: 16) {
                    effects(state)
                    rack(state)
                }.padding(.top, 16).padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, inset)
    }

    @ViewBuilder private func rack(_ state: FfiPlaybackSnapshot) -> some View {
        EqCurveView(gains: state.dsp.eqGainsDb, rate: store.outputRate)
        RotaryRack(snapshot: state)
        SpeedControls(params: state.timePitch)
        StemsMixerView(snapshot: state)
        exportButton
    }

    private var modeControls: some View {
        HStack(spacing: 12) {
            Button { store.mixMode = false } label: {
                HStack {
                    Circle().fill(signature.onAccentText).frame(width: 6, height: 6)
                        .shadow(color: signature.onAccentText, radius: 4)
                    Text("MIX MODE")
                }
            }.buttonStyle(StagePill(active: true))
            Button { store.mixMode = false } label: { Label("EXIT MIX", systemImage: "xmark") }
                .buttonStyle(StagePill())
        }
    }

    private var compactDeck: some View {
        HStack(spacing: 20) {
            VinylDiscView().frame(width: 126, height: 126)
                .background { EdgeBacklight() }
            VStack(alignment: .leading, spacing: 6) {
                Text(track.displayTitle).font(.title3.bold()).lineLimit(2)
                Text(track.displayArtist).font(.subheadline).foregroundStyle(Ink.secondary).lineLimit(1)
                HStack(spacing: 12) {
                    Button { store.send(.toggle) } label: {
                        Image(systemName: store.playing ? "pause.fill" : "play.fill")
                            .frame(width: 46, height: 46).foregroundStyle(signature.onAccentText)
                            .background(signature.accent, in: Circle())
                    }.accessibilityLabel(store.playing ? "Pause" : "Play")
                    Button { store.send(.next) } label: {
                        Image(systemName: "forward.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel("Next track")
                }.buttonStyle(.plain)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func effects(_ state: FfiPlaybackSnapshot) -> some View {
        HStack {
            Button { store.editDSP { $0.enabled.toggle() } } label: {
                HStack {
                    Circle().fill(state.dsp.enabled ? Ink.active : Ink.muted).frame(width: 7, height: 7)
                    Text(state.dsp.enabled ? "ACTIVE" : "BYPASS")
                }
            }.accessibilityLabel("Bypass effects")
            Text("FX").smallLabel()
            Spacer()
            Button("RESET") { store.resetMix() }
        }.buttonStyle(SmallPill())
    }

    private var exportButton: some View {
        VStack(spacing: 10) {
            if store.exporting {
                if let progress = store.exportProgress {
                    ProgressView(value: progress) {
                        Text("Bouncing WAV · \(Int(progress * 100))%").font(.subheadline.monospacedDigit())
                    }
                } else {
                    ProgressView("Preparing mix…").padding(.vertical, 8)
                }
            } else {
                Button { store.exportMix() } label: {
                    Label("EXPORT MIX", systemImage: "square.and.arrow.up")
                }.buttonStyle(ActionStyle(light: true)).disabled(store.savingID != nil)
            }
            Text("24-bit WAV  •  One pass through the trimmed region")
                .font(.caption).foregroundStyle(Ink.secondary)
        }
    }
}

struct StudioHeading: View {
    let number: String
    let title: String

    var body: some View {
        HStack(spacing: 9) {
            Text(number).font(.caption.monospaced().bold()).foregroundStyle(Ink.muted)
            Text(title).font(.headline.weight(.bold)).tracking(-0.4)
        }
    }
}

private struct SpeedControls: View {
    let params: FfiTimePitchParams
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                StudioHeading(number: "04", title: "Pitch & tempo")
                Spacer()
                Button("VINYL LINK") { store.editSpeed { $0.vinylLink.toggle() } }
                    .foregroundStyle(params.vinylLink ? signature.accent : Ink.secondary)
                    .buttonStyle(SmallPill())
                    .overlay(Capsule().strokeBorder(params.vinylLink ? signature.accent : .clear))
            }
            HStack {
                Text("PITCH").smallLabel()
                Spacer()
                Text(String(format: "%+.1f ST", Double(params.pitchSemitones)))
                    .monospacedDigit().onTapGesture(count: 2) { pitch(0) }
            }
            HStack {
                Button("−1") { pitch(params.pitchSemitones - 1) }
                Slider(value: Binding(get: { params.pitchSemitones }, set: pitch), in: -12...12, step: 0.1)
                    .accessibilityLabel("Pitch in semitones")
                    .simultaneousGesture(TapGesture(count: 2).onEnded { pitch(0) })
                Button("+1") { pitch(params.pitchSemitones + 1) }
            }.buttonStyle(SmallPill())
            Divider()
            HStack {
                Text("TEMPO").smallLabel()
                Spacer()
                Text(String(format: "%.2f×", Double(params.tempo)))
                    .monospacedDigit().onTapGesture(count: 2) { tempo(1) }
            }
            Slider(value: Binding(get: { params.tempo }, set: tempo), in: 0.5...2, step: 0.01)
                .accessibilityLabel("Tempo")
                .simultaneousGesture(TapGesture(count: 2).onEnded { tempo(1) })
                .sensoryFeedback(.selection, trigger: params.tempo == 1) { _, snapped in snapped }
            HStack(spacing: 5) {
                ForEach([Float(0.75), 0.85, 1, 1.25, 1.5], id: \.self) { speed in
                    Button { tempo(speed) } label: {
                        Text(String(format: "%.2f×", Double(speed)))
                            .font(.caption2.monospacedDigit().bold()).lineLimit(1).minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .foregroundStyle(abs(params.tempo - speed) < 0.001 ? signature.accent : Ink.secondary)
                            .background(Ink.recessed, in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
        }.studioGlass()
    }

    private func pitch(_ value: Float) {
        store.editSpeed { $0.pitchSemitones = min(12, max(-12, value)) }
    }

    private func tempo(_ value: Float) {
        store.editSpeed { $0.tempo = abs(value - 1) < 0.026 ? 1 : value }
    }
}

struct MixResultSheet: View {
    let bounce: MixBounce
    @EnvironmentObject private var store: SauceAppStore

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.active).font(.largeTitle)
            Text("Mix exported").font(.title2.bold())
            Text(bounce.url.lastPathComponent).font(.subheadline.monospaced())
                .multilineTextAlignment(.center).foregroundStyle(Ink.secondary)
            Button {
                store.bounce = nil
                store.playExport(bounce.asset)
                store.mixMode = false
                store.tab = .player
            } label: { Label("Play Export", systemImage: "play.fill") }
            .buttonStyle(ActionStyle(light: true)).disabled(store.loadingID != nil || store.changingLibrary)
            ShareLink(item: bounce.url) { Label("Share WAV", systemImage: "square.and.arrow.up") }
                .buttonStyle(ActionStyle())
        }
        .padding(24).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}

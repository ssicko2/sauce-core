import SwiftUI
import UIKit

struct PlayerView: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var settings: AppAppearanceSettings
    @State private var showLyrics = false

    var body: some View {
        ZStack {
            Ink.canvas.ignoresSafeArea()
            if let track = store.current {
                if store.mixMode {
                    MixStudioView(track: track)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    listening(track)
                        .allowsHitTesting(!showLyrics)
                        .accessibilityHidden(showLyrics)
                    if showLyrics {
                        LyricsOverlayView(isPresented: $showLyrics)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            } else {
                VStack(spacing: 24) {
                    Image("SauceLogoCutout").resizable().scaledToFit().frame(width: 176, height: 176)
                        .background { EdgeBacklight() }
                    Text("Ready to play").font(.title.bold())
                    Button("Open Library") { store.tab = .library }.buttonStyle(ActionStyle(light: true))
                }.padding(40)
            }
        }
        .animation(.easeInOut(duration: 0.32), value: showLyrics)
        .animation(.easeInOut(duration: 0.35), value: store.mixMode)
        .onChange(of: store.tab) { _, tab in if tab != .player { showLyrics = false } }
        .onChange(of: store.current?.sauceId) { _, id in if id == nil { store.mixMode = false } }
    }

    private func listening(_ track: FfiSauceAsset) -> some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 705
            let controls: CGFloat = compact ? 344 : 382
            let side = max(190, min(proxy.size.width - 56, proxy.size.height - controls, 460))
            ScrollView {
                VStack(spacing: 0) {
                    HStack {
                        Text("sauce.").font(.system(size: 25, weight: .black, design: .rounded).italic()).tracking(-1.3)
                        Spacer()
                        Button { store.openEditor(track) } label: { Label("Edit Track", systemImage: "pencil") }
                            .buttonStyle(SmallPill())
                    }
                    Spacer(minLength: compact ? 12 : 20)
                    hero.frame(width: side, height: side)
                        .background { EdgeBacklight() }
                        .contentShape(Rectangle())
                        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
                            if drag.translation.height < -46 && abs(drag.translation.width) < -drag.translation.height {
                                showLyrics = true
                            }
                        })
                    Spacer(minLength: compact ? 14 : 28)
                    trackInfo(track)
                    Scrubber().id(track.sauceId).padding(.top, 8)
                    Transport().padding(.vertical, compact ? 8 : 16)
                    HStack(spacing: 12) {
                        Button { showLyrics = true } label: {
                            Label("LYRICS", systemImage: "quote.bubble.fill")
                        }
                        Button { store.mixMode = true } label: {
                            Label("MIX MODE", systemImage: "slider.horizontal.3")
                        }
                    }.buttonStyle(StagePill())
                }
                .padding(.horizontal, 24).padding(.vertical, 12)
                .frame(minHeight: proxy.size.height)
            }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize)
        }
    }

    private var hero: some View {
        ZStack {
            if settings.alwaysShowVinyl {
                VinylDiscView()
            } else if let cover = store.cover {
                Artwork(image: cover, radius: 18)
                    .shadow(color: .black.opacity(0.42), radius: 24, y: 16)
                    .id(ObjectIdentifier(cover)).transition(.opacity)
            } else {
                Image("SauceLogoCutout").resizable().scaledToFit().scaleEffect(0.88)
                    .shadow(color: .black.opacity(0.3), radius: 16, y: 12)
            }
        }
        .animation(.easeInOut(duration: 0.65), value: store.cover.map { ObjectIdentifier($0) })
        .animation(.easeInOut(duration: 0.35), value: settings.alwaysShowVinyl)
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

struct StagePill: ButtonStyle {
    @Environment(\.signature) private var signature
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .bold)).tracking(1).lineLimit(1).minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(active ? signature.onAccentText : Ink.primary)
            .background(active ? signature.accent : .clear, in: Capsule())
            .background(.thinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(signature.accent.opacity(0.22)))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
    }
}

struct EdgeBacklight: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var settings: AppAppearanceSettings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        let image = settings.dynamicCoverAccent ? store.cover : nil
        let palette = image == nil ? CoverPalette.fallback : store.palette
        let identity = image.map { ObjectIdentifier($0) }
        return ZStack {
            GeometryReader { proxy in
                let radius = proxy.size.width * 0.43
                ZStack {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                            .scaleEffect(0.84).blur(radius: 42).opacity(0.5)
                    }
                    glow(palette.top, 0.45, 0.18, radius)
                    glow(palette.right, 0.82, 0.50, radius)
                    glow(palette.bottom, 0.48, 0.80, radius)
                    glow(palette.left, 0.18, 0.50, radius)
                    if image == nil {
                        glow(Ink.rgb(0x818CF8), 0.62, 0.24, radius)
                        glow(Ink.rgb(0xFB7185), 0.69, 0.71, radius * 0.76)
                        glow(Ink.rgb(0xFACC15), 0.30, 0.72, radius * 0.6)
                    }
                }
                .compositingGroup()
                .blur(radius: proxy.size.width * 0.07)
                .opacity(scheme == .dark ? 0.78 : 0.53)
            }
            .scaleEffect(1.47).id(identity).transition(.opacity)
        }
        .animation(reducedMotion ? nil : .easeInOut(duration: 0.65), value: identity)
        .allowsHitTesting(false)
    }

    private func glow(_ color: Color, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> some View {
        RadialGradient(colors: [color, color.opacity(0.38), color.opacity(0)],
                       center: UnitPoint(x: x, y: y), startRadius: 0, endRadius: radius)
    }
}

private struct Scrubber: View {
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature
    @State private var preview: Double?
    @EnvironmentObject private var clock: PlaybackClock

    var body: some View {
        if let snapshot = clock.snapshot {
            TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !snapshot.isPlaying)) { _ in
                let elapsed = min(0.040, max(0, ProcessInfo.processInfo.systemUptime - clock.sampledAt))
                let advance = snapshot.isPlaying ? elapsed * Double(snapshot.timePitch.tempo) : 0
                bar(snapshot, advance: advance)
            }
        }
    }

    private func bar(_ snapshot: FfiPlaybackSnapshot, advance: Double) -> some View {
        let duration = max(0.01, snapshot.durationSecs)
        let position = min(duration, max(0, preview ?? (snapshot.positionSecs + advance)))
        return VStack(spacing: 0) {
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

import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var store: SauceAppStore

    var body: some View {
        ZStack {
            Ink.canvas.ignoresSafeArea()
            if store.ready {
                TabView(selection: Binding(get: { store.tab }, set: { tab in
                    if tab == .edit, let track = store.current, store.editorRequest?.trackID != track.sauceId {
                        store.openEditor(track)
                    } else {
                        store.tab = tab
                    }
                })) {
                    LibraryView()
                        .toolbarBackground(Ink.chrome, for: .tabBar)
                        .toolbarBackground(.visible, for: .tabBar)
                        .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
                        .tabItem { Label("Library", systemImage: "square.stack.fill") }
                        .tag(SauceTab.library)
                    PlayerView()
                        .toolbarBackground(Ink.chrome, for: .tabBar)
                        .toolbarBackground(.visible, for: .tabBar)
                        .tabItem { Label("Player", systemImage: "waveform") }
                        .tag(SauceTab.player)
                    EditView()
                        .toolbarBackground(Ink.chrome, for: .tabBar)
                        .toolbarBackground(.visible, for: .tabBar)
                        .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
                        .tabItem { Label("Edit", systemImage: "square.and.pencil") }
                        .tag(SauceTab.edit)
                    SyncView()
                        .toolbarBackground(Ink.chrome, for: .tabBar)
                        .toolbarBackground(.visible, for: .tabBar)
                        .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
                        .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                        .tag(SauceTab.sync)
                }
            } else if let problem = store.startupError {
                VStack(spacing: 16) {
                    Text("Couldn’t open sauce.").font(.title2.bold())
                    Text(problem).foregroundStyle(Ink.secondary)
                    Button("Try again") { Task { await store.start() } }
                        .buttonStyle(ActionStyle(light: true))
                }
                .padding(28)
            } else {
                Text("sauce.").font(.system(size: 54, weight: .black, design: .rounded).italic())
                    .tracking(-2)
            }
        }
        .foregroundStyle(Ink.primary)
        .sheet(item: $store.bounce) { bounce in MixResultSheet(bounce: bounce) }
        .sheet(item: $store.stemShare) { share in StemShareSheet(files: share.files) }
        .overlay(alignment: .top) {
            if let text = store.toast {
                Label(text, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.bold()).padding(.horizontal, 18).padding(.vertical, 12)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
                    .padding(.top, 8).transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: store.toast)
        // Native scroll views can underlap a hidden navigation bar. Keep
        // the system indicators on a solid canvas, including during bounce.
        .overlay {
            GeometryReader { bounds in
                let top = bounds.safeAreaInsets.top
                Ink.canvas.frame(height: top).offset(y: -top)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .alert("sauce.", isPresented: Binding(get: { store.message != nil },
                                              set: { if !$0 { store.message = nil } })) {
            Button("OK") { store.message = nil }
        } message: { Text(store.message ?? "") }
    }
}

private struct MiniPlayer: View {
    @Environment(\.signature) private var signature
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var clock: PlaybackClock

    var body: some View {
        if let track = store.current {
            HStack(spacing: 6) {
                Button { store.tab = .player } label: {
                    HStack(spacing: 12) {
                        Artwork(image: store.cover, radius: 8).frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.displayTitle).font(.subheadline.bold())
                            Text(track.displayArtist).font(.caption).foregroundStyle(Ink.secondary)
                        }.lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                Button { store.send(.toggle) } label: {
                    Image(systemName: store.playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel(store.playing ? "Pause" : "Play")
                Button { store.send(.next) } label: {
                    Image(systemName: "forward.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Next track")
            }
            .buttonStyle(.plain)
            .padding(10)
            .background(.ultraThinMaterial)
            .overlay(alignment: .bottom) {
                if let state = clock.snapshot {
                    GeometryReader { proxy in
                        signature.accent.frame(width: proxy.size.width * CGFloat(min(1, state.positionSecs / max(0.01, state.durationSecs))))
                    }
                    .frame(height: 2)
                    .padding(.horizontal, 14)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Ink.canvas.opacity(0.94))
        }
    }
}

private struct StemShareSheet: UIViewControllerRepresentable {
    let files: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: files, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

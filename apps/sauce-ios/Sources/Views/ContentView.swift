import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var store: SauceAppStore

    var body: some View {
        ZStack {
            Ink.canvas.ignoresSafeArea()
            if store.ready {
                NavigationChrome()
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
        .sheet(isPresented: $store.showingEditor) {
            EditView()
                .foregroundStyle(Ink.primary)
                .presentationDetents([.large])
                .modifier(LibraryFeedback(editor: true))
        }
        .sheet(item: $store.bounce) { bounce in MixResultSheet(bounce: bounce) }
        .sheet(item: $store.stemShare) { share in StemShareSheet(files: share.files) }
        .modifier(LibraryFeedback(editor: false))
    }
}

private struct LibraryFeedback: ViewModifier {
    @EnvironmentObject private var store: SauceAppStore
    let editor: Bool

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if editor == store.showingEditor, let text = store.toast {
                    Label(text, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.bold()).padding(.horizontal, 18).padding(.vertical, 12)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
                        .padding(.top, editor ? 64 : 8).transition(.move(edge: .top).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: store.toast)
            .alert("sauce.", isPresented: Binding(get: { editor == store.showingEditor && store.message != nil },
                                                  set: { if !$0 { store.message = nil } })) {
                Button("OK") { store.message = nil }
            } message: { Text(store.message ?? "") }
    }
}

struct MiniPlayer: View {
    @Environment(\.signature) private var signature
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var clock: PlaybackClock

    var body: some View {
        if let track = store.current {
            HStack(spacing: 6) {
                Button { store.tab = .player } label: {
                    HStack(spacing: 12) {
                        Artwork(image: store.cover, radius: 10).frame(width: 40, height: 40)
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
                if sizeClass != .regular {
                    Button { store.send(.next) } label: {
                        Image(systemName: "forward.fill").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Next track")
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                if let state = clock.snapshot {
                    GeometryReader { proxy in
                        let fraction = state.positionSecs / max(0.01, state.durationSecs)
                        signature.accent.frame(width: proxy.size.width * CGFloat(max(0, min(1, fraction))))
                    }
                    .frame(height: 2)
                    .padding(.horizontal, 14)
                }
            }
            .floatingChrome(radius: 20)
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

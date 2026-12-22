import SwiftUI

struct LyricsOverlayView: View {
    @Binding var isPresented: Bool
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var clock: PlaybackClock
    @Environment(\.signature) private var signature

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Artwork(image: store.cover, radius: 9).frame(width: 50, height: 50)
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.current?.displayTitle ?? "").font(.headline)
                    Text(store.current?.displayArtist ?? "").font(.subheadline).foregroundStyle(.secondary)
                }.lineLimit(1)
                Spacer()
                Button { isPresented = false } label: {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44)
                        .background(Ink.recessed, in: Circle())
                }.buttonStyle(.plain).accessibilityLabel("Close lyrics")
            }
            .padding(22)
            .contentShape(Rectangle())
            .gesture(DragGesture().onEnded { if $0.translation.height > 42 { isPresented = false } })

            if let words = store.lyrics, !words.rawText.isEmpty {
                Group {
                    if words.mode == .synced, !words.lines.isEmpty {
                        timed(words.lines, position: clock.snapshot?.positionSecs ?? 0)
                    } else {
                        ScrollView {
                            Text(words.rawText).font(.title3.weight(.semibold)).lineSpacing(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled).padding(.horizontal, 26).padding(.vertical, 64)
                        }
                    }
                }
                .id(store.current?.sauceId)
                .scrollIndicators(.hidden)
                .mask(LinearGradient(stops: [
                    .init(color: .clear, location: 0), .init(color: .white, location: 0.10),
                    .init(color: .white, location: 0.88), .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom))
            } else if let track = store.current {
                Spacer()
                VStack(spacing: 18) {
                    Image(systemName: "quote.bubble").font(.largeTitle)
                    Text("No lyrics yet").font(.title2.bold())
                    if !store.sharedIDs.contains(track.sauceId) {
                        Button("Add or Fetch Lyrics") {
                            isPresented = false
                            store.openEditor(track, lyrics: true)
                        }.buttonStyle(ActionStyle(light: true))
                    }
                }.padding(36)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Ink.primary)
        .background(Ink.glass.opacity(0.88))
        .background(.ultraThinMaterial)
    }

    private func timed(_ lines: [FfiLyricsLine], position: Double) -> some View {
        let active = lines.lastIndex { ($0.timeSecs ?? .infinity) <= position }
        return GeometryReader { proxy in
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(lines.indices, id: \.self) { index in
                            let line = lines[index]
                            Button {
                                if let seconds = line.timeSecs { store.send(.seek(seconds)) }
                            } label: {
                                Text(line.text)
                                    .font(.system(size: 24, weight: .bold)).multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .foregroundStyle(active == index ? Ink.primary : Ink.secondary.opacity(0.8))
                                    .shadow(color: active == index ? signature.accent.opacity(0.48) : .clear, radius: 10)
                                    .animation(.easeInOut(duration: 0.2), value: active == index)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(index)
                        }
                    }
                    .padding(.horizontal, 26).padding(.vertical, proxy.size.height / 2)
                }
                .onChange(of: active, initial: true) { _, line in
                    withAnimation(.easeInOut(duration: 0.32)) {
                        reader.scrollTo(line ?? 0, anchor: .center)
                    }
                }
            }
        }
    }
}

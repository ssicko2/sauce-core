import SwiftUI

struct LyricsSheet: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var clock: PlaybackClock
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("LYRICS").smallLabel()
                    Text(store.current?.displayTitle ?? "").font(.headline).lineLimit(1)
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 40, height: 40)
                        .background(.thinMaterial, in: Circle())
                }.accessibilityLabel("Close lyrics")
            }
            .padding(.horizontal, 24).padding(.vertical, 22)
            if let words = store.lyrics, words.mode == .synced, !words.lines.isEmpty {
                timed(words.lines, position: clock.snapshot?.positionSecs ?? 0)
                    .id(store.current?.sauceId)
            } else if let words = store.lyrics, !words.rawText.isEmpty {
                ScrollView {
                    Text(words.rawText).font(.title2.bold()).lineSpacing(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(24).textSelection(.enabled)
                }
            } else {
                ContentUnavailableView("No lyrics yet", systemImage: "quote.bubble",
                    description: Text("Add a matching .lrc file next to the audio and refresh your library."))
            }
        }
    }

    private func timed(_ lines: [FfiLyricsLine], position: Double) -> some View {
        let active = lines.lastIndex { ($0.timeSecs ?? .infinity) <= position }
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(lines.indices, id: \.self) { index in
                        Button {
                            if let time = lines[index].timeSecs { store.send(.seek(time)) }
                        } label: {
                            Text(lines[index].text)
                                .font(.system(size: 30, weight: .bold))
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(index == active ? Ink.primary : Ink.secondary.opacity(0.55))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 160)
            }
            .onChange(of: active, initial: true) { _, line in
                withAnimation(.easeInOut(duration: 0.28)) {
                    reader.scrollTo(line ?? 0, anchor: .center)
                }
            }
        }
    }
}

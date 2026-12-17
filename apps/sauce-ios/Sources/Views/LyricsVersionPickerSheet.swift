import SwiftUI

struct LyricsVersionPickerSheet: View {
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var artist: String
    @State private var searching = false
    @State private var issue: String?
    @State private var candidates = [FfiLyricsCandidate]()
    let duration: Double
    let use: (String) -> Void

    init(title: String, artist: String, duration: Double, use: @escaping (String) -> Void) {
        _title = State(initialValue: title)
        _artist = State(initialValue: artist)
        self.duration = duration
        self.use = use
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack {
                        TextField("Title", text: $title)
                        Divider()
                        TextField("Artist", text: $artist)
                    }.autocorrectionDisabled().padding(14).obsidianPanel(radius: 16)
                    Button("Recheck") { Task { await search() } }
                        .buttonStyle(SmallPill())
                        .disabled(searching || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(18)
                if searching {
                    Spacer()
                    ProgressView("Checking LRCLIB and Genius…")
                    Spacer()
                } else if let issue {
                    ContentUnavailableView("Couldn’t fetch lyrics", systemImage: "exclamationmark.bubble",
                                           description: Text(issue))
                } else if candidates.isEmpty {
                    ContentUnavailableView("No versions found", systemImage: "text.magnifyingglass",
                                           description: Text("Try a shorter title or remove the artist and recheck."))
                } else {
                    List(candidates.indices, id: \.self) { index in
                        let candidate = candidates[index]
                        NavigationLink {
                            preview(candidate)
                        } label: { summary(candidate) }
                        .listRowBackground(Color.clear)
                    }
                    .listStyle(.plain).scrollContentBackground(.hidden).scrollDismissesKeyboard(.immediately)
                }
            }
            .background(Ink.canvas)
            .navigationTitle("Fetch Lyrics").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task { await search() }
    }

    private func summary(_ candidate: FfiLyricsCandidate) -> some View {
        let synced = candidate.lyrics.mode == .synced
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Badge(text: synced ? "SYNCED" : "PLAIN", highlighted: synced)
                Text(candidate.source == .lrclib ? "LRCLIB" : "GENIUS").smallLabel()
            }
            Text(candidate.title).font(.headline)
            Text(candidate.artist).font(.subheadline).foregroundStyle(Ink.secondary)
            if let seconds = candidate.durationSecs {
                let delta = candidate.durationDiff.map { String(format: "  •  ±%.1fs match", abs($0)) } ?? ""
                Text(playbackTime(seconds) + delta).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
            }
        }.padding(.vertical, 8)
    }

    private func preview(_ candidate: FfiLyricsCandidate) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summary(candidate)
                Divider()
                Text(candidate.lyrics.rawText).font(.body.monospaced()).lineSpacing(6)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.padding(20)
        }
        .background(Ink.canvas)
        .navigationTitle("Preview")
        .safeAreaInset(edge: .bottom) {
            Button("Use This Version") {
                use(candidate.lyrics.rawText)
                dismiss()
            }.buttonStyle(ActionStyle(light: true)).padding(18).background(.regularMaterial)
        }
    }

    private func search() async {
        guard !searching else { return }
        let query = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        searching = true
        issue = nil
        defer { searching = false }
        do {
            candidates = try await store.fetchLyrics(title: query,
                artist: artist.trimmingCharacters(in: .whitespacesAndNewlines), duration: duration)
        } catch { issue = error.localizedDescription }
    }
}

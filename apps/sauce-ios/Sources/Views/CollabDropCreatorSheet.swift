import SwiftUI

struct CollabDropCreatorSheet: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var account: AccountSyncController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.signature) private var colors
    let editing: RemoteCollabDrop?
    @State private var title = ""
    @State private var search = ""
    @State private var selected = Set<String>()
    @State private var limit = 10
    @State private var published: RemoteCollabDrop?

    init(editing: RemoteCollabDrop? = nil) {
        self.editing = editing
        _selected = State(initialValue: Set(editing?.trackManifest.map(\.trackId) ?? []))
    }

    private var name: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selection: [String] {
        store.personalAssets.filter { selected.contains($0.sauceId) }.map(\.sauceId)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let published {
                        Text("Your drop is live.").font(.largeTitle.bold()).tracking(-1)
                        ExtraKeyShareCard(drop: published)
                        AccountFeedback()
                    } else {
                        if let editing {
                            Text(editing.title).font(.title2.bold())
                            Text("Saving publishes a new version. Removed tracks disappear on the next pull.")
                                .font(.footnote).foregroundStyle(Ink.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 16) {
                                TextField("Drop title", text: $title).font(.headline).accountField()
                                Stepper("Recipient limit · \(limit)", value: $limit, in: 1...100)
                                    .font(.subheadline.weight(.medium))
                                Text("Only selected tracks, embedded artwork, lyrics and attached stems are shared. Keep this device online for transfers.")
                                    .font(.footnote).foregroundStyle(Ink.secondary)
                            }.studioGlass()
                        }
                        TextField("Find a track", text: $search).autocorrectionDisabled().accountField()
                        trackPicker
                    }
                }.padding(18)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Ink.canvas)
            .safeAreaInset(edge: .bottom) {
                if published == nil {
                    VStack(spacing: 10) {
                        AccountFeedback()
                        Button { save() } label: {
                            if account.busy { ProgressView() }
                            else { Text("\(editing == nil ? "Create Extra Key" : "Update Mix") • \(selection.count) selected") }
                        }
                        .buttonStyle(ActionStyle(light: true))
                        .disabled(account.busy || (editing == nil && (name.isEmpty || name.utf8.count > 128 || selection.isEmpty)))
                    }.padding(16).background(.ultraThinMaterial)
                }
            }
            .navigationTitle(published != nil ? "Share Drop" : (editing == nil ? "New Drop" : "Update Mix"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(published == nil ? "Cancel" : "Done") { dismiss() }.disabled(account.busy) }
        }
        .interactiveDismissDisabled(account.busy)
        .onAppear { account.clearFeedback() }
        .presentationDragIndicator(.visible)
    }

    private var trackPicker: some View {
        let tracks = store.personalAssets.filter { $0.matches(search) }
        return LazyVStack(spacing: 8) {
            if tracks.isEmpty {
                ContentUnavailableView("No tracks", systemImage: "music.note",
                                       description: Text("Import a track or try another search."))
            }
            ForEach(tracks, id: \.sauceId) { track in
                let checked = selected.contains(track.sauceId)
                Button {
                    if checked { selected.remove(track.sauceId) } else { selected.insert(track.sauceId) }
                } label: {
                    HStack(spacing: 12) {
                        Thumbnail(asset: track, side: 46)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.displayTitle).font(.headline).lineLimit(1)
                            Text(track.displayArtist).font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.title2).foregroundStyle(checked ? colors.accent : Ink.muted)
                    }.padding(12).obsidianPanel(radius: 16)
                }.buttonStyle(.plain).accessibilityAddTraits(checked ? .isSelected : [])
            }
        }
    }

    private func save() {
        let ids = selection
        Task {
            if let editing {
                if await account.updateMix(editing.id, trackIDs: ids) { dismiss() }
            } else {
                published = await account.createDrop(title: name, trackIDs: ids, limit: limit)
            }
        }
    }
}

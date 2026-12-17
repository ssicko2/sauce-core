import SwiftUI

struct PlaylistsView: View {
    @EnvironmentObject private var store: SauceAppStore
    @State private var creating = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Playlists").font(.title3.bold())
                Spacer()
                Button { creating = true } label: { Label("New Playlist", systemImage: "plus") }
                    .buttonStyle(SmallPill())
            }
            if !store.playlists.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12) {
                        ForEach(store.playlists, id: \.playlistId) { list in
                            NavigationLink(value: list) {
                                let members = store.members[list.playlistId] ?? []
                                HStack(spacing: 10) {
                                    if let id = members.first, let track = store.assets.first(where: { $0.sauceId == id }) {
                                        Thumbnail(asset: track, side: 52)
                                    } else {
                                        Image(systemName: "music.note.list").frame(width: 52, height: 52)
                                            .background(Ink.recessed, in: RoundedRectangle(cornerRadius: 12))
                                    }
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(list.name).font(.subheadline.bold()).lineLimit(1)
                                        Text(members.count == 1 ? "1 track" : "\(members.count) tracks")
                                            .font(.caption).foregroundStyle(Ink.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }.padding(10).frame(width: 194).obsidianPanel(radius: 16)
                            }.buttonStyle(.plain)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
        .sheet(isPresented: $creating) { PlaylistPicker(asset: nil) }
    }
}

struct PlaylistPicker: View {
    let asset: FfiSauceAsset?
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                Section("New playlist") {
                    TextField("Playlist name", text: $name)
                    Button(asset == nil ? "Create Playlist" : "Create and Add Track") {
                        commit(.create(trimmed, first: asset?.sauceId))
                    }.disabled(trimmed.isEmpty)
                }.listRowBackground(Ink.card)
                if let asset, !store.playlists.isEmpty {
                    Section("Your playlists") {
                        ForEach(store.playlists, id: \.playlistId) { list in
                            let added = store.members[list.playlistId]?.contains(asset.sauceId) == true
                            Button {
                                commit(.add(list.playlistId, tracks: [asset.sauceId]))
                            } label: {
                                Label(list.name, systemImage: added ? "checkmark" : "plus")
                            }.disabled(added)
                        }
                    }.listRowBackground(Ink.card)
                }
            }
            .disabled(store.changingLibrary)
            .scrollContentBackground(.hidden).background(Ink.canvas)
            .navigationTitle(asset == nil ? "New Playlist" : "Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func commit(_ action: PlaylistChange) {
        Task { if await store.changePlaylist(action) { dismiss() } }
    }
}

struct PlaylistDetail: View {
    let playlist: FfiPlaylist
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var deleting = false

    var body: some View {
        let tracks = store.playlistTracks(playlist.playlistId)
        List {
            HStack {
                Button {
                    if let first = tracks.first {
                        store.select(first, within: tracks)
                        store.tab = .player
                    }
                } label: { Label("Play All", systemImage: "play.fill") }
                .buttonStyle(ActionStyle(light: true)).disabled(tracks.isEmpty || store.loadingID != nil)
                Button { adding = true } label: { Label("Add Tracks", systemImage: "plus") }
                    .buttonStyle(ActionStyle())
            }.listRowBackground(Color.clear).listRowSeparator(.hidden)
            if tracks.isEmpty {
                ContentUnavailableView("No tracks yet", systemImage: "music.note.list",
                                       description: Text("Add tracks from your library to get started."))
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            ForEach(tracks, id: \.sauceId) { asset in
                TrackRow(asset: asset, queue: tracks)
                    .listRowBackground(Color.clear)
                    .swipeActions {
                        Button("Remove", role: .destructive) {
                            Task { await store.changePlaylist(.remove(playlist.playlistId, track: asset.sauceId)) }
                        }
                    }
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(Ink.canvas)
        .navigationTitle(playlist.name).navigationBarTitleDisplayMode(.large)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(Ink.chrome, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) { deleting = true } label: {
                    Label("Delete Playlist", systemImage: "trash")
                }
            }
        }
        .confirmationDialog("Delete \(playlist.name)?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) {
                Task { if await store.changePlaylist(.delete(playlist.playlistId)) { dismiss() } }
            }
        } message: { Text("All tracks stay in your library.") }
        .sheet(isPresented: $adding) { AddTracksSheet(playlistID: playlist.playlistId) }
    }
}

private struct AddTracksSheet: View {
    let playlistID: String
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var ids = [String]()
    @State private var query = ""

    var body: some View {
        let existing = Set(store.members[playlistID] ?? [])
        let options = store.assets.filter { !existing.contains($0.sauceId) && $0.matches(query) }
        NavigationStack {
            List(options, id: \.sauceId) { track in
                Button {
                    if let index = ids.firstIndex(of: track.sauceId) { ids.remove(at: index) }
                    else { ids.append(track.sauceId) }
                } label: {
                    HStack {
                        Thumbnail(asset: track, side: 44)
                        VStack(alignment: .leading) {
                            Text(track.displayTitle).font(.headline)
                            Text(track.displayArtist).font(.caption).foregroundStyle(Ink.secondary)
                        }.lineLimit(1)
                        Spacer()
                        Image(systemName: ids.contains(track.sauceId) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(Color.accentColor)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).listRowBackground(Color.clear)
            }
            .overlay {
                if options.isEmpty { ContentUnavailableView("No available tracks", systemImage: "music.note") }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).background(Ink.canvas)
            .navigationTitle("Add Tracks").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Title, artist or album")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(ids.count))") {
                        Task { if await store.changePlaylist(.add(playlistID, tracks: ids)) { dismiss() } }
                    }.disabled(ids.isEmpty || store.changingLibrary)
                }
            }
        }
    }
}

import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum LibraryFilter: String, CaseIterable {
    case all = "All", songs = "Songs", beats = "Beats", loops = "Loops", wip = "WIP", synced = "Synced"

    func includes(_ asset: FfiSauceAsset) -> Bool {
        switch self {
        case .all: return true
        case .songs: return asset.kind == .song
        case .beats: return asset.kind == .beat
        case .loops: return asset.kind == .loop
        case .wip: return asset.kind == .wip
        case .synced: return asset.source == .synced
        }
    }
}

extension FfiSauceAsset {
    func matches(_ query: String) -> Bool {
        query.isEmpty || [displayTitle, artist, album].contains { $0.localizedStandardContains(query) }
    }
}

struct LibraryView: View {
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature
    @State private var picking = false
    @State private var folderMode = false
    @State private var query = ""
    @State private var filter = LibraryFilter.all

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ScreenHeading(title: "Library")
                    actions
                    PlaylistsView()
                    search
                    tracks
                }
                .padding(.horizontal, 20).padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .clipped()
            .background { Ink.canvas.ignoresSafeArea() }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: FfiPlaylist.self) { PlaylistDetail(playlist: $0) }
        }
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: folderMode ? [.folder] : FilesBookmarkManager.audioTypes,
                      allowsMultipleSelection: !folderMode) { result in
            switch result {
            case .success(let urls):
                if folderMode, let folder = urls.first { store.updateLibrary(.folder(folder)) }
                else if !urls.isEmpty { store.updateLibrary(.files(urls)) }
            case .failure(let error):
                store.message = error.localizedDescription
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                folderMode = false
                picking = true
            } label: { Label("Import Files", systemImage: "plus") }
            .buttonStyle(ActionStyle(light: true))
            Button {
                folderMode = true
                picking = true
            } label: { Label("Link Folder", systemImage: "folder.badge.plus") }
            .buttonStyle(ActionStyle())
            Button { store.updateLibrary(.refresh) } label: {
                Group {
                    if store.scanning { ProgressView() }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .frame(width: 48, height: 48).background(Ink.recessed, in: Circle())
            }.accessibilityLabel("Refresh")
        }.disabled(store.scanning || store.savingID != nil || store.changingLibrary)
    }

    private var search: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.secondary)
                TextField("Title, artist or album", text: $query).autocorrectionDisabled()
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Clear search")
                }
            }.padding(.horizontal, 14).frame(height: 46).background(Ink.recessed, in: Capsule())
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    ForEach(LibraryFilter.allCases, id: \.self) { kind in
                        Button { filter = kind } label: {
                            Text(kind.rawValue).font(.subheadline.bold()).padding(.horizontal, 15)
                                .frame(height: 36)
                                .foregroundStyle(filter == kind ? signature.onAccentText : Ink.secondary)
                                .background(filter == kind ? signature.accent : Ink.card, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(filter == kind ? .isSelected : [])
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    @ViewBuilder private var tracks: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = store.assets.filter { filter.includes($0) && $0.matches(term) }
        if store.assets.isEmpty {
            VStack(spacing: 12) {
                Text(store.scanning ? "Finding music…" : "Your library starts here").font(.title3.bold())
                Text("Import a track, link a folder in Files, or bring over your latest mix from your PC.")
                    .foregroundStyle(Ink.secondary).font(.subheadline).multilineTextAlignment(.center)
                Button("Open Sync") { store.tab = .sync }.font(.subheadline.bold()).padding(.vertical, 10)
            }.padding(24).frame(maxWidth: .infinity).obsidianPanel()
        } else if results.isEmpty {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                   description: Text("Try a different search or filter."))
        } else {
            Text(results.count == 1 ? "1 TRACK" : "\(results.count) TRACKS").smallLabel()
            LazyVStack(spacing: 0) {
                ForEach(results, id: \.sauceId) { asset in
                    TrackRow(asset: asset, queue: results)
                    Divider().overlay(Ink.stroke).padding(.leading, 74)
                }
            }.padding(.top, -14)
        }
    }
}

struct Thumbnail: View {
    let asset: FfiSauceAsset
    var side: CGFloat = 60
    @EnvironmentObject private var store: SauceAppStore
    @State private var image: UIImage?

    var body: some View {
        Artwork(image: image).frame(width: side, height: side)
            .task(id: [asset.sauceId, asset.filePath, asset.blake3Hash]) {
                let loaded = await store.thumbnail(for: asset)
                if !Task.isCancelled { image = loaded }
            }
    }
}

struct TrackRow: View {
    let asset: FfiSauceAsset
    let queue: [FfiSauceAsset]
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature
    @State private var addToList = false
    @State private var confirmingRemoval = false

    var body: some View {
        let selected = store.current?.sauceId == asset.sauceId
        Button { store.select(asset, within: queue) } label: {
            HStack(spacing: 14) {
                Thumbnail(asset: asset)
                VStack(alignment: .leading, spacing: 4) {
                    Text(asset.displayTitle).font(.headline).lineLimit(1)
                    Text(asset.displayArtist).font(.subheadline).lineLimit(1).foregroundStyle(Ink.secondary)
                    HStack(spacing: 5) {
                        Badge(text: "\(asset.formatLabel) · v\(asset.version)")
                        if asset.source == .synced { Badge(text: "SYNCED", highlighted: true) }
                        if asset.lyricsMode == .synced { Badge(text: "LRC") }
                    }
                }
                Spacer(minLength: 0)
                if store.loadingID == asset.sauceId {
                    ProgressView()
                } else {
                    Image(systemName: selected && store.playing ? "waveform" : "play.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(selected ? signature.accent : Ink.secondary)
                }
            }.padding(.vertical, 12).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.loadingID != nil || store.savingID == asset.sauceId)
        .contextMenu {
            Button("Play Now", systemImage: "play.fill") { store.select(asset, within: queue) }
            Button("Edit Track", systemImage: "pencil") { store.openEditor(asset) }
            Button("Add to Playlist", systemImage: "text.badge.plus") { addToList = true }
            Button(role: .destructive) {
                confirmingRemoval = true
            } label: { Label("Remove from Library", systemImage: "trash") }
            .disabled(store.scanning || store.changingLibrary || store.savingID != nil)
        }
        .sheet(isPresented: $addToList) { PlaylistPicker(asset: asset) }
        .confirmationDialog("Remove \(asset.displayTitle)?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove from Library") { Task { await store.remove(asset, deleteFile: false) } }
            Button("Delete File", role: .destructive) { Task { await store.remove(asset, deleteFile: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Remove keeps the file. A later scan or sync can add it back. Delete File also deletes the original audio, associated lyrics file and stems, including in linked folders.")
        }
    }
}

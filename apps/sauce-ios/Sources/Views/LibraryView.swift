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
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var account: AccountSyncController
    @EnvironmentObject private var sync: SyncController
    @State private var shared = false
    @Environment(\.signature) private var signature
    @State private var picking = false
    @State private var query = ""
    @State private var filter = LibraryFilter.all

    var body: some View {
        GeometryReader { bounds in
            let wide = sizeClass == .regular && bounds.size.width >= 680
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack(spacing: 16) {
                            ScreenHeading(title: "Library")
                            if wide && !shared {
                                actions.frame(maxWidth: 400).padding(.top, 12)
                            }
                        }
                        librarySwitcher.frame(maxWidth: wide ? 390 : .infinity)
                        if shared {
                            sharedDrops(wide: wide)
                        } else {
                            if !wide { actions }
                            PlaylistsView()
                            search
                            tracks(wide: wide)
                        }
                    }
                    .padding(.horizontal, wide ? 26 : 20).padding(.bottom, 24)
                    .frame(maxWidth: 1200).frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .clipped()
                .background { Ink.canvas.ignoresSafeArea() }
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: FfiPlaylist.self) { PlaylistDetail(playlist: $0) }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder): store.updateLibrary(.folder(folder))
            case .failure(let error):
                store.message = error.localizedDescription
            }
        }
    }

    private var librarySwitcher: some View {
        HStack(spacing: 4) {
            ForEach([false, true], id: \.self) { showShared in
                let selected = shared == showShared
                Button { shared = showShared } label: {
                    HStack(spacing: 7) {
                        Text(showShared ? "Shared" : "My Library").font(.subheadline.bold())
                        if showShared && !store.sharedCollections.isEmpty {
                            Text("\(store.sharedCollections.count)").font(.caption2.bold().monospacedDigit())
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.primary.opacity(0.13), in: Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .foregroundStyle(selected ? signature.onAccentText : Ink.secondary)
                    .background(selected ? signature.accent : Color.clear, in: Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(4).background(Ink.recessed, in: Capsule())
    }

    @ViewBuilder private func sharedDrops(wide: Bool) -> some View {
        AccountFeedback()
        if store.sharedCollections.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "person.2.fill").font(.largeTitle)
                Text("Shared with you").font(.title2.bold())
                Text("Redeem an Extra Key or accept an @handle invite in Sync. Downloaded mixes play offline.")
                    .font(.subheadline).foregroundStyle(Ink.secondary).multilineTextAlignment(.center)
                Button("Open Sync") { store.tab = .sync }.buttonStyle(ActionStyle(light: true))
            }.padding(20).obsidianPanel()
        }
        ForEach(store.sharedCollections) { collection in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(collection.drop.title).font(.title3.bold())
                        Text("@\(collection.drop.ownerHandle) • v\(collection.drop.version)")
                            .font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
                    }
                    Spacer()
                    Button {
                        if account.session == nil { store.tab = .sync }
                        else { Task { await account.syncShared(collection.id) } }
                    } label: {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                            .font(.footnote.bold()).padding(.horizontal, 12).frame(height: 40)
                            .background(Ink.recessed, in: Capsule())
                    }.buttonStyle(.plain).disabled(account.busy || sync.busy)
                }
                if collection.tracks.isEmpty {
                    Text("No tracks downloaded.").font(.subheadline).foregroundStyle(Ink.secondary)
                } else if wide {
                    TrackTableHeading(count: collection.tracks.count)
                }
                ForEach(collection.tracks, id: \.sauceId) { asset in
                    Divider()
                    TrackRow(asset: asset, queue: collection.tracks, wide: wide)
                }
            }.padding(15).obsidianPanel()
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                store.importingAudio = true
            } label: { Label("Import Files", systemImage: "plus") }
            .buttonStyle(ActionStyle(light: true))
            Button {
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

    @ViewBuilder private func tracks(wide: Bool) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let personal = store.personalAssets
        let results = personal.filter { filter.includes($0) && $0.matches(term) }
        if personal.isEmpty {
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
            TrackTableHeading(count: results.count, wide: wide)
            LazyVStack(spacing: 0) {
                ForEach(results, id: \.sauceId) { asset in
                    TrackRow(asset: asset, queue: results, wide: wide)
                    Divider().overlay(Ink.stroke).padding(.leading, 74)
                }
            }.padding(.top, -14)
        }
    }
}

private struct TrackTableHeading: View {
    let count: Int
    var wide = true

    var body: some View {
        HStack(spacing: 14) {
            Text(count == 1 ? "1 TRACK" : "\(count) TRACKS").smallLabel()
            Spacer(minLength: 0)
            if wide {
                TrackColumns(asset: nil).smallLabel()
                Color.clear.frame(width: 24, height: 1)
            }
        }
    }
}

private struct TrackColumns: View {
    let asset: FfiSauceAsset?

    var body: some View {
        HStack(spacing: 14) {
            Text(asset.map { $0.album.isEmpty ? "—" : $0.album } ?? "ALBUM")
                .frame(width: 124, alignment: .leading)
            Text(asset?.formatLabel ?? "FORMAT").frame(width: 74, alignment: .leading)
            Text(asset.map { playbackTime($0.durationSecs) } ?? "TIME")
                .monospacedDigit().frame(width: 54, alignment: .trailing)
        }.lineLimit(1).foregroundStyle(Ink.secondary)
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
    var wide = false
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature
    @State private var addToList = false
    @State private var confirmingRemoval = false

    var body: some View {
        let selected = store.current?.sauceId == asset.sauceId
        Button { play() } label: {
            HStack(spacing: 14) {
                Thumbnail(asset: asset)
                VStack(alignment: .leading, spacing: 4) {
                    Text(asset.displayTitle).font(.headline).lineLimit(1)
                    Text(asset.displayArtist).font(.subheadline).lineLimit(1).foregroundStyle(Ink.secondary)
                    HStack(spacing: 5) {
                        Badge(text: wide ? "v\(asset.version)" : "\(asset.formatLabel) · v\(asset.version)")
                        if store.sharedIDs.contains(asset.sauceId) { Badge(text: "SHARED", highlighted: true) }
                        else if asset.source == .synced { Badge(text: "SYNCED", highlighted: true) }
                        if asset.lyricsMode == .synced { Badge(text: "LRC") }
                    }
                }
                Spacer(minLength: 0)
                if wide { TrackColumns(asset: asset).font(.subheadline) }
                Group {
                    if store.loadingID == asset.sauceId {
                        ProgressView()
                    } else {
                        Image(systemName: selected && store.playing ? "waveform" : "play.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(selected ? signature.accent : Ink.secondary)
                    }
                }.frame(width: 24)
            }.padding(.vertical, 12).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.loadingID != nil || store.savingID == asset.sauceId)
        .contextMenu {
            Button("Play Now", systemImage: "play.fill") { play() }
            if !store.sharedIDs.contains(asset.sauceId) {
                Button("Edit Track", systemImage: "pencil") { store.openEditor(asset) }
            }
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

    private func play() {
        store.select(asset, within: queue)
        if store.sharedIDs.contains(asset.sauceId) { store.tab = .player }
    }
}

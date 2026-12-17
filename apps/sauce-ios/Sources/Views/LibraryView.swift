import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var store: SauceAppStore
    @State private var picking = false
    @State private var folderMode = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ScreenHeading(title: "Library")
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
                        .frame(width: 48, height: 48).obsidianPanel(radius: 14)
                    }.accessibilityLabel("Refresh")
                }
                .disabled(store.scanning)
                if store.assets.isEmpty {
                    VStack(spacing: 16) {
                        Artwork(image: nil, radius: 22).frame(width: 126, height: 126)
                            .rotationEffect(.degrees(-8))
                            .padding(.bottom, 12)
                        Text(store.scanning ? "Finding music…" : "Your library starts here")
                            .font(.title3.bold())
                        Text("Import a track, link a folder in Files, or bring over your latest mix from your PC.")
                            .foregroundStyle(Ink.secondary).font(.subheadline).multilineTextAlignment(.center)
                        Button("Open Sync") { store.tab = .sync }.font(.subheadline.bold())
                            .padding(.vertical, 10)
                    }
                    .padding(28).frame(maxWidth: .infinity).padding(.top, 32)
                } else {
                    HStack {
                        Text(store.assets.count == 1 ? "1 TRACK" : "\(store.assets.count) TRACKS").smallLabel()
                        Spacer()
                        if store.scanning { Text("Updating…").font(.caption).foregroundStyle(Ink.secondary) }
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(store.assets, id: \.sauceId) { asset in
                            TrackRow(asset: asset)
                            Divider().overlay(Ink.stroke).padding(.leading, 74)
                        }
                    }
                    .padding(.top, -14)
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 24)
        }
        .background(Ink.canvas)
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
}

private struct TrackRow: View {
    @EnvironmentObject private var store: SauceAppStore
    @State private var image: UIImage?
    let asset: FfiSauceAsset

    var body: some View {
        let selected = store.current?.sauceId == asset.sauceId
        Button { store.select(asset) } label: {
            HStack(spacing: 14) {
                Artwork(image: image).frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 4) {
                    Text(asset.displayTitle).font(.headline).lineLimit(1)
                    Text(asset.displayArtist).font(.subheadline).lineLimit(1).foregroundStyle(Ink.secondary)
                    HStack(spacing: 5) {
                        badge("\(asset.formatLabel) · v\(asset.version)")
                        if asset.source == .synced { badge("SYNCED") }
                        if asset.lyricsMode == .synced { badge("LRC") }
                    }
                }
                Spacer(minLength: 0)
                if store.loadingID == asset.sauceId {
                    ProgressView()
                } else {
                    Image(systemName: selected && store.playing ? "waveform" : "play.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(selected ? Ink.primary : Ink.secondary)
                }
            }
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.loadingID != nil)
        .task(id: asset.blake3Hash) {
            let loaded = await store.thumbnail(for: asset)
            if !Task.isCancelled { image = loaded }
        }
    }

    private func badge(_ label: String) -> some View {
        Text(label).font(.system(size: 10, weight: .medium, design: .monospaced))
            .lineLimit(1).foregroundStyle(Ink.secondary)
            .padding(.horizontal, 6).padding(.vertical, 3).background(Ink.stroke, in: Capsule())
    }
}

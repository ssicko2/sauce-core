import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit

private struct MetadataDraft: Equatable {
    var title = ""
    var artist = ""
    var album = ""
    var bpm = ""
    var key = ""
    var kind = FfiAssetKind.song

    init() {}

    init(_ metadata: FfiTrackMetadata, track: FfiSauceAsset) {
        let filenameFallback = track.source == .synced && metadata.title == track.sauceId
        title = metadata.title.isEmpty || filenameFallback ? track.displayTitle : metadata.title
        let name = metadata.artist == "Unknown artist" || metadata.artist.isEmpty ? track.artist : metadata.artist
        artist = name == "Unknown artist" ? "" : name
        album = metadata.album.isEmpty ? track.album : metadata.album
        bpm = metadata.bpm.map { String($0) } ?? track.bpm.map { String(format: "%.0f", $0) } ?? ""
        key = metadata.musicalKey.isEmpty ? (track.musicalKey ?? "") : metadata.musicalKey
        kind = track.kind
    }

    var validBPM: Bool { bpm.isEmpty || (UInt32(bpm) ?? 0) > 0 }

    func patch(since old: Self) -> FfiMetadataPatch {
        let newBPM: UInt32? = bpm == old.bpm ? nil : (UInt32(bpm) ?? 0)
        return FfiMetadataPatch(kind: kind, title: title == old.title ? nil : title,
            artist: artist == old.artist ? nil : artist, album: album == old.album ? nil : album,
            albumArtist: nil, year: nil, genre: nil, bpm: newBPM, musicalKey: key == old.key ? nil : key)
    }
}

private enum ImportChoice {
    case artwork, lyrics
    var types: [UTType] {
        switch self {
        case .artwork: return [.png, .jpeg, .webP, .heic]
        case .lyrics: return [.plainText, UTType(filenameExtension: "lrc") ?? .text]
        }
    }
}

struct EditView: View {
    @EnvironmentObject private var store: SauceAppStore
    @State private var track: FfiSauceAsset?
    @State private var draft = MetadataDraft()
    @State private var original = MetadataDraft()
    @State private var cover: UIImage?
    @State private var duration = 0.0
    @State private var text = ""
    @State private var sidecar = true
    @State private var fetching = false
    @State private var picking = false
    @State private var choice = ImportChoice.artwork
    @State private var photo: PhotosPickerItem?
    @State private var photoPicker = false
    @State private var busy = false
    @State private var failure: String?
    @State private var metadataSaved: String?
    @State private var lyricsSaved: String?

    private var selected: FfiSauceAsset? {
        let requested = store.editorRequest?.trackID ?? store.current?.sauceId
        return store.assets.first(where: { $0.sauceId == requested }) ?? store.assets.first
    }

    private var locked: Bool { busy || store.savingID != nil || store.changingLibrary || store.scanning }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Color.clear.frame(height: 1).id("top")
                    if let selection = selected {
                        selector(selection)
                        if store.sharedIDs.contains(selection.sauceId) {
                            Label("Shared tracks are read-only. Export a mix to edit your own copy.", systemImage: "lock")
                                .font(.subheadline).foregroundStyle(Ink.secondary).studioGlass()
                        } else if let failure {
                            ContentUnavailableView("Couldn’t open track", systemImage: "exclamationmark.triangle",
                                                   description: Text(failure))
                            Button("Try Again") { Task { await open(selection) } }.buttonStyle(ActionStyle())
                        } else if let track, track.sauceId == selection.sauceId {
                            if track.version != selection.version || track.blake3Hash != selection.blake3Hash {
                                Button("Track changed · Reload v\(selection.version)") {
                                    Task { await open(selection) }
                                }.buttonStyle(ActionStyle())
                            }
                            artwork
                            metadataForm
                            lyricsStudio.id("lyrics")
                        } else {
                            ProgressView("Opening track…").frame(maxWidth: .infinity).padding(48)
                        }
                    } else {
                        ContentUnavailableView {
                            Label("No tracks to edit", systemImage: "square.and.pencil")
                        } description: {
                            Text("Add a song or beat to start editing.")
                        } actions: {
                            Button("Open Library") {
                                store.showingEditor = false
                                store.tab = .library
                            }.buttonStyle(ActionStyle(light: true))
                        }
                    }
                }
                .disabled(locked)
                .padding(.horizontal, 20).padding(.bottom, 28)
            }
            .clipped()
            .background { Ink.canvas.ignoresSafeArea() }
            .scrollDismissesKeyboard(.interactively)
            .overlay(alignment: .top) {
                if locked { ProgressView().padding(12).background(.regularMaterial, in: Circle()) }
            }
            .task(id: selected?.sauceId) {
                guard let selection = selected else { track = nil; return }
                if track?.sauceId != selection.sauceId { await open(selection) }
            }
            .onChange(of: track?.sauceId) { _, _ in scroll(reader) }
            .onChange(of: store.editorRequest?.id, initial: true) { _, _ in scroll(reader) }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Text("Edit Track & Lyrics").font(.title2.bold())
                Spacer()
                Button("Done") { store.showingEditor = false }
                    .font(.headline).frame(minHeight: 44).disabled(busy || store.savingID != nil)
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
            .background(Ink.chrome)
        }
        .interactiveDismissDisabled(busy || store.savingID != nil)
        .photosPicker(isPresented: $photoPicker, selection: $photo, matching: .images)
        .onChange(of: photo) { _, selection in
            guard let selection else { return }
            photo = nil
            Task { await importPhoto(selection) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: choice.types) { result in
            switch result {
            case .success(let url): Task { await importFile(url, as: choice) }
            case .failure(let error): store.message = error.localizedDescription
            }
        }
        .sheet(isPresented: $fetching) {
            LyricsVersionPickerSheet(title: draft.title, artist: draft.artist, duration: duration) {
                text = $0
                sidecar = true
            }
        }
    }

    private func scroll(_ reader: ScrollViewProxy) {
        guard track != nil else { return }
        let target = store.editorRequest?.lyrics == true ? "lyrics" : "top"
        reader.scrollTo(target, anchor: .top)
    }

    private func selector(_ selection: FfiSauceAsset) -> some View {
        Menu {
            ForEach(store.assets, id: \.sauceId) { item in
                Button {
                    if selection.sauceId != item.sauceId { store.openEditor(item) }
                } label: {
                    Text("\(item.displayTitle) · \(item.displayArtist)")
                    if selection.sauceId == item.sauceId { Image(systemName: "checkmark") }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "music.note")
                Text(selection.displayTitle).font(.headline).lineLimit(1)
                Spacer()
                Badge(text: "v\(selection.version)", highlighted: true)
                Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
            }
            .padding(.horizontal, 18).frame(height: 52).background(Ink.recessed, in: Capsule())
        }.buttonStyle(.plain)
    }

    private var artwork: some View {
        VStack(spacing: 13) {
            Button { photoPicker = true } label: {
                Artwork(image: cover, radius: 18)
                    .frame(maxWidth: 288)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "camera.fill").frame(width: 40, height: 40)
                            .background(.regularMaterial, in: Circle()).padding(12)
                    }
            }.buttonStyle(.plain).accessibilityLabel("Choose cover from Photos")
            HStack(spacing: 8) {
                Button("Choose from Photos") { photoPicker = true }.buttonStyle(ActionStyle())
                Button("Choose from Files") { choice = .artwork; picking = true }.buttonStyle(ActionStyle())
            }
            Text("Choosing a cover saves it immediately.").font(.caption).foregroundStyle(Ink.secondary)
        }
    }

    private var metadataForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Track details").font(.title3.bold())
                Spacer()
                if let metadataSaved { Badge(text: metadataSaved, highlighted: true) }
            }
            field("Title", text: $draft.title)
            field("Artist", text: $draft.artist)
            field("Album", text: $draft.album)
            HStack(spacing: 12) {
                field("BPM", text: $draft.bpm).keyboardType(.numberPad)
                field("Musical key", text: $draft.key, hint: "F# min")
            }
            if !draft.validBPM { Text("Use a positive whole number.").font(.caption).foregroundStyle(.red) }
            Picker("Asset kind", selection: $draft.kind) {
                Text("Song").tag(FfiAssetKind.song)
                Text("Beat").tag(FfiAssetKind.beat)
                Text("Loop").tag(FfiAssetKind.loop)
                Text("WIP").tag(FfiAssetKind.wip)
            }.pickerStyle(.segmented)
            Button("Save Metadata") {
                Task {
                    if await commit(.metadata(draft.patch(since: original))) { original = draft }
                }
            }
            .buttonStyle(ActionStyle(light: true)).disabled(!draft.validBPM || draft == original)
        }
        .padding(18).obsidianPanel()
        .onChange(of: draft) { _, _ in metadataSaved = nil }
    }

    private func field(_ name: String, text: Binding<String>, hint: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name.uppercased()).smallLabel()
            TextField(hint ?? name, text: text)
                .autocorrectionDisabled().padding(12)
                .background(Ink.recessed, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var lyricsStudio: some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let timed = text.range(of: #"\[[0-9]{1,9}:[0-5][0-9](?:[.:][0-9]{1,3})?\]"#,
                               options: .regularExpression) != nil
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Lyrics").font(.title3.bold())
                Badge(text: empty ? "NONE" : (timed ? "SYNCED" : "PLAIN"), highlighted: timed)
                Spacer()
                if let lyricsSaved { Badge(text: lyricsSaved, highlighted: true) }
            }
            HStack {
                Button("Fetch Lyrics") { fetching = true }
                Button("Load .lrc / .txt") { choice = .lyrics; picking = true }
            }.buttonStyle(SmallPill())
            HStack {
                Group {
                    Button("−0.1s") { nudge(-0.1) }
                    Button("+0.1s") { nudge(0.1) }
                }.disabled(!timed).opacity(timed ? 1 : 0.4)
                Spacer()
                Button("Clear", role: .destructive) { text = "" }.disabled(empty)
            }.buttonStyle(SmallPill())
            TextEditor(text: $text)
                .font(.system(.subheadline, design: .monospaced))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .scrollContentBackground(.hidden).frame(minHeight: 270).padding(9)
                .background(Ink.recessed, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityLabel("Lyrics text")
            Toggle("Write sidecar .lrc file", isOn: $sidecar).tint(Ink.active).font(.subheadline).disabled(!timed)
            if track?.lrcPath != nil && !(timed && sidecar) {
                Text("This saves embedded lyrics only. Playback will still use the existing .lrc file.")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            Button("Save Lyrics") {
                Task { await commit(.lyrics(text, sidecar: timed && sidecar)) }
            }.buttonStyle(ActionStyle(light: true)).disabled(empty)
        }
        .padding(18).obsidianPanel()
        .onChange(of: text) { _, _ in lyricsSaved = nil }
    }

    private func open(_ selection: FfiSauceAsset) async {
        track = nil
        failure = nil
        do {
            let data = try await store.editorData(for: selection)
            guard !Task.isCancelled, selected?.sauceId == selection.sauceId else { return }
            draft = MetadataDraft(data.metadata, track: selection)
            original = draft
            cover = data.image
            duration = data.metadata.durationSecs > 0 ? data.metadata.durationSecs : selection.durationSecs
            text = data.words.rawText
            sidecar = true
            metadataSaved = nil
            lyricsSaved = nil
            track = selection
        } catch {
            if !Task.isCancelled, selected?.sauceId == selection.sauceId { failure = error.localizedDescription }
        }
    }

    @discardableResult
    private func commit(_ change: TrackChange) async -> Bool {
        guard let track, track.sauceId == selected?.sauceId else { return false }
        do {
            let saved = try await store.save(change, for: track)
            guard self.track?.sauceId == track.sauceId else { return false }
            self.track = saved
            let note = "Saved v\(track.version) → v\(saved.version)"
            switch change {
            case .metadata: metadataSaved = note
            case .lyrics: lyricsSaved = note
            case .artwork: break
            }
            return true
        } catch {
            store.message = error.localizedDescription
            return false
        }
    }

    private func nudge(_ seconds: Double) {
        let source = text
        Task {
            busy = true
            defer { busy = false }
            let shifted = await store.shiftLyrics(source, by: seconds)
            if source == text { text = shifted }
        }
    }

    private func importPhoto(_ item: PhotosPickerItem) async {
        busy = true
        defer { busy = false }
        let id = track?.sauceId
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try await embed(data, for: id)
        } catch { store.message = error.localizedDescription }
    }

    private func importFile(_ url: URL, as type: ImportChoice) async {
        busy = true
        defer { busy = false }
        let id = track?.sauceId
        do {
            let data = try await Task.detached { try FilesBookmarkManager.readSelection(url) }.value
            guard track?.sauceId == id else { return }
            switch type {
            case .artwork: try await embed(data, for: id)
            case .lyrics:
                let utf16 = data.starts(with: [255, 254]) || data.starts(with: [254, 255])
                guard let words = String(data: data, encoding: utf16 ? .utf16 : .utf8) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                text = words.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
                sidecar = true
            }
        } catch { store.message = error.localizedDescription }
    }

    private func embed(_ data: Data, for id: String?) async throws {
        let (preview, png) = try await Task.detached { try CoverCache.prepareForEmbedding(data) }.value
        guard track?.sauceId == id else { return }
        let old = cover
        cover = preview
        let saved = await commit(.artwork(png))
        if !saved, track?.sauceId == id { cover = old }
    }
}

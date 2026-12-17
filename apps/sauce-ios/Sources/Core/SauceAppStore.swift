import Foundation
import Combine
import UIKit

enum SauceTab: Hashable { case library, player, edit, sync }

struct EditorRequest: Identifiable {
    let id = UUID()
    let trackID: String
    let lyrics: Bool
}

enum TrackChange {
    case metadata(FfiMetadataPatch)
    case artwork(Data)
    case lyrics(String, sidecar: Bool)
}

enum PlaylistChange {
    case create(String, first: String?)
    case add(String, tracks: [String])
    case remove(String, track: String)
    case delete(String)
}

struct EditorData {
    let metadata: FfiTrackMetadata
    let words: FfiLyricsData
    let image: UIImage?
}

struct LibrarySnapshot {
    let tracks: [FfiSauceAsset]
    let lists: [FfiPlaylist]
    let members: [String: [String]]

    static func read(_ core: SauceCore) throws -> Self {
        let tracks = try core.listAssets(kindFilter: nil, searchQuery: nil).sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.sauceId < $1.sauceId : comparison == .orderedAscending
        }
        let lists = try core.listPlaylists()
        var members: [String: [String]] = [:]
        for list in lists {
            members[list.playlistId] = try core.listPlaylistAssets(playlistId: list.playlistId).map(\.sauceId)
        }
        return Self(tracks: tracks, lists: lists, members: members)
    }
}

@MainActor
final class PlaybackClock: ObservableObject {
    @Published var snapshot: FfiPlaybackSnapshot?
}

enum LibraryAction {
    case refresh
    case files([URL])
    case folder(URL)
}

@MainActor
final class SauceAppStore: ObservableObject {
    @Published var tab: SauceTab = .library
    @Published var message: String?
    @Published private(set) var ready = false
    @Published private(set) var startupError: String?
    @Published private(set) var assets = [FfiSauceAsset]()
    @Published private(set) var scanning = false
    @Published private(set) var loadingID: String?
    @Published private(set) var current: FfiSauceAsset?
    @Published private(set) var cover: UIImage?
    @Published private(set) var lyrics: FfiLyricsData?
    @Published private(set) var playing = false
    @Published private(set) var palette = CoverPalette.fallback
    @Published private(set) var playlists = [FfiPlaylist]()
    @Published private(set) var members = [String: [String]]()
    @Published private(set) var editorRequest: EditorRequest?
    @Published private(set) var savingID: String?
    @Published private(set) var changingLibrary = false
    @Published private(set) var toast: String?
    @Published private(set) var shuffle = false
    @Published var repeatOne = false

    let clock = PlaybackClock()
    let sync = SyncController()
    private let covers = CoverCache()
    private let palettes = CoverPaletteExtractor()
    private var queue = [String]()
    private var originalOrder = [String]()
    private var toastTask: Task<Void, Never>?
    private var core: SauceCore?
    private var audio: AudioHostEngine?
    private var files: FilesBookmarkManager?
    private var ticker: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var starting = false
    private var playAfterLoad = false

    func start() async {
        guard !starting, !ready else { return }
        starting = true
        startupError = nil
        defer { starting = false }
        let name = UIDevice.current.name
        do {
            let (bridge, documents) = try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                         appropriateFor: nil, create: true)
                let docs = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
                let synced = docs.appendingPathComponent("Synced", isDirectory: true)
                try fm.createDirectory(at: synced, withIntermediateDirectories: true)
                let config = FfiCoreConfig(dbPath: support.appendingPathComponent("sauce.db").path,
                                           syncDir: synced.path, deviceName: name, syncRole: .bidirectional,
                                           identityEncryptionKey: try KeychainKeyStore.loadOrCreate())
                return (try SauceCore(config: config), docs)
            }.value
            core = bridge
            files = FilesBookmarkManager(documents: documents, core: bridge)
            let host = AudioHostEngine(core: bridge)
            host.onCommand = { [weak self] in self?.send($0) }
            host.onError = { [weak self] in self?.message = $0.localizedDescription }
            audio = host
            clock.snapshot = bridge.getPlaybackSnapshot()
            sync.attach(bridge) { [weak self] in self?.reloadLibrary() }
            ready = true
            reloadLibrary()
            updateLibrary(.refresh)
        } catch {
            startupError = error.localizedDescription
        }
    }

    func updateLibrary(_ action: LibraryAction) {
        guard !scanning, savingID == nil, !changingLibrary, let files else { return }
        scanning = true
        Task {
            defer { scanning = false }
            do {
                let issues: [String]
                switch action {
                case .refresh: issues = try await files.refresh()
                case .files(let urls): issues = try await files.importFiles(urls)
                case .folder(let url): issues = try await files.link(url)
                }
                reloadLibrary()
                if let issue = issues.first {
                    message = issues.count == 1 ? issue : "\(issue)\n\(issues.count - 1) more issues"
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func reloadLibrary() {
        guard let core else { return }
        reloadTask?.cancel()
        reloadTask = Task {
            do {
                let snapshot = try await Task.detached(priority: .utility) { try LibrarySnapshot.read(core) }.value
                if !Task.isCancelled { apply(snapshot) }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    func thumbnail(for asset: FfiSauceAsset) async -> UIImage? {
        guard let core else { return nil }
        return await covers.image(for: asset, pixels: 160, core: core)
    }

    private func apply(_ snapshot: LibrarySnapshot) {
        assets = snapshot.tracks
        playlists = snapshot.lists
        members = snapshot.members
    }

    func select(_ asset: FfiSauceAsset, within tracks: [FfiSauceAsset]? = nil) {
        guard loadingID == nil, savingID != asset.sauceId, !changingLibrary else { return }
        originalOrder = (tracks ?? assets).map(\.sauceId)
        orderQueue(start: asset.sauceId)
        load(asset)
    }

    func toggleShuffle() {
        shuffle.toggle()
        if let current { orderQueue(start: current.sauceId) }
    }

    private func orderQueue(start: String) {
        queue = shuffle ? [start] + originalOrder.filter { $0 != start }.shuffled() : originalOrder
    }

    private func load(_ asset: FfiSauceAsset) {
        guard let core, loadingID == nil, savingID != asset.sauceId, !changingLibrary else { return }
        send(.pause)
        loadingID = asset.sauceId
        playAfterLoad = true
        Task {
            do {
                let (snapshot, words, track) = try await Task.detached(priority: .userInitiated) {
                    try FilesBookmarkManager.withScopedAccess(for: asset.filePath) {
                        let loaded = try core.loadTrack(audioPath: asset.filePath, stemPaths: nil)
                        let text = try? core.loadLyrics(audioPath: asset.filePath)
                        // The smoke sender can supply just a filename. Fill missing
                        // Now Playing fields without creating a local revision.
                        var track = asset
                        if asset.source == .synced, asset.artist.isEmpty,
                           let tags = try? core.readTrackMetadata(audioPath: asset.filePath) {
                            track.artist = tags.artist
                            if track.album.isEmpty { track.album = tags.album }
                        }
                        return (loaded, text, track)
                    }
                }.value
                current = track
                lyrics = words
                clock.snapshot = snapshot
                audio?.setArtwork(nil)
                loadingID = nil
                if playAfterLoad { send(.play) } else { publishPlayback() }
                await updateArtwork(for: track, core: core)
            } catch {
                loadingID = nil
                message = error.localizedDescription
            }
        }
    }

    func send(_ command: TransportCommand) {
        guard let core, let audio else { return }
        do {
            switch command {
            case .toggle: send(playing ? .pause : .play)
            case .play:
                if loadingID != nil { playAfterLoad = true; return }
                guard current != nil else {
                    if let first = assets.first { select(first) }
                    return
                }
                try audio.play()
                publishPlayback()
                startClock()
            case .pause:
                playAfterLoad = false
                ticker?.cancel()
                audio.pause()
                publishPlayback()
            case .seek(let seconds):
                guard loadingID == nil else { return }
                try core.seek(positionSecs: seconds)
                publishPlayback()
            case .next: skip(1)
            case .previous: skip(-1)
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func updateArtwork(for track: FfiSauceAsset, core: SauceCore) async {
        let image = await covers.image(for: track, pixels: 1100, core: core)
        let colors = await palettes.palette(for: track, cover: image)
        guard current?.sauceId == track.sauceId, current?.version == track.version else { return }
        cover = image
        palette = colors
        audio?.setArtwork(image)
        publishPlayback()
    }

    private func skip(_ step: Int, automatic: Bool = false) {
        guard !queue.isEmpty, loadingID == nil else { return }
        let index = queue.firstIndex { $0 == current?.sauceId } ?? (step > 0 ? -1 : 0)
        if automatic && index + step == queue.count { return }
        let id = queue[(index + step + queue.count) % queue.count]
        if let next = assets.first(where: { $0.sauceId == id }) { load(next) }
    }

    private func publishPlayback() {
        guard let core else { return }
        let snapshot = core.getPlaybackSnapshot()
        clock.snapshot = snapshot
        if playing != snapshot.isPlaying { playing = snapshot.isPlaying }
        if let current { audio?.updateNowPlaying(current, snapshot: snapshot) }
    }

    private func startClock() {
        ticker?.cancel()
        guard playing else { return }
        ticker = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(55)) } catch { return }
                guard let self, let core = self.core else { return }
                let state = core.getPlaybackSnapshot()
                self.clock.snapshot = state
                guard state.isPlaying else {
                    self.send(.pause)
                    if self.repeatOne { self.send(.play) }
                    else { self.skip(1, automatic: true) }
                    return
                }
                tick += 1
                if tick % 18 == 0, let current = self.current {
                    self.audio?.updateNowPlaying(current, snapshot: state)
                }
            }
        }
    }

    func editDSP(_ edit: (inout FfiDspParams) -> Void) {
        guard let core, var params = clock.snapshot?.dsp else { return }
        edit(&params)
        core.setDspParams(params: params)
        clock.snapshot = core.getPlaybackSnapshot()
    }

    func editSpeed(_ edit: (inout FfiTimePitchParams) -> Void) {
        guard let core, var params = clock.snapshot?.timePitch else { return }
        edit(&params)
        core.setTimePitchParams(params: params)
        publishPlayback()
    }

    func resetMix() {
        guard let core else { return }
        core.resetDsp()
        core.setTimePitchParams(params: FfiTimePitchParams(pitchSemitones: 0, tempo: 1, vinylLink: false))
        publishPlayback()
    }

    deinit {
        ticker?.cancel()
        reloadTask?.cancel()
        toastTask?.cancel()
    }
}

extension SauceAppStore {
    func openEditor(_ asset: FfiSauceAsset, lyrics: Bool = false) {
        editorRequest = EditorRequest(trackID: asset.sauceId, lyrics: lyrics)
        tab = .edit
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        toast = text
        toastTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.toast = nil
        }
    }

    func playlistTracks(_ id: String) -> [FfiSauceAsset] {
        let index = Dictionary(uniqueKeysWithValues: assets.map { ($0.sauceId, $0) })
        return (members[id] ?? []).compactMap { index[$0] }
    }

    @discardableResult
    func changePlaylist(_ action: PlaylistChange) async -> Bool {
        guard let core, !changingLibrary else { return false }
        changingLibrary = true
        defer { changingLibrary = false }
        do {
            let confirmation = try await Task.detached(priority: .userInitiated) { () throws -> String in
                switch action {
                case .create(let name, let first):
                    let list = try core.createPlaylist(name: name)
                    if let first { try core.addAssetToPlaylist(playlistId: list.playlistId, sauceId: first) }
                    return "Created \(list.name)"
                case .delete(let id):
                    try core.deletePlaylist(playlistId: id)
                    return "Playlist deleted"
                case .add(let id, let tracks):
                    for track in tracks { try core.addAssetToPlaylist(playlistId: id, sauceId: track) }
                    return tracks.count == 1 ? "Track added" : "\(tracks.count) tracks added"
                case .remove(let id, let track):
                    try core.removeAssetFromPlaylist(playlistId: id, sauceId: track)
                    return "Removed from playlist"
                }
            }.value
            reloadLibrary()
            await reloadTask?.value
            showToast(confirmation)
            return true
        } catch {
            reloadLibrary()
            message = error.localizedDescription
            return false
        }
    }

    func remove(_ track: FfiSauceAsset, deleteFile: Bool) async {
        guard let core, !changingLibrary, !scanning, savingID == nil, loadingID == nil else { return }
        changingLibrary = true
        defer { changingLibrary = false }
        let id = track.sauceId
        do {
            try await Task.detached {
                try FilesBookmarkManager.withScopedAccess(for: track.filePath) {
                    try core.deleteAsset(sauceId: id, deleteLocalFiles: deleteFile)
                }
            }.value
            if current?.sauceId == id {
                send(.pause)
                current = nil
                cover = nil
                lyrics = nil
                palette = .fallback
                audio?.clearNowPlaying()
            }
            queue.removeAll { $0 == id }
            originalOrder.removeAll { $0 == id }
            if editorRequest?.trackID == id { editorRequest = nil }
            assets.removeAll { $0.sauceId == id }
            await invalidateCover(id)
            reloadLibrary()
            showToast(deleteFile ? "File deleted" : "Removed from library")
        } catch { message = error.localizedDescription }
    }

    private func invalidateCover(_ id: String) async {
        await covers.invalidate(id)
        await palettes.invalidate(id)
    }

    func editorData(for track: FfiSauceAsset) async throws -> EditorData {
        guard let core else { throw FfiError.AssetMissing(sauceId: track.sauceId) }
        let (metadata, words) = try await Task.detached(priority: .userInitiated) {
            try FilesBookmarkManager.withScopedAccess(for: track.filePath) {
                let tags = try core.readTrackMetadata(audioPath: track.filePath)
                let lyrics = try core.loadLyrics(audioPath: track.filePath)
                return (tags, lyrics)
            }
        }.value
        let image = await covers.image(for: track, pixels: 1100, core: core)
        return EditorData(metadata: metadata, words: words, image: image)
    }

    func save(_ change: TrackChange, for track: FfiSauceAsset) async throws -> FfiSauceAsset {
        let id = track.sauceId
        guard let core, savingID == nil, !changingLibrary, !scanning, loadingID == nil else {
            throw FfiError.InvalidInput(message: "Finish the current operation before saving.")
        }
        savingID = id
        defer { savingID = nil }
        let result = try await Task.detached(priority: .userInitiated) {
            try FilesBookmarkManager.withScopedAccess(for: track.filePath) {
                guard let existing = try core.getAsset(sauceId: id), existing.version == track.version,
                      existing.filePath == track.filePath, existing.blake3Hash == track.blake3Hash else {
                    throw FfiError.InvalidInput(message: "This track changed. Reopen it before saving.")
                }
                let saved: FfiSauceAsset
                switch change {
                case .metadata(let patch):
                    saved = try core.updateAssetMetadata(sauceId: id, patch: patch)
                case .artwork(let data):
                    saved = try core.updateAssetCoverArt(sauceId: id, imageBytes: data)
                case .lyrics(let text, let sidecar):
                    saved = try core.saveAssetLyrics(sauceId: id, rawText: text, writeSidecarLrc: sidecar)
                }
                return (saved, try? core.loadLyrics(audioPath: saved.filePath))
            }
        }.value
        let saved = result.0
        await invalidateCover(id)
        if let index = assets.firstIndex(where: { $0.sauceId == id }) { assets[index] = saved }
        if current?.sauceId == id {
            current = saved
            lyrics = result.1
            publishPlayback()
            await updateArtwork(for: saved, core: core)
        }
        reloadLibrary()
        showToast("Saved  ·  v\(track.version) → v\(saved.version)")
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    let status = core.syncStatus()
                    if status.isRunning && status.syncEnabled {
                        try FilesBookmarkManager.withLibraryAccess {
                            try core.notifyLibraryChanged()
                        }
                    }
                }.value
            } catch {
                sync.reportPushFailure(error)
            }
        }
        return saved
    }

    func shiftLyrics(_ text: String, by seconds: Double) async -> String {
        guard let core else { return text }
        return await Task.detached(priority: .userInitiated) {
            core.shiftLrcTimestamps(rawLrc: text, offsetSecs: seconds)
        }.value
    }

    func fetchLyrics(title: String, artist: String, duration: Double) async throws -> [FfiLyricsCandidate] {
        guard let core else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            try core.fetchLyricsCandidates(title: title, artist: artist.isEmpty ? nil : artist,
                                            durationSecs: duration > 0 ? duration : nil)
        }.value
    }
}

import Foundation
import Combine
import UIKit

enum SauceTab: Hashable { case feed, library, player, sync }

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
    let shared: [SharedCollection]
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
        let shared = try core.listCollabDrops().filter { $0.direction == "incoming" }.map { drop in
            SharedCollection(drop: drop, tracks: try core.listDropTracks(dropId: drop.dropId))
        }
        return Self(tracks: tracks, shared: shared, lists: lists, members: members)
    }
}

@MainActor
final class PlaybackClock: ObservableObject {
    private(set) var motion = PlatterMotion()
    private(set) var sampledAt = ProcessInfo.processInfo.systemUptime
    @Published var snapshot: FfiPlaybackSnapshot? {
        didSet {
            sampledAt = ProcessInfo.processInfo.systemUptime
            motion.drive(tempo: snapshot?.timePitch.tempo ?? 1, playing: snapshot?.isPlaying == true, now: sampledAt)
        }
    }
}

enum LibraryAction {
    case refresh
    case files([URL])
    case folder(URL)
}

@MainActor
final class SauceAppStore: ObservableObject {
    @Published var tab: SauceTab = .library
    @Published var showingEditor = false
    @Published var importingAudio = false
    @Published var message: String?
    @Published private(set) var ready = false
    @Published private(set) var startupError: String?
    @Published private(set) var assets = [FfiSauceAsset]()
    @Published private(set) var sharedCollections = [SharedCollection]()
    private(set) var sharedIDs = Set<String>()
    var personalAssets: [FfiSauceAsset] { assets.filter { !sharedIDs.contains($0.sauceId) } }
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
    @Published var mixMode = false
    @Published private(set) var cachedStems: FfiStemPaths?
    @Published private(set) var loadedStems: FfiStemPaths?
    @Published private(set) var stemSplitState: StemSplitState = .idle
    @Published private(set) var stemCacheSummary = StemCacheSummary()
    @Published private(set) var lastSplitDiagnostics = ""
    private var resumeAfterSplit: String?
    @Published private(set) var splitTrackPath: String?
    @Published private(set) var cancellingSplit = false
    @Published private(set) var stemFilesBusy = false
    @Published var stemShare: StemShare?
    private var splitTask: Task<FfiStemPaths, Error>?
    private var cacheRefresh: Task<Void, Never>?
    @Published private(set) var exporting = false
    @Published private(set) var exportProgress: Double?
    @Published var bounce: MixBounce?
    private var waveforms = [String: [Float]]()

    let clock = PlaybackClock()
    let sync = SyncController()
    let account = AccountSyncController()
    lazy var feed = FeedController(store: self)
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
    private var beforeAudition: (dsp: FfiDspParams, speed: FfiTimePitchParams)?

    func start() async {
        guard !starting, !ready else { return }
        starting = true
        startupError = nil
        defer { starting = false }
        let name = UIDevice.current.name
        do {
            let (bridge, documents) = try await Task.detached(priority: .userInitiated) {
                StemSplitterService.cleanInterruptedJobs()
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
            refreshStemCacheSummary()
            files = FilesBookmarkManager(documents: documents, core: bridge)
            let host = AudioHostEngine(core: bridge)
            host.onCommand = { [weak self] command in
                self?.feed.stopPreview()
                self?.send(command)
            }
            host.onError = { [weak self] in self?.message = $0.localizedDescription }
            audio = host
            clock.snapshot = bridge.getPlaybackSnapshot()
            Task {
                await sync.attach(bridge) { [weak self] in self?.reloadLibrary() }
                await account.attach(bridge, sync: sync) { [weak self] in self?.reloadLibrary() }
            }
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

    func prepareFeedMedia(_ asset: FfiSauceAsset, start: Double, duration: Double?) async throws -> FeedMedia {
        guard let core, personalAssets.contains(where: {
            $0.sauceId == asset.sauceId && $0.filePath == asset.filePath && $0.blake3Hash == asset.blake3Hash
        }) else { throw AccountError.message("This track changed. Select it again in My Library.") }
        return try await FeedAudioExporter.prepare(asset, start: start, duration: duration, core: core, covers: covers)
    }

    private func apply(_ snapshot: LibrarySnapshot) {
        sharedCollections = snapshot.shared
        sharedIDs = Set(snapshot.shared.flatMap { $0.tracks.map(\.sauceId) })
        assets = snapshot.tracks
        playlists = snapshot.lists
        members = snapshot.members
    }

    func select(_ asset: FfiSauceAsset, within tracks: [FfiSauceAsset]? = nil) {
        guard loadingID == nil, savingID != asset.sauceId, !changingLibrary else { return }
        let shared = sharedCollections.first { $0.tracks.contains { $0.sauceId == asset.sauceId } }
        originalOrder = (tracks ?? shared?.tracks ?? personalAssets).map(\.sauceId)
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

    func playExport(_ asset: FfiSauceAsset) {
        originalOrder = personalAssets.map(\.sauceId)
        orderQueue(start: asset.sauceId)
        load(asset, audition: true)
    }

    private func load(_ asset: FfiSauceAsset, audition: Bool = false) {
        guard let core, loadingID == nil, savingID != asset.sauceId, !changingLibrary, !stemFilesBusy else { return }
        feed.stopPreview()
        send(.pause)
        loadingID = asset.sauceId
        playAfterLoad = true
        let auto = mixMode || UserDefaults.standard.bool(forKey: "autoLoadCachedStems")
        if case .error = stemSplitState { stemSplitState = .idle }
        Task {
            do {
                let (snapshot, words, track, cached, warning) = try await Task.detached(priority: .userInitiated) {
                    try FilesBookmarkManager.withScopedAccess(for: asset.filePath) {
                        let paths = MixFiles.stems(for: asset)
                        let loaded: FfiPlaybackSnapshot
                        var warning: String?
                        do {
                            loaded = try core.loadTrack(audioPath: asset.filePath, stemPaths: auto ? paths : nil)
                        } catch {
                            guard auto, paths != nil else { throw error }
                            warning = "Playing original. Cached stems could not load. \(error.localizedDescription)"
                            loaded = try core.loadTrack(audioPath: asset.filePath, stemPaths: nil)
                        }
                        let text = try? core.loadLyrics(audioPath: asset.filePath)
                        // The smoke sender can supply just a filename. Fill missing
                        // Now Playing fields without creating a local revision.
                        var track = asset
                        if asset.source == .synced, asset.artist.isEmpty,
                           let tags = try? core.readTrackMetadata(audioPath: asset.filePath) {
                            track.artist = tags.artist
                            if track.album.isEmpty { track.album = tags.album }
                        }
                        return (loaded, text, track, paths, warning)
                    }
                }.value
                current = track
                cachedStems = cached
                loadedStems = snapshot.stemMix.active ? cached : nil
                if let warning { message = warning }
                lyrics = words
                // The exported PCM already contains the effects and speed change.
                // Audition it once at unity, then restore the listening session.
                if audition {
                    if beforeAudition == nil { beforeAudition = (snapshot.dsp, snapshot.timePitch) }
                    core.resetDsp()
                    core.setTimePitchParams(params: FfiTimePitchParams(pitchSemitones: 0, tempo: 1, vinylLink: false))
                } else if let saved = beforeAudition {
                    core.setDspParams(params: saved.dsp)
                    core.setTimePitchParams(params: saved.speed)
                    beforeAudition = nil
                }
                clock.snapshot = core.getPlaybackSnapshot()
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
        // A user command, track change or interruption supersedes a split-induced pause.
        resumeAfterSplit = nil
        guard let core, let audio else { return }
        do {
            switch command {
            case .toggle: send(playing ? .pause : .play)
            case .play:
                feed.stopPreview()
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
                do { try await Task.sleep(for: .milliseconds(34)) } catch { return }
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
                if tick % 29 == 0, let current = self.current {
                    self.audio?.updateNowPlaying(current, snapshot: state)
                }
            }
        }
    }

    func editDSP(_ edit: (inout FfiDspParams) -> Void) {
        guard var params = getDspParams() else { return }
        edit(&params)
        setDspParams(params)
    }

    func setDspParams(_ params: FfiDspParams) {
        guard let core else { return }
        core.setDspParams(params: params)
        clock.snapshot = core.getPlaybackSnapshot()
    }

    func editSpeed(_ edit: (inout FfiTimePitchParams) -> Void) {
        guard var params = getTimePitchParams() else { return }
        edit(&params)
        setTimePitchParams(params)
    }

    func setTimePitchParams(_ params: FfiTimePitchParams) {
        guard let core else { return }
        core.setTimePitchParams(params: params)
        publishPlayback()
    }

    func resetMix() {
        guard let core, loadingID == nil else { return }
        resetDspParams()
        core.setTimePitchParams(params: FfiTimePitchParams(pitchSemitones: 0, tempo: 1, vinylLink: false))
        resetRegionParams()
        resetStemMixParams()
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
        showingEditor = true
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
                cachedStems = nil
                loadedStems = nil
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

// The playback snapshot is the single source of truth for clamped DSP values.
extension SauceAppStore {
    var outputRate: Double {
        guard let rate = audio?.sourceRate, rate > 0 else { return 48_000 }
        return rate
    }
    var stemsLoaded: Bool { loadedStems != nil }
    func getDspParams() -> FfiDspParams? { clock.snapshot?.dsp }
    func getTimePitchParams() -> FfiTimePitchParams? { clock.snapshot?.timePitch }
    func getRegionParams() -> FfiRegionParams? { clock.snapshot?.region }

    func resetDspParams() {
        guard let core else { return }
        core.resetDsp()
        clock.snapshot = core.getPlaybackSnapshot()
    }

    func setRegionParams(_ region: FfiRegionParams) {
        guard let core, loadingID == nil else { return }
        do {
            try core.setRegionParams(params: region)
            clock.snapshot = core.getPlaybackSnapshot()
        } catch { message = error.localizedDescription }
    }

    func resetRegionParams() {
        setRegionParams(FfiRegionParams(trimStartSecs: 0, trimEndSecs: 0,
                                        loopEnabled: false, loopStartSecs: 0, loopEndSecs: 0))
    }

    func getTrackWaveform(_ track: FfiSauceAsset) async throws -> [Float] {
        let key = track.blake3Hash
        if let hit = waveforms[key] { return hit }
        guard let core else { throw FfiError.AssetMissing(sauceId: track.sauceId) }
        let peaks = try await Task.detached(priority: .utility) {
            try FilesBookmarkManager.withScopedAccess(for: track.filePath) {
                try core.extractWaveform(audioPath: track.filePath, bins: 180)
            }
        }.value
        if waveforms.count >= 64, let first = waveforms.keys.first { waveforms.removeValue(forKey: first) }
        waveforms[key] = peaks
        return peaks
    }

    func setStemMixParams(_ change: (inout FfiStemMixParams) -> Void) {
        guard let core, stemsLoaded, loadingID == nil, var mix = clock.snapshot?.stemMix else { return }
        change(&mix)
        do {
            try core.setStemMixParams(params: mix)
            clock.snapshot = core.getPlaybackSnapshot()
        } catch { message = error.localizedDescription }
    }

    func resetStemMixParams() {
        let strip = FfiStemStrip(gain: 1, mute: false, solo: false)
        setStemMixParams {
            $0 = FfiStemMixParams(active: true, vocals: strip, drums: strip, bass: strip, other: strip)
        }
    }

    func loadTrackStems() {
        if !stemFilesBusy, let paths = cachedStems { replaceStems(paths) }
    }

    func importStems(from folder: URL, for track: FfiSauceAsset) async {
        guard splitTask == nil, !stemFilesBusy else { return }
        stemFilesBusy = true
        defer { stemFilesBusy = false; refreshStemCacheSummary() }
        do {
            let paths = try await Task.detached(priority: .userInitiated) {
                try MixFiles.importStems(from: folder, for: track)
            }.value
            guard current?.sauceId == track.sauceId, current?.blake3Hash == track.blake3Hash else { return }
            cachedStems = paths
            replaceStems(paths, freshImport: true)
        } catch { message = error.localizedDescription }
    }

    func clearTrackStems() { replaceStems(nil) }

    // UniFFI attaches files during loadTrack. A/B switching uses the live
    // stem mixer instead, so comparing the original never decodes again.
    private func replaceStems(_ paths: FfiStemPaths?, freshImport: Bool = false) {
        guard let core, let track = current, let state = clock.snapshot, let region = getRegionParams(),
              loadingID == nil, savingID == nil, !changingLibrary else { return }
        let resume = playing
        let attachLive = resume && paths != nil
        if !attachLive { send(.pause) }
        playAfterLoad = resume
        loadingID = track.sauceId
        Task {
            defer {
                loadingID = nil
                if playAfterLoad && !core.getPlaybackSnapshot().isPlaying { send(.play) }
                else { publishPlayback() }
            }
            do {
                do {
                    let loaded = try await Task.detached(priority: .userInitiated) {
                        try FilesBookmarkManager.withScopedAccess(for: track.filePath) {
                            try core.loadTrack(audioPath: track.filePath, stemPaths: paths)
                        }
                    }.value
                    loadedStems = paths
                    if attachLive && loaded.isPlaying { return }
                } catch {
                    if freshImport, let paths {
                        await Task.detached { MixFiles.discardFailedImport(paths, for: track) }.value
                        cachedStems = nil
                        refreshStemCacheSummary()
                    }
                    throw error
                }
                try core.setRegionParams(params: region)
                try core.seek(positionSecs: attachLive ? (clock.snapshot?.positionSecs ?? state.positionSecs) : state.positionSecs)
            } catch { message = error.localizedDescription }
        }
    }

    func exportMix() {
        guard let core, let track = current, let state = clock.snapshot,
              !exporting, !stemFilesBusy, loadingID == nil, savingID == nil else { return }
        guard assets.first(where: { $0.sauceId == track.sauceId })?.blake3Hash == track.blake3Hash else {
            message = "Load the updated track before exporting."
            return
        }
        let stems = state.stemMix.active ? loadedStems : nil
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(".bounce-\(UUID().uuidString)", isDirectory: true)
        let request = FfiExportRequest(audioPath: track.filePath,
            outputPath: folder.appendingPathComponent("mix.wav").path, stemPaths: stems,
            dsp: state.dsp, timePitch: state.timePitch, region: state.region, stemMix: state.stemMix)
        let end = state.region.trimEndSecs == 0 ? state.durationSecs : state.region.trimEndSecs
        let seconds = (end - state.region.trimStartSecs) / Double(state.timePitch.tempo)
        exporting = true
        exportProgress = nil
        Task {
            let poll = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                    let fraction = await Task.detached(priority: .utility) {
                        MixFiles.progress(in: folder, seconds: seconds)
                    }.value
                    guard !Task.isCancelled else { return }
                    if let fraction { exportProgress = fraction }
                }
            }
            defer {
                poll.cancel()
                exporting = false
                exportProgress = nil
            }
            do {
                let exported = try await Task.detached(priority: .userInitiated) {
                    try MixFiles.render(request, track: track, core: core)
                }.value
                reloadLibrary()
                await reloadTask?.value
                bounce = MixBounce(asset: exported)
            } catch { message = error.localizedDescription }
        }
    }
}

struct StemShare: Identifiable {
    let id = UUID()
    let files: [URL]
}

extension SauceAppStore {
    var canManageStems: Bool {
        splitTrackPath == nil && !stemFilesBusy && loadingID == nil && !exporting && savingID == nil && !changingLibrary
    }

    func refreshStemCacheSummary() {
        cacheRefresh?.cancel()
        cacheRefresh = Task {
            do {
                let summary = try await Task.detached(priority: .utility) { try StemSplitterService.summary() }.value
                if !Task.isCancelled { stemCacheSummary = summary }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    func refreshSplitDiagnostics() async {
        let contents = await Task.detached(priority: .utility) { StemSplitLog.read() }.value
        if !Task.isCancelled && contents != lastSplitDiagnostics { lastSplitDiagnostics = contents }
    }

    private func prepareForStemSession() async -> Bool {
        await covers.removeAll()
        await palettes.removeAll()
        guard !Task.isCancelled, StemSplitLog.availableMB < 700, playing,
              loadingID == nil, let current else { return resumeAfterSplit != nil }
        send(.pause)
        resumeAfterSplit = current.sauceId
        return true
    }

    func startStemSplitForCurrentTrack(quality: StemSplitQuality = .fast) {
        guard let track = current, let core, canManageStems else { return }
        guard assets.first(where: { $0.sauceId == track.sauceId })?.blake3Hash == track.blake3Hash else {
            message = "Reload the updated track before splitting."
            return
        }
        if cachedStems != nil { loadTrackStems(); return }
        splitTrackPath = track.filePath
        lastSplitDiagnostics = ""
        stemSplitState = stemCacheSummary.modelDownloaded ? .decoding :
            .downloadingModel(progress: 0, downloadedMB: 0, totalMB: Double(StemSplitterService.modelBytes) / 1e6)
        let previousIdle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let (updates, sink) = AsyncStream<StemSplitState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let preflight: StemPreflight = { [weak self] in
            guard let self else { return false }
            return await self.prepareForStemSession()
        }
        let job = Task.detached(priority: .utility) {
            defer { sink.finish() }
            return try await StemSplitterService.split(track, core: core, quality: quality,
                                                       preflight: preflight) { state in
                sink.yield(state)
            }
        }
        splitTask = job
        Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = previousIdle
                splitTask = nil
                splitTrackPath = nil
                cancellingSplit = false
                refreshStemCacheSummary()
            }
            for await state in updates {
                if case .decoding = state { refreshStemCacheSummary() }
                stemSplitState = state
            }
            let result = await job.result
            if let pausedID = resumeAfterSplit {
                resumeAfterSplit = nil
                if current?.sauceId == pausedID && loadingID == nil && !playing { send(.play) }
            }
            do {
                let paths = try result.get()
                stemSplitState = .idle
                // A long split may finish after a skip, remote update or metadata edit.
                guard current?.sauceId == track.sauceId, current?.blake3Hash == track.blake3Hash,
                      loadingID == nil else {
                    showToast("Stems saved for \(track.displayTitle)")
                    return
                }
                cachedStems = paths
                loadTrackStems()
            } catch {
                if job.isCancelled || error is CancellationError {
                    stemSplitState = .idle
                    showToast("Split cancelled")
                } else {
                    stemSplitState = .error(message: error.localizedDescription)
                    if current?.filePath != track.filePath { message = error.localizedDescription }
                }
            }
        }
    }

    func cancelStemSplit() {
        guard let splitTask else { return }
        cancellingSplit = true
        splitTask.cancel()
    }

    func saveCurrentStemsToExports() {
        guard !stemFilesBusy, let core, let track = current, let paths = loadedStems else { return }
        stemFilesBusy = true
        Task {
            defer { stemFilesBusy = false }
            do {
                let urls = try await Task.detached(priority: .userInitiated) {
                    try MixFiles.saveStems(paths, track: track, core: core)
                }.value
                stemShare = StemShare(files: urls)
            } catch { message = error.localizedDescription }
        }
    }

    func clearStemCache() { removeStemFiles(model: false) }
    func deleteStemModel() { removeStemFiles(model: true) }

    private func removeStemFiles(model: Bool) {
        guard canManageStems else { return }
        stemFilesBusy = true
        let track = current
        let unload = loadedStems.map { URL(fileURLWithPath: $0.vocals).deletingLastPathComponent()
            .deletingLastPathComponent().standardizedFileURL == StemSplitterService.cacheRoot.standardizedFileURL } ?? false
        Task {
            defer { stemFilesBusy = false; refreshStemCacheSummary() }
            do {
                try await Task.detached(priority: .utility) {
                    if model { try StemSplitterService.deleteModel() }
                    else { try StemSplitterService.clearCache() }
                }.value
            } catch { message = error.localizedDescription }
            if !model, let track, current?.sauceId == track.sauceId {
                let remaining = await Task.detached(priority: .utility) { MixFiles.stems(for: track) }.value
                cachedStems = remaining
                if unload && loadedStems != remaining { clearTrackStems() }
            }
        }
    }
}

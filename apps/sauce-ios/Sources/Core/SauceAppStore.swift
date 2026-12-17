import Foundation
import Combine
import UIKit

enum SauceTab: Hashable { case library, player, sync }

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

    let clock = PlaybackClock()
    let sync = SyncController()
    private let covers = CoverCache()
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
                                           syncDir: synced.path, deviceName: name, syncRole: .receiver,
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
        guard !scanning, let files else { return }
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
                let rows = try await Task.detached(priority: .utility) {
                    try core.listAssets(kindFilter: nil, searchQuery: nil).sorted {
                        let comparison = $0.title.localizedStandardCompare($1.title)
                        return comparison == .orderedSame ? $0.sauceId < $1.sauceId : comparison == .orderedAscending
                    }
                }.value
                if !Task.isCancelled { assets = rows }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    func thumbnail(for asset: FfiSauceAsset) async -> UIImage? {
        guard let core else { return nil }
        return await covers.image(for: asset, pixels: 160, core: core)
    }

    func select(_ asset: FfiSauceAsset) {
        guard let core, loadingID == nil else { return }
        send(.pause)
        loadingID = asset.sauceId
        playAfterLoad = true
        Task {
            do {
                let (snapshot, words, track) = try await Task.detached(priority: .userInitiated) {
                    try FilesBookmarkManager.withFileAccess(asset.filePath) {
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
                cover = nil
                audio?.setArtwork(nil)
                loadingID = nil
                if playAfterLoad { send(.play) } else { publishPlayback() }
                let image = await covers.image(for: asset, pixels: 1100, core: core)
                guard current?.blake3Hash == asset.blake3Hash else { return }
                cover = image
                audio?.setArtwork(image)
                publishPlayback()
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

    private func skip(_ step: Int) {
        guard !assets.isEmpty, loadingID == nil else { return }
        let index = assets.firstIndex { $0.sauceId == current?.sauceId } ?? (step > 0 ? -1 : 0)
        select(assets[(index + step + assets.count) % assets.count])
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
                    if let index = self.assets.firstIndex(where: { $0.sauceId == self.current?.sauceId }),
                       index + 1 < self.assets.count {
                        self.select(self.assets[index + 1])
                    }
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
    }
}

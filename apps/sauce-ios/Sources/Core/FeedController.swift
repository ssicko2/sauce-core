import AVFoundation
import Combine
import Foundation

struct FeedDraft {
    let track: FfiSauceAsset
    let title: String
    let artistCredit: String
    let caption: String
    let bpm: Int?
    let musicalKey: String?
    let start: Double
    let duration: Double?
    let drop: RemoteCollabDrop?
}

@MainActor
final class FeedController: ObservableObject {
    @Published private(set) var posts = [FeedPost]()
    @Published private(set) var selectedFilter = FeedFilter.all
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = false
    @Published private(set) var isPublishing = false
    @Published private(set) var publishStageText = ""
    @Published private(set) var publishedID: String?
    @Published private(set) var pendingLikes = Set<String>()
    @Published private(set) var deleting = Set<String>()
    @Published var errorMessage: String?

    @Published private(set) var playingPostId: String?
    @Published private(set) var isPreviewPlaying = false
    @Published private(set) var previewCurrentTime = 0.0
    @Published private(set) var previewDuration = 0.0

    private weak var store: SauceAppStore?
    private let account: AccountSyncController
    private let pageSize = 20
    private var offset = 0
    private var generation = 0
    private var pageLikes = [String: FeedLikeResult]()
    private var pageRemovals = Set<String>()
    private var lastLoad: Date?
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var playbackObserver: NSKeyValueObservation?
    private var notifications = [NSObjectProtocol]()

    init(store: SauceAppStore) {
        self.store = store
        account = store.account
    }

    deinit {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        for token in notifications { NotificationCenter.default.removeObserver(token) }
    }

    func resetAccount() {
        invalidatePage()
        stopPreview()
        posts = []
        lastLoad = nil
        offset = 0
        hasMore = false
        selectedFilter = .all
        pendingLikes.removeAll()
        deleting.removeAll()
        errorMessage = nil
    }

    func activate() async {
        if lastLoad.map({ Date().timeIntervalSince($0) < 60 }) != true && !isLoading { await refresh() }
    }

    private func invalidatePage() {
        generation += 1
        pageLikes.removeAll()
        pageRemovals.removeAll()
        isLoading = false
    }

    func refresh(filter: FeedFilter? = nil, more: Bool = false) async {
        if more && (isLoading || !hasMore) { return }
        if let filter, filter != selectedFilter {
            stopPreview()
            selectedFilter = filter
            posts = []
            offset = 0
            hasMore = false
            lastLoad = nil
        }
        invalidatePage()
        let requestID = generation
        let start = more ? offset : 0
        isLoading = true
        errorMessage = nil
        defer { if requestID == generation { isLoading = false } }
        do {
            var page = try await account.feedPage(filter: selectedFilter, limit: pageSize, offset: start)
            guard requestID == generation, !Task.isCancelled else { return }
            // Merge edits that overlapped the request without discarding a
            // newly selected filter or resurrecting a deleted post.
            hasMore = page.count == pageSize
            page.removeAll { pageRemovals.contains($0.id) }
            for index in page.indices {
                let id = page[index].id
                if pendingLikes.contains(id), let optimistic = posts.first(where: { $0.id == id }) {
                    page[index] = optimistic
                } else if let result = pageLikes[id] {
                    page[index].isLikedByMe = result.liked
                    page[index].likesCount = result.likesCount
                }
            }
            offset = (more ? offset : 0) + page.count
            if more {
                let seen = Set(posts.map(\.id))
                posts.append(contentsOf: page.filter { !seen.contains($0.id) })
            } else {
                posts = page
                if let id = playingPostId, !posts.contains(where: { $0.id == id }) { stopPreview() }
            }
            lastLoad = Date()
        } catch {
            if requestID == generation && !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    func toggleLike(_ id: String) async {
        guard let user = account.session?.userId, !deleting.contains(id),
              let index = posts.firstIndex(where: { $0.id == id }), pendingLikes.insert(id).inserted else { return }
        let previous = posts[index]
        posts[index].isLikedByMe.toggle()
        posts[index].likesCount = max(0, previous.likesCount + (previous.isLikedByMe ? -1 : 1))
        errorMessage = nil
        defer { pendingLikes.remove(id) }
        do {
            let result = try await account.authorized { try await $0.toggleFeedLike(session: $1, postId: id) }
            guard account.session?.userId == user else { return }
            if isLoading { pageLikes[id] = result }
            if let current = posts.firstIndex(where: { $0.id == id }) {
                posts[current].isLikedByMe = result.liked
                posts[current].likesCount = result.likesCount
            }
        } catch {
            guard account.session?.userId == user else { return }
            if let current = posts.firstIndex(where: { $0.id == id }) { posts[current] = previous }
            errorMessage = "Couldn’t update your like. \(error.localizedDescription)"
        }
    }

    func delete(_ post: FeedPost) async {
        guard account.session?.userId.lowercased() == post.authorId, !pendingLikes.contains(post.id),
              deleting.insert(post.id).inserted else { return }
        defer { deleting.remove(post.id) }
        do {
            try await account.authorized { try await $0.deleteFeedPost(session: $1, postId: post.id) }
            guard account.session?.userId.lowercased() == post.authorId else { return }
            if isLoading { pageRemovals.insert(post.id) }
            if playingPostId == post.id { stopPreview() }
            if posts.contains(where: { $0.id == post.id }) { offset = max(0, offset - 1) }
            posts.removeAll { $0.id == post.id }
            let media = [post.audioUrl, post.coverUrl].compactMap { $0 }
            do { try await account.authorized { try await $0.removeFeedMedia(session: $1, urls: media) } }
            catch { errorMessage = "Post deleted. The media could not be removed from public storage." }
        } catch { errorMessage = error.localizedDescription }
    }

    func publish(_ draft: FeedDraft) async -> Bool {
        guard let store, let user = account.session?.userId, !isPublishing else { return false }
        isPublishing = true
        errorMessage = nil
        publishStageText = "Preparing snippet…"
        defer { isPublishing = false; publishStageText = "" }
        var uploaded = [String]()
        var submitted = false
        do {
            let media = try await store.prepareFeedMedia(draft.track, start: draft.start, duration: draft.duration)
            guard account.session?.userId == user else { throw CancellationError() }
            let base = user.lowercased() + "/" + UUID().uuidString.lowercased()
            publishStageText = "Uploading media…"
            let audio = try await account.authorized {
                try await $0.uploadFeedMedia(session: $1, objectPath: base + "." + media.fileExtension,
                                             data: media.audio, contentType: media.contentType)
            }
            uploaded.append(audio)
            var cover: String?
            if let jpeg = media.cover {
                guard account.session?.userId == user else { throw CancellationError() }
                let url = try await account.authorized {
                    try await $0.uploadFeedMedia(session: $1, objectPath: base + ".jpg", data: jpeg, contentType: "image/jpeg")
                }
                uploaded.append(url)
                cover = url
            }
            guard account.session?.userId == user else { throw CancellationError() }
            if let drop = draft.drop, !account.outgoing.contains(where: {
                $0.id == drop.id && $0.ownerId == user && $0.canAttach && $0.extraKey == drop.extraKey
            }) { throw AccountError.message("This drop is no longer active. Choose another drop or detach it.") }
            let request = CreateFeedPostRequest(title: draft.title, artistCredit: draft.artistCredit, caption: draft.caption,
                bpm: draft.bpm, musicalKey: draft.musicalKey, audioUrl: audio, coverUrl: cover, durationSecs: media.duration,
                collabDropId: draft.drop?.id, collabExtraKey: draft.drop?.extraKey)
            publishStageText = "Publishing to Feed…"
            submitted = true
            let post = try await account.authorized { try await $0.createFeedPost(session: $1, request: request) }
            guard account.session?.userId == user else { return false }
            invalidatePage()
            stopPreview()
            let switchToAll = selectedFilter == .collabDrops && post.collabExtraKey == nil
            if switchToAll {
                selectedFilter = .all
                posts = []
                offset = 0
                hasMore = true
            }
            if !posts.contains(where: { $0.id == post.id }) { offset += 1 }
            posts.removeAll { $0.id == post.id }
            posts.insert(post, at: 0)
            publishedID = post.id
            store.tab = .feed
            if switchToAll {
                lastLoad = Date()
                Task { await refresh(more: true) }
            }
            return true
        } catch {
            guard account.session?.userId == user else { return false }
            // Don't remove media after a lost insert response: Postgres may
            // have committed it before the connection dropped.
            if let failure = error as? AccountError, case .feedRejected = failure { submitted = false }
            if !submitted && !uploaded.isEmpty {
                do { try await account.authorized { try await $0.removeFeedMedia(session: $1, urls: uploaded) } }
                catch {
                    errorMessage = "Publishing failed and the uploaded media may still be public."
                    return false
                }
            }
            errorMessage = submitted
                ? "\(error.localizedDescription) Media may be public. Refresh Feed before retrying."
                : error.localizedDescription
            return false
        }
    }

    func togglePreview(post: FeedPost) {
        guard let raw = post.audioUrl, let url = URL(string: raw), url.scheme == "https" else { return }
        if playingPostId == post.id, let player, player.timeControlStatus != .paused {
            player.pause()
            isPreviewPlaying = false
            return
        }
        store?.send(.pause)
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .default)
            try audio.setActive(true)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if playingPostId != post.id {
            stopPreview()
            playingPostId = post.id
            previewDuration = post.duration
            let item = AVPlayerItem(url: url)
            let next = AVPlayer(playerItem: item)
            player = next
            observe(next, item: item)
        }
        errorMessage = nil
        player?.play()
    }

    private func observe(_ source: AVPlayer, item: AVPlayerItem) {
        timeObserver = source.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) {
            [weak self, weak source] time in
            Task { @MainActor in
                guard let self, let source, self.player === source else { return }
                if let length = source.currentItem?.duration.seconds, length.isFinite, length > 0 {
                    self.previewDuration = length
                }
                if time.seconds.isFinite { self.previewCurrentTime = max(0, time.seconds) }
            }
        }
        playbackObserver = source.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.player === player else { return }
                self.isPreviewPlaying = player.timeControlStatus != .paused
            }
        }
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] current, _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === current, current.status == .failed else { return }
                self.previewFailed()
            }
        }
        let center = NotificationCenter.default
        notifications = [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification].map { name in
            center.addObserver(forName: name, object: item, queue: .main) { [weak self, weak item] _ in
                Task { @MainActor in
                    guard let self, let item, self.player?.currentItem === item else { return }
                    if name == AVPlayerItem.didPlayToEndTimeNotification { self.stopPreview() }
                    else { self.previewFailed() }
                }
            }
        }
    }

    func seekPreview(_ seconds: Double) {
        let target = min(previewDuration, max(0, seconds))
        previewCurrentTime = target
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    private func previewFailed() {
        stopPreview()
        errorMessage = "Can’t play this preview. Check your connection or refresh the Feed."
    }

    func stopPreview() {
        guard let player else { return }
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObserver = nil
        playbackObserver = nil
        for token in notifications { NotificationCenter.default.removeObserver(token) }
        notifications.removeAll()
        player.replaceCurrentItem(with: nil)
        self.player = nil
        playingPostId = nil
        previewCurrentTime = 0
        previewDuration = 0
        isPreviewPlaying = false
    }
}

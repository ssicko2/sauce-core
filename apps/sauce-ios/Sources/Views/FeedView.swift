import SwiftUI
import UIKit

private struct FeedRedemption: Identifiable {
    let id: String
}

struct FeedView: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var account: AccountSyncController
    @EnvironmentObject private var feed: FeedController
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.signature) private var colors
    @State private var showAuth = false
    @State private var pendingKey: String?
    @State private var redeem: FeedRedemption?
    let post: () -> Void

    private var columns: [GridItem] {
        sizeClass == .regular ? [GridItem(.adaptive(minimum: 340), spacing: 20, alignment: .top)] :
            [GridItem(.flexible())]
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header.id("feed-top")
                    filters
                    if feed.posts.isEmpty { empty }
                    else {
                        LazyVGrid(columns: columns, alignment: .center, spacing: 20) {
                            ForEach(feed.posts) { item in
                                FeedCard(post: item, signIn: { showAuth = true }, openDrop: openDrop)
                            }
                        }
                        if feed.isLoading {
                            ProgressView().frame(maxWidth: .infinity)
                        } else if feed.hasMore {
                            Button("Load More") { Task { await feed.refresh(more: true) } }
                                .buttonStyle(ActionStyle())
                        }
                    }
                }
                .padding(.horizontal, sizeClass == .regular ? 22 : 16)
                .padding(.bottom, 32).frame(maxWidth: 1050).frame(maxWidth: .infinity)
            }
            .refreshable { await feed.refresh() }
            .onChange(of: feed.publishedID) { _, _ in reader.scrollTo("feed-top", anchor: .top) }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let message = feed.errorMessage, !feed.isPublishing {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                        Text(message).font(.footnote.weight(.medium)).frame(maxWidth: .infinity, alignment: .leading)
                        Button { feed.errorMessage = nil } label: {
                            Image(systemName: "xmark").frame(width: 38, height: 38)
                        }.accessibilityLabel("Dismiss error")
                    }.padding(.horizontal, 12).padding(.vertical, 6).obsidianPanel(radius: 16).padding(12)
                }
            }
        }
        // The navigation shell retains this page. Don't request network data
        // or keep playing a preview while listening in another tab.
        .task(id: store.tab) {
            if store.tab == .feed { await feed.activate() }
            else { feed.stopPreview() }
        }
        .onChange(of: [account.session?.userId ?? "", account.config.url, account.config.anonKey]) { _, _ in
            reloadForAccount()
        }
        .sheet(isPresented: $showAuth, onDismiss: {
            if account.session != nil, let pendingKey { redeem = FeedRedemption(id: pendingKey) }
            pendingKey = nil
        }) { AccountAuthView() }
        .sheet(item: $redeem) { request in CollabConsentSheet(extraKey: request.id) }
    }

    private func reloadForAccount() {
        feed.resetAccount()
        if store.tab == .feed { Task { await feed.activate() } }
    }

    private func openDrop(_ key: String) {
        feed.stopPreview()
        if account.session == nil {
            pendingKey = key
            showAuth = true
        } else { redeem = FeedRedemption(id: key) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Feed").font(.system(size: 36, weight: .bold)).tracking(-1.4)
            Spacer()
            Button { Task { await feed.refresh() } } label: {
                Image(systemName: "arrow.clockwise").font(.body.weight(.medium)).frame(width: 44, height: 44)
                    .background(Ink.recessed, in: Circle())
            }.disabled(feed.isLoading).accessibilityLabel("Refresh Feed")
            Button(action: post) {
                Label("Post", systemImage: "plus").font(.subheadline.bold())
                    .padding(.horizontal, 20).frame(minHeight: 44)
                    .foregroundStyle(Ink.createGlyph).background(Ink.createFill, in: Capsule())
            }
        }.buttonStyle(.plain).padding(.top, 12)
    }

    private var filters: some View {
        HStack(spacing: 6) {
            ForEach(FeedFilter.allCases, id: \.self) { filter in
                let selected = feed.selectedFilter == filter
                Button { Task { await feed.refresh(filter: filter) } } label: {
                    Text(filter.rawValue).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 16).frame(minHeight: 42)
                        .foregroundStyle(selected ? colors.onAccentText : Ink.secondary)
                        .background(selected ? colors.accent : Ink.recessed, in: Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            if feed.isLoading {
                ProgressView("Loading Feed…")
            } else if feed.errorMessage != nil {
                Button("Try Again") { Task { await feed.refresh() } }.buttonStyle(SmallPill())
            } else {
                Image("SauceVinylLabel").resizable().scaledToFit().frame(width: 118, height: 118)
                    .shadow(color: colors.accent.opacity(0.18), radius: 26).accessibilityHidden(true)
                if feed.selectedFilter == .mine && account.session == nil {
                    Text("Your posts").font(.title2.bold())
                    Button("Sign In / Create Account") { showAuth = true }.buttonStyle(ActionStyle(light: true))
                } else {
                    Text(feed.selectedFilter == .collabDrops ? "No public drops yet" : "No posts yet")
                        .font(.title2.bold())
                    Text("Share a preview from your library. Attach an Extra Key to invite collaborators.")
                        .font(.subheadline).foregroundStyle(Ink.secondary).frame(maxWidth: 300)
                    Button("Post to Feed", action: post).buttonStyle(SmallPill())
                }
            }
        }
        .multilineTextAlignment(.center).padding(24)
        .frame(maxWidth: .infinity, minHeight: 340).obsidianPanel(radius: 26)
    }
}

private struct FeedCard: View {
    let post: FeedPost
    let signIn: () -> Void
    let openDrop: (String) -> Void
    @EnvironmentObject private var account: AccountSyncController
    @EnvironmentObject private var feed: FeedController
    @Environment(\.signature) private var colors
    @State private var confirmDelete = false
    @State private var scrubbing: Double?

    private var mine: Bool { account.session?.userId.lowercased() == post.authorId }
    private var active: Bool { feed.playingPostId == post.id }
    private var playing: Bool { active && feed.isPreviewPlaying }
    private var extraKey: String? {
        guard let key = post.collabExtraKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return nil }
        return key
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            author
            media
            if active { scrubber }
            VStack(alignment: .leading, spacing: 5) {
                Text(post.title).font(.title2.bold()).tracking(-0.5).lineLimit(3)
                Text(post.artistCredit).font(.subheadline.weight(.medium)).foregroundStyle(Ink.secondary)
                if !post.caption.isEmpty {
                    Text(post.caption).font(.subheadline).lineSpacing(3).padding(.top, 4)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            Divider()
            actions
        }
        .padding(16).obsidianPanel(radius: 24)
        .disabled(feed.deleting.contains(post.id))
        .onChange(of: active) { _, _ in scrubbing = nil }
        .confirmationDialog("Delete this public post and its uploaded preview?", isPresented: $confirmDelete,
                            titleVisibility: .visible) {
            Button("Delete Post", role: .destructive) { Task { await feed.delete(post) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your local audio and Collab Drop will stay in your library.") }
    }

    private var author: some View {
        HStack(spacing: 10) {
            Text(String(post.authorHandle.prefix(1)).uppercased())
                .font(.headline.bold()).foregroundStyle(colors.accent)
                .frame(width: 38, height: 38).background(colors.accent.opacity(0.10), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("@\(post.authorHandle)").font(.subheadline.bold())
                Text(post.authorDisplayName).font(.caption).foregroundStyle(Ink.secondary)
            }.lineLimit(1)
            Spacer(minLength: 0)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(timestamp(context.date)).font(.caption).foregroundStyle(Ink.secondary)
            }
            if mine || extraKey != nil {
                Menu {
                    if let extraKey {
                        Button("Copy Extra Key", systemImage: "doc.on.doc") { UIPasteboard.general.string = extraKey }
                    }
                    if mine {
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Label("Delete Post", systemImage: "trash")
                        }.disabled(feed.pendingLikes.contains(post.id))
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 36, height: 42).contentShape(Rectangle())
                }.accessibilityLabel("Post options")
            }
        }
    }

    private func timestamp(_ now: Date) -> String {
        let age = Int(max(0, now.timeIntervalSince(post.createdAt)))
        if age < 60 { return "Just now" }
        if age < 3600 { return "\(age / 60)m" }
        if age < 86_400 { return "\(age / 3600)h" }
        return "\(age / 86_400)d"
    }

    private var media: some View {
        Ink.recessed.aspectRatio(1.25, contentMode: .fit)
            .overlay {
                AsyncImage(url: post.coverUrl.flatMap { URL(string: $0) }) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else { vinyl }
                }.accessibilityHidden(true)
            }
            .overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.06), .black.opacity(0.48)],
                               startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
                if post.audioUrl != nil {
                    Button { feed.togglePreview(post: post) } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill").font(.title2.bold())
                            .offset(x: playing ? 0 : 2).foregroundStyle(.white).frame(width: 68, height: 68)
                            .background(.black.opacity(0.44), in: Circle())
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.35)))
                    }.buttonStyle(.plain).accessibilityLabel(playing ? "Pause preview" : "Play preview")
                }
            }
            .overlay(alignment: .bottom) {
                HStack(spacing: 6) {
                    if let bpm = post.bpm { mediaTag("\(bpm) BPM") }
                    if let key = post.musicalKey, !key.isEmpty { mediaTag(key) }
                    Spacer()
                    if post.audioUrl != nil { mediaTag(playbackTime(post.duration)) }
                }.padding(12).allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var vinyl: some View {
        ZStack {
            LinearGradient(colors: [Ink.rgb(0x38BDF8), Ink.rgb(0x818CF8), Ink.rgb(0xF472B6)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(Ink.rgb(0x101014)).shadow(color: .black.opacity(0.45), radius: 12, y: 8)
            ForEach(0..<15, id: \.self) { ring in
                Circle().strokeBorder(.white.opacity(0.09), lineWidth: 0.7)
                    .scaleEffect(0.96 - CGFloat(ring) * 0.035)
            }
            Image("SauceVinylLabel").resizable().scaledToFit().scaleEffect(0.50)
        }
    }

    private func mediaTag(_ title: String) -> some View {
        Text(title).font(.caption2.monospaced().bold()).lineLimit(1)
            .foregroundStyle(.white).padding(.horizontal, 9).padding(.vertical, 5)
            .background(.black.opacity(0.56), in: Capsule())
    }

    private var scrubber: some View {
        let duration = max(0.01, feed.previewDuration)
        let position = min(duration, scrubbing ?? feed.previewCurrentTime)
        return HStack(spacing: 10) {
            Text(playbackTime(position))
            Slider(value: Binding(get: { position }, set: { scrubbing = $0 }),
                   in: 0...duration, onEditingChanged: { editing in
                if !editing, let target = scrubbing {
                    feed.seekPreview(target)
                    scrubbing = nil
                }
            }).accessibilityLabel("Preview position")
            Text(playbackTime(duration))
        }.font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                if account.session == nil { signIn() }
                else { Task { await feed.toggleLike(post.id) } }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: post.isLikedByMe ? "heart.fill" : "heart")
                        .foregroundStyle(post.isLikedByMe ? Ink.rgb(0xFB7185) : Ink.primary)
                    Text("\(post.likesCount)").font(.subheadline.monospacedDigit().bold())
                }.frame(minWidth: 44, minHeight: 44)
            }.disabled(feed.pendingLikes.contains(post.id))
                .accessibilityLabel(post.isLikedByMe ? "Unlike" : "Like")
                .accessibilityValue("\(post.likesCount) likes")
            if let extraKey {
                Button { openDrop(extraKey) } label: {
                    Label("Extra Key Drop • Sync", systemImage: "key.fill")
                        .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(colors.onAccentText)
                        .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 44)
                        .background(colors.accent, in: Capsule())
                }
            } else { Spacer() }
            ShareLink(item: shareText) {
                Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
            }.accessibilityLabel("Share post")
        }.buttonStyle(.plain)
    }

    private var shareText: String {
        let title = "\(post.title) — \(post.artistCredit) • @\(post.authorHandle) on sauce."
        return [title, post.audioUrl, extraKey.map { "Extra Key \($0)" }].compactMap { $0 }.joined(separator: "\n")
    }
}

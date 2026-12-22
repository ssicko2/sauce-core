import SwiftUI

struct FeedComposerSheet: View {
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var feed: FeedController
    @EnvironmentObject private var account: AccountSyncController
    @Environment(\.dismiss) private var dismiss
    @State private var showAuth = false
    @State private var track: FfiSauceAsset?
    @State private var title = ""
    @State private var artist = ""
    @State private var caption = ""
    @State private var bpm = ""
    @State private var key = ""
    @State private var seconds = 30
    @State private var start = 0.0
    @State private var attach = false
    @State private var dropID = ""

    private var drops: [RemoteCollabDrop] {
        account.outgoing.filter { $0.canAttach && $0.ownerId == account.session?.userId }
    }

    private var attachment: RemoteCollabDrop? { attach ? drops.first { $0.id == dropID } : nil }

    private var validBPM: Bool {
        bpm.isEmpty || Int32(bpm).map { $0 > 0 } == true
    }

    private var canPost: Bool {
        track != nil && !trim(title).isEmpty && !trim(artist).isEmpty && validBPM &&
        (!attach || attachment != nil) && !feed.isPublishing
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if account.session == nil {
                        signIn
                    } else if store.personalAssets.isEmpty {
                        ContentUnavailableView("Add music first", systemImage: "music.note",
                            description: Text("Import a track into My Library to publish a preview."))
                        Button("Open Library") { store.tab = .library; dismiss() }
                            .buttonStyle(ActionStyle(light: true))
                    } else {
                        selection
                        if let track {
                            snippet(track)
                            details
                            extraKey
                        }
                    }
                }
                .padding(18).disabled(feed.isPublishing)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if account.session != nil && !store.personalAssets.isEmpty { publishBar }
            }
            .background(Ink.canvas)
            .navigationTitle("Post to Feed").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() }.disabled(feed.isPublishing) }
        }
        .foregroundStyle(Ink.primary)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(feed.isPublishing)
        .sheet(isPresented: $showAuth) { AccountAuthView() }
        .onAppear {
            feed.stopPreview()
            feed.errorMessage = nil
            if track == nil, let active = store.current,
               let local = store.personalAssets.first(where: { $0.sauceId == active.sauceId }) { select(local) }
        }
    }

    private var signIn: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "waveform").font(.largeTitle)
            Text("Share a preview").font(.title2.bold())
            Text("Sign in to publish from your library. Anyone can listen to public posts.")
                .foregroundStyle(Ink.secondary)
            Button("Sign In / Create Account") { showAuth = true }.buttonStyle(ActionStyle(light: true))
        }.studioGlass()
    }

    private var selection: some View {
        NavigationLink {
            FeedTrackPicker(select: select)
        } label: {
            HStack(spacing: 14) {
                if let track {
                    Thumbnail(asset: track, side: 66)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(track.displayTitle).font(.headline)
                        Text(track.displayArtist).font(.subheadline).foregroundStyle(Ink.secondary)
                        Text("CHANGE TRACK").smallLabel()
                    }.lineLimit(1)
                } else {
                    Image(systemName: "music.note.list").font(.title2)
                    Text("Choose from My Library").font(.headline)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Ink.secondary)
            }.studioGlass()
        }.buttonStyle(.plain)
    }

    private func snippet(_ track: FfiSauceAsset) -> some View {
        let duration = track.durationSecs.isFinite ? max(0, track.durationSecs) : 0
        let lastStart = max(0, duration - Double(seconds))
        return VStack(alignment: .leading, spacing: 12) {
            Text("SNIPPET WINDOW").smallLabel()
            Picker("Snippet length", selection: $seconds) {
                ForEach([15, 30, 45], id: \.self) { Text("\($0)s").tag($0) }
                Text("Full").tag(0)
            }.pickerStyle(.segmented)
            .onChange(of: seconds) { _, value in
                start = value == 0 ? 0 : min(start, max(0, duration - Double(value)))
            }
            if seconds > 0 {
                HStack {
                    Text("Start offset")
                    Spacer()
                    Text(playbackTime(start) + " – " + playbackTime(duration > 0
                        ? min(duration, start + Double(seconds)) : start + Double(seconds)))
                        .monospacedDigit()
                }.font(.subheadline.weight(.medium))
                Slider(value: $start, in: 0...max(0.01, lastStart))
                    .disabled(lastStart == 0).accessibilityLabel("Start offset")
                if duration > 0 && lastStart == 0 {
                    Text("This window includes the entire track.").font(.caption).foregroundStyle(Ink.secondary)
                } else if duration == 0 {
                    Text("Duration unavailable. The preview will start at the beginning.")
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
            } else {
                Text("Full publishes the complete track. Small MP3 and M4A files include their original metadata.")
                    .font(.footnote.weight(.medium)).foregroundStyle(Ink.secondary)
            }
        }.studioGlass()
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("POST DETAILS").smallLabel()
            TextField("Title", text: $title).accountField()
            TextField("Artist Credit", text: $artist).accountField()
            TextField("Caption", text: $caption, axis: .vertical)
                .lineLimit(3...7).padding(.vertical, 10).accountField()
            HStack {
                TextField("BPM", text: $bpm).keyboardType(.numberPad).accountField()
                TextField("Key · C#m", text: $key).autocorrectionDisabled().accountField()
            }
            Text(validBPM ? "BPM and key are optional." : "Use a positive whole number for BPM.")
                .font(.caption).foregroundStyle(validBPM ? Ink.secondary : Color.red)
        }.studioGlass()
    }

    private var extraKey: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Attach Public Extra Key Drop", isOn: $attach).tint(Ink.active)
            if attach {
                Text("Anyone on the Feed can preview & request to sync this drop")
                    .font(.footnote.weight(.medium)).foregroundStyle(Ink.secondary)
                if drops.isEmpty {
                    Text(account.busy ? "Checking drops…" : "Create an active Collab Drop in Sync to attach one.")
                        .font(.subheadline)
                } else {
                    Picker("Outgoing drop", selection: $dropID) {
                        Text("Choose a drop").tag("")
                        ForEach(drops) { drop in Text("\(drop.title) · v\(drop.version)").tag(drop.id) }
                    }.pickerStyle(.menu)
                    if let attachment {
                        Text(attachment.extraKey).font(.headline.monospaced())
                        DropTrackList(tracks: attachment.trackManifest)
                    }
                }
            }
        }.studioGlass()
    }

    private var publishBar: some View {
        VStack(spacing: 10) {
            if let error = feed.errorMessage {
                Text(error).font(.footnote).foregroundStyle(Color.red).fixedSize(horizontal: false, vertical: true)
            }
            if feed.isPublishing {
                ProgressView(feed.publishStageText).frame(minHeight: 54)
            } else {
                Button(action: publish) {
                    Label("Publish to Feed", systemImage: "globe")
                }.buttonStyle(ActionStyle(light: true)).disabled(!canPost)
                Text("Your audio, artwork and post details will be public.")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
        }.frame(maxWidth: .infinity).padding(16).background(.regularMaterial)
    }

    private func select(_ asset: FfiSauceAsset) {
        track = asset
        title = asset.displayTitle
        artist = asset.artist.isEmpty ? (account.session?.displayName ?? "") : asset.artist
        bpm = asset.bpm.flatMap { $0.isFinite && $0 >= 1 ? String(format: "%.0f", $0) : nil } ?? ""
        key = asset.musicalKey ?? ""
        start = 0
        seconds = 30
        feed.errorMessage = nil
    }

    private func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func publish() {
        guard let track, canPost else { return }
        let draft = FeedDraft(track: track, title: trim(title), artistCredit: trim(artist), caption: trim(caption),
                              bpm: Int(bpm), musicalKey: trim(key).isEmpty ? nil : trim(key),
                              start: seconds == 0 ? 0 : start, duration: seconds == 0 ? nil : Double(seconds),
                              drop: attachment)
        Task { if await feed.publish(draft) { dismiss() } }
    }
}

private struct FeedTrackPicker: View {
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    let select: (FfiSauceAsset) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(store.personalAssets.filter { $0.matches(search) }, id: \.sauceId) { asset in
                    Button { select(asset); dismiss() } label: {
                        HStack(spacing: 12) {
                            Thumbnail(asset: asset, side: 52)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(asset.displayTitle).font(.headline)
                                Text(asset.displayArtist).font(.subheadline).foregroundStyle(Ink.secondary)
                            }.lineLimit(1)
                            Spacer()
                            Badge(text: asset.formatLabel)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(18)
        }
        .background(Ink.canvas).navigationTitle("My Library")
        .searchable(text: $search, prompt: "Track, artist or album")
    }
}

import SwiftUI

struct DropTrackList: View {
    let tracks: [CollabTrack]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(tracks.count) TRACKS").smallLabel()
                Spacer()
                Text(collabSize(tracks.reduce(0.0) { $0 + Double($1.sizeBytes) })).smallLabel()
            }
            ForEach(tracks) { track in
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "waveform").foregroundStyle(Ink.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title.isEmpty ? "Untitled" : track.title).font(.subheadline.bold())
                        Text(track.artist.isEmpty ? "Unknown artist" : track.artist)
                            .font(.caption).foregroundStyle(Ink.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("\(track.format.uppercased()) • \(playbackTime(min(track.durationSecs, Double(Int32.max))))")
                        Text(collabSize(Double(track.sizeBytes))).foregroundStyle(Ink.secondary)
                    }.font(.caption.monospacedDigit())
                }
            }
        }
    }
}

struct ConsentCard: View {
    let preview: CollabDropPreview
    let extraKey: String?
    let onClose: () -> Void
    @EnvironmentObject private var account: AccountSyncController
    @Environment(\.signature) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("FROM @\(preview.ownerHandle)", systemImage: "person.crop.circle").smallLabel()
            Text(preview.ownerDisplayName).font(.subheadline).foregroundStyle(Ink.secondary)
            HStack {
                Text(preview.title).font(.title2.bold()).tracking(-0.6)
                Spacer()
                Badge(text: "v\(preview.version)", highlighted: true)
            }
            DropTrackList(tracks: preview.trackManifest)
            Label("Read-only collab drop • Only these tracks sync • Your private library is never shared",
                  systemImage: "lock.shield.fill")
                .font(.footnote.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                .padding(12).background(colors.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
            Text("Accepting shares this device’s sync ID with the producer. Future versions of this drop can sync automatically.")
                .font(.caption).foregroundStyle(Ink.secondary)
            HStack {
                Button(preview.memberStatus == .pending ? "Decline" : "Cancel") {
                    Task {
                        if preview.memberStatus == .pending {
                            guard await account.decline(preview.id) else { return }
                        }
                        onClose()
                    }
                }.buttonStyle(ActionStyle())
                Button {
                    Task { if await account.accept(preview, key: extraKey) { onClose() } }
                } label: {
                    if account.busy { ProgressView() } else { Text("Accept & Sync") }
                }.buttonStyle(ActionStyle(light: true))
            }.disabled(account.busy)
        }
        .studioGlass()
    }
}

struct CollabConsentSheet: View {
    @EnvironmentObject private var account: AccountSyncController
    @Environment(\.dismiss) private var dismiss
    @State private var key: String
    @State private var autoPreview: Bool
    @State private var opening = false
    @State private var preview: CollabDropPreview?
    @FocusState private var typing: Bool
    private var code: String { key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }

    init(extraKey: String? = nil) {
        _key = State(initialValue: extraKey ?? "")
        _autoPreview = State(initialValue: extraKey != nil)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let preview {
                        ConsentCard(preview: preview, extraKey: code) { dismiss() }
                    } else if autoPreview || opening {
                        ProgressView("Opening drop…").frame(maxWidth: .infinity).padding(32)
                    } else {
                        VStack(alignment: .leading, spacing: 16) {
                            Image(systemName: "key.horizontal").font(.largeTitle)
                            Text("Enter your Extra Key").font(.title2.bold())
                            Text("Review the producer and track list before anything downloads.")
                                .font(.subheadline).foregroundStyle(Ink.secondary)
                            TextField("SAUCE-XXXX-XXXX", text: $key)
                                .font(.headline.monospaced()).textInputAutocapitalization(.characters)
                                .autocorrectionDisabled().focused($typing).accountField()
                            Button {
                                typing = false
                                Task { preview = await account.preview(key: code) }
                            } label: {
                                if account.busy { ProgressView() } else { Text("Preview Drop") }
                            }.buttonStyle(ActionStyle(light: true)).disabled(code.isEmpty || account.busy)
                        }.studioGlass().disabled(account.busy)
                    }
                    AccountFeedback()
                }.padding(18)
            }.background(Ink.canvas)
            .navigationTitle(preview == nil ? "Redeem Extra Key" : "Review Drop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() }.disabled(account.busy) }
        }
        .interactiveDismissDisabled(account.busy)
        .onAppear { account.clearFeedback() }
        .onChange(of: account.busy, initial: true) { _, busy in
            // A sign-in can finish before the account's device refresh.
            guard autoPreview, !busy else { return }
            autoPreview = false
            opening = true
            Task {
                preview = await account.preview(key: code)
                opening = false
            }
        }
        .presentationDragIndicator(.visible)
    }
}

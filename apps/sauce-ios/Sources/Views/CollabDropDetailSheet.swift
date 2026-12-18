import SwiftUI
import UIKit

struct ExtraKeyShareCard: View {
    let drop: RemoteCollabDrop
    @EnvironmentObject private var account: AccountSyncController
    @Environment(\.signature) private var colors
    @State private var handle = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("EXTRA KEY", systemImage: "key.fill").smallLabel()
                Spacer()
                Badge(text: "v\(drop.version)", highlighted: true)
            }
            Text(drop.extraKey).font(.system(size: 32, weight: .bold, design: .monospaced))
                .tracking(-0.9).minimumScaleFactor(0.65).lineLimit(1)
                .foregroundStyle(colors.accent).textSelection(.enabled)
            Text("Anyone with this key can request the mix. Share it privately.")
                .font(.footnote).foregroundStyle(Ink.secondary)
            HStack {
                Button(copied ? "Copied" : "Copy Extra Key") {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": drop.extraKey]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
                    copied = true
                }.buttonStyle(ActionStyle())
                ShareLink(item: "Join “\(drop.title)” in sauce. using Extra Key \(drop.extraKey)") {
                    Label("Share", systemImage: "square.and.arrow.up")
                }.buttonStyle(ActionStyle(light: true))
            }
            Divider()
            Text("Invite by @handle").font(.headline)
            HStack {
                HandleField(handle: $handle)
                Button {
                    Task {
                        await account.invite(drop.id, handle: handle)
                        if account.problem == nil { handle = "" }
                    }
                } label: {
                    Image(systemName: "paperplane.fill").frame(width: 48, height: 48)
                        .background(colors.accent, in: Circle()).foregroundStyle(colors.onAccentText)
                }
                .buttonStyle(.plain).accessibilityLabel("Send invite")
                .disabled(handle.count < 3 || account.busy)
                .opacity(handle.count < 3 || account.busy ? 0.4 : 1)
            }
        }.studioGlass()
    }
}

struct CollabDropDetailSheet: View {
    let initial: RemoteCollabDrop
    @EnvironmentObject private var account: AccountSyncController
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var revoking: CollabDropMember?
    @State private var deactivating = false

    private var drop: RemoteCollabDrop { account.outgoing.first { $0.id == initial.id } ?? initial }
    private var isSender: Bool { drop.senderNodeId == account.localNodeID && account.local[drop.id]?.direction == "outgoing" }
    private var active: Bool { drop.isActive && account.local[drop.id]?.isActive != false }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(drop.title).font(.largeTitle.bold()).tracking(-1)
                    if active { ExtraKeyShareCard(drop: drop) }
                    else { Badge(text: "DEACTIVATED") }
                    AccountFeedback()
                    VStack(alignment: .leading, spacing: 14) {
                        DropTrackList(tracks: drop.trackManifest)
                        if active && isSender {
                            Button("Update Mix") { editing = true }
                                .buttonStyle(ActionStyle()).disabled(account.busy)
                        } else if active {
                            Text("Edit the selection or deactivate the drop on its sender device.")
                                .font(.footnote).foregroundStyle(Ink.secondary)
                        }
                    }.studioGlass()
                    memberList
                    if active && isSender {
                        Button("Deactivate Drop", role: .destructive) { deactivating = true }
                            .frame(maxWidth: .infinity, minHeight: 48).disabled(account.busy)
                    }
                }.padding(18)
            }.background(Ink.canvas)
            .navigationTitle("Collab Drop").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .onAppear { account.clearFeedback() }
        .sheet(isPresented: $editing) { CollabDropCreatorSheet(editing: drop) }
        .confirmationDialog("Deactivate this drop?", isPresented: $deactivating, titleVisibility: .visible) {
            Button("Deactivate", role: .destructive) { Task { await account.deactivate(drop) } }
        } message: { Text("Stops future syncs for everyone. Downloaded files remain on their devices.") }
        .confirmationDialog("Revoke access?", isPresented: Binding(get: { revoking != nil },
            set: { if !$0 { revoking = nil } }), titleVisibility: .visible, presenting: revoking) { member in
            Button("Revoke @\(member.handle)", role: .destructive) {
                Task { await account.revoke(drop.id, member: member) }
            }
        } message: { _ in Text("Blocks future pulls for the registered device. Existing copies stay on the device.") }
        .presentationDragIndicator(.visible)
    }

    private var memberList: some View {
        let people = account.members[drop.id] ?? []
        return VStack(alignment: .leading, spacing: 12) {
            Text("Collaborators").font(.headline)
            if people.isEmpty {
                Text("No invites yet.").font(.subheadline).foregroundStyle(Ink.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(people) { member in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("@\(member.handle)").font(.subheadline.bold())
                        Text("\(member.displayName) • \(member.status.rawValue.capitalized)")
                            .font(.caption).foregroundStyle(Ink.secondary)
                    }
                    Spacer()
                    if active && (member.status == .accepted || member.status == .pending) {
                        Button("Revoke", role: .destructive) { revoking = member }
                            .font(.footnote.weight(.medium)).disabled(account.busy)
                    }
                }
            }
        }.studioGlass()
    }
}

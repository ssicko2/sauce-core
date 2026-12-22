import SwiftUI
import UIKit

struct SyncView: View {
    @EnvironmentObject private var sync: SyncController
    @FocusState private var editing: Bool
    @State private var copied = false

    @EnvironmentObject private var account: AccountSyncController
    @State private var auth = false
    @State private var settings = false
    @State private var creating = false
    @State private var redeeming = false
    @State private var detail: RemoteCollabDrop?
    @State private var manual = false
    @State private var forget: AccountDevice?

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScreenHeading(title: "Sync")
                if sizeClass == .regular {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(alignment: .leading, spacing: 16) {
                            accountHeader
                            AccountFeedback()
                            devicePanels
                            activity
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .leading, spacing: 18) {
                            if account.session != nil {
                                pendingInvites
                                dropsSection
                            } else {
                                signedOutDrops
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    accountHeader
                    AccountFeedback()
                    if account.session != nil { pendingInvites }
                    devicePanels
                    if account.session != nil { dropsSection }
                    activity
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 24)
            .frame(maxWidth: 1200).frame(maxWidth: .infinity)
        }
        .clipped()
        .background { Ink.canvas.ignoresSafeArea() }
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await account.refresh() }
        .sheet(isPresented: $auth) { AccountAuthView() }
        .sheet(isPresented: $settings) { AppearanceView() }
        .sheet(isPresented: $creating) { CollabDropCreatorSheet() }
        .sheet(isPresented: $redeeming) { CollabConsentSheet() }
        .sheet(item: $detail) { CollabDropDetailSheet(initial: $0) }
        .confirmationDialog("Remove account device?", isPresented: Binding(get: { forget != nil },
            set: { if !$0 { forget = nil } }), titleVisibility: .visible, presenting: forget) { device in
            Button("Remove \(device.deviceName)", role: .destructive) {
                Task { await account.removeDevice(device.id) }
            }
        } message: { _ in
            Text("This unpairs the device here. It can register again if it is still signed in.")
        }
    }

    @ViewBuilder private var devicePanels: some View {
        if account.session != nil { devicesCard }
        else { statusCard }
        DisclosureGroup("Manual / PC CLI Pairing", isExpanded: $manual) {
            manualPanel.padding(.top, 14)
        }.font(.subheadline.bold()).padding(16).obsidianPanel()
    }

    private var signedOutDrops: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Collab Drops", systemImage: "key.fill").font(.title2.bold())
            Text("Sign in to review invites, redeem an Extra Key, or send a private selection of tracks.")
                .font(.subheadline).foregroundStyle(Ink.secondary)
            Button("Sign In for Collabs") { auth = true }.buttonStyle(ActionStyle())
        }.studioGlass()
    }

    @ViewBuilder private var accountHeader: some View {
        if let profile = account.session {
            HStack {
                Button { settings = true } label: {
                    HStack {
                        Image(systemName: "person.crop.circle.fill")
                        Text("@\(profile.handle) • \(profile.displayName)").font(.subheadline.bold()).lineLimit(1)
                    }.padding(.horizontal, 14).frame(height: 44).background(Ink.card, in: Capsule())
                }.buttonStyle(.plain)
                Spacer()
                Button { Task { await account.refresh() } } label: {
                    if account.busy { ProgressView() }
                    else { Label("Refresh", systemImage: "arrow.clockwise").font(.footnote.weight(.semibold)) }
                }.buttonStyle(.plain).disabled(account.busy || sync.busy).frame(minHeight: 44)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text("Bring your devices together.").font(.title2.bold()).tracking(-0.5)
                Text("Pair automatically on your account or share a selection with an Extra Key.")
                    .font(.subheadline).foregroundStyle(Ink.secondary)
                Button("Sign In / Create Account") { auth = true }.buttonStyle(ActionStyle(light: true))
            }.studioGlass()
        }
    }

    @ViewBuilder private var pendingInvites: some View {
        if !account.pending.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("PENDING INVITES • \(account.pending.count)").smallLabel()
                ForEach(account.pending) { preview in
                    ConsentCard(preview: preview, extraKey: nil) {}
                }
            }
        }
    }

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("My Account Devices", systemImage: "desktopcomputer").font(.headline)
            Toggle("Sync Enabled", isOn: enableBinding).tint(Ink.active).font(.subheadline)
                .disabled(sync.busy || account.busy)
            if account.devices.isEmpty {
                Text("Enable sync to register this device.").font(.footnote).foregroundStyle(Ink.secondary)
            }
            ForEach(account.devices) { device in
                Divider()
                deviceRow(device)
            }
            Button { Task { await account.refresh(start: true) } } label: {
                Label("Sync My Devices", systemImage: "arrow.triangle.2.circlepath")
            }.buttonStyle(ActionStyle(light: true)).disabled(account.busy || sync.busy)
        }.studioGlass()
    }

    private func deviceRow(_ device: AccountDevice) -> some View {
        let mine = device.id == account.localNodeID
        let online = mine ? sync.enabled : (device.online || sync.isConnected(device.id))
        let platform = device.platform.lowercased()
        let symbol = platform.contains("win") ? "desktopcomputer" :
            (device.deviceName.lowercased().contains("ipad") ? "ipad" : "iphone")
        return HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 26).font(.title3)
            VStack(alignment: .leading, spacing: 5) {
                Text(mine ? "This Device • \(device.deviceName)" : device.deviceName)
                    .font(.subheadline.bold()).lineLimit(2)
                HStack(spacing: 5) {
                    Circle().fill(online ? Ink.active : Ink.muted).frame(width: 6, height: 6)
                    Text(online ? "Online" : (mine ? "Sync stopped" : "Open app on device to refresh"))
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
            }
            Spacer()
            if !mine {
                Button { forget = device } label: {
                    Image(systemName: "minus.circle").foregroundStyle(Ink.secondary).frame(width: 36, height: 44)
                }.buttonStyle(.plain).disabled(account.busy || sync.busy).accessibilityLabel("Remove device")
            }
        }
    }

    private var dropsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Collab Drops").font(.title2.bold()).tracking(-0.6)
            ViewThatFits(in: .horizontal) {
                dropActions(horizontal: true).fixedSize(horizontal: true, vertical: false)
                dropActions(horizontal: false)
            }.disabled(account.busy || sync.busy)
            Text("OUTGOING DROPS").smallLabel()
            if account.outgoing.isEmpty { empty("Pick a few tracks to start your first drop.") }
            ForEach(account.outgoing) { drop in
                Button { detail = drop } label: {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(drop.title).font(.headline)
                            Spacer()
                            Badge(text: "v\(drop.version)")
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        Badge(text: drop.isActive ? drop.extraKey : "DEACTIVATED", highlighted: drop.isActive)
                        let count = account.members[drop.id]?.filter { $0.status == .accepted }.count ?? 0
                        Text("\(drop.trackManifest.count) tracks • \(count) accepted")
                            .font(.caption).foregroundStyle(Ink.secondary)
                    }.padding(16).obsidianPanel()
                }.buttonStyle(.plain)
            }
            Text("INCOMING DROPS").smallLabel()
            if account.accepted.isEmpty { empty("Accepted drops will appear here and in Library → Shared.") }
            ForEach(account.accepted) { incomingCard($0) }
        }
    }

    private func dropActions(horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            Button("New Drop (Extra Key)") { creating = true }.buttonStyle(ActionStyle(light: true))
            Button("Redeem Extra Key") { redeeming = true }.buttonStyle(ActionStyle())
        }
    }

    private func incomingCard(_ preview: CollabDropPreview) -> some View {
        let copy = account.local[preview.id]
        let update = preview.version > (copy?.version ?? preview.version)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(preview.title).font(.headline)
                Spacer()
                Badge(text: "v\(preview.version)")
            }
            Text("from @\(preview.ownerHandle) • \(preview.trackManifest.count) tracks")
                .font(.subheadline).foregroundStyle(Ink.secondary)
            if update { Badge(text: "Update Available", highlighted: true) }
            DisclosureGroup("Track list") {
                DropTrackList(tracks: preview.trackManifest).padding(.top, 10)
            }.font(.subheadline)
            Button(update ? "Sync Updates" : "Sync") {
                Task { await account.syncShared(preview.id) }
            }.buttonStyle(ActionStyle(light: update)).disabled(account.busy || sync.busy)
        }.studioGlass()
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(Ink.secondary)
    }

    private var enableBinding: Binding<Bool> {
        Binding(get: { sync.enabled }, set: { sync.run($0 ? .enable : .disable) })
    }

    private var manualPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if account.session != nil { statusCard }
            pairingCard
            ForEach(sync.peers, id: \.peerEndpointId) { peer in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(peer.deviceName).font(.subheadline.bold())
                        Text(String(peer.peerEndpointId.prefix(16)) + "…")
                            .font(.caption.monospaced()).foregroundStyle(Ink.secondary)
                    }
                    Spacer()
                    if sync.isConnected(peer.peerEndpointId) { Badge(text: "LIVE") }
                    Button(role: .destructive) { sync.run(.remove(peer.peerEndpointId)) } label: {
                        Image(systemName: "trash").frame(width: 36, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("Unpair device")
                }
            }
        }.disabled(account.busy || sync.busy)
    }

    private var activity: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            Text("SYNC ACTIVITY").smallLabel()
            ForEach(sync.transfers) { transfer in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Receiving • \(transfer.id.prefix(8))")
                        Spacer()
                        Text(transfer.fraction, format: .percent.precision(.fractionLength(0)))
                    }.font(.caption.monospacedDigit())
                    ProgressView(value: transfer.fraction)
                }.padding(14).obsidianPanel(radius: 16)
            }
            if sync.activity.isEmpty { empty("Pair or sync to see activity here.") }
            ForEach(sync.activity) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(entry.date, format: .dateTime.hour().minute().second())
                        .font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
                    Text(entry.text)
                        .font(.footnote).foregroundStyle(entry.isError ? Color.red : Ink.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.vertical, 5)
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: sync.enabled ? "dot.radiowaves.left.and.right" : "pause.circle")
                    .foregroundStyle(sync.enabled ? Ink.active : Ink.muted)
                Text(sync.status?.isRunning == true ? "Sync Running" : "Sync Stopped").font(.headline)
                Spacer()
                if sync.busy { ProgressView() }
            }
            if let endpoint = sync.status?.endpointId {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ENDPOINT ID").smallLabel()
                        Text(endpoint).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button {
                        UIPasteboard.general.string = endpoint
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .frame(width: 42, height: 42)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy endpoint ID")
                    .task(id: copied) {
                        guard copied else { return }
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
            }
            Divider()
            Toggle("Sync Enabled", isOn: enableBinding).tint(Ink.active)
                .font(.subheadline.weight(.medium))
                .disabled(sync.busy)
            Button {
                if account.session == nil { sync.run(.pull) }
                else { Task { await account.refresh(start: true) } }
            } label: {
                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(ActionStyle(light: true))
            .disabled(sync.busy || account.busy || !sync.enabled || (account.session == nil && sync.peers.isEmpty))
        }
        .padding(18).obsidianPanel()
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair with PC").font(.headline)
            Text("Pair only with a trusted device. Two-way peers can receive your whole library and future edits. A send-only PC can only send tracks to this device.")
                .font(.footnote).foregroundStyle(Ink.secondary)
            SecureField("sauce-pair://…", text: $sync.ticket)
                .font(.subheadline.monospaced())
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .focused($editing)
                .padding(14).background(Ink.canvas, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("Pairing ticket")
            Button {
                sync.ticket = UIPasteboard.general.string ?? ""
                editing = false
            } label: {
                Label("Paste from Clipboard", systemImage: "doc.on.clipboard").font(.subheadline)
            }
            .buttonStyle(.plain)
            Button("Pair & Sync") {
                editing = false
                sync.run(.pair)
            }
            .buttonStyle(ActionStyle(light: true))
            .disabled(sync.busy || sync.ticket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let last = sync.activity.first, last.isError {
                Text(last.text).font(.footnote).foregroundStyle(Color.red)
            }
        }
        .padding(18).obsidianPanel()
    }
}

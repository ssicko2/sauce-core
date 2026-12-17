import SwiftUI
import UIKit

struct SyncView: View {
    @EnvironmentObject private var sync: SyncController
    @FocusState private var editing: Bool
    @State private var copied = false

    var body: some View {
        List {
            ScreenHeading(title: "Sync")
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 18, trailing: 20))
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
            statusCard
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 18, trailing: 20))
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
            pairingCard
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 18, trailing: 20))
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
            Section {
                if sync.peers.isEmpty {
                    Text("No paired devices").font(.subheadline)
                        .foregroundStyle(Ink.secondary).listRowBackground(Color.clear)
                }
                ForEach(sync.peers, id: \.peerEndpointId) { peer in
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer").frame(width: 32)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(peer.deviceName).font(.headline)
                            Text(String(peer.peerEndpointId.prefix(16)) + "…")
                                .font(.caption.monospaced()).foregroundStyle(Ink.secondary)
                        }
                        Spacer()
                        if sync.isConnected(peer.peerEndpointId) {
                            Text("CONNECTED").smallLabel()
                        }
                    }
                    .padding(.vertical, 8)
                    .listRowBackground(Ink.card)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            sync.run(.remove(peer.peerEndpointId))
                        } label: { Label("Remove", systemImage: "trash") }
                        .disabled(sync.busy)
                    }
                }
            } header: { Text("PAIRED DEVICES").smallLabel() }

            Section {
                ForEach(sync.transfers) { transfer in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Receiving • \(transfer.id.prefix(8))")
                            Spacer()
                            Text(transfer.fraction, format: .percent.precision(.fractionLength(0)))
                        }.font(.caption.monospacedDigit())
                        ProgressView(value: transfer.fraction)
                    }
                    .listRowBackground(Ink.card)
                }
                if sync.activity.isEmpty {
                    Text("Pair or sync to see activity here.").font(.subheadline)
                        .foregroundStyle(Ink.secondary).listRowBackground(Color.clear)
                }
                ForEach(sync.activity) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(entry.date, format: .dateTime.hour().minute().second())
                            .font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
                        Text(entry.text)
                            .font(.footnote).foregroundStyle(entry.isError ? Color.red : Ink.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 5)
                    .listRowBackground(Color.clear)
                }
            } header: { Text("SYNC ACTIVITY").smallLabel() }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .clipped()
        .background { Ink.canvas.ignoresSafeArea() }
        .scrollDismissesKeyboard(.interactively)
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
            Toggle("Sync Enabled", isOn: Binding(get: { sync.enabled }, set: { value in
                sync.run(value ? .enable : .disable)
            }))
            .font(.subheadline.weight(.medium))
            .disabled(sync.busy)
            Button { sync.run(.pull) } label: {
                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(ActionStyle(light: true))
            .disabled(sync.busy || !sync.enabled || sync.peers.isEmpty)
        }
        .padding(18).obsidianPanel()
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair with PC").font(.headline)
            Text("Pair only with a trusted device. Two-way peers can receive your whole library and future edits. A send-only PC can only send tracks to this iPhone.")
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

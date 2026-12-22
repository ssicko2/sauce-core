import SwiftUI
import UIKit

struct AppearanceView: View {
    @EnvironmentObject private var settings: AppAppearanceSettings
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var confirmDelete = false
    private let colors = ["#818CF8", "#22D3EE", "#F472B6", "#FB7185", "#FACC15", "#22C55E"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    AccountSettingsCard()
                    VStack(alignment: .leading, spacing: 16) {
                        Label("Appearance", systemImage: "circle.lefthalf.filled").font(.headline)
                        Picker("Appearance", selection: $settings.themeMode) {
                            ForEach(ThemeMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue.capitalized).tag(mode)
                            }
                        }.pickerStyle(.segmented)
                        Toggle("Dynamic Cover Accent", isOn: $settings.dynamicCoverAccent)
                            .tint(Ink.active)
                        Text("Adapts to cover art • Off = Crisp White + Multicolor Glow")
                            .font(.caption).foregroundStyle(Ink.secondary)
                    }.studioGlass()
                    VStack(alignment: .leading, spacing: 14) {
                        Label("Vinyl Deck", systemImage: "record.circle").font(.headline)
                        VinylDiscView().frame(width: 156, height: 156)
                            .background { EdgeBacklight() }
                            .frame(maxWidth: .infinity)
                            .allowsHitTesting(false)
                        Toggle("Always Show Vinyl", isOn: $settings.alwaysShowVinyl)
                            .tint(Ink.active)
                        Divider()
                        Picker("Vinyl Finish", selection: $settings.vinylStyle) {
                            ForEach(VinylStyle.allCases, id: \.self) { style in
                                Text(style.title).tag(style)
                            }
                        }.pickerStyle(.menu)
                        if settings.vinylStyle == .custom {
                            ColorPicker("Wax · \(settings.vinylCustomColorHex)", selection: $settings.wax,
                                        supportsOpacity: false).font(.subheadline.monospaced())
                            HStack {
                                ForEach(colors, id: \.self) { hex in
                                    Button { settings.vinylCustomColorHex = hex } label: {
                                        Circle().fill(Ink.rgb(Int(hex.dropFirst(), radix: 16) ?? 0))
                                            .frame(width: 29, height: 29).padding(3)
                                            .overlay(Circle().strokeBorder(settings.vinylCustomColorHex == hex
                                                ? Ink.primary : .clear, lineWidth: 1.5))
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.plain).accessibilityLabel("Wax color \(hex)")
                                }
                            }
                        }
                    }.studioGlass()
                    stemSettings
                }.padding(18)
            }
            .background(Ink.canvas)
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDragIndicator(.visible)
        .preferredColorScheme(settings.themeMode.scheme)
        .onAppear { store.refreshStemCacheSummary() }
    }

    private var stemSettings: some View {
        let summary = store.stemCacheSummary
        let count = summary.cachedTrackCount
        let modelMB = Int((Double(summary.modelBytes) / 1e6).rounded())
        let cacheMB = String(format: "%.1f", Double(summary.cachedStemsBytes) / 1e6)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("AI Stem Splitter", systemImage: "waveform.badge.plus").font(.headline)
                Spacer()
                Badge(text: "ON DEVICE")
            }
            if store.splitTrackPath != nil { StemProgressCard() }
            VStack(alignment: .leading, spacing: 6) {
                Text("Split Quality").font(.subheadline.bold())
                Picker("Split Quality", selection: $settings.stemSplitQuality) {
                    Text("Fast (10%)").tag(StemSplitQuality.fast)
                    Text("Studio (25%)").tag(StemSplitQuality.studio)
                }
                .pickerStyle(.segmented)
                .disabled(store.splitTrackPath != nil)
                Text("Fast reduces split time ~15–20% with smooth 0.78s crossfades.")
                    .font(.footnote).foregroundStyle(Ink.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("HTDemucs").font(.subheadline.bold())
                Text(summary.modelDownloaded ? "Downloaded • \(modelMB) MB" : "Not downloaded (166 MB on first split)")
                    .font(.footnote).foregroundStyle(Ink.secondary)
                if summary.modelBytes > 0 {
                    Button("Delete Model", role: .destructive) { confirmDelete = true }
                        .disabled(!store.canManageStems)
                        .confirmationDialog("Delete the HTDemucs model?", isPresented: $confirmDelete, titleVisibility: .visible) {
                            Button("Delete Model", role: .destructive) { store.deleteStemModel() }
                        } message: { Text("Your stems will stay available. The next split downloads the model again.") }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Cached stems").font(.subheadline.bold())
                Text("\(count) \(count == 1 ? "track" : "tracks") • \(cacheMB) MB")
                    .font(.footnote.monospacedDigit()).foregroundStyle(Ink.secondary)
                Button("Clear Stem Cache", role: .destructive) { confirmClear = true }
                    .disabled(!store.canManageStems || count == 0)
                    .alert("Clear cached stems?", isPresented: $confirmClear) {
                        Button("Cancel", role: .cancel) {}
                        Button("Clear Stem Cache", role: .destructive) { store.clearStemCache() }
                    } message: {
                        Text("Removes on-device splits and cached copies of imported stems. Original folders, synced files and exports stay on your phone.")
                    }
            }
            Divider()
            splitDiagnostics
        }
        .font(.subheadline)
        .studioGlass()
    }

    private var splitDiagnostics: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Last Split Diagnostics").font(.subheadline.bold())
                Spacer()
                Button("Copy Log") { UIPasteboard.general.string = store.lastSplitDiagnostics }
                    .buttonStyle(SmallPill())
                    .disabled(store.lastSplitDiagnostics.isEmpty)
            }
            if store.lastSplitDiagnostics.isEmpty {
                Text("No split recorded yet.").font(.footnote).foregroundStyle(Ink.secondary)
            } else {
                ScrollView {
                    Text(verbatim: store.lastSplitDiagnostics)
                        .font(.system(.caption2, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .defaultScrollAnchor(.bottom)
                .frame(height: 148)
                .padding(10)
                .background(Ink.recessed, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .task(id: store.splitTrackPath) {
            repeat {
                await store.refreshSplitDiagnostics()
                guard store.splitTrackPath != nil else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            } while !Task.isCancelled
        }
    }
}

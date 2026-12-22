import SwiftUI
import UniformTypeIdentifiers

struct StemsMixerView: View {
    let snapshot: FfiPlaybackSnapshot
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var settings: AppAppearanceSettings
    @Environment(\.signature) private var signature
    @AppStorage("autoLoadCachedStems") private var autoLoad = false
    @State private var chooseFolder = false
    @State private var importing = false
    @State private var target: FfiSauceAsset?
    private let names = ["VOCALS", "DRUMS", "BASS", "OTHER"]
    private let strips: [WritableKeyPath<FfiStemMixParams, FfiStemStrip>] = [
        \.vocals, \.drums, \.bass, \.other
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                StudioHeading(number: "05", title: "Stems")
                Spacer()
                if store.stemsLoaded {
                    Button(snapshot.stemMix.active ? "STEMS" : "ORIGINAL") {
                        store.setStemMixParams { $0.active.toggle() }
                    }
                    .buttonStyle(SmallPill())
                    .foregroundStyle(snapshot.stemMix.active ? signature.accent : Ink.secondary)
                    .accessibilityLabel("Switch between original and stems")
                } else { Badge(text: "4 CHANNEL") }
            }
            if store.stemsLoaded {
                HStack(spacing: 5) {
                    Button("Acapella") { preset(vocals: true) }
                    Button("Instrumental") { preset(vocals: false) }
                    Button("Reset") { store.resetStemMixParams() }
                }.buttonStyle(SmallPill())
            }
            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { i in channel(i) }
            }
            .opacity(store.stemsLoaded ? (snapshot.stemMix.active ? 1 : 0.55) : 0.23)
            .disabled(!store.stemsLoaded)
            .accessibilityHidden(!store.stemsLoaded)
            .overlay {
                if !store.stemsLoaded && store.splitTrackPath == nil && !importing {
                    VStack(spacing: 8) {
                        if store.cachedStems != nil {
                            Button { store.loadTrackStems() } label: {
                                Label("Load Cached Stems", systemImage: "waveform")
                            }.buttonStyle(StagePill(active: true))
                        } else {
                            Button {
                                store.startStemSplitForCurrentTrack(quality: settings.stemSplitQuality)
                            } label: {
                                Label("SPLIT STEMS", systemImage: "waveform.badge.plus")
                            }
                            .buttonStyle(StagePill(active: true))
                            .shadow(color: signature.accent.opacity(0.28), radius: 11)
                            .disabled(!store.canManageStems)
                            Text(store.stemCacheSummary.modelDownloaded
                                 ? "On-Device AI • HTDemucs 4-Stem" : "Downloads 166 MB AI model once")
                                .font(.caption.weight(.medium)).multilineTextAlignment(.center)
                        }
                    }.padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
                        .padding(.horizontal, 12)
                }
            }
            if store.splitTrackPath != nil {
                StemProgressCard()
            } else if case .error(let message) = store.stemSplitState {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.footnote.weight(.medium)).foregroundStyle(Ink.secondary)
            }
            if store.stemsLoaded {
                HStack {
                    Button { store.saveCurrentStemsToExports() } label: {
                        Label("Save Stems", systemImage: "square.and.arrow.up")
                    }.buttonStyle(StagePill(active: true))
                    Button("Unload stems") { store.clearTrackStems() }.buttonStyle(SmallPill())
                }.disabled(store.stemFilesBusy)
            } else if importing {
                ProgressView("Caching stems…")
            } else if store.cachedStems == nil && store.splitTrackPath == nil {
                Button {
                    target = store.current
                    chooseFolder = true
                } label: { Label("Load Folder", systemImage: "folder") }
                .buttonStyle(SmallPill()).foregroundStyle(Ink.secondary)
                .disabled(!store.canManageStems)
            } else if store.cachedStems != nil && store.splitTrackPath != nil {
                Button("Load Cached Stems") { store.loadTrackStems() }.buttonStyle(SmallPill())
            }
            Toggle("Auto-load cached stems", isOn: $autoLoad)
                .tint(Ink.active)
                .font(.subheadline)
                .onChange(of: autoLoad) { _, enabled in
                    if enabled && !store.stemsLoaded { store.loadTrackStems() }
                }
        }
        .studioGlass()
        .fileImporter(isPresented: $chooseFolder, allowedContentTypes: [.folder]) { result in
            guard let target else { return }
            switch result {
            case .success(let folder):
                importing = true
                Task {
                    await store.importStems(from: folder, for: target)
                    importing = false
                }
            case .failure(let error): store.message = error.localizedDescription
            }
        }
    }

    private func preset(vocals: Bool) {
        store.setStemMixParams { mix in
            mix.active = true
            for (i, key) in strips.enumerated() {
                mix[keyPath: key] = FfiStemStrip(gain: 1, mute: (i == 0) != vocals, solo: false)
            }
        }
    }

    private func channel(_ i: Int) -> some View {
        let strip = snapshot.stemMix[keyPath: strips[i]]
        let peak = snapshot.stemPeaks.indices.contains(i) ? snapshot.stemPeaks[i] : 0
        return VStack(spacing: 8) {
            Text(names[i]).font(.system(size: 10, weight: .bold, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.7)
            Text("\(Int((strip.gain * 100).rounded()))%").font(.caption.monospacedDigit())
            GeometryReader { proxy in
                let height = max(1, proxy.size.height - 18)
                let level = height * CGFloat(strip.gain / 1.5)
                ZStack {
                    Capsule().fill(Ink.muted.opacity(0.23)).frame(width: 4, height: height)
                        .overlay(alignment: .bottom) {
                            Capsule().fill(signature.accent).frame(width: 4, height: level)
                        }
                    Rectangle().fill(Ink.muted).frame(width: 20, height: 1).offset(y: -height / 6)
                    RoundedRectangle(cornerRadius: 5).fill(Ink.primary).frame(width: 28, height: 16)
                        .overlay(Rectangle().fill(Ink.canvas).frame(width: 20, height: 1))
                        .shadow(color: .black.opacity(0.25), radius: 3, y: 1).offset(y: height / 2 - level)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .trailing) { HairlineMeter(fraction: peak).padding(.vertical, 9) }
                .contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let next = 1.5 * Float(1 - (drag.location.y - 9) / height)
                    setGain(i, next)
                })
            }
            .frame(height: sizeClass == .regular ? 184 : 124).accessibilityElement(children: .ignore)
            .accessibilityLabel("\(names[i]) gain")
            .accessibilityValue("\(Int((strip.gain * 100).rounded())) percent")
            .accessibilityAdjustableAction { setGain(i, strip.gain + ($0 == .increment ? 0.05 : -0.05)) }
            HStack(spacing: 3) {
                stripButton("M", strip.mute, i) { $0.mute.toggle() }
                stripButton("S", strip.solo, i) { $0.solo.toggle() }
            }
        }.padding(.horizontal, 4).padding(.vertical, 12)
        .background(Ink.recessed, in: RoundedRectangle(cornerRadius: 14))
    }

    private func setGain(_ i: Int, _ gain: Float) {
        store.setStemMixParams { $0[keyPath: strips[i]].gain = min(1.5, max(0, gain)) }
    }

    private func stripButton(_ title: String, _ selected: Bool, _ i: Int,
                             change: @escaping (inout FfiStemStrip) -> Void) -> some View {
        Button {
            store.setStemMixParams { mix in change(&mix[keyPath: strips[i]]) }
        } label: {
            Text(title).font(.caption.bold()).frame(maxWidth: .infinity, minHeight: sizeClass == .regular ? 44 : 34)
                .foregroundStyle(selected ? signature.onAccentText : Ink.secondary)
                .background(selected ? signature.accent : Ink.card, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((title == "M" ? "Mute " : "Solo ") + names[i])
        .accessibilityAddTraits(selected ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: selected)
    }
}

struct StemProgressCard: View {
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.signature) private var signature

    private var stage: (label: String, fraction: Double?) {
        switch store.stemSplitState {
        case .downloadingModel(let fraction, let done, let total):
            let percent = Int((fraction * 100).rounded())
            return ("Downloading HTDemucs • \(percent)% (\(Int(done.rounded())) / \(Int(total.rounded())) MB)", fraction)
        case .decoding: return ("Preparing stereo audio…", nil)
        case .separating(let chunk, let total, let provider, let fraction):
            return ("Separating (\(provider)) • Chunk \(chunk) / \(total)", fraction)
        case .saving: return ("Saving stems…", nil)
        case .error(let message): return (message, nil)
        case .idle: return ("Preparing HTDemucs…", nil)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let path = store.splitTrackPath, path != store.current?.filePath {
                Text(store.assets.first { $0.filePath == path }?.displayTitle ?? URL(fileURLWithPath: path).lastPathComponent)
                    .font(.caption).foregroundStyle(Ink.secondary).lineLimit(1)
            }
            Text(stage.label).font(.footnote.bold().monospacedDigit())
            HStack(spacing: 14) {
                if let fraction = stage.fraction {
                    ProgressView(value: fraction).tint(signature.accent)
                        .animation(.easeOut(duration: 0.2), value: fraction)
                } else {
                    ProgressView().tint(signature.accent)
                    Spacer()
                }
                Button(store.cancellingSplit ? "Cancelling…" : "Cancel") { store.cancelStemSplit() }
                    .buttonStyle(SmallPill()).disabled(store.cancellingSplit)
            }
        }
        .padding(14).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}

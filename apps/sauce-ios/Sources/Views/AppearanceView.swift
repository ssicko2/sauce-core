import SwiftUI

struct AppearanceView: View {
    @EnvironmentObject private var settings: AppAppearanceSettings
    @EnvironmentObject private var store: SauceAppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.signature) private var signature

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Artwork(image: store.cover).frame(width: 72, height: 72)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("APPEARANCE").smallLabel()
                        Text(store.current?.displayTitle ?? "sauce.").font(.headline).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "play.fill").foregroundStyle(signature.onAccentText)
                        .frame(width: 44, height: 44).background(signature.accent, in: Circle())
                }
                Picker("Appearance", selection: $settings.themeMode) {
                    ForEach(ThemeMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue.capitalized).tag(mode)
                    }
                }.pickerStyle(.segmented)
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Dynamic cover accent", isOn: $settings.dynamicCoverAccent)
                        .font(.headline)
                    Text("Use the playing track’s artwork for buttons and highlights. Switch off for a monochrome finish.")
                        .font(.subheadline).foregroundStyle(Ink.secondary)
                }.padding(18).obsidianPanel()
                Spacer()
            }
            .padding(22).background(Ink.canvas)
            .navigationTitle("Appearance & App Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(settings.themeMode.scheme)
    }
}

import SwiftUI

@main
@MainActor
struct SauceApp: App {
    @StateObject private var store = SauceAppStore()
    @StateObject private var appearance = AppAppearanceSettings()

    var body: some Scene {
        WindowGroup {
            let colors = appearance.dynamicCoverAccent ? store.palette.signature : CoverSignature.neutral
            ContentView()
                .environmentObject(appearance)
                .environment(\.signature, colors)
                .environmentObject(store)
                .environmentObject(store.clock)
                .environmentObject(store.sync)
                .preferredColorScheme(appearance.themeMode.scheme)
                .tint(colors.accent)
                .animation(.easeInOut(duration: 0.65), value: colors.accent)
                .task { await store.start() }
        }
    }
}

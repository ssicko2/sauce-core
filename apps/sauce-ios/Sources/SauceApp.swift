import SwiftUI

@main
@MainActor
struct SauceApp: App {
    @Environment(\.scenePhase) private var phase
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
                .environmentObject(store.account)
                .environmentObject(store.feed)
                .preferredColorScheme(appearance.themeMode.scheme)
                .toggleStyle(.switch)
                .tint(colors.accent)
                .animation(.easeInOut(duration: 0.65), value: colors.accent)
                .task { await store.start() }
                .task(id: phase) {
                    guard phase == .active else { return }
                    await store.account.refresh()
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(240)) } catch { return }
                        if store.sync.enabled { await store.account.refresh() }
                    }
                }
        }
    }
}

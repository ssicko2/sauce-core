import SwiftUI

@main
@MainActor
struct SauceApp: App {
    @StateObject private var store = SauceAppStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(store.clock)
                .environmentObject(store.sync)
                .preferredColorScheme(.dark)
                .tint(Ink.primary)
                .task { await store.start() }
        }
    }
}

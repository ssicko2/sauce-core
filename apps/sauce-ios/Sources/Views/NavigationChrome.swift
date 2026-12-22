import SwiftUI
import UniformTypeIdentifiers

private extension SauceTab {
    var title: String {
        switch self {
        case .feed: return "Feed"
        case .library: return "Library"
        case .player: return "Player"
        case .sync: return "Sync"
        }
    }

    var symbol: String {
        switch self {
        case .feed: return "sparkles"
        case .library: return "square.stack.fill"
        case .player: return "waveform"
        case .sync: return "arrow.triangle.2.circlepath"
        }
    }
}

struct NavigationChrome: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.signature) private var colors
    @EnvironmentObject private var store: SauceAppStore
    @EnvironmentObject private var account: AccountSyncController
    @EnvironmentObject private var sync: SyncController
    @State private var showSidebar = false
    @State private var showHub = false
    @State private var pendingAction: CreateAction?
    @State private var showAuth = false
    @State private var showSettings = false
    @State private var showCreator = false
    @State private var showPost = false

    var body: some View {
        GeometryReader { bounds in
            let regular = sizeClass == .regular
            // Keep the 228pt sidebar pinned while the active layout fits.
            // A narrow two-column workspace can borrow that space temporarily.
            let twoColumns = store.tab == .sync || (store.tab == .player && store.mixMode)
            let drawer = regular && bounds.size.width < (twoColumns ? 888 : 720)
            HStack(spacing: 0) {
                if regular && !drawer { sidebar }
                VStack(spacing: 0) {
                    if drawer { drawerHeader }
                    pages.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped().contentShape(Rectangle())
                    if !regular { bottomBar }
                }
                .accessibilityHidden(drawer && showSidebar)
            }
            .overlay(alignment: .leading) {
                if drawer && showSidebar {
                    Color.black.opacity(0.35).ignoresSafeArea()
                        .onTapGesture { closeSidebar() }
                        .accessibilityHidden(true)
                    sidebar.transition(.move(edge: .leading))
                        .accessibilityAction(.escape) { closeSidebar() }
                }
            }
            .onChange(of: drawer) { _, _ in showSidebar = false }
        }
        .onChange(of: store.tab) { _, _ in closeSidebar() }
        .sheet(isPresented: $showHub, onDismiss: runPendingAction) {
            CreateHubSheet { action in
                pendingAction = action
                showHub = false
            }
        }
        .sheet(isPresented: $showSettings) { AppearanceView() }
        .sheet(isPresented: $showAuth, onDismiss: {
            if account.session != nil { runPendingAction() }
            else { pendingAction = nil }
        }) { AccountAuthView() }
        .sheet(isPresented: $showCreator) { CollabDropCreatorSheet() }
        .sheet(isPresented: $showPost) { FeedComposerSheet() }
        .fileImporter(isPresented: $store.importingAudio,
                      allowedContentTypes: FilesBookmarkManager.audioTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                if !urls.isEmpty { store.updateLibrary(.files(urls)) }
            case .failure(let error): store.message = error.localizedDescription
            }
        }
    }

    // Retain searches, playlist navigation, and the pairing form across tabs.
    private var pages: some View {
        ZStack {
            FeedView { showPost = true }.pageVisible(store.tab == .feed)
            LibraryView().pageVisible(store.tab == .library)
            SyncView().pageVisible(store.tab == .sync)
            if store.tab == .player { PlayerView() }
        }
    }

    private func closeSidebar() {
        withAnimation(.easeOut(duration: 0.2)) { showSidebar = false }
    }

    private func select(_ tab: SauceTab) {
        store.tab = tab
        closeSidebar()
    }

    private func create() {
        closeSidebar()
        showHub = true
    }

    // Wait for the hub (or login) to finish dismissing before presenting
    // a sheet or the system document picker from this same window.
    private func runPendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .post: showPost = true
        case .drop:
            if account.session == nil {
                pendingAction = .drop
                showAuth = true
            } else {
                showCreator = true
            }
        case .edit:
            if let track = store.current, !store.sharedIDs.contains(track.sauceId) { store.openEditor(track) }
            else if let track = store.personalAssets.first { store.openEditor(track) }
            else { store.showingEditor = true }
        case .studio:
            store.mixMode = true
            select(.player)
        case .audio: store.importingAudio = true
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if store.tab != .player && store.current != nil { MiniPlayer() }
            HStack(spacing: 0) {
                tabButton(.feed)
                tabButton(.library)
                Button(action: create) {
                    Image(systemName: "plus").font(.system(size: 19, weight: .heavy))
                        .foregroundStyle(Ink.createGlyph).frame(width: 44, height: 34)
                        .background(Ink.createFill, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(colors.accent.opacity(0.45)))
                        .shadow(color: colors.accent.opacity(0.22), radius: 8)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 50).contentShape(Rectangle())
                }.accessibilityLabel("Create")
                tabButton(.player)
                tabButton(.sync)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4).padding(.vertical, 4)
            .floatingChrome(radius: 28)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: 560)
    }

    private func tabButton(_ tab: SauceTab) -> some View {
        let active = tab == store.tab
        return Button { select(tab) } label: {
            VStack(spacing: 3) {
                Image(systemName: tab.symbol).font(.system(size: 18, weight: .semibold)).frame(height: 22)
                Text(tab.title).font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(active ? colors.accent : Ink.secondary)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 50).contentShape(Rectangle())
        }
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var drawerHeader: some View {
        HStack {
            Button {
                withAnimation(.easeOut(duration: 0.22)) { showSidebar = true }
            } label: {
                Image(systemName: "sidebar.left").frame(width: 44, height: 44)
            }.accessibilityLabel("Show sidebar")
            Spacer()
            Button(action: create) {
                Label("Create", systemImage: "plus").font(.subheadline.bold())
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
        }.buttonStyle(.plain).padding(.horizontal, 20).background(Ink.chrome)
    }

    private var sidebar: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 6) {
                    Image("SauceLogoCutout").resizable().scaledToFit().frame(width: 94, height: 94)
                        .padding(.vertical, 14).accessibilityLabel("sauce.")
                    Button(action: create) {
                        Label("Create", systemImage: "plus").font(.headline)
                            .foregroundStyle(Ink.createGlyph).frame(maxWidth: .infinity, minHeight: 46)
                            .background(Ink.createFill, in: Capsule())
                    }.padding(.bottom, 20)
                    ForEach([SauceTab.feed, .library, .player, .sync], id: \.self) { tab in
                        let active = store.tab == tab
                        Button { select(tab) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: tab.symbol).frame(width: 22)
                                Text(tab.title).font(.body.weight(active ? .bold : .medium))
                                Spacer()
                            }
                            .padding(.horizontal, 16).frame(minHeight: 48)
                            .foregroundStyle(active ? Ink.primary : Ink.secondary)
                            .background(active ? Ink.card : Color.clear, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(alignment: .leading) {
                                if active { Capsule().fill(colors.accent).frame(width: 3, height: 22) }
                            }
                            .contentShape(Rectangle())
                        }.accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }.scrollIndicators(.hidden)
            if store.current != nil && store.tab != .player { MiniPlayer() }
            Divider()
            HStack(spacing: 6) {
                Button {
                    closeSidebar()
                    if account.session == nil { showAuth = true } else { showSettings = true }
                } label: {
                    HStack(spacing: 8) {
                        Circle().fill(sync.enabled ? Ink.active : Ink.muted).frame(width: 7, height: 7)
                        Text(account.session.map { "@\($0.handle)" } ?? "Sign In")
                            .font(.subheadline.bold()).lineLimit(1)
                    }
                    .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 44)
                    .background(Ink.card, in: Capsule())
                }.accessibilityValue(sync.enabled ? "Sync running" : "Sync stopped")
                Button {
                    closeSidebar()
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape").font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("Settings")
            }
        }
        .buttonStyle(.plain).padding(.horizontal, 16).padding(.bottom, 14)
        .frame(width: 228)
        .background { Ink.chrome.ignoresSafeArea() }
        .overlay(alignment: .trailing) { Ink.stroke.frame(width: 0.7) }
    }
}

private extension View {
    func pageVisible(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible).disabled(!visible)
    }
}

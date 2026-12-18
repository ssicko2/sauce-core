import Combine
import Foundation

struct ActivityEntry: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
    let isError: Bool
}

struct Transfer: Identifiable {
    let id: String
    let done: UInt64
    let total: UInt64
    var fraction: Double { total == 0 ? 0 : min(1, Double(done) / Double(total)) }
}

@MainActor
final class SyncController: ObservableObject {
    @Published private(set) var status: FfiSyncStatus?
    @Published private(set) var peers = [FfiPairedPeer]()
    @Published private(set) var activity = [ActivityEntry]()
    @Published private(set) var transfers = [Transfer]()
    @Published private(set) var busy = false
    @Published var ticket = ""
    var enabled: Bool { status?.isRunning == true && status?.syncEnabled == true }

    private var core: SauceCore?
    private var onLibraryChange: (() -> Void)?
    private var poller: Task<Void, Never>?
    private let startPreference = "sauce.start-sync"
    private var connected = Set<String>()

    var onEnabled: (() async -> Void)?

    func attach(_ bridge: SauceCore, onLibraryChange: @escaping () -> Void) async {
        core = bridge
        self.onLibraryChange = onLibraryChange
        busy = true
        defer { busy = false }
        await refreshStatus()
        if status?.syncEnabled == true && (!peers.isEmpty || UserDefaults.standard.bool(forKey: startPreference)) {
            do { try await ensureRunning() }
            catch { record(error.localizedDescription, error: true) }
        }
    }

    func ensureRunning() async throws {
        guard let core else { throw AccountError.message("The library is starting up.") }
        guard !enabled else { return }
        try await Task.detached {
            try core.setSyncEnabled(enabled: true)
            _ = try core.startSync()
        }.value
        UserDefaults.standard.set(true, forKey: startPreference)
        await refreshStatus()
        startPolling()
        record("Sync started")
    }

    func stopForSignOut() async throws {
        guard let core else { return }
        poller?.cancel()
        poller = nil
        try await Task.detached { try core.stopSync() }.value
        UserDefaults.standard.set(false, forKey: startPreference)
        connected.removeAll()
        transfers = []
        ticket = ""
        await refreshStatus()
    }

    func refreshStatus() async {
        guard let core else { return }
        let (info, paired) = await Task.detached(priority: .utility) {
            (core.syncStatus(), Result { try core.listPairedPeers() })
        }.value
        status = info
        switch paired {
        case .success(let devices): peers = devices
        case .failure(let error): record(error.localizedDescription, error: true)
        }
    }

    enum Action {
        case enable, disable, pull, pair
        case remove(String)
    }

    func run(_ action: Action) {
        guard !busy, let core else { return }
        let code = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .pair = action, !code.hasPrefix("sauce-pair://") {
            record("Paste the complete ticket from the PC.", error: true)
            return
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                switch action {
                case .disable:
                    poller?.cancel()
                    poller = nil
                    try await Task.detached {
                        try core.setSyncEnabled(enabled: false)
                        try core.stopSync()
                    }.value
                    UserDefaults.standard.set(false, forKey: startPreference)
                    connected.removeAll()
                    transfers = []
                    record("Sync stopped")
                case .remove(let id):
                    try await Task.detached {
                        try core.removePairedPeer(peerEndpointId: id)
                    }.value
                    connected.remove(id)
                    record("Device unpaired")
                case .enable, .pair, .pull:
                    try await ensureRunning()
                    if case .enable = action {
                        await onEnabled?()
                        break
                    }
                    if case .pair = action {
                        let device = try await Task.detached {
                            try core.pairWithTicket(ticket: code)
                        }.value
                        ticket = ""
                        record("Paired with \(device.deviceName)")
                        await refreshStatus()
                    }
                    let summary = try await Task.detached { try core.syncNow() }.value
                    if summary.peersFailed > 0 {
                        record("\(summary.peersFailed) devices could not sync", error: true)
                    }
                    if summary.assetsSynced > 0 {
                        record("Received \(summary.filesTransferred) files")
                        onLibraryChange?()
                    } else if summary.peersSynced > 0 {
                        record("Library is up to date")
                    } else {
                        record("No paired sender available")
                    }
                }
            } catch {
                transfers = []
                record(error.localizedDescription, error: true)
            }
            await refreshStatus()
            if enabled { startPolling() }
        }
    }

    func isConnected(_ id: String) -> Bool { connected.contains(id) }

    func reportPushFailure(_ error: Error) {
        record("Saved locally. Sync failed. \(error.localizedDescription)", error: true)
    }

    private func startPolling() {
        guard let core, poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                let events = await Task.detached(priority: .utility) { core.pollSyncEvents() }.value
                guard !Task.isCancelled, let self else { return }
                if !events.isEmpty { self.receive(events) }
            }
        }
    }

    private func receive(_ events: [FfiSyncEvent]) {
        var changed = false
        var pending = Dictionary(uniqueKeysWithValues: transfers.map { ($0.id, $0) })
        for event in events {
            switch event {
            case .peerConnected(let id):
                connected.insert(id)
                record("Connected • \(peerName(id))")
            case .peerDisconnected(let id):
                connected.remove(id)
                pending.removeAll()
                record("Disconnected • \(peerName(id))")
            case .manifestCompared(let count):
                record("Manifest compared • \(count) to download")
            case .transferProgress(let id, let done, let total):
                pending[id] = Transfer(id: id, done: done, total: total)
            case .assetSynced(let id, let version, let path):
                pending.removeValue(forKey: id)
                changed = true
                record("Asset synced v\(version) • \(URL(fileURLWithPath: path).pathExtension.uppercased()) • \(id.prefix(8))")
            case .error(let message):
                pending.removeAll()
                changed = true // A lagged broadcast can skip an AssetSynced event.
                record(message, error: true)
            }
        }
        transfers = pending.values.sorted { $0.id < $1.id }
        if changed { onLibraryChange?() }
    }

    private func peerName(_ id: String) -> String {
        peers.first { $0.peerEndpointId == id }?.deviceName ?? String(id.prefix(8))
    }

    func record(_ text: String, error: Bool = false) {
        activity.insert(ActivityEntry(text: text, isError: error), at: 0)
        if activity.count > 80 { activity.removeLast(activity.count - 80) }
    }

    deinit { poller?.cancel() }
}

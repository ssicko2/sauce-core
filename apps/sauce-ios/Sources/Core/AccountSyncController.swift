import Combine
import Foundation
import UIKit

@MainActor
final class AccountSyncController: ObservableObject {
    @Published private(set) var session: AccountSession?
    @Published private(set) var devices = [AccountDevice]()
    @Published private(set) var outgoing = [RemoteCollabDrop]()
    @Published private(set) var incoming = [IncomingCollabDropItem]()
    @Published private(set) var members = [String: [CollabDropMember]]()
    @Published private(set) var local = [String: FfiCollabDrop]()
    @Published private(set) var busy = false
    @Published private(set) var problem: String?
    @Published private(set) var notice: String?
    @Published private(set) var config: SupabaseConfig
    var pending: [CollabDropPreview] { incoming.map(\.preview).filter { $0.memberStatus == .pending } }
    var accepted: [CollabDropPreview] { incoming.map(\.preview).filter { $0.memberStatus == .accepted } }

    private let factory: (SupabaseConfig) -> any AccountBackendProtocol
    private var backend: any AccountBackendProtocol
    private var tokenRefresh: Task<AccountSession, Error>?
    private var bridge: SauceCore?
    private weak var sync: SyncController?
    private var libraryChanged: (() -> Void)?
    private let peerKey = "sauce.account.managedPeerIDs"
    private var managedPeers: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: peerKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: peerKey) }
    }

    init(factory: @escaping (SupabaseConfig) -> any AccountBackendProtocol = { SupabaseAccountBackend(config: $0) }) {
        let config = SupabaseConfig.current
        self.config = config
        self.factory = factory
        backend = factory(config)
    }

    func attach(_ core: SauceCore, sync: SyncController, libraryChanged: @escaping () -> Void) async {
        bridge = core
        self.sync = sync
        self.libraryChanged = libraryChanged
        sync.onEnabled = { [weak self] in await self?.refresh() }
        do {
            session = try KeychainKeyStore.session(for: config.root().absoluteString)
            await refresh()
        } catch { problem = error.localizedDescription }
    }

    func configure(url: String, key: String) {
        guard session == nil, !busy else { return }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = SupabaseConfig(url: trimmed.isEmpty ? SupabaseConfig.defaultURL : trimmed,
                                         anonKey: token.isEmpty ? SupabaseConfig.defaultAnonKey : token)
        do {
            try replacement.save()
            config = replacement
            backend = factory(replacement)
            problem = nil
            notice = "Backend saved."
        } catch { problem = error.localizedDescription }
    }

    func clearFeedback() { problem = nil; notice = nil }

    private func persist(_ current: AccountSession?) throws {
        try KeychainKeyStore.saveSession(current, for: config.root().absoluteString)
        session = current
    }

    // Serialize pairing and membership changes. Feed requests can run while
    // another device is transferring audio, sharing the token refresh below.
    @discardableResult
    private func perform<T>(_ action: () async throws -> T) async -> T? {
        guard !busy else { return nil }
        busy = true
        clearFeedback()
        defer { busy = false }
        do { return try await action() }
        catch AccountError.confirmEmail { notice = AccountError.confirmEmail.localizedDescription }
        catch is CancellationError { return nil }
        catch { problem = Self.describe(error) }
        return nil
    }

    private static func describe(_ error: Error) -> String {
        guard let native = error as? FfiError else { return error.localizedDescription }
        switch native {
        case FfiError.Sync(let text):
            if text.contains("Timed out") || text.contains("QUIC transport") {
                return "The other device is unreachable. Open sauce. on the sender and try again."
            }
            return text
        case FfiError.Database(let text), FfiError.InvalidInput(let text), FfiError.Io(let text):
            return text
        default: return error.localizedDescription
        }
    }

    private func renew(_ previous: AccountSession) async throws -> AccountSession {
        guard let latest = session, latest.userId == previous.userId else { throw CancellationError() }
        if latest.accessToken != previous.accessToken { return latest }
        if let tokenRefresh { return try await tokenRefresh.value }
        let task = Task<AccountSession, Error> {
            defer { tokenRefresh = nil }
            let fresh = try await backend.refreshSession(latest)
            guard session?.refreshToken == latest.refreshToken else { throw CancellationError() }
            try persist(fresh)
            return fresh
        }
        tokenRefresh = task
        return try await task.value
    }

    func authorized<T>(_ call: (any AccountBackendProtocol, AccountSession) async throws -> T) async throws -> T {
        guard var current = session else { throw AccountError.message("Sign in to sync your account.") }
        if current.expiresAt.timeIntervalSinceNow <= 90 {
            current = try await renew(current)
        }
        do { return try await call(backend, current) }
        catch AccountError.unauthorized {
            let refreshed = try await renew(current)
            return try await call(backend, refreshed)
        }
    }

    func feedPage(filter: FeedFilter, limit: Int, offset: Int) async throws -> [FeedPost] {
        if session == nil {
            return try await backend.listFeedPosts(session: nil, filter: filter, limit: limit, offset: offset)
        }
        return try await authorized { try await $0.listFeedPosts(session: $1, filter: filter, limit: limit, offset: offset) }
    }

    func authenticate(email: String, password: String, handle: String?, displayName: String) async {
        await perform {
            let signed: AccountSession
            if let handle {
                signed = try await backend.signUp(email: email, password: password, handle: handle, displayName: displayName)
            } else {
                signed = try await backend.signIn(email: email, password: password)
            }
            try persist(signed)
            try await reconcile(start: false)
        }
    }

    func signOut() async {
        await perform {
            guard let signed = session else { return }
            let nodeID = sync?.status?.endpointId ?? localNodeID
            try await sync?.stopForSignOut()
            try await forgetPeers(managedPeers)
            if let nodeID {
                do { try await authorized { try await $0.deleteDevice(session: $1, irohNodeId: nodeID) } }
                catch { notice = "Signed out here. The offline device entry may remain until removed." }
            }
            let token = session?.accessToken ?? signed.accessToken
            try persist(nil)
            devices = []
            outgoing = []
            incoming = []
            members = [:]
            local = [:]
            localNodeID = nil
            await backend.signOut(accessToken: token)
        }
    }

    @Published private(set) var localNodeID: String?

    private func forgetPeers(_ ids: Set<String>) async throws {
        guard let core = bridge, !ids.isEmpty else { return }
        try await Task.detached {
            for id in ids { try core.removePairedPeer(peerEndpointId: id) }
        }.value
        managedPeers.subtract(ids)
        await sync?.refreshStatus()
    }

    func removeDevice(_ id: String) async {
        await perform {
            guard id != localNodeID else { return }
            try await authorized { try await $0.deleteDevice(session: $1, irohNodeId: id) }
            try await forgetPeers([id])
            devices.removeAll { $0.id == id }
        }
    }

    func refresh(start: Bool = false) async {
        guard session != nil, bridge != nil else { return }
        await perform { try await reconcile(start: start) }
    }

    private func runningCore() async throws -> SauceCore {
        guard let core = bridge, let sync else { throw AccountError.message("The library is starting up.") }
        if !sync.enabled {
            try await sync.ensureRunning()
            try await register(core)
        }
        return core
    }

    private func identity(_ core: SauceCore) async throws -> FfiLocalSyncIdentity {
        let value = try await Task.detached { try core.getLocalSyncIdentity() }.value
        guard value.isSyncRunning, !value.pairingTicket.isEmpty else {
            throw AccountError.message("Turn on sync to connect this device.")
        }
        localNodeID = value.nodeId
        return value
    }

    private func register(_ core: SauceCore) async throws {
        let me = try await identity(core)
        let name = UIDevice.current.name
        let registration = try await authorized { try await $0.upsertDevice(session: $1, deviceName: name, platform: "ios",
                                                                          irohNodeId: me.nodeId, pairingTicket: me.pairingTicket) }
        devices.removeAll { $0.id == me.nodeId }
        devices.insert(registration, at: 0)
    }

    private func reconcile(start: Bool) async throws {
        guard let core = bridge, let sync else { return }
        let profile = try await authorized { try await $0.fetchMyProfile(session: $1) }
        if var saved = session, saved.userId == profile.id {
            saved.handle = profile.handle
            saved.displayName = profile.displayName
            try persist(saved)
        }
        let active = start || sync.status?.syncEnabled == true
        if active {
            try await sync.ensureRunning()
            try await register(core)
        } else {
            localNodeID = try await Task.detached { try core.getLocalSyncIdentity().nodeId }.value
        }
        devices = try await authorized { try await $0.listMyDevices(session: $1) }
        try await forgetPeers(managedPeers.subtracting(devices.map(\.id)))
        try await reloadLocal(core)
        outgoing = try await authorized { try await $0.listMyOutgoingDrops(session: $1) }
        for row in outgoing {
            do { try await reconcileOwner(row, core: core, active: active) }
            catch { problem = Self.describe(error) }
        }
        do {
            incoming = try await authorized { try await $0.listIncomingDrops(session: $1) }
            if active {
                for preview in accepted {
                    // A remote membership alone cannot initiate the first download.
                    guard let copy = local[preview.id], copy.direction == "incoming",
                          preview.version > copy.version else { continue }
                    do { try await receive(preview, extraKey: nil) }
                    catch { problem = Self.describe(error) }
                }
            }
        } catch { problem = Self.describe(error) }
        if active { try await syncPersonal(core) }
    }

    private func syncPersonal(_ core: SauceCore) async throws {
        guard let session, let sync else { return }
        let manual = Set(sync.peers.map(\.peerEndpointId)).subtracting(managedPeers)
        for device in devices where device.userId == session.userId && device.id != localNodeID && device.online {
            guard TicketPin.personal(device.pairingTicket, node: device.id) else {
                sync.record("Ignored a mismatched account ticket.", error: true)
                continue
            }
            do {
                let peer = try await Task.detached { try core.pairWithTicket(ticket: device.pairingTicket) }.value
                if !manual.contains(peer.peerEndpointId) { managedPeers.insert(peer.peerEndpointId) }
            } catch { sync.record("Open sauce. on \(device.deviceName) to refresh pairing.", error: true) }
        }
        await sync.refreshStatus()
        guard !sync.peers.isEmpty else {
            if notice == nil { notice = "Device registered. Open sauce. on another device to pair." }
            return
        }
        do {
            let result = try await Task.detached { try core.syncNow() }.value
            if result.assetsSynced > 0 { libraryChanged?() }
            let text = result.assetsSynced == 0 ? "Personal library up to date" : "Synced \(result.assetsSynced) personal tracks"
            sync.record(text)
            if notice == nil { notice = text }
            if result.peersFailed > 0 { sync.record("\(result.peersFailed) devices offline", error: true) }
        } catch {
            let text = "Some devices are unavailable. Open sauce. on them to reconnect."
            sync.record(text, error: true)
            if notice == nil { notice = text }
        }
    }

    private func reloadLocal(_ core: SauceCore) async throws {
        let records = try await Task.detached { try core.listCollabDrops() }.value
        local = Dictionary(records.map { ($0.dropId, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func reconcileOwner(_ remote: RemoteCollabDrop, core: SauceCore, active: Bool) async throws {
        guard remote.ownerId == session?.userId else { return }
        guard let copy = local[remote.id], copy.direction == "outgoing", copy.senderNodeId == localNodeID,
              remote.senderNodeId == copy.senderNodeId else {
            members[remote.id] = try await authorized { try await $0.listDropMembers(session: $1, dropId: remote.id) }
            return
        }
        if !remote.isActive {
            if copy.isActive {
                try await Task.detached { try core.deactivateCollabDrop(dropId: remote.id) }.value
                local[remote.id]?.isActive = false
            }
            return
        }
        if !copy.isActive {
            try await patch(copy, manifest: remote.trackManifest, active: false)
            return
        }
        let list = try await authorized { try await $0.listDropMembers(session: $1, dropId: remote.id) }
        members[remote.id] = list
        try await Task.detached {
            // A revoked endpoint takes precedence if several accounts report
            // the same device. One malformed device must not skip the others.
            let blocked = Set(list.filter { $0.status == .revoked }.compactMap(\.recipientNodeId))
            var failure: Error?
            for member in list {
                guard let node = member.recipientNodeId, !node.isEmpty else { continue }
                do {
                    if blocked.contains(node) {
                        try core.revokeCollabPeer(dropId: remote.id, peerNodeId: node)
                    } else if member.status == .accepted {
                        try core.authorizeCollabPeer(dropId: remote.id, peerNodeId: node, peerHandle: member.handle)
                    }
                } catch { failure = error }
            }
            if let failure { throw failure }
        }.value
        if active {
            let (live, manifest) = try await Task.detached {
                let fresh = try core.refreshCollabDropTicket(dropId: remote.id)
                return (fresh, try core.getCollabDropManifest(dropId: remote.id).map(CollabTrack.init))
            }.value
            try await patch(live, manifest: manifest, active: true)
        }
    }

    private func patch(_ drop: FfiCollabDrop, manifest: [CollabTrack], active: Bool) async throws {
        local[drop.dropId] = drop
        try await authorized { try await $0.updateRemoteCollabDrop(session: $1, dropId: drop.dropId,
            scopedTicket: drop.scopedTicket, manifest: manifest, version: drop.version, isActive: active) }
        if let index = outgoing.firstIndex(where: { $0.id == drop.dropId }) {
            let old = outgoing[index]
            outgoing[index] = RemoteCollabDrop(id: old.id, ownerId: old.ownerId, title: old.title,
                extraKey: old.extraKey, senderNodeId: old.senderNodeId, scopedTicket: drop.scopedTicket,
                trackManifest: manifest, maxRecipients: old.maxRecipients, version: drop.version,
                isActive: active, updatedAt: Date(), expiresAt: old.expiresAt)
        }
    }

    func createDrop(title: String, trackIDs: [String], limit: Int) async -> RemoteCollabDrop? {
        await perform {
            guard let owner = session?.handle, !owner.isEmpty, !trackIDs.isEmpty else {
                throw AccountError.message("Choose tracks and check your account profile.")
            }
            let core = try await runningCore()
            let id = UUID().uuidString.lowercased()
            let key = ExtraKey.generate()
            let drop = try await Task.detached {
                try core.createCollabDrop(dropId: id, title: title, ownerHandle: owner, extraKey: key, trackIds: trackIDs)
            }.value
            do {
                let manifest = try await Task.detached { try core.getCollabDropManifest(dropId: id).map(CollabTrack.init) }.value
                let result = try await authorized {
                    try await $0.publishCollabDrop(session: $1, drop: drop, manifest: manifest, maxRecipients: limit)
                }
                localNodeID = drop.senderNodeId
                local[id] = drop
                outgoing.insert(result, at: 0)
                return result
            } catch {
                // A failed publication must never leave a usable orphan capability.
                try? await Task.detached { try core.deactivateCollabDrop(dropId: id) }.value
                throw error
            }
        }
    }

    func updateMix(_ id: String, trackIDs: [String]) async -> Bool {
        let saved = await perform {
            let core = try await runningCore()
            let (drop, manifest) = try await Task.detached {
                _ = try core.updateCollabDropTracks(dropId: id, trackIds: trackIDs)
                let fresh = try core.refreshCollabDropTicket(dropId: id)
                return (fresh, try core.getCollabDropManifest(dropId: id).map(CollabTrack.init))
            }.value
            try await patch(drop, manifest: manifest, active: true)
            notice = "Mix updated to v\(drop.version)."
            return true
        }
        return saved == true
    }

    func invite(_ id: String, handle: String) async {
        await perform {
            let member = try await authorized { try await $0.inviteHandleToDrop(session: $1, dropId: id, handle: handle) }
            members[id] = try await authorized { try await $0.listDropMembers(session: $1, dropId: id) }
            notice = "Invited @\(member.handle)."
        }
    }

    func revoke(_ id: String, member: CollabDropMember) async {
        await perform {
            try await authorized { try await $0.revokeCollabMember(session: $1, dropId: id, recipientId: member.recipientId) }
            if let core = bridge, let node = member.recipientNodeId, !node.isEmpty, local[id]?.direction == "outgoing" {
                try await Task.detached { try core.revokeCollabPeer(dropId: id, peerNodeId: node) }.value
            }
            members[id] = try await authorized { try await $0.listDropMembers(session: $1, dropId: id) }
            notice = "Revoked @\(member.handle)."
        }
    }

    func deactivate(_ row: RemoteCollabDrop) async {
        await perform {
            guard let core = bridge, var drop = local[row.id], drop.direction == "outgoing" else {
                throw AccountError.message("Deactivate this drop on its sender device.")
            }
            try await Task.detached { try core.deactivateCollabDrop(dropId: row.id) }.value
            drop.isActive = false
            try await patch(drop, manifest: row.trackManifest, active: false)
            notice = "Drop deactivated."
        }
    }

    func preview(key: String) async -> CollabDropPreview? {
        await perform {
            let preview = try await authorized { try await $0.previewCollabDrop(session: $1, extraKey: key) }
            guard preview.ownerId != session?.userId else { throw AccountError.message("You already own this drop.") }
            guard preview.memberStatus != .revoked else { throw AccountError.message("The creator revoked access.") }
            return preview
        }
    }

    func decline(_ id: String) async -> Bool {
        let done = await perform {
            try await authorized { try await $0.declineCollabDrop(session: $1, dropId: id) }
            incoming.removeAll { $0.id == id }
            notice = "Invite declined."
            return true
        }
        return done == true
    }

    func accept(_ preview: CollabDropPreview, key: String?) async -> Bool {
        let done = await perform {
            try await receive(preview, extraKey: preview.memberStatus == .unclaimed ? key : nil)
            return true
        }
        return done == true
    }

    func syncShared(_ id: String) async {
        await perform {
            guard let preview = accepted.first(where: { $0.id == id }) else {
                throw AccountError.message("Refresh Sync to check your access to this drop.")
            }
            try await receive(preview, extraKey: nil)
        }
    }

    private func receive(_ preview: CollabDropPreview, extraKey: String?) async throws {
        let core = try await runningCore()
        let me = try await identity(core)
        let accepted = try await authorized { try await $0.acceptCollabDrop(session: $1, dropId: preview.id,
                                                                          extraKey: extraKey, deviceNodeId: me.nodeId) }
        guard accepted.id == preview.id, accepted.ownerId == preview.ownerId,
              TicketPin.collab(accepted.scopedTicket, node: accepted.senderNodeId, drop: accepted.id) else {
            throw AccountError.message("The sender or drop changed. Check the invitation again.")
        }
        let current = CollabDropPreview(id: accepted.id, title: accepted.title, ownerId: accepted.ownerId,
            ownerHandle: accepted.ownerHandle, ownerDisplayName: accepted.ownerDisplayName,
            trackManifest: accepted.trackManifest, version: accepted.version, memberStatus: .accepted)
        incoming.removeAll { $0.id == current.id }
        incoming.insert(IncomingCollabDropItem(preview: current), at: 0)
        if preview.memberStatus != .accepted && (current.version != preview.version || current.trackManifest != preview.trackManifest) {
            throw AccountError.message("The mix changed during review. Check the updated track list before syncing.")
        }
        let result = try await Task.detached {
            _ = try core.acceptCollabDrop(dropId: accepted.id, title: accepted.title,
                                         ownerHandle: accepted.ownerHandle, scopedTicket: accepted.scopedTicket)
            return try core.syncCollabDrop(dropId: accepted.id)
        }.value
        libraryChanged?()
        try await reloadLocal(core)
        let removed = result.tracksRemoved == 0 ? "" : " • \(result.tracksRemoved) removed"
        let text = "Synced \(result.tracksSynced) tracks • \(collabSize(Double(result.bytesTransferred)))\(removed)"
        sync?.record(text)
        notice = text
    }
}

// Verify that the routing ID in a backend row matches the capability before
// passing it to the native pairing methods, which persist trust on success.
private enum TicketPin {
    private struct Address: Decodable { let id: String }
    private struct Personal: Decodable { let endpointAddr: Address }
    private struct Scoped: Decodable { let dropId: String; let senderNodeId: String }

    private static func payload<T: Decodable>(_ raw: String, prefix: String) -> T? {
        guard raw.hasPrefix(prefix), raw.utf8.count <= 16_384 else { return nil }
        var encoded = String(raw.dropFirst(prefix.count)).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(T.self, from: data)
    }

    static func personal(_ raw: String, node: String) -> Bool {
        let ticket: Personal? = payload(raw, prefix: "sauce-pair://")
        return ticket?.endpointAddr.id == node
    }

    static func collab(_ raw: String, node: String, drop: String) -> Bool {
        let ticket: Scoped? = payload(raw, prefix: "sauce-collab://")
        return ticket?.dropId == drop && ticket?.senderNodeId == node
    }
}

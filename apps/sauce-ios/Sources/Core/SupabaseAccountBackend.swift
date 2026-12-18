import Foundation

private final class NoCredentialRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct SupabaseAccountBackend: AccountBackendProtocol {
    let config: SupabaseConfig
    private static let client: URLSession = {
        let options = URLSessionConfiguration.ephemeral
        options.urlCache = nil
        options.httpShouldSetCookies = false
        options.timeoutIntervalForRequest = 20
        return URLSession(configuration: options, delegate: NoCredentialRedirects(), delegateQueue: nil)
    }()

    private struct Failure: Decodable {
        let msg: String?
        let errorDescription: String?
        let message: String?
        let hint: String?
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { input in
            let raw = try input.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw) { return date }
            throw AccountError.message("The server returned an invalid timestamp.")
        }
        do { return try decoder.decode(T.self, from: data) }
        catch { throw AccountError.message("Unexpected account response. Check the backend configuration and schema.") }
    }

    private func request(_ path: String, _ method: String = "GET", token: String? = nil,
                         query: [String: String] = [:], body: Data? = nil, prefer: String? = nil) async throws -> Data {
        let root = try config.root()
        var parts = URLComponents(url: root, resolvingAgainstBaseURL: false)
        parts?.path = path
        if !query.isEmpty { parts?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = parts?.url else { throw AccountError.message("Invalid account URL.") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        req.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let prefer { req.setValue(prefer, forHTTPHeaderField: "Prefer") }
        let (data, response) = try await Self.client.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            let failure: Failure? = try? decode(data)
            let main = failure?.msg ?? failure?.errorDescription ?? failure?.message
            let detail = [main, failure?.hint].compactMap { $0 }.joined(separator: " ")
            let text = detail.isEmpty ? "Account request failed (HTTP \(http.statusCode))." : String(detail.prefix(320))
            if http.statusCode == 401 { throw AccountError.unauthorized(text) }
            throw AccountError.message(text)
        }
        return data
    }

    private struct AuthResponse: Decodable {
        struct AuthUser: Decodable {
            let id: String
            let email: String?
            struct Metadata: Decodable { let handle: String?; let displayName: String? }
            let userMetadata: Metadata?
        }
        let accessToken: String?
        let refreshToken: String?
        let expiresAt: TimeInterval?
        let expiresIn: TimeInterval?
        let user: AuthUser?
    }

    private func auth(_ path: String, grant: String? = nil, body: Data,
                      previous: AccountSession? = nil) async throws -> AccountSession {
        let data = try await request(path, "POST", query: grant.map { ["grant_type": $0] } ?? [:], body: body)
        let result: AuthResponse = try decode(data)
        guard let access = result.accessToken, let refresh = result.refreshToken, let user = result.user else {
            if grant == nil { throw AccountError.confirmEmail }
            throw AccountError.unauthorized("Please sign in again.")
        }
        if let previous, previous.userId != user.id { throw AccountError.unauthorized("Account changed. Sign in again.") }
        let expiry = result.expiresAt.map { Date(timeIntervalSince1970: $0) }
            ?? Date().addingTimeInterval(result.expiresIn ?? 3600)
        return AccountSession(accessToken: access, refreshToken: refresh, userId: user.id,
                              email: user.email ?? previous?.email ?? "",
                              handle: previous?.handle ?? user.userMetadata?.handle ?? "",
                              displayName: previous?.displayName ?? user.userMetadata?.displayName ?? "",
                              expiresAt: expiry)
    }

    func signUp(email: String, password: String, handle: String, displayName: String) async throws -> AccountSession {
        struct Signup: Encodable { let email: String; let password: String; let data: [String: String] }
        let body = Signup(email: email, password: password, data: ["handle": handle, "display_name": displayName])
        return try await auth("/auth/v1/signup", body: encode(body))
    }

    func signIn(email: String, password: String) async throws -> AccountSession {
        try await auth("/auth/v1/token", grant: "password", body: encode(["email": email, "password": password]))
    }

    func refreshSession(_ session: AccountSession) async throws -> AccountSession {
        try await auth("/auth/v1/token", grant: "refresh_token",
                       body: encode(["refresh_token": session.refreshToken]), previous: session)
    }

    func signOut(accessToken: String) async {
        _ = try? await request("/auth/v1/logout", "POST", token: accessToken, query: ["scope": "local"])
    }

    private func rows<Row: Decodable>(_ table: String, _ session: AccountSession,
                                      _ query: [String: String]) async throws -> [Row] {
        let data = try await request("/rest/v1/" + table, token: session.accessToken, query: query)
        return try decode(data)
    }

    private func first<Row: Decodable>(_ data: Data) throws -> Row {
        let returned: [Row] = try decode(data)
        guard let row = returned.first else { throw AccountError.message("The server did not return this record.") }
        return row
    }

    func fetchMyProfile(session: AccountSession) async throws -> UserProfile {
        let data = try await request("/rest/v1/profiles", token: session.accessToken,
                                     query: ["id": "eq." + session.userId, "select": "id,handle,display_name"])
        return try first(data)
    }

    func upsertDevice(session: AccountSession, deviceName: String, platform: String,
                      irohNodeId: String, pairingTicket: String) async throws -> AccountDevice {
        let device = AccountDevice(userId: session.userId, deviceName: deviceName, platform: platform,
                                   irohNodeId: irohNodeId, pairingTicket: pairingTicket, lastSeenAt: Date())
        let data = try await request("/rest/v1/user_devices", "POST", token: session.accessToken,
                                     query: ["on_conflict": "user_id,iroh_node_id"], body: encode(device),
                                     prefer: "resolution=merge-duplicates,return=representation")
        return try first(data)
    }

    func listMyDevices(session: AccountSession) async throws -> [AccountDevice] {
        try await rows("user_devices", session, ["user_id": "eq." + session.userId, "order": "last_seen_at.desc"])
    }

    func deleteDevice(session: AccountSession, irohNodeId: String) async throws {
        _ = try await request("/rest/v1/user_devices", "DELETE", token: session.accessToken,
                              query: ["user_id": "eq." + session.userId, "iroh_node_id": "eq." + irohNodeId])
    }

    func publishCollabDrop(session: AccountSession, drop: FfiCollabDrop, manifest: [CollabTrack],
                           maxRecipients: Int) async throws -> RemoteCollabDrop {
        let row = RemoteCollabDrop(id: drop.dropId, ownerId: session.userId, title: drop.title,
                                   extraKey: drop.extraKey, senderNodeId: drop.senderNodeId,
                                   scopedTicket: drop.scopedTicket, trackManifest: manifest,
                                   maxRecipients: maxRecipients, version: drop.version, isActive: true, updatedAt: Date())
        let data = try await request("/rest/v1/collab_drops", "POST", token: session.accessToken,
                                     body: encode(row), prefer: "return=representation")
        return try first(data)
    }

    func updateRemoteCollabDrop(session: AccountSession, dropId: String, scopedTicket: String,
                                manifest: [CollabTrack], version: UInt32, isActive: Bool) async throws {
        struct Patch: Encodable {
            let scopedTicket: String
            let trackManifest: [CollabTrack]
            let version: UInt32
            let isActive: Bool
            let updatedAt: Date
        }
        let patch = Patch(scopedTicket: scopedTicket, trackManifest: manifest, version: version,
                          isActive: isActive, updatedAt: Date())
        var filters = ["id": "eq." + dropId, "owner_id": "eq." + session.userId]
        if isActive { filters["is_active"] = "eq.true" }
        let data = try await request("/rest/v1/collab_drops", "PATCH", token: session.accessToken,
                                     query: filters, body: encode(patch), prefer: "return=representation")
        let _: RemoteCollabDrop = try first(data)
    }

    func listMyOutgoingDrops(session: AccountSession) async throws -> [RemoteCollabDrop] {
        try await rows("collab_drops", session, ["owner_id": "eq." + session.userId, "order": "updated_at.desc"])
    }

    private struct Membership: Decodable {
        let dropId: String
        let ownerId: String
        let recipientId: String
        let recipientNodeId: String?
        let status: MemberStatus
    }

    // Avoid the two competing profiles foreign keys. Keep each URL small.
    private func batch<Row: Decodable>(_ table: String, _ session: AccountSession, _ ids: [String],
                                       select: String) async throws -> [Row] {
        let unique = Array(Set(ids))
        var result: [Row] = []
        for offset in stride(from: 0, to: unique.count, by: 40) {
            let group = unique.dropFirst(offset).prefix(40).joined(separator: ",")
            let page: [Row] = try await rows(table, session, ["id": "in.(\(group))", "select": select])
            result += page
        }
        return result
    }

    private func profiles(_ ids: [String], _ session: AccountSession) async throws -> [String: UserProfile] {
        let list: [UserProfile] = try await batch("profiles", session, ids, select: "id,handle,display_name")
        return Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func listDropMembers(session: AccountSession, dropId: String) async throws -> [CollabDropMember] {
        let links: [Membership] = try await rows("collab_drop_members", session,
            ["drop_id": "eq." + dropId, "owner_id": "eq." + session.userId, "order": "created_at.desc"])
        let people = try await profiles(links.map(\.recipientId), session)
        return links.map { link in
            let person = people[link.recipientId]
            return CollabDropMember(recipientId: link.recipientId, handle: person?.handle ?? "unknown",
                                    displayName: person?.displayName ?? "Collaborator", status: link.status,
                                    recipientNodeId: link.recipientNodeId)
        }
    }

    func inviteHandleToDrop(session: AccountSession, dropId: String, handle: String) async throws -> CollabDropMember {
        let data = try await request("/rest/v1/rpc/invite_handle_to_drop", "POST", token: session.accessToken,
                                     body: encode(["p_drop_id": dropId, "p_handle": handle]))
        return try decode(data)
    }

    func revokeCollabMember(session: AccountSession, dropId: String, recipientId: String) async throws {
        _ = try await request("/rest/v1/rpc/revoke_collab_member", "POST", token: session.accessToken,
                              body: encode(["p_drop_id": dropId, "p_recipient_id": recipientId]))
    }

    func previewCollabDrop(session: AccountSession, extraKey: String) async throws -> CollabDropPreview {
        let data = try await request("/rest/v1/rpc/preview_collab_drop_by_key", "POST", token: session.accessToken,
                                     body: encode(["p_extra_key": extraKey]))
        return try decode(data)
    }

    func acceptCollabDrop(session: AccountSession, dropId: String, extraKey: String?,
                          deviceNodeId: String) async throws -> AcceptedCollabDrop {
        let parameters: [String: String?] = ["p_drop_id": dropId, "p_extra_key": extraKey,
                                             "p_device_node_id": deviceNodeId]
        let data = try await request("/rest/v1/rpc/accept_collab_drop", "POST", token: session.accessToken,
                                     body: encode(parameters))
        return try decode(data)
    }

    func declineCollabDrop(session: AccountSession, dropId: String) async throws {
        _ = try await request("/rest/v1/rpc/decline_collab_drop", "POST", token: session.accessToken,
                              body: encode(["p_drop_id": dropId]))
    }

    // This projection intentionally cannot decode either the Extra Key or a ticket.
    private struct PreviewRow: Decodable {
        let id: String
        let ownerId: String
        let title: String
        let trackManifest: [CollabTrack]
        let version: UInt32
        let isActive: Bool
        let expiresAt: Date?
    }

    func listIncomingDrops(session: AccountSession) async throws -> [IncomingCollabDropItem] {
        let links: [Membership] = try await rows("collab_drop_members", session,
            ["recipient_id": "eq." + session.userId, "status": "in.(pending,accepted)", "order": "created_at.desc"])
        guard !links.isEmpty else { return [] }
        let columns = "id,owner_id,title,track_manifest,version,is_active,expires_at"
        let ids = links.map(\.dropId)
        var drops: [PreviewRow] = try await batch("collab_drops", session, ids, select: columns)
        let visible = Set(drops.map(\.id))
        let missing = ids.filter { !visible.contains($0) }
        if !missing.isEmpty {
            // Deployments with owner-only base rows expose a metadata-only view.
            do {
                let more: [PreviewRow] = try await batch("collab_drop_previews", session, missing, select: columns)
                drops += more
            } catch AccountError.unauthorized(let message) {
                throw AccountError.unauthorized(message)
            } catch {
                throw AccountError.message("Some invites are hidden. Check the collab preview policy on the server.")
            }
        }
        let people = try await profiles(drops.map(\.ownerId), session)
        return links.compactMap { link in
            guard let drop = drops.first(where: { $0.id == link.dropId && $0.ownerId == link.ownerId }),
                  drop.isActive, drop.expiresAt.map({ $0 > Date() }) ?? true,
                  let owner = people[drop.ownerId] else { return nil }
            let preview = CollabDropPreview(id: drop.id, title: drop.title, ownerId: owner.id,
                ownerHandle: owner.handle, ownerDisplayName: owner.displayName,
                trackManifest: drop.trackManifest, version: drop.version, memberStatus: link.status)
            return IncomingCollabDropItem(preview: preview)
        }
    }
}

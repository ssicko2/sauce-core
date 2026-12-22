import Foundation

struct AccountSession: Codable {
    let accessToken: String
    let refreshToken: String
    let userId: String
    let email: String
    var handle: String
    var displayName: String
    let expiresAt: Date
}

struct UserProfile: Codable, Identifiable {
    let id: String
    let handle: String
    let displayName: String

    static func sanitize(_ value: String) -> String {
        String(value.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }.prefix(24))
    }
}

enum FeedFilter: String, CaseIterable {
    case all = "All"
    case collabDrops = "Collab Drops"
    case mine = "Mine"
}

struct FeedPost: Decodable, Identifiable {
    let id: String
    let authorId: String
    var authorHandle = "unknown"
    var authorDisplayName = ""
    let title: String
    let artistCredit: String
    let caption: String
    let bpm: Int?
    let musicalKey: String?
    var audioUrl: String?
    var coverUrl: String?
    let durationSecs: Double
    let collabDropId: String?
    let collabExtraKey: String?
    var likesCount: Int
    var isLikedByMe = false
    let createdAt: Date

    // Author labels and the viewer's heart come from separate, batched reads.
    private enum CodingKeys: String, CodingKey {
        case id, authorId, title, artistCredit, caption, bpm, musicalKey, audioUrl, coverUrl
        case durationSecs, collabDropId, collabExtraKey, likesCount, createdAt
    }

    var duration: Double { durationSecs.isFinite ? min(86_400, max(0, durationSecs)) : 0 }
}

struct CreateFeedPostRequest: Encodable {
    let title: String
    let artistCredit: String
    let caption: String
    let bpm: Int?
    let musicalKey: String?
    let audioUrl: String?
    let coverUrl: String?
    let durationSecs: Double
    let collabDropId: String?
    let collabExtraKey: String?
    var authorId: String? = nil // Assigned by the backend from the authenticated session.
}

struct FeedLikeResult: Decodable {
    let liked: Bool
    let likesCount: Int
}

struct AccountDevice: Codable, Identifiable {
    let userId: String
    let deviceName: String
    let platform: String
    let irohNodeId: String
    let pairingTicket: String
    let lastSeenAt: Date
    var id: String { irohNodeId }
    var online: Bool {
        let age = Date().timeIntervalSince(lastSeenAt)
        return !pairingTicket.isEmpty && age >= -60 && age < 600
    }
}

struct CollabTrack: Codable, Identifiable, Equatable {
    let trackId: String
    let title: String
    let artist: String
    let album: String
    let format: String
    let durationSecs: Double
    let sizeBytes: UInt64
    let contentHash: String
    var id: String { trackId }

    init(_ item: FfiCollabTrackManifestEntry) {
        trackId = item.trackId
        title = item.title
        artist = item.artist
        album = item.album
        format = item.format
        durationSecs = item.durationSecs
        sizeBytes = item.sizeBytes
        contentHash = item.contentHash
    }
}

struct RemoteCollabDrop: Codable, Identifiable {
    let id: String
    let ownerId: String
    let title: String
    let extraKey: String
    let senderNodeId: String
    let scopedTicket: String
    let trackManifest: [CollabTrack]
    let maxRecipients: Int
    let version: UInt32
    let isActive: Bool
    let updatedAt: Date
    var expiresAt: Date? = nil
    var canAttach: Bool { isActive && !extraKey.isEmpty && (expiresAt.map { $0 > Date() } ?? true) }
}

enum MemberStatus: String, Codable { case unclaimed, pending, accepted, declined, revoked }

struct CollabDropMember: Decodable, Identifiable {
    let recipientId: String
    let handle: String
    let displayName: String
    let status: MemberStatus
    let recipientNodeId: String?
    var id: String { recipientId }
}

struct CollabDropPreview: Decodable, Identifiable {
    let id: String
    let title: String
    let ownerId: String
    let ownerHandle: String
    let ownerDisplayName: String
    let trackManifest: [CollabTrack]
    let version: UInt32
    let memberStatus: MemberStatus
}

struct AcceptedCollabDrop: Decodable {
    let id: String
    let title: String
    let ownerId: String
    let ownerHandle: String
    let ownerDisplayName: String
    let senderNodeId: String
    let scopedTicket: String
    let trackManifest: [CollabTrack]
    let version: UInt32
}

struct IncomingCollabDropItem: Identifiable {
    let preview: CollabDropPreview
    var id: String { preview.id }
}

struct SharedCollection: Identifiable {
    let drop: FfiCollabDrop
    let tracks: [FfiSauceAsset]
    var id: String { drop.dropId }
}

enum AccountError: LocalizedError {
    case unauthorized(String)
    case feedRejected(String)
    case message(String)
    case confirmEmail

    var errorDescription: String? {
        switch self {
        case .unauthorized(let message), .message(let message), .feedRejected(let message): return message
        case .confirmEmail: return "Check your email to confirm your account, then sign in."
        }
    }
}

enum ExtraKey {
    static func generate() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        func group() -> String {
            String((0..<4).map { _ in alphabet[Int.random(in: alphabet.indices)] })
        }
        return "SAUCE-\(group())-\(group())"
    }
}

func collabSize(_ bytes: Double) -> String {
    String(format: "%.1f MB", bytes / 1_000_000)
}

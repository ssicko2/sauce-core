import Foundation

protocol AccountBackendProtocol {
    func signUp(email: String, password: String, handle: String, displayName: String) async throws -> AccountSession
    func signIn(email: String, password: String) async throws -> AccountSession
    func refreshSession(_ session: AccountSession) async throws -> AccountSession
    func signOut(accessToken: String) async
    func fetchMyProfile(session: AccountSession) async throws -> UserProfile
    func upsertDevice(session: AccountSession, deviceName: String, platform: String,
                      irohNodeId: String, pairingTicket: String) async throws -> AccountDevice
    func listMyDevices(session: AccountSession) async throws -> [AccountDevice]
    func deleteDevice(session: AccountSession, irohNodeId: String) async throws
    func publishCollabDrop(session: AccountSession, drop: FfiCollabDrop, manifest: [CollabTrack],
                           maxRecipients: Int) async throws -> RemoteCollabDrop
    func updateRemoteCollabDrop(session: AccountSession, dropId: String, scopedTicket: String,
                                manifest: [CollabTrack], version: UInt32, isActive: Bool) async throws
    func listMyOutgoingDrops(session: AccountSession) async throws -> [RemoteCollabDrop]
    func listDropMembers(session: AccountSession, dropId: String) async throws -> [CollabDropMember]
    func inviteHandleToDrop(session: AccountSession, dropId: String, handle: String) async throws -> CollabDropMember
    func revokeCollabMember(session: AccountSession, dropId: String, recipientId: String) async throws
    func previewCollabDrop(session: AccountSession, extraKey: String) async throws -> CollabDropPreview
    func acceptCollabDrop(session: AccountSession, dropId: String, extraKey: String?,
                          deviceNodeId: String) async throws -> AcceptedCollabDrop
    func declineCollabDrop(session: AccountSession, dropId: String) async throws
    func listIncomingDrops(session: AccountSession) async throws -> [IncomingCollabDropItem]
    func listFeedPosts(session: AccountSession?, filter: FeedFilter, limit: Int, offset: Int) async throws -> [FeedPost]
    func uploadFeedMedia(session: AccountSession, objectPath: String, data: Data, contentType: String) async throws -> String
    func removeFeedMedia(session: AccountSession, urls: [String]) async throws
    func createFeedPost(session: AccountSession, request: CreateFeedPostRequest) async throws -> FeedPost
    func deleteFeedPost(session: AccountSession, postId: String) async throws
    func toggleFeedLike(session: AccountSession, postId: String) async throws -> FeedLikeResult
}

import Foundation

struct SupabaseConfig {
    static let defaultURL = "https://zcfedcotfjgxyyzzbkbk.supabase.co/rest/v1/"
    static let defaultAnonKey = "sb_publishable_K67pBvIhxKOrNfdmVGJiXw_1D9Eo1Ed"
    private static let urlKey = "sauce.backend.url"
    private static let publishableKey = "sauce.backend.publishable"
    let url: String
    let anonKey: String

    static var current: Self {
        Self(url: UserDefaults.standard.string(forKey: urlKey) ?? defaultURL,
             anonKey: UserDefaults.standard.string(forKey: publishableKey) ?? defaultAnonKey)
    }

    // Accept the copied REST URL or the project root. Never send account
    // credentials to cleartext URLs, redirects or userinfo-bearing hosts.
    func root() throws -> URL {
        guard var parts = URLComponents(string: url), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/", "/rest/v1", "/rest/v1/"].contains(parts.path),
              anonKey.hasPrefix("sb_publishable_"), !anonKey.contains(where: { $0.isWhitespace }) else {
            throw AccountError.message("Enter an HTTPS project URL and an sb_publishable_ key.")
        }
        parts.path = ""
        guard let root = parts.url else { throw AccountError.message("Invalid project URL.") }
        return root
    }

    func save() throws {
        _ = try root()
        UserDefaults.standard.set(url, forKey: Self.urlKey)
        UserDefaults.standard.set(anonKey, forKey: Self.publishableKey)
    }
}

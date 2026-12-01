import Foundation
import Security

/// Twitch login. Three ways, like Xtra for Android:
/// - Device code with Twitch's own TV app client id (default; no setup).
/// - Signing in on twitch.tv inside the app and keeping the website's "auth-token" cookie.
/// - Device code with the user's own Twitch developer app (optional override).
/// Tokens live in the Keychain, along with the client id they were issued to.
@MainActor
final class AuthStore: ObservableObject {
    static let shared = AuthStore()

    struct DeviceCode {
        let deviceCode: String
        let userCode: String
        let verificationURL: URL
        let expiresAt: Date
        let interval: TimeInterval
    }

    enum AuthError: LocalizedError {
        case noClientId, denied, expired, server(String)
        var errorDescription: String? {
            switch self {
            case .noClientId: return "Enter your Twitch app's Client ID first."
            case .denied: return "Login was cancelled on Twitch."
            case .expired: return "The code expired. Try again."
            case .server(let m): return m
            }
        }
    }

    /// Twitch's Android TV app (what Xtra for Android uses for device code login).
    static let twitchAppClientId = "ue6666qo983tsx6so1t0vnawi233wa"
    /// Twitch's website (tokens from the twitch.tv login cookie belong to it).
    static let webClientId = "kimne78kx3ncx6brgo4mv6wki5h1ko"
    /// Scopes for your own developer app.
    static let ownScopes = "chat:read chat:edit user:read:follows"
    /// Scopes Xtra requests from Twitch's TV app (first-party tokens can also chat).
    static let twitchAppScopes = "channel_read chat:read user_blocks_edit user_blocks_read user_follows_edit user_read"

    /// Device code login uses your Client ID if set, otherwise Twitch's app.
    private var deviceClientId: String {
        let own = clientId.trimmingCharacters(in: .whitespaces)
        return own.isEmpty ? Self.twitchAppClientId : own
    }
    private var deviceScopes: String {
        deviceClientId == Self.twitchAppClientId ? Self.twitchAppScopes : Self.ownScopes
    }
    /// The client id the current token belongs to.
    private var tokenClientId: String {
        get { UserDefaults.standard.string(forKey: "auth.tokenClientId") ?? deviceClientId }
        set { UserDefaults.standard.set(newValue, forKey: "auth.tokenClientId") }
    }

    @Published var clientId: String {
        didSet { UserDefaults.standard.set(clientId.trimmingCharacters(in: .whitespaces), forKey: "auth.clientId") }
    }
    @Published private(set) var login: String?
    @Published private(set) var userId: String?
    private var expiresAt: Date?

    var isLoggedIn: Bool { login != nil && Keychain.get("auth.accessToken") != nil }

    private init() {
        clientId = UserDefaults.standard.string(forKey: "auth.clientId") ?? ""
        login = UserDefaults.standard.string(forKey: "auth.login")
        userId = UserDefaults.standard.string(forKey: "auth.userId")
    }

    // MARK: Device code flow

    func startLogin() async throws -> DeviceCode {
        let id = deviceClientId
        let json = try await post("https://id.twitch.tv/oauth2/device", ["client_id": id, "scopes": deviceScopes])
        guard let device = json["device_code"] as? String,
              let user = json["user_code"] as? String,
              let uri = (json["verification_uri"] as? String).flatMap(URL.init(string:)) else {
            throw AuthError.server(json["message"] as? String ?? (id == Self.twitchAppClientId
                ? "Twitch didn't return a code. Try \"Sign in on twitch.tv\" instead."
                : "Twitch didn't return a code. Check the Client ID and that the app is a Public client."))
        }
        return DeviceCode(
            deviceCode: device, userCode: user, verificationURL: uri,
            expiresAt: Date().addingTimeInterval((json["expires_in"] as? NSNumber)?.doubleValue ?? 1800),
            interval: max(2, (json["interval"] as? NSNumber)?.doubleValue ?? 5))
    }

    /// Waits until the user approves the code on Twitch (or it fails).
    func finishLogin(_ code: DeviceCode) async throws {
        let id = deviceClientId
        while Date() < code.expiresAt {
            try await Task.sleep(nanoseconds: UInt64(code.interval * 1_000_000_000))
            let json = try await post("https://id.twitch.tv/oauth2/token", [
                "client_id": id,
                "scopes": deviceScopes,
                "device_code": code.deviceCode,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ])
            if let token = json["access_token"] as? String {
                tokenClientId = id
                try await store(token: token, refresh: json["refresh_token"] as? String,
                                expiresIn: (json["expires_in"] as? NSNumber)?.doubleValue)
                return
            }
            let message = (json["message"] as? String ?? "").lowercased()
            if message.contains("pending") || message.contains("slow_down") { continue }
            if message.contains("denied") { throw AuthError.denied }
            if message.contains("invalid device code") || message.contains("expired") { throw AuthError.expired }
            throw AuthError.server(json["message"] as? String ?? "Login failed.")
        }
        throw AuthError.expired
    }

    /// Sign-in on twitch.tv: the website's "auth-token" cookie is an OAuth token.
    func loginWithWebToken(_ token: String) async throws {
        tokenClientId = Self.webClientId
        Keychain.delete("auth.refreshToken")   // web tokens can't be refreshed
        try await store(token: token, refresh: nil, expiresIn: nil)
    }

    func logout() {
        if let token = Keychain.get("auth.accessToken") {
            let id = tokenClientId
            Task {   // best effort
                _ = try? await post("https://id.twitch.tv/oauth2/revoke", ["client_id": id, "token": token])
            }
        }
        Keychain.delete("auth.accessToken")
        Keychain.delete("auth.refreshToken")
        login = nil
        userId = nil
        UserDefaults.standard.removeObject(forKey: "auth.login")
        UserDefaults.standard.removeObject(forKey: "auth.userId")
    }

    // MARK: Tokens

    /// A working access token, refreshed if needed; nil when logged out or refresh fails.
    func validToken() async -> String? {
        guard let token = Keychain.get("auth.accessToken") else { return nil }
        if let exp = expiresAt, exp.timeIntervalSinceNow > 300 { return token }
        if await validate(token) { return token }
        return await refresh()
    }

    /// Client id + token for Twitch's internal API as the logged-in user (nil when logged out).
    func gqlAuth() async -> (clientId: String, token: String)? {
        guard let token = await validToken() else { return nil }
        return (tokenClientId, token)
    }

    private func validate(_ token: String) async -> Bool {
        var req = URLRequest(url: URL(string: "https://id.twitch.tv/oauth2/validate")!)
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        // Web tokens report expires_in 0 (no fixed expiry).
        let secs = (json["expires_in"] as? NSNumber)?.doubleValue ?? 0
        expiresAt = Date().addingTimeInterval(secs > 0 ? secs : 3600)
        if let c = json["client_id"] as? String, !c.isEmpty { tokenClientId = c }
        if let l = json["login"] as? String { setUser(login: l, id: json["user_id"] as? String) }
        return secs > 60 || secs == 0
    }

    private func refresh() async -> String? {
        guard let refresh = Keychain.get("auth.refreshToken") else { return nil }
        guard let json = try? await post("https://id.twitch.tv/oauth2/token", [
            "client_id": tokenClientId, "grant_type": "refresh_token", "refresh_token": refresh,
        ]), let token = json["access_token"] as? String else { return nil }
        try? await store(token: token, refresh: json["refresh_token"] as? String,
                         expiresIn: (json["expires_in"] as? NSNumber)?.doubleValue)
        return token
    }

    private func store(token: String, refresh: String?, expiresIn: Double?) async throws {
        Keychain.set(token, for: "auth.accessToken")
        if let refresh { Keychain.set(refresh, for: "auth.refreshToken") }
        if let e = expiresIn { expiresAt = Date().addingTimeInterval(e) }
        guard await validate(token) else { throw AuthError.server("Twitch rejected the new token.") }
    }

    private func setUser(login: String, id: String?) {
        self.login = login
        self.userId = id
        UserDefaults.standard.set(login, forKey: "auth.login")
        UserDefaults.standard.set(id, forKey: "auth.userId")
    }

    // MARK: Helix

    /// Channels the logged-in user follows on Twitch: the official API for your own app's
    /// token, Twitch's internal API (as the website does) for Twitch-app and web tokens.
    func followedChannels() async throws -> [(login: String, name: String)] {
        guard let token = await validToken() else { throw AuthError.server("Not logged in.") }
        let client = tokenClientId
        if client == Self.twitchAppClientId || client == Self.webClientId {
            if let list = try? await gqlFollows(token: token, clientId: client), !list.isEmpty { return list }
        }
        return try await helixFollows(token: token, clientId: client)
    }

    private func gqlFollows(token: String, clientId: String) async throws -> [(login: String, name: String)] {
        let q = """
        query($after: Cursor) {
          currentUser { follows(first: 100, after: $after) {
            edges { cursor node { login displayName } }
            pageInfo { hasNextPage }
          } }
        }
        """
        var out: [(String, String)] = []
        var cursor: String?
        repeat {
            var req = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
            req.httpMethod = "POST"
            req.setValue(clientId, forHTTPHeaderField: "Client-ID")
            req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var vars: [String: Any] = [:]
            if let cursor { vars["after"] = cursor }
            req.httpBody = try JSONSerialization.data(withJSONObject: ["query": q, "variables": vars])
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let follows = ((root["data"] as? [String: Any])?["currentUser"] as? [String: Any])?["follows"] as? [String: Any]
            else { throw AuthError.server("Couldn't load your follows from Twitch.") }
            let edges = follows["edges"] as? [[String: Any]] ?? []
            for e in edges {
                if let n = e["node"] as? [String: Any], let l = n["login"] as? String {
                    out.append((l, n["displayName"] as? String ?? l))
                }
            }
            let more = (follows["pageInfo"] as? [String: Any])?["hasNextPage"] as? Bool ?? false
            cursor = more ? edges.last?["cursor"] as? String : nil
        } while cursor != nil && out.count < 2000
        return out
    }

    private func helixFollows(token: String, clientId: String) async throws -> [(login: String, name: String)] {
        guard let userId else { throw AuthError.server("Not logged in.") }
        var out: [(String, String)] = []
        var cursor: String?
        repeat {
            var c = URLComponents(string: "https://api.twitch.tv/helix/channels/followed")!
            c.queryItems = [URLQueryItem(name: "user_id", value: userId), URLQueryItem(name: "first", value: "100")]
            if let cursor { c.queryItems?.append(URLQueryItem(name: "after", value: cursor)) }
            var req = URLRequest(url: c.url!)
            req.setValue(clientId, forHTTPHeaderField: "Client-Id")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AuthError.server("Couldn't load your follows from Twitch.")
            }
            for f in json["data"] as? [[String: Any]] ?? [] {
                if let l = f["broadcaster_login"] as? String {
                    out.append((l, f["broadcaster_name"] as? String ?? l))
                }
            }
            cursor = (json["pagination"] as? [String: Any])?["cursor"] as? String
        } while cursor != nil && out.count < 2000
        return out
    }

    // MARK: HTTP

    private func post(_ url: String, _ form: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = c.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .data(using: .utf8)
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

/// Minimal Keychain wrapper for the login tokens.
enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "xtra.auth",
         kSecAttrAccount as String: key]
    }

    static func set(_ value: String, for key: String) {
        delete(key)
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}

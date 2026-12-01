import Foundation
import Security

/// Twitch login with the OAuth device code flow, using the user's own Twitch developer app
/// (a "Public" client registered at dev.twitch.tv). The app shows a code, the user approves it
/// on twitch.tv/activate, and the app receives a token. Tokens live in the Keychain.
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

    static let scopes = "chat:read chat:edit user:read:follows"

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
        let id = clientId.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { throw AuthError.noClientId }
        let json = try await post("https://id.twitch.tv/oauth2/device", ["client_id": id, "scopes": Self.scopes])
        guard let device = json["device_code"] as? String,
              let user = json["user_code"] as? String,
              let uri = (json["verification_uri"] as? String).flatMap(URL.init(string:)) else {
            throw AuthError.server(json["message"] as? String ?? "Twitch didn't return a code. Check the Client ID and that the app is a Public client.")
        }
        return DeviceCode(
            deviceCode: device, userCode: user, verificationURL: uri,
            expiresAt: Date().addingTimeInterval((json["expires_in"] as? NSNumber)?.doubleValue ?? 1800),
            interval: max(2, (json["interval"] as? NSNumber)?.doubleValue ?? 5))
    }

    /// Waits until the user approves the code on Twitch (or it fails).
    func finishLogin(_ code: DeviceCode) async throws {
        let id = clientId.trimmingCharacters(in: .whitespaces)
        while Date() < code.expiresAt {
            try await Task.sleep(nanoseconds: UInt64(code.interval * 1_000_000_000))
            let json = try await post("https://id.twitch.tv/oauth2/token", [
                "client_id": id,
                "scopes": Self.scopes,
                "device_code": code.deviceCode,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ])
            if let token = json["access_token"] as? String {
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

    func logout() {
        if let token = Keychain.get("auth.accessToken") {
            let id = clientId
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

    private func validate(_ token: String) async -> Bool {
        var req = URLRequest(url: URL(string: "https://id.twitch.tv/oauth2/validate")!)
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let secs = (json["expires_in"] as? NSNumber)?.doubleValue ?? 0
        expiresAt = Date().addingTimeInterval(secs)
        if let l = json["login"] as? String { setUser(login: l, id: json["user_id"] as? String) }
        return secs > 60
    }

    private func refresh() async -> String? {
        guard let refresh = Keychain.get("auth.refreshToken") else { return nil }
        guard let json = try? await post("https://id.twitch.tv/oauth2/token", [
            "client_id": clientId, "grant_type": "refresh_token", "refresh_token": refresh,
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

    /// Channels the logged-in user follows on Twitch.
    func followedChannels() async throws -> [(login: String, name: String)] {
        guard let token = await validToken(), let userId else { throw AuthError.server("Not logged in.") }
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

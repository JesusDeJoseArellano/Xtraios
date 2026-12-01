import Foundation

/// Twitch chat badge images (moderator, subscriber, VIP…), keyed by "setID/version".
actor BadgeService {
    static let shared = BadgeService()

    private var global: [String: URL]?
    private var channels: [String: [String: URL]] = [:]

    /// Global badges with the channel's own (e.g. custom sub badges) on top.
    func badges(channelLogin: String?) async -> [String: URL] {
        if global == nil { global = await fetchGlobal() }
        var map = global ?? [:]
        if let login = channelLogin?.lowercased(), !login.isEmpty {
            if channels[login] == nil { channels[login] = await fetchChannel(login) }
            map.merge(channels[login] ?? [:]) { _, channel in channel }
        }
        return map
    }

    private func fetchGlobal() async -> [String: URL] {
        let q = "query { badges { setID version imageURL(size: DOUBLE) } }"
        guard let d = try? await TwitchAPI.shared.gql(q) else { return [:] }
        return parse(d["badges"])
    }

    private func fetchChannel(_ login: String) async -> [String: URL] {
        let q = """
        query($login: String!) { user(login: $login) { broadcastBadges { setID version imageURL(size: DOUBLE) } } }
        """
        guard let d = try? await TwitchAPI.shared.gql(q, variables: ["login": login]) else { return [:] }
        return parse((d["user"] as? [String: Any])?["broadcastBadges"])
    }

    private func parse(_ value: Any?) -> [String: URL] {
        var out: [String: URL] = [:]
        for b in value as? [[String: Any]] ?? [] {
            guard let set = b["setID"] as? String, let version = b["version"] as? String,
                  let s = b["imageURL"] as? String, let url = URL(string: s) else { continue }
            out["\(set)/\(version)"] = url
        }
        return out
    }
}

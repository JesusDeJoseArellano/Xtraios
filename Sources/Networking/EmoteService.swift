import Foundation

/// Loads BetterTTV, FrankerFaceZ and 7TV emotes (global + per channel) into a name -> image URL map.
actor EmoteService {
    static let shared = EmoteService()

    private var globalCache: [String: URL]?
    private var channelCache: [String: [String: URL]] = [:]
    private var globalSummary = ""
    private var channelSummary = ""
    /// For on-screen diagnostics: how many emotes each provider returned.
    var summary: String { "global \(globalSummary) · channel \(channelSummary)" }

    func emotes(channelId: String?) async -> [String: URL] {
        var result = await globals()
        if let id = channelId, !id.isEmpty {
            if let cached = channelCache[id] {
                result.merge(cached) { _, new in new }
            } else {
                let loaded = await channel(id)
                channelCache[id] = loaded
                result.merge(loaded) { _, new in new }
            }
        }
        return result
    }

    private func globals() async -> [String: URL] {
        if let g = globalCache { return g }
        async let b = Self.bttvGlobal()
        async let f = Self.ffzGlobal()
        async let s = Self.stvGlobal()
        var merged: [String: URL] = [:]
        let all = await [b, f, s]
        globalSummary = "B\(all[0].count) F\(all[1].count) 7\(all[2].count)"
        for d in all { merged.merge(d) { _, new in new } }
        // Don't cache an empty result, so a failed load is retried next time.
        if !merged.isEmpty { globalCache = merged }
        return merged
    }

    private func channel(_ id: String) async -> [String: URL] {
        async let b = Self.bttvChannel(id)
        async let f = Self.ffzChannel(id)
        async let s = Self.stvChannel(id)
        var merged: [String: URL] = [:]
        let all = await [b, f, s]
        channelSummary = "B\(all[0].count) F\(all[1].count) 7\(all[2].count)"
        for d in all { merged.merge(d) { _, new in new } }
        return merged
    }

    // MARK: - Fetching

    private static func json(_ urlString: String) async -> Any? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("XtraiOS/0.1", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    // BetterTTV
    private static func bttvList(_ arr: [[String: Any]]) -> [String: URL] {
        var m: [String: URL] = [:]
        for e in arr {
            if let id = e["id"] as? String,
               let code = e["code"] as? String,
               let u = URL(string: "https://cdn.betterttv.net/emote/\(id)/2x.webp") {
                m[code] = u
            }
        }
        return m
    }

    private static func bttvGlobal() async -> [String: URL] {
        guard let arr = await json("https://api.betterttv.net/3/cached/emotes/global") as? [[String: Any]] else { return [:] }
        return bttvList(arr)
    }

    private static func bttvChannel(_ id: String) async -> [String: URL] {
        guard let obj = await json("https://api.betterttv.net/3/cached/users/twitch/\(id)") as? [String: Any] else { return [:] }
        var m = bttvList(obj["channelEmotes"] as? [[String: Any]] ?? [])
        m.merge(bttvList(obj["sharedEmotes"] as? [[String: Any]] ?? [])) { _, new in new }
        return m
    }

    // FrankerFaceZ
    private static func ffzSets(_ obj: [String: Any]) -> [String: URL] {
        var m: [String: URL] = [:]
        guard let sets = obj["sets"] as? [String: Any] else { return m }
        for (_, value) in sets {
            guard let set = value as? [String: Any],
                  let emoticons = set["emoticons"] as? [[String: Any]] else { continue }
            for e in emoticons {
                guard let name = e["name"] as? String,
                      let urls = e["urls"] as? [String: Any] else { continue }
                guard var s = (urls["2"] as? String) ?? (urls["1"] as? String) else { continue }
                if s.hasPrefix("//") { s = "https:" + s }
                if let u = URL(string: s) { m[name] = u }
            }
        }
        return m
    }

    private static func ffzGlobal() async -> [String: URL] {
        guard let obj = await json("https://api.frankerfacez.com/v1/set/global") as? [String: Any] else { return [:] }
        return ffzSets(obj)
    }

    private static func ffzChannel(_ id: String) async -> [String: URL] {
        guard let obj = await json("https://api.frankerfacez.com/v1/room/id/\(id)") as? [String: Any] else { return [:] }
        return ffzSets(obj)
    }

    // 7TV (https://7tv.io/v3). Each emote lists its CDN host and available files.
    private static func stvURL(_ e: [String: Any]) -> URL? {
        guard let id = e["id"] as? String else { return nil }
        if let data = e["data"] as? [String: Any],
           let host = data["host"] as? [String: Any],
           var base = host["url"] as? String {
            if base.hasPrefix("//") { base = "https:" + base }
            let files = (host["files"] as? [[String: Any]]) ?? []
            let names = files.compactMap { $0["name"] as? String }
            // Prefer a 2x WebP (animated emotes keep their animation), then any 2x, then 1x.
            let pick = names.first { $0 == "2x.webp" }
                ?? names.first { $0.hasPrefix("2x.") && !$0.contains("static") }
                ?? names.first { $0 == "1x.webp" }
                ?? names.first { !$0.contains("static") }
                ?? "2x.webp"
            if let u = URL(string: base + "/" + pick) { return u }
        }
        return URL(string: "https://cdn.7tv.app/emote/\(id)/2x.webp")
    }

    private static func stvList(_ arr: [[String: Any]]) -> [String: URL] {
        var m: [String: URL] = [:]
        for e in arr {
            if let name = e["name"] as? String, let u = stvURL(e) { m[name] = u }
        }
        return m
    }

    private static func stvGlobal() async -> [String: URL] {
        guard let obj = await json("https://7tv.io/v3/emote-sets/global") as? [String: Any],
              let arr = obj["emotes"] as? [[String: Any]] else { return [:] }
        return stvList(arr)
    }

    private static func stvChannel(_ id: String) async -> [String: URL] {
        guard let obj = await json("https://7tv.io/v3/users/twitch/\(id)") as? [String: Any] else { return [:] }
        if let set = obj["emote_set"] as? [String: Any],
           let arr = set["emotes"] as? [[String: Any]], !arr.isEmpty {
            return stvList(arr)
        }
        // Fallback: look the set up by id from the user's connections.
        let connections = obj["connections"] as? [[String: Any]] ?? []
        for c in connections {
            if let setId = c["emote_set_id"] as? String, !setId.isEmpty,
               let set = await json("https://7tv.io/v3/emote-sets/\(setId)") as? [String: Any],
               let arr = set["emotes"] as? [[String: Any]], !arr.isEmpty {
                return stvList(arr)
            }
        }
        return [:]
    }
}

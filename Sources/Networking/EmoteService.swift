import Foundation
import CoreGraphics

/// One third-party emote as the providers describe it.
struct EmoteInfo: Hashable {
    let url: URL
    /// width / height when the provider tells us, so rows can reserve the right space before the image loads.
    let aspect: CGFloat?
    /// Zero-width (overlay) emotes are drawn on top of the emote before them, like Chatsen / Chatterino.
    let zeroWidth: Bool
    /// Not drawn at all (FFZ effect modifiers flagged "hidden").
    var hidden = false
}

/// Loads BetterTTV, FrankerFaceZ and 7TV emotes (global + per channel) into a name -> emote map.
actor EmoteService {
    static let shared = EmoteService()

    private var globalCache: [String: EmoteInfo]?
    private var channelCache: [String: [String: EmoteInfo]] = [:]
    private var globalSummary = ""
    private var channelSummary = ""
    /// For on-screen diagnostics: how many emotes each provider returned.
    var summary: String { "global \(globalSummary) · channel \(channelSummary)" }

    func emotes(channelId: String?) async -> [String: EmoteInfo] {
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

    private func globals() async -> [String: EmoteInfo] {
        if let g = globalCache { return g }
        async let b = Self.bttvGlobal()
        async let f = Self.ffzGlobal()
        async let s = Self.stvGlobal()
        var merged: [String: EmoteInfo] = [:]
        let all = await [b, f, s]
        globalSummary = "B\(all[0].count) F\(all[1].count) 7\(all[2].count)"
        for d in all { merged.merge(d) { _, new in new } }
        // Don't cache an empty result, so a failed load is retried next time.
        if !merged.isEmpty { globalCache = merged }
        return merged
    }

    private func channel(_ id: String) async -> [String: EmoteInfo] {
        async let b = Self.bttvChannel(id)
        async let f = Self.ffzChannel(id)
        async let s = Self.stvChannel(id)
        var merged: [String: EmoteInfo] = [:]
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

    // BetterTTV. The API has no zero-width flag; these are BTTV's built-in overlay emotes.
    private static let bttvZeroWidth: Set<String> = [
        "SoSnowy", "IceCold", "SantaHat", "TopHat", "ReinDeer", "CandyCane", "cvMask", "cvHazmat"
    ]

    private static func bttvList(_ arr: [[String: Any]]) -> [String: EmoteInfo] {
        var m: [String: EmoteInfo] = [:]
        for e in arr {
            if let id = e["id"] as? String,
               let code = e["code"] as? String,
               let u = URL(string: "https://cdn.betterttv.net/emote/\(id)/2x.webp") {
                m[code] = EmoteInfo(url: u, aspect: nil, zeroWidth: bttvZeroWidth.contains(code))
            }
        }
        return m
    }

    private static func bttvGlobal() async -> [String: EmoteInfo] {
        guard let arr = await json("https://api.betterttv.net/3/cached/emotes/global") as? [[String: Any]] else { return [:] }
        return bttvList(arr)
    }

    private static func bttvChannel(_ id: String) async -> [String: EmoteInfo] {
        guard let obj = await json("https://api.betterttv.net/3/cached/users/twitch/\(id)") as? [String: Any] else { return [:] }
        var m = bttvList(obj["channelEmotes"] as? [[String: Any]] ?? [])
        m.merge(bttvList(obj["sharedEmotes"] as? [[String: Any]] ?? [])) { _, new in new }
        return m
    }

    // FrankerFaceZ
    private static func ffzSets(_ obj: [String: Any]) -> [String: EmoteInfo] {
        var m: [String: EmoteInfo] = [:]
        guard let sets = obj["sets"] as? [String: Any] else { return m }
        for (_, value) in sets {
            guard let set = value as? [String: Any],
                  let emoticons = set["emoticons"] as? [[String: Any]] else { continue }
            for e in emoticons {
                guard let name = e["name"] as? String,
                      let urls = e["urls"] as? [String: Any] else { continue }
                // Animated FFZ emotes list their moving version separately; prefer it.
                let animated = e["animated"] as? [String: Any]
                guard var s = (animated?["2"] as? String) ?? (animated?["1"] as? String)
                        ?? (urls["2"] as? String) ?? (urls["1"] as? String) else { continue }
                if s.hasPrefix("//") { s = "https:" + s }
                var aspect: CGFloat?
                if let w = e["width"] as? Double, let h = e["height"] as? Double, h > 0 { aspect = w / h }
                let modifier = (e["modifier"] as? Bool) == true
                // modifier_flags bit 0 = "hidden": an effect like ffzSpin with only a placeholder image.
                let hidden = modifier && ((e["modifier_flags"] as? Int ?? 0) & 1) != 0
                if let u = URL(string: s) { m[name] = EmoteInfo(url: u, aspect: aspect, zeroWidth: modifier, hidden: hidden) }
            }
        }
        return m
    }

    private static func ffzGlobal() async -> [String: EmoteInfo] {
        guard let obj = await json("https://api.frankerfacez.com/v1/set/global") as? [String: Any] else { return [:] }
        return ffzSets(obj)
    }

    private static func ffzChannel(_ id: String) async -> [String: EmoteInfo] {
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

    private static func stvAspect(_ e: [String: Any]) -> CGFloat? {
        guard let data = e["data"] as? [String: Any],
              let host = data["host"] as? [String: Any],
              let files = host["files"] as? [[String: Any]],
              let f = files.first(where: { ($0["name"] as? String)?.hasPrefix("1x") == true }),
              let w = f["width"] as? Double, let h = f["height"] as? Double, h > 0 else { return nil }
        return w / h
    }

    private static func stvZeroWidth(_ e: [String: Any]) -> Bool {
        // Active-emote flag 1 = zero-width in this set; emote flag 256 = zero-width by default.
        let setFlags = e["flags"] as? Int ?? 0
        let emoteFlags = (e["data"] as? [String: Any])?["flags"] as? Int ?? 0
        return setFlags & 1 != 0 || emoteFlags & 256 != 0
    }

    private static func stvList(_ arr: [[String: Any]]) -> [String: EmoteInfo] {
        var m: [String: EmoteInfo] = [:]
        for e in arr {
            if let name = e["name"] as? String, let u = stvURL(e) {
                m[name] = EmoteInfo(url: u, aspect: stvAspect(e), zeroWidth: stvZeroWidth(e))
            }
        }
        return m
    }

    private static func stvGlobal() async -> [String: EmoteInfo] {
        guard let obj = await json("https://7tv.io/v3/emote-sets/global") as? [String: Any],
              let arr = obj["emotes"] as? [[String: Any]] else { return [:] }
        return stvList(arr)
    }

    private static func stvChannel(_ id: String) async -> [String: EmoteInfo] {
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

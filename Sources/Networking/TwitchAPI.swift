import Foundation

enum APIError: LocalizedError {
    case http(Int)
    case graphQL(String)
    case malformed

    var errorDescription: String? {
        switch self {
        case .http(let code): return "Twitch returned HTTP \(code)."
        case .graphQL(let message): return "Twitch error: \(message)"
        case .malformed: return "Unexpected response from Twitch."
        }
    }
}

final class TwitchAPI {
    static let shared = TwitchAPI()

    // Public client id used by the Twitch web player.
    private let clientId = "kimne78kx3ncx6brgo4mv6wki5h1ko"
    private let session = URLSession.shared
    private static let iso = ISO8601DateFormatter()

    private let streamFields = """
    id title viewersCount previewImageURL(width: 640, height: 360)
    broadcaster { id login displayName profileImageURL(width: 70) }
    game { displayName }
    """

    // MARK: - Core

    func gql(_ query: String, variables: [String: Any] = [:]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        req.httpMethod = "POST"
        req.setValue(clientId, forHTTPHeaderField: "Client-ID")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["query": query, "variables": variables]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.malformed
        }
        if let d = root["data"] as? [String: Any] { return d }
        if let errs = root["errors"] as? [[String: Any]], let m = errs.first?["message"] as? String {
            throw APIError.graphQL(m)
        }
        throw APIError.malformed
    }

    /// A GQL persisted query (an operation Twitch's own site uses, referenced by its hash).
    func gqlPersisted(_ operation: String, hash: String, variables: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        req.httpMethod = "POST"
        req.setValue(clientId, forHTTPHeaderField: "Client-ID")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "operationName": operation,
            "variables": variables,
            "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.malformed
        }
        if let errs = root["errors"] as? [[String: Any]], let m = errs.first?["message"] as? String {
            throw APIError.graphQL(m)
        }
        if let d = root["data"] as? [String: Any] { return d }
        throw APIError.malformed
    }

    private func vars(first: Int, after: String?) -> [String: Any] {
        var v: [String: Any] = ["first": first]
        if let after = after { v["after"] = after }
        return v
    }

    // MARK: - Browse

    func topStreams(first: Int = 30, after: String?) async throws -> PageResult<StreamItem> {
        let q = """
        query($first: Int!, $after: Cursor) {
          streams(first: $first, after: $after) { edges { cursor node { \(streamFields) } } }
        }
        """
        let d = try await gql(q, variables: vars(first: first, after: after))
        return parseStreams(d["streams"])
    }

    func gameStreams(name: String, first: Int = 30, after: String?) async throws -> PageResult<StreamItem> {
        let q = """
        query($name: String!, $first: Int!, $after: Cursor) {
          game(name: $name) { streams(first: $first, after: $after) { edges { cursor node { \(streamFields) } } } }
        }
        """
        var v = vars(first: first, after: after)
        v["name"] = name
        let d = try await gql(q, variables: v)
        let game = d["game"] as? [String: Any]
        return parseStreams(game?["streams"])
    }

    func topGames(first: Int = 30, after: String?) async throws -> PageResult<GameItem> {
        let fields = "id name displayName viewersCount boxArtURL(width: 285, height: 380)"
        let v = vars(first: first, after: after)

        let primary = """
        query($first: Int!, $after: Cursor) {
          games(first: $first, after: $after) { edges { cursor node { \(fields) } } }
        }
        """
        do {
            let d = try await gql(primary, variables: v)
            let page = parseGames(d["games"])
            if !page.items.isEmpty { return page }
        } catch {
            // fall through to the alternative query
        }

        let fallback = """
        query($first: Int!, $after: Cursor) {
          directoriesWithTags(first: $first, after: $after, options: { sort: VIEWER_COUNT }) {
            edges { cursor node { \(fields) } }
          }
        }
        """
        let d = try await gql(fallback, variables: v)
        return parseGames(d["directoriesWithTags"])
    }

    // MARK: - Channel

    func userId(login: String) async throws -> String? {
        let q = "query($login: String!) { user(login: $login) { id } }"
        let d = try await gql(q, variables: ["login": login.lowercased()])
        return (d["user"] as? [String: Any])?["id"] as? String
    }

    func channel(login: String) async throws -> ChannelDetail {
        let q = """
        query($login: String!) {
          user(login: $login) {
            id login displayName description profileImageURL(width: 150)
            stream { \(streamFields) }
          }
        }
        """
        let d = try await gql(q, variables: ["login": login.lowercased()])
        guard let u = d["user"] as? [String: Any],
              let id = u["id"] as? String,
              let login = u["login"] as? String else { throw APIError.malformed }
        let stream = (u["stream"] as? [String: Any]).flatMap { self.parseStream($0) }
        return ChannelDetail(
            id: id,
            login: login,
            displayName: (u["displayName"] as? String) ?? login,
            description: (u["description"] as? String) ?? "",
            avatarURL: url(u["profileImageURL"]),
            stream: stream
        )
    }

    func videos(login: String, first: Int = 20, after: String?) async throws -> PageResult<VideoItem> {
        let q = """
        query($login: String!, $first: Int!, $after: Cursor) {
          user(login: $login) {
            videos(first: $first, after: $after, type: ARCHIVE, sort: TIME) {
              edges { cursor node {
                id title lengthSeconds viewCount createdAt
                previewThumbnailURL(width: 640, height: 360)
                game { displayName }
                owner { displayName }
              } }
            }
          }
        }
        """
        var v = vars(first: first, after: after)
        v["login"] = login.lowercased()
        let d = try await gql(q, variables: v)
        let conn = (d["user"] as? [String: Any])?["videos"] as? [String: Any]
        let edges = conn?["edges"] as? [[String: Any]] ?? []
        var items: [VideoItem] = []
        var last: String?
        for e in edges {
            last = (e["cursor"] as? String) ?? last
            guard let n = e["node"] as? [String: Any], let v = parseVideo(n, channel: login) else { continue }
            items.append(v)
        }
        return PageResult(items: items, cursor: last)
    }

    func clips(login: String, first: Int = 20, after: String?) async throws -> PageResult<ClipItem> {
        let q = """
        query($login: String!, $first: Int!, $after: Cursor) {
          user(login: $login) {
            clips(first: $first, after: $after, criteria: { period: ALL_TIME, sort: VIEWS_DESC }) {
              edges { cursor node {
                slug title viewCount durationSeconds thumbnailURL createdAt
                broadcaster { displayName }
                game { displayName }
              } }
            }
          }
        }
        """
        var v = vars(first: first, after: after)
        v["login"] = login.lowercased()
        let d = try await gql(q, variables: v)
        let conn = (d["user"] as? [String: Any])?["clips"] as? [String: Any]
        let edges = conn?["edges"] as? [[String: Any]] ?? []
        var items: [ClipItem] = []
        var last: String?
        for e in edges {
            last = (e["cursor"] as? String) ?? last
            guard let n = e["node"] as? [String: Any], let slug = n["slug"] as? String else { continue }
            items.append(ClipItem(
                id: slug,
                title: (n["title"] as? String) ?? "",
                viewCount: int(n["viewCount"]),
                durationSeconds: int(n["durationSeconds"]),
                thumbnailURL: url(n["thumbnailURL"]),
                createdAt: date(n["createdAt"]),
                channelName: (n["broadcaster"] as? [String: Any])?["displayName"] as? String ?? login,
                gameName: (n["game"] as? [String: Any])?["displayName"] as? String
            ))
        }
        return PageResult(items: items, cursor: last)
    }

    // MARK: - Search

    func searchChannels(_ text: String) async throws -> [ChannelItem] {
        let q = """
        query($q: String!) {
          searchFor(userQuery: $q, platform: "web", options: { targets: [{ index: CHANNEL }] }) {
            channels { edges { item { ... on User {
              id login displayName profileImageURL(width: 70) stream { id viewersCount }
            } } } }
          }
        }
        """
        var out: [ChannelItem] = []
        if let d = try? await gql(q, variables: ["q": text]),
           let search = d["searchFor"] as? [String: Any],
           let channels = search["channels"] as? [String: Any],
           let edges = channels["edges"] as? [[String: Any]] {
            for e in edges {
                if let item = e["item"] as? [String: Any], let c = parseChannelItem(item) {
                    out.append(c)
                }
            }
        }

        // Fallback: exact login lookup.
        if out.isEmpty {
            let uq = """
            query($login: String!) {
              user(login: $login) { id login displayName profileImageURL(width: 70) stream { id viewersCount } }
            }
            """
            if let d = try? await gql(uq, variables: ["login": text.lowercased()]),
               let u = d["user"] as? [String: Any],
               let c = parseChannelItem(u) {
                out = [c]
            }
        }
        return out
    }

    // MARK: - Playback

    func liveMasterURL(login: String, playerType: String = "site", platform: String = "web") async throws -> URL {
        let q = """
        query($login: String!, $platform: String!, $playerType: String!) {
          streamPlaybackAccessToken(channelName: $login, params: { platform: $platform, playerBackend: "mediaplayer", playerType: $playerType }) {
            value signature
          }
        }
        """
        let d = try await gql(q, variables: [
            "login": login.lowercased(),
            "platform": platform,
            "playerType": playerType
        ])
        guard let t = d["streamPlaybackAccessToken"] as? [String: Any],
              let value = t["value"] as? String,
              let sig = t["signature"] as? String else { throw APIError.malformed }
        return try usher(path: "api/channel/hls/\(login.lowercased()).m3u8", token: value, sig: sig)
    }

    /// Tries different player types and returns the first stream whose playlist has no stitched ads.
    /// Falls back to the normal stream if every attempt has ads or fails.
    func liveMasterURLAdFree(login: String) async throws -> (url: URL, adFree: Bool) {
        let attempts: [(String, String)] = [("site", "web"), ("embed", "web"), ("popout", "web"), ("autoplay", "android")]
        var firstWorking: URL?
        for (type, platform) in attempts {
            guard let master = try? await liveMasterURL(login: login, playerType: type, platform: platform) else { continue }
            if firstWorking == nil { firstWorking = master }
            if await playlistIsClean(master: master) { return (master, true) }
        }
        guard let fallback = firstWorking else { throw APIError.malformed }
        return (fallback, false)
    }

    private func playlistIsClean(master: URL) async -> Bool {
        guard let (data, _) = try? await session.data(from: master),
              let text = String(data: data, encoding: .utf8) else { return false }
        let lines = text.components(separatedBy: .newlines)
        guard let media = lines.first(where: { $0.hasPrefix("http") }),
              let mediaURL = URL(string: media),
              let (mdata, _) = try? await session.data(from: mediaURL),
              let mtext = String(data: mdata, encoding: .utf8) else { return false }
        return !mtext.contains("stitched")
    }

    // MARK: - VOD chat replay

    struct VodCommentPage {
        /// Comment nodes, oldest first.
        let comments: [[String: Any]]
        /// Cursor of the last comment, for the next page.
        let cursor: String?
        let hasNextPage: Bool
    }

    /// A VOD owner's channel id and login (for loading the channel's emotes and badges).
    func videoOwner(id: String) async -> (id: String?, login: String?) {
        let q = "query($id: ID!) { video(id: $id) { owner { id login } } }"
        guard let d = try? await gql(q, variables: ["id": id]) else { return (nil, nil) }
        let owner = (d["video"] as? [String: Any])?["owner"] as? [String: Any]
        return (owner?["id"] as? String, owner?["login"] as? String)
    }

    /// One page of a VOD's chat, starting at `offset` seconds into the video, or continuing
    /// after `cursor` (from the previous page). Pass one of the two.
    func videoComments(videoId: String, offset: Int?, cursor: String?) async throws -> VodCommentPage {
        var v: [String: Any] = ["videoID": videoId]
        if let cursor { v["cursor"] = cursor } else { v["contentOffsetSeconds"] = max(0, offset ?? 0) }

        let d: [String: Any]
        do {
            // The operation Twitch's web player uses (also what TwitchDownloader uses).
            d = try await gqlPersisted("VideoCommentsByOffsetOrCursor",
                                       hash: "b70a3591ff0f4e0313d126c6a1502d79a1c02baebb288227c582044aa76adf6a",
                                       variables: v)
        } catch {
            // Fallback: the same data through a plain query.
            let q = """
            query($id: ID!, $offset: Int, $after: Cursor) {
              video(id: $id) {
                comments(contentOffsetSeconds: $offset, after: $after) {
                  edges { cursor node {
                    id contentOffsetSeconds createdAt
                    commenter { login displayName }
                    message { userColor userBadges { setID version } fragments { text emote { emoteID } } }
                  } }
                  pageInfo { hasNextPage }
                }
              }
            }
            """
            var qv: [String: Any] = ["id": videoId]
            if let cursor { qv["after"] = cursor } else { qv["offset"] = max(0, offset ?? 0) }
            d = try await gql(q, variables: qv)
        }

        let comments = (d["video"] as? [String: Any])?["comments"] as? [String: Any]
        let edges = comments?["edges"] as? [[String: Any]] ?? []
        let page = comments?["pageInfo"] as? [String: Any]
        return VodCommentPage(
            comments: edges.compactMap { $0["node"] as? [String: Any] },
            cursor: edges.last?["cursor"] as? String,
            hasNextPage: page?["hasNextPage"] as? Bool ?? false
        )
    }

    func vodMasterURL(id: String) async throws -> URL {
        // 1. Try the normal authenticated Usher path first
        do {
            let q = """
            query($id: ID!) {
              videoPlaybackAccessToken(id: $id, params: { platform: "web", playerBackend: "mediaplayer", playerType: "site" }) {
                value signature
              }
            }
            """
            let d = try await gql(q, variables: ["id": id])
            if let t = d["videoPlaybackAccessToken"] as? [String: Any],
               let value = t["value"] as? String,
               let sig = t["signature"] as? String {
                let url = try usher(path: "vod/\(id).m3u8", token: value, sig: sig)

                // Quick check: if Usher returns a usable playlist, use it
                if let (data, resp) = try? await session.data(from: url),
                   let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let text = String(data: data, encoding: .utf8),
                   text.contains("#EXT-X-STREAM-INF") {
                    return url
                }
            }
        } catch {
            // Fall through to unlocked playlist
        }

        // 2. Fallback: reconstruct public CDN playlist (sub-only VODs)
        return try await TwitchNoSub.unlockedMasterURL(vodID: id)
    }

    func clipQualities(slug: String) async throws -> [Quality] {
        let q = """
        query($slug: ID!) {
          clip(slug: $slug) {
            playbackAccessToken(params: { platform: "web", playerBackend: "mediaplayer", playerType: "site" }) {
              value signature
            }
            videoQualities { frameRate quality sourceURL }
          }
        }
        """
        let d = try await gql(q, variables: ["slug": slug])
        guard let clip = d["clip"] as? [String: Any],
              let token = clip["playbackAccessToken"] as? [String: Any],
              let value = token["value"] as? String,
              let sig = token["signature"] as? String,
              let list = clip["videoQualities"] as? [[String: Any]] else { throw APIError.malformed }

        var out: [Quality] = []
        for item in list {
            guard let src = item["sourceURL"] as? String,
                  var comps = URLComponents(string: src) else { continue }
            var items = comps.queryItems ?? []
            items.append(URLQueryItem(name: "sig", value: sig))
            items.append(URLQueryItem(name: "token", value: value))
            comps.queryItems = items
            guard let u = comps.url else { continue }
            let res = (item["quality"] as? String) ?? "?"
            let fps = (item["frameRate"] as? NSNumber)?.intValue ?? 30
            let name = fps > 30 ? "\(res)p\(fps)" : "\(res)p"
            out.append(Quality(id: name, name: name, url: u))
        }
        return out
    }

    /// Reads the HLS master playlist and returns the selectable quality variants.
    func variants(master: URL) async throws -> [Quality] {
        let text: String
        if let local = LocalPlaylistLoader.shared.playlist(for: master) {
            text = local
        } else {
            let (data, _) = try await session.data(from: master)
            guard let fetched = String(data: data, encoding: .utf8) else { return [] }
            text = fetched
        }
        let lines = text.components(separatedBy: .newlines)

        var names: [String: String] = [:]
        for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
            if let g = attribute("GROUP-ID", in: line), let n = attribute("NAME", in: line) {
                names[g] = n
            }
        }

        var result: [Quality] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:"), i + 1 < lines.count {
                let next = lines[i + 1].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix("http"), let u = URL(string: next) {
                    let group = attribute("VIDEO", in: line) ?? "\(result.count)"
                    var name = names[group] ?? group
                    if group == "audio_only" { name = "Audio only" }
                    result.append(Quality(id: group, name: name, url: u))
                    i += 2
                    continue
                }
            }
            i += 1
        }
        return result
    }

    // MARK: - Helpers

    private func usher(path: String, token: String, sig: String) throws -> URL {
        var c = URLComponents(string: "https://usher.ttvnw.net/\(path)")!
        c.queryItems = [
            URLQueryItem(name: "allow_source", value: "true"),
            URLQueryItem(name: "allow_audio_only", value: "true"),
            URLQueryItem(name: "fast_bread", value: "true"),
            URLQueryItem(name: "p", value: String(Int.random(in: 100_000...999_999))),
            URLQueryItem(name: "player_backend", value: "mediaplayer"),
            URLQueryItem(name: "playlist_include_framerate", value: "true"),
            URLQueryItem(name: "reassignments_supported", value: "true"),
            URLQueryItem(name: "sig", value: sig),
            URLQueryItem(name: "supported_codecs", value: "avc1"),
            URLQueryItem(name: "token", value: token),
        ]
        guard let url = c.url else { throw APIError.malformed }
        return url
    }

    private func attribute(_ key: String, in line: String) -> String? {
        guard let r = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    private func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }

    private func url(_ v: Any?) -> URL? {
        guard let s = v as? String else { return nil }
        return URL(string: s)
    }

    private func date(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        return TwitchAPI.iso.date(from: s)
    }

    private func parseStream(_ n: [String: Any]) -> StreamItem? {
        guard let id = n["id"] as? String,
              let b = n["broadcaster"] as? [String: Any],
              let login = b["login"] as? String else { return nil }
        return StreamItem(
            id: id,
            title: (n["title"] as? String) ?? "",
            viewers: int(n["viewersCount"]),
            previewURL: url(n["previewImageURL"]),
            userId: (b["id"] as? String) ?? "",
            login: login,
            displayName: (b["displayName"] as? String) ?? login,
            avatarURL: url(b["profileImageURL"]),
            gameName: (n["game"] as? [String: Any])?["displayName"] as? String
        )
    }

    private func parseVideo(_ n: [String: Any], channel: String) -> VideoItem? {
        guard let id = n["id"] as? String else { return nil }
        return VideoItem(
            id: id,
            title: (n["title"] as? String) ?? "",
            lengthSeconds: int(n["lengthSeconds"]),
            viewCount: int(n["viewCount"]),
            createdAt: date(n["createdAt"]),
            thumbnailURL: url(n["previewThumbnailURL"]),
            gameName: (n["game"] as? [String: Any])?["displayName"] as? String,
            channelName: (n["owner"] as? [String: Any])?["displayName"] as? String ?? channel
        )
    }

    // MARK: - Filters, search, channel extras

    /// Live streams (all, or one game) matching a language and/or tag. Twitch's API doesn't
    /// reliably filter, so pages are filtered here, fetching up to 5 pages to find matches.
    func filteredStreams(game: String?, filter: StreamFilter, after: String?) async throws -> PageResult<StreamItem> {
        let fields = streamFields + " freeformTags { name } broadcaster { broadcastSettings { language } }"
        let q: String
        if game != nil {
            q = """
            query($name: String!, $first: Int!, $after: Cursor) {
              game(name: $name) { streams(first: $first, after: $after) { edges { cursor node { \(fields) } } } }
            }
            """
        } else {
            q = """
            query($first: Int!, $after: Cursor) {
              streams(first: $first, after: $after) { edges { cursor node { \(fields) } } }
            }
            """
        }
        var cursor = after
        var found: [StreamItem] = []
        for _ in 0..<5 {
            var v = vars(first: 30, after: cursor)
            if let game { v["name"] = game }
            let d = try await gql(q, variables: v)
            let conn = game != nil ? (d["game"] as? [String: Any])?["streams"] : d["streams"]
            let edges = (conn as? [String: Any])?["edges"] as? [[String: Any]] ?? []
            if edges.isEmpty { return PageResult(items: found, cursor: nil) }
            for e in edges {
                cursor = (e["cursor"] as? String) ?? cursor
                guard let n = e["node"] as? [String: Any], let stream = parseStream(n) else { continue }
                let tags = (n["freeformTags"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                let lang = (((n["broadcaster"] as? [String: Any])?["broadcastSettings"] as? [String: Any])?["language"] as? String) ?? ""
                if filter.matches(language: lang, tags: tags) { found.append(stream) }
            }
            if !found.isEmpty { break }
        }
        return PageResult(items: found, cursor: cursor)
    }

    func searchGames(_ text: String) async throws -> [GameItem] {
        let q = """
        query($q: String!) {
          searchFor(userQuery: $q, platform: "web", options: { targets: [{ index: GAME }] }) {
            games { edges { item { ... on Game { id name displayName viewersCount boxArtURL(width: 285, height: 380) } } } }
          }
        }
        """
        let d = try await gql(q, variables: ["q": text])
        let edges = ((d["searchFor"] as? [String: Any])?["games"] as? [String: Any])?["edges"] as? [[String: Any]] ?? []
        return parseGames(["edges": edges.map { ["node": $0["item"] ?? [:]] }]).items
    }

    func searchVideos(_ text: String) async throws -> [VideoItem] {
        let q = """
        query($q: String!) {
          searchFor(userQuery: $q, platform: "web", options: { targets: [{ index: VOD }] }) {
            videos { edges { item { ... on Video {
              id title lengthSeconds viewCount createdAt previewThumbnailURL(width: 640, height: 360)
              game { displayName } owner { displayName }
            } } } }
          }
        }
        """
        let d = try await gql(q, variables: ["q": text])
        let edges = ((d["searchFor"] as? [String: Any])?["videos"] as? [String: Any])?["edges"] as? [[String: Any]] ?? []
        return edges.compactMap { ($0["item"] as? [String: Any]).flatMap { parseVideo($0, channel: "") } }
    }

    /// The panels under a channel's About section.
    func panels(login: String) async -> [ChannelPanel] {
        let q = """
        query($login: String!) {
          user(login: $login) { panels { id ... on DefaultPanel { title description imageURL linkURL } } }
        }
        """
        guard let d = try? await gql(q, variables: ["login": login.lowercased()]) else { return [] }
        return ((d["user"] as? [String: Any])?["panels"] as? [[String: Any]] ?? []).compactMap { p in
            let panel = ChannelPanel(
                id: p["id"] as? String ?? UUID().uuidString,
                title: p["title"] as? String,
                description: p["description"] as? String,
                imageURL: url(p["imageURL"]),
                linkURL: url(p["linkURL"]))
            return panel.isEmpty ? nil : panel
        }
    }

    /// Upcoming streams from the channel's schedule.
    func schedule(login: String) async -> [ScheduleSegment] {
        let q = """
        query($login: String!) {
          user(login: $login) { channel { schedule { segments { id startAt endAt title categories { displayName } } } } }
        }
        """
        guard let d = try? await gql(q, variables: ["login": login.lowercased()]) else { return [] }
        let segs = (((d["user"] as? [String: Any])?["channel"] as? [String: Any])?["schedule"] as? [String: Any])?["segments"] as? [[String: Any]] ?? []
        return segs.compactMap { s in
            guard let start = date(s["startAt"]), start > Date().addingTimeInterval(-3600) else { return nil }
            return ScheduleSegment(id: s["id"] as? String ?? UUID().uuidString, start: start, end: date(s["endAt"]),
                                   title: s["title"] as? String ?? "",
                                   category: (s["categories"] as? [[String: Any]])?.first?["displayName"] as? String)
        }
        .sorted { $0.start < $1.start }
        .prefix(10).map { $0 }
    }

    private func parseStreams(_ conn: Any?) -> PageResult<StreamItem> {
        let edges = (conn as? [String: Any])?["edges"] as? [[String: Any]] ?? []
        var items: [StreamItem] = []
        var last: String?
        for e in edges {
            last = (e["cursor"] as? String) ?? last
            if let n = e["node"] as? [String: Any], let s = parseStream(n) { items.append(s) }
        }
        return PageResult(items: items, cursor: last)
    }

    private func parseGames(_ conn: Any?) -> PageResult<GameItem> {
        let edges = (conn as? [String: Any])?["edges"] as? [[String: Any]] ?? []
        var items: [GameItem] = []
        var last: String?
        for e in edges {
            last = (e["cursor"] as? String) ?? last
            guard let n = e["node"] as? [String: Any],
                  let id = n["id"] as? String,
                  let name = n["name"] as? String else { continue }
            items.append(GameItem(
                id: id,
                name: name,
                displayName: (n["displayName"] as? String) ?? name,
                viewers: int(n["viewersCount"]),
                boxArtURL: url(n["boxArtURL"])
            ))
        }
        return PageResult(items: items, cursor: last)
    }

    private func parseChannelItem(_ u: [String: Any]) -> ChannelItem? {
        guard let id = u["id"] as? String, let login = u["login"] as? String else { return nil }
        let stream = u["stream"] as? [String: Any]
        return ChannelItem(
            id: id,
            login: login,
            displayName: (u["displayName"] as? String) ?? login,
            avatarURL: url(u["profileImageURL"]),
            isLive: stream != nil,
            viewers: int(stream?["viewersCount"])
        )
    }
}

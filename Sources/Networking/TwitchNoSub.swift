import Foundation

enum TwitchNoSubError: LocalizedError {
    case missingSeekPreviews
    case noValidQualities
    case network(Error)

    var errorDescription: String? {
        switch self {
        case .missingSeekPreviews: return "Missing seekPreviewsURL – cannot unlock VOD."
        case .noValidQualities: return "No playable qualities found for this VOD."
        case .network(let e): return e.localizedDescription
        }
    }
}

/// Reconstructs a public master playlist for sub-only (and other) VODs.
enum TwitchNoSub {

    private struct QualityInfo {
        let name: String
        let resolution: String
        let frameRate: Int
    }

    // Higher quality first (same order as the original extension)
    private static let qualities: [(key: String, info: QualityInfo)] = [
        ("chunked", QualityInfo(name: "Source",   resolution: "chunked",   frameRate: 60)),
        ("1440p60", QualityInfo(name: "1440p60",  resolution: "2560x1440", frameRate: 60)),
        ("1080p60", QualityInfo(name: "1080p60",  resolution: "1920x1080", frameRate: 60)),
        ("720p60",  QualityInfo(name: "720p60",   resolution: "1280x720",  frameRate: 60)),
        ("480p30",  QualityInfo(name: "480p",     resolution: "854x480",   frameRate: 30)),
        ("360p30",  QualityInfo(name: "360p",     resolution: "640x360",   frameRate: 30)),
        ("160p30",  QualityInfo(name: "160p",     resolution: "284x160",   frameRate: 30)),
    ]

    private static let clientId = "kimne78kx3ncx6brgo4mv6wki5h1ko"

    /// Returns a URL to a generated master playlist that AVPlayer can play (see LocalPlaylistLoader).
    static func unlockedMasterURL(vodID: String) async throws -> URL {
        let cleanID = vodID.replacingOccurrences(of: "v", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let meta = try await fetchVideoMeta(id: cleanID)

        guard let seek = meta.seekPreviewsURL,
              let seekURL = URL(string: seek) else {
            throw TwitchNoSubError.missingSeekPreviews
        }

        let domain = seekURL.host ?? ""
        let parts = seekURL.pathComponents
        guard let sb = parts.firstIndex(where: { $0.contains("storyboards") }), sb > 0 else {
            throw TwitchNoSubError.missingSeekPreviews
        }
        let specialID = parts[sb - 1]
        let login = meta.login ?? ""
        let broadcast = (meta.broadcastType ?? "").lowercased()

        let daysOld: Double = {
            guard let created = meta.createdAt.flatMap({ ISO8601DateFormatter().date(from: $0) }) else { return 0 }
            // Same reference date the original JS uses
            let ref = Date(timeIntervalSince1970: 1_675_987_200) // 2023-02-10
            return ref.timeIntervalSince(created) / 86_400
        }()

        var playlist = """
        #EXTM3U
        #EXT-X-TWITCH-INFO:ORIGIN="s3",B="false",REGION="EU",USER-IP="127.0.0.1",SERVING-ID="\(servingID())",CLUSTER="cloudfront_vod",USER-COUNTRY="BE",MANIFEST-CLUSTER="cloudfront_vod"
        """

        var bandwidth = 8_534_030
        var found = false

        for (key, info) in qualities {
            let url: String
            if broadcast == "highlight" {
                url = "https://\(domain)/\(specialID)/\(key)/highlight-\(cleanID).m3u8"
            } else if broadcast == "upload" && daysOld > 7 {
                url = "https://\(domain)/\(login)/\(cleanID)/\(specialID)/\(key)/index-dvr.m3u8"
            } else {
                url = "https://\(domain)/\(specialID)/\(key)/index-dvr.m3u8"
            }

            guard let codec = await validCodec(for: url) else { continue }

            let enabled = key == "chunked" ? "YES" : "NO"
            // RESOLUTION must be WIDTHxHEIGHT; Source's real size isn't known, so leave it out.
            let resolution = info.resolution.contains("x") ? "RESOLUTION=\(info.resolution)," : ""
            playlist += """

            #EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID="\(key)",NAME="\(info.name)",AUTOSELECT=\(enabled),DEFAULT=\(enabled)
            #EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth),CODECS="\(codec),mp4a.40.2",\(resolution)VIDEO="\(key)",FRAME-RATE=\(info.frameRate)
            \(url)
            """
            bandwidth -= 100
            found = true
        }

        guard found else { throw TwitchNoSubError.noValidQualities }

        // AVPlayer can't play an HLS master playlist from a file:// URL, so it is served
        // from memory through a resource loader instead.
        return LocalPlaylistLoader.shared.register(playlist)
    }

    // MARK: - Private

    private struct VideoMeta {
        let broadcastType: String?
        let createdAt: String?
        let seekPreviewsURL: String?
        let login: String?
    }

    private static func fetchVideoMeta(id: String) async throws -> VideoMeta {
        let query = """
        query { video(id: "\(id)") { broadcastType createdAt seekPreviewsURL owner { login } } }
        """
        var req = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        req.httpMethod = "POST"
        req.setValue(clientId, forHTTPHeaderField: "Client-Id")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query])

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw TwitchNoSubError.network(URLError(.badServerResponse))
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dataObj = root["data"] as? [String: Any],
                  let video = dataObj["video"] as? [String: Any] else {
                throw TwitchNoSubError.missingSeekPreviews
            }
            let owner = video["owner"] as? [String: Any]
            return VideoMeta(
                broadcastType: video["broadcastType"] as? String,
                createdAt: video["createdAt"] as? String,
                seekPreviewsURL: video["seekPreviewsURL"] as? String,
                login: owner?["login"] as? String
            )
        } catch let e as TwitchNoSubError {
            throw e
        } catch {
            throw TwitchNoSubError.network(error)
        }
    }

    private static func validCodec(for urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.cachePolicy = .returnCacheDataElseLoad
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { return nil }

        if text.contains(".ts") { return "avc1.4D001E" }
        if text.contains(".mp4") {
            let initURL = urlString.replacingOccurrences(of: "index-dvr.m3u8", with: "init-0.mp4")
            if let u = URL(string: initURL),
               let (d, _) = try? await URLSession.shared.data(from: u),
               let t = String(data: d, encoding: .utf8), t.contains("hev1") {
                return "hev1.1.6.L93.B0"
            }
            return "avc1.4D001E"
        }
        return nil
    }

    private static func servingID() -> String {
        let chars = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        return String((0..<32).map { _ in chars.randomElement()! })
    }
}

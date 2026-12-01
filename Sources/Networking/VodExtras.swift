import Foundation
import UIKit

/// A chapter of a VOD (Twitch adds one at every game/category change).
struct VodChapter: Identifiable, Hashable {
    let start: Double      // seconds
    let duration: Double   // seconds
    let title: String
    var id: Double { start }
}

extension TwitchAPI {
    /// The VOD's seek-preview storyboard URL and its chapters. Either may be missing.
    func vodExtras(id: String) async -> (storyboard: URL?, chapters: [VodChapter]) {
        let full = """
        query($id: ID!) {
          video(id: $id) {
            seekPreviewsURL
            moments(momentRequestType: VIDEO_CHAPTER_MARKERS) {
              edges { node {
                positionMilliseconds durationMilliseconds description
                details { ... on GameChangeMomentDetails { game { displayName } } }
              } }
            }
          }
        }
        """
        let basic = "query($id: ID!) { video(id: $id) { seekPreviewsURL } }"

        var video: [String: Any]?
        if let d = try? await gql(full, variables: ["id": id]) {
            video = d["video"] as? [String: Any]
        } else if let d = try? await gql(basic, variables: ["id": id]) {
            video = d["video"] as? [String: Any]
        }
        guard let video else { return (nil, []) }

        let storyboard = (video["seekPreviewsURL"] as? String).flatMap(URL.init(string:))
        let edges = (video["moments"] as? [String: Any])?["edges"] as? [[String: Any]] ?? []
        let chapters: [VodChapter] = edges.compactMap { edge in
            guard let node = edge["node"] as? [String: Any],
                  let pos = (node["positionMilliseconds"] as? NSNumber)?.doubleValue else { return nil }
            let length = (node["durationMilliseconds"] as? NSNumber)?.doubleValue ?? 0
            let game = ((node["details"] as? [String: Any])?["game"] as? [String: Any])?["displayName"] as? String
            let title = game ?? (node["description"] as? String) ?? "Chapter"
            return VodChapter(start: pos / 1000, duration: length / 1000, title: title)
        }
        return (storyboard, chapters.sorted { $0.start < $1.start })
    }
}

/// Twitch's seek-preview sprite sheets for a VOD: a JSON file listing grids of small
/// thumbnails, one every `interval` seconds.
actor Storyboard {
    private struct Sheet {
        let width: Int, height: Int, rows: Int, cols: Int, count: Int
        let interval: Double
        let images: [URL]
    }

    private let sheet: Sheet
    private var cache: [URL: CGImage] = [:]

    var interval: Double { sheet.interval }

    private init(sheet: Sheet) { self.sheet = sheet }

    static func load(from url: URL) async -> Storyboard? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !list.isEmpty else { return nil }
        // Prefer the larger thumbnails.
        let entry = list.first { ($0["quality"] as? String) == "high" } ?? list[0]
        func int(_ k: String) -> Int { (entry[k] as? NSNumber)?.intValue ?? 0 }
        let base = url.deletingLastPathComponent()
        let images = (entry["images"] as? [String] ?? []).map { base.appendingPathComponent($0) }
        let interval = (entry["interval"] as? NSNumber)?.doubleValue ?? 0
        guard int("width") > 0, int("height") > 0, int("rows") > 0, int("cols") > 0,
              interval > 0, !images.isEmpty else { return nil }
        return Storyboard(sheet: Sheet(width: int("width"), height: int("height"), rows: int("rows"),
                                       cols: int("cols"), count: int("count"), interval: interval,
                                       images: images))
    }

    /// The thumbnail for a moment in the video.
    func thumbnail(at seconds: Double) async -> UIImage? {
        let s = sheet
        var index = max(0, Int(seconds / s.interval))
        if s.count > 0 { index = min(index, s.count - 1) }
        let perSheet = s.rows * s.cols
        let sheetIndex = index / perSheet
        guard sheetIndex < s.images.count else { return nil }
        let url = s.images[sheetIndex]

        let image: CGImage
        if let cached = cache[url] {
            image = cached
        } else {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let loaded = UIImage(data: data)?.cgImage else { return nil }
            cache[url] = loaded
            image = loaded
        }
        let i = index % perSheet
        let rect = CGRect(x: (i % s.cols) * s.width, y: (i / s.cols) * s.height,
                          width: s.width, height: s.height)
        return image.cropping(to: rect).map { UIImage(cgImage: $0) }
    }
}

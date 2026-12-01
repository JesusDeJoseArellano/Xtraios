import Foundation

/// Builds one continuous HLS media playlist for AVPlayer while the ad filter switches between
/// Twitch's normal stream, ad-free backup streams, and ad-stripped versions of the normal stream.
///
/// AVPlayer is strict about live playlists: a media sequence number must always point to the same
/// segment, and a change of source must be marked with EXT-X-DISCONTINUITY. Handing it a different
/// stream's playlist as-is (what vaft does inside Twitch's web player) makes AVPlayer log
/// -12312 "Media Entry URL not match previous playlist", freeze, and skip or replay content.
///
/// So this keeps its own window of segments:
/// - every segment gets a sequence number once and keeps it,
/// - segments are lined up by broadcast time (EXT-X-PROGRAM-DATE-TIME), so switching sources
///   never replays or skips what was already played,
/// - a discontinuity is inserted wherever the source changes or ads were cut out.
struct PlaylistStitcher {
    private struct Segment {
        let seq: Int
        let uri: String
        let duration: Double
        let pdt: Date?
        let pdtLine: String?
        let extinf: String
        let map: String?
        let discontinuity: Bool
    }

    private var window: [Segment] = []
    private var nextSeq: Int?
    private var discontinuitySeq = 0
    private var targetDuration = 0
    private var version = 3
    private var lastSource: String?
    /// Ads were skipped since the last appended segment.
    private var pendingGap = false
    private let maxWindow = 20

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso = ISO8601DateFormatter()

    static func date(_ s: String) -> Date? { isoFrac.date(from: s) ?? iso.date(from: s) }

    /// Adds the new content of `text` (a media playlist from `source`) and returns the playlist
    /// to give AVPlayer. With `adsPresent`, segments whose #EXTINF title isn't "live" are ads and dropped.
    mutating func update(with text: String, source: String, adsPresent: Bool) -> String {
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var mediaSequence = 0
        var currentMap: String?
        var pdtLine: String?
        var extinf: String?
        var gap = pendingGap

        for line in lines {
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                targetDuration = max(targetDuration, Int(line.dropFirst(22)) ?? 0)
            } else if line.hasPrefix("#EXT-X-VERSION:") {
                version = max(version, Int(line.dropFirst(15)) ?? 3)
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst(22)) ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:") {
                currentMap = line
            } else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                pdtLine = line
            } else if line.hasPrefix("#EXTINF:") {
                extinf = line
            } else if !line.hasPrefix("#") {
                // A segment URI: everything collected since the previous one belongs to it.
                defer { pdtLine = nil; extinf = nil; mediaSequence += 1 }
                guard let inf = extinf else { continue }
                let isAd = adsPresent && !inf.hasSuffix(",live")
                if isAd { gap = true; continue }

                let duration = Double(inf.dropFirst(8).split(separator: ",").first ?? "") ?? 2
                let pdt = pdtLine.flatMap { Self.date(String($0.dropFirst(25))) }

                // Already have it (same file), or it's from before what was already played.
                if window.contains(where: { $0.uri == line }) { gap = false; continue }
                if let last = window.last, let p = pdt, let lp = last.pdt,
                   p < lp.addingTimeInterval(last.duration - 0.5) { continue }

                if nextSeq == nil { nextSeq = mediaSequence }   // start out matching Twitch's numbering
                let changedSource = lastSource != nil && lastSource != source
                let seg = Segment(seq: nextSeq!, uri: line, duration: duration, pdt: pdt, pdtLine: pdtLine,
                                  extinf: inf, map: currentMap,
                                  discontinuity: !window.isEmpty && (changedSource || gap))
                nextSeq! += 1
                window.append(seg)
                lastSource = source
                gap = false
            }
        }
        pendingGap = gap

        // Slide the window; count discontinuities that fall off the front.
        while window.count > maxWindow {
            if window[0].discontinuity { discontinuitySeq += 1 }
            window.removeFirst()
        }
        return render()
    }

    private func render() -> String {
        let longest = Int((window.map(\.duration).max() ?? 2).rounded(.up))
        var out = [
            "#EXTM3U",
            "#EXT-X-VERSION:\(max(version, 3))",
            "#EXT-X-TARGETDURATION:\(max(targetDuration, longest, 1))",
            "#EXT-X-MEDIA-SEQUENCE:\(window.first?.seq ?? nextSeq ?? 0)",
            "#EXT-X-DISCONTINUITY-SEQUENCE:\(discontinuitySeq)",
        ]
        var map: String?
        for s in window {
            // DISCONTINUITY-SEQUENCE only counts tags that have left the window, so a tag on the
            // first segment is still written.
            if s.discontinuity { out.append("#EXT-X-DISCONTINUITY") }
            if let m = s.map, m != map || s.discontinuity { out.append(m); map = m }
            if let p = s.pdtLine { out.append(p) }
            out.append(s.extinf)
            out.append(s.uri)
        }
        return out.joined(separator: "\n") + "\n"
    }
}

import XCTest
import AVFoundation
@testable import XtraiOS

@MainActor
final class LatencyDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func test0_rawPlaylist() async throws {
        let top = try await TwitchAPI.shared.topStreams(first: 1, after: nil)
        let s = top.items[0]
        let master = try await TwitchAPI.shared.liveMasterURL(login: s.login)
        let variants = try await TwitchAPI.shared.variants(master: master)
        guard let v = variants.first(where: { $0.id.hasPrefix("720") }) ?? variants.first else { return }
        let (data, _) = try await URLSession.shared.data(from: v.url)
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\n")
        log("media playlist for \(s.login) \(v.id): \(lines.count) lines")
        for l in lines.prefix(12) { log("  " + String(l.prefix(160))) }
        log("  …")
        for l in lines.suffix(10) { log("  " + String(l.prefix(160))) }
        let pdts = lines.filter { $0.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") }.compactMap { PlaylistStitcher.date(String($0.dropFirst(25))) }
        if let last = pdts.last { log(String(format: "newest segment starts %.1fs ago", Date().timeIntervalSince(last))) }
    }

    func test1_baseline() async throws {
        let top = try await TwitchAPI.shared.topStreams(first: 1, after: nil)
        let m = PlayerModel(request: top.items[0].request)
        await m.start()
        for t in stride(from: 5, through: 45, by: 5) {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            let item = m.player.currentItem
            let lat = item?.currentDate().map { Date().timeIntervalSince($0) } ?? -1
            log(String(format: "baseline t=%02d latency=%.1fs stalls=%d recommendedOffset=%.1f", t, lat,
                       item?.accessLog()?.events.last?.numberOfStalls ?? -1,
                       item?.recommendedTimeOffsetFromLive.seconds ?? -1))
        }
        m.stop()
    }
}

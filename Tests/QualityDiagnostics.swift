import XCTest
import AVFoundation
@testable import XtraiOS

@MainActor
final class QualityDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func test1440p() async throws {
        // Find live streams that offer 1440p, across the top games.
        var found: [(StreamItem, URL)] = []
        var scanned = 0, hevc = 0
        let games = try await TwitchAPI.shared.topGames(first: 30, after: nil).items
        scan: for g in games {
            guard let page = try? await TwitchAPI.shared.gameStreams(name: g.name, first: 30, after: nil) else { continue }
            for s in page.items {
                scanned += 1
                guard let master = try? await TwitchAPI.shared.liveMasterURL(login: s.login),
                      let (data, _) = try? await URLSession.shared.data(from: master),
                      let text = String(data: data, encoding: .utf8) else { continue }
                if text.contains("hvc1") || text.contains("hev1") {
                    hevc += 1
                    log("HEVC stream \(s.login) (\(s.viewers) viewers):")
                    for l in text.components(separatedBy: "\n") where l.hasPrefix("#EXT-X-STREAM-INF") || l.hasPrefix("#EXT-X-MEDIA") || l.hasPrefix("#EXT-X-SESSION") { log("  " + String(l.prefix(300))) }
                    if !text.contains("x1440") { found.append((s, master)) }
                }
                if text.contains("x1440") {
                    found.append((s, master))
                    if found.count == 1 {
                        log("master playlist for \(s.login):")
                        for l in text.components(separatedBy: "\n") where l.hasPrefix("#EXT-X-STREAM-INF") { log("  " + String(l.prefix(260))) }
                    }
                    if found.count >= 3 { break scan }
                }
                if scanned >= 450 { break scan }
            }
        }
        log("HEVC variants seen in \(hevc) streams")
        log("scanned \(scanned) streams, 1440p offered by: \(found.map { $0.0.login })")
        guard let (stream, _) = found.first else { return }

        // Play it exactly like the app: PlayerModel (ad-filter proxy) then pick the 1440p quality.
        let model = PlayerModel(request: stream.request)
        await model.start()
        log("qualities: \(model.qualities.map(\.name))")
        guard let q = model.qualities.first(where: { $0.name.hasPrefix("1440") }) ?? model.qualities.first else {
            XCTFail("no qualities"); model.stop(); return
        }
        log("selecting \(q.name)")
        model.select(q)
        for t in stride(from: 5, through: 30, by: 5) {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            let item = model.player.currentItem
            let ev = item?.accessLog()?.events.last
            log(String(format: "t=%ds status=%d size=%.0fx%.0f playing=%@ indicatedBitrate=%.0f err=%@",
                       t, item?.status.rawValue ?? -1,
                       item?.presentationSize.width ?? 0, item?.presentationSize.height ?? 0,
                       model.isPlaying ? "y" : "n", ev?.indicatedBitrate ?? 0,
                       item?.error.map { "\($0)" } ?? (item?.errorLog()?.events.last?.errorComment ?? "none")))
        }
        let size = model.player.currentItem?.presentationSize ?? .zero
        model.stop()
        log("final size \(size)")
    }
}

import XCTest
import AVFoundation
@testable import XtraiOS

@MainActor
final class QualityDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func test0_codecParam() async throws {
        let variantsParam = ["avc1", "h264", "h265,h264", "hevc,avc1", "av1,h265,h264", "h264,h265,av1"]
        var stats: [String: (hevc: Int, av1: Int, p1440: Int, ok: Int)] = [:]
        var cursor: String?
        var logins: [String] = []
        for _ in 0..<6 {
            let page = try await TwitchAPI.shared.topStreams(first: 30, after: cursor)
            logins += page.items.map(\.login); cursor = page.cursor
            if cursor == nil { break }
        }
        var printed = false
        for login in logins.prefix(150) {
            guard let base = try? await TwitchAPI.shared.liveMasterURL(login: login) else { continue }
            for v in variantsParam {
                var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
                c.queryItems = c.queryItems!.map { $0.name == "supported_codecs" ? URLQueryItem(name: $0.name, value: v) : $0 }
                guard let (data, resp) = try? await URLSession.shared.data(from: c.url!),
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let text = String(data: data, encoding: .utf8) else { continue }
                var e = stats[v] ?? (0, 0, 0, 0)
                e.ok += 1
                if text.contains("hev1") || text.contains("hvc1") { e.hevc += 1 }
                if text.contains("av01") { e.av1 += 1 }
                if text.contains("x1440") { e.p1440 += 1
                    if !printed { printed = true; log("example 1440p master (\(login), param \(v)):")
                        for l in text.components(separatedBy: "\n") where l.hasPrefix("#EXT-X-STREAM-INF") { log("  " + String(l.prefix(240))) } }
                }
                stats[v] = e
            }
        }
        log("checked \(min(logins.count, 150)) live streams")
        for v in variantsParam { let e = stats[v] ?? (0,0,0,0); log("param \(v): ok=\(e.ok) withHEVC=\(e.hevc) withAV1=\(e.av1) with1440p=\(e.p1440)") }
    }

    func test1440p() async throws {
        // Find live streams that offer 1440p.
        var found: [(StreamItem, URL)] = []
        var cursor: String?
        var scanned = 0
        pages: for _ in 0..<4 {
            let page = try await TwitchAPI.shared.topStreams(first: 30, after: cursor)
            for s in page.items {
                scanned += 1
                guard let master = try? await TwitchAPI.shared.liveMasterURL(login: s.login),
                      let (data, _) = try? await URLSession.shared.data(from: master),
                      let text = String(data: data, encoding: .utf8) else { continue }
                if text.contains("x1440") {
                    found.append((s, master))
                    if found.count == 1 {
                        log("master playlist for \(s.login):")
                        for l in text.components(separatedBy: "\n") where l.hasPrefix("#EXT-X-STREAM-INF") || l.hasPrefix("#EXT-X-MEDIA") {
                            log("  " + String(l.prefix(260)))
                        }
                    }
                    if found.count >= 2 { break pages }
                }
            }
            cursor = page.cursor
        }
        log("scanned \(scanned) streams, 1440p offered by: \(found.map { $0.0.login })")
        guard let (stream, _) = found.first else { return }

        // Play it exactly like the app: PlayerModel (ad-filter proxy) then pick the 1440p quality.
        let model = PlayerModel(request: stream.request)
        await model.start()
        log("qualities: \(model.qualities.map(\.name))")
        guard let q = model.qualities.first(where: { $0.name.hasPrefix("1440") }) else {
            XCTFail("1440p missing from the quality menu"); model.stop(); return
        }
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
        XCTAssertEqual(size.height, 1440, "not playing at 1440p")
    }
}

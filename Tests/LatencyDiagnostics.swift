import XCTest
import AVFoundation
@testable import XtraiOS

@MainActor
final class LatencyDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func measure(_ label: String, lowLatency: Bool, offset: Double?, prefetch: Int = 0, seconds: Int = 120) async throws {
        UserDefaults.standard.set(lowLatency, forKey: "player.lowLatency")
        PlayerSettings.liveOffset = offset
        PlayerSettings.prefetchCount = prefetch
        let top = try await TwitchAPI.shared.topStreams(first: 1, after: nil)
        let m = PlayerModel(request: top.items[0].request)
        await m.start()
        var lats: [Double] = []
        var lastDate: Date?
        var backJumps = 0, frozen = 0
        for t in stride(from: 3, through: seconds, by: 3) {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let item = m.player.currentItem
            let d = item?.currentDate()
            let lat = d.map { Date().timeIntervalSince($0) } ?? -1
            if t > 10 { lats.append(lat) }
            if let d, let l = lastDate {
                let dd = d.timeIntervalSince(l)
                if dd < -0.3 { backJumps += 1 }
                if abs(dd) < 0.3 { frozen += 1 }
            }
            lastDate = d
            if t % 24 == 0 || item?.status == .failed {
                let err = item?.errorLog()?.events.last
                log(String(format: "[%@] t=%02d latency=%.1fs chatSync=%@ stalls=%d err=%@", label, t, lat,
                           m.chat.syncDelay.map { String(format: "%.1f", $0) } ?? "nil",
                           item?.accessLog()?.events.last?.numberOfStalls ?? -1,
                           err.map { "\($0.errorStatusCode) \(($0.errorComment ?? "").prefix(80))" } ?? "none"))
            }
        }
        if let e = m.player.currentItem?.error { log("[\(label)] ITEM FAILED: \(e)") }
        let errs = Set((m.player.currentItem?.errorLog()?.events ?? []).map { "\($0.errorStatusCode)" })
        log("[\(label)] distinct error codes: \(errs.sorted())")
        let avg = lats.reduce(0, +) / Double(max(lats.count, 1))
        log(String(format: "SUMMARY [%@] avg latency %.1fs (min %.1f max %.1f) stalls=%d backJumps=%d frozenTicks=%d",
                   label, avg, lats.min() ?? 0, lats.max() ?? 0,
                   m.player.currentItem?.accessLog()?.events.last?.numberOfStalls ?? -1, backJumps, frozen))
        m.stop()
        UserDefaults.standard.removeObject(forKey: "player.lowLatency")
        PlayerSettings.liveOffset = nil
    }

    func test1_targetOnly() async throws { try await measure("target only", lowLatency: true, offset: nil, prefetch: 0) }
    func test2_prefetch1() async throws { try await measure("prefetch 1", lowLatency: true, offset: nil, prefetch: 1) }
}

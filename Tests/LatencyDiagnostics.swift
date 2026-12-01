import XCTest
import AVFoundation
@testable import XtraiOS

@MainActor
final class LatencyDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func measure(_ label: String, index: Int, seconds: Int = 90) async throws {
        let top = try await TwitchAPI.shared.topStreams(first: 5, after: nil)
        guard top.items.count > index else { return }
        log("[\(label)] channel \(top.items[index].login)")
        let m = PlayerModel(request: top.items[index].request)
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
    }

    func test1() async throws { try await measure("stream 2", index: 1) }
    func test2() async throws { try await measure("stream 3", index: 2) }
    func test3_qualitySwitch() async throws {
        let top = try await TwitchAPI.shared.topStreams(first: 1, after: nil)
        let m = PlayerModel(request: top.items[0].request)
        await m.start()
        try await Task.sleep(nanoseconds: 15_000_000_000)
        for q in m.videoQualities.prefix(3) {
            m.select(q)
            try await Task.sleep(nanoseconds: 15_000_000_000)
            let item = m.player.currentItem
            let lat = item?.currentDate().map { Date().timeIntervalSince($0) } ?? -1
            log(String(format: "[switch] %@ latency=%.1fs size=%.0f failed=%@ errors=%@", q.name, lat,
                       item?.presentationSize.height ?? 0, item?.status == .failed ? "YES" : "no",
                       Set((item?.errorLog()?.events ?? []).map { "\($0.errorStatusCode)" }).sorted().joined(separator: ",")))
        }
        m.stop()
    }
}

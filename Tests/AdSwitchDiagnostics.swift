import XCTest
import AVFoundation
@testable import XtraiOS

/// Forces the ad filter onto backup streams mid-playback and records what AVPlayer does.
@MainActor
final class AdSwitchDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func run(_ label: String, pickQuality: Bool) async throws {
        AdFilterProxy.debugForceAds = false
        let top = try await TwitchAPI.shared.topStreams(first: 3, after: nil)
        guard let stream = top.items.first else { return log("no live streams") }
        let m = PlayerModel(request: stream.request)
        await m.start()
        if pickQuality, let q = m.videoQualities.first(where: { $0.name.hasPrefix("720") }) ?? m.videoQualities.first { m.select(q) }
        log("=== \(label) on \(stream.login) quality=\(m.selected?.name ?? "Auto") ===")
        var lastDate: Date?
        var frozenTicks = 0, jumps = 0
        for t in stride(from: 2, through: 96, by: 2) {
            if t == 26 { AdFilterProxy.debugForceAds = true; log("--- ad break starts (forced) ---") }
            if t == 62 { AdFilterProxy.debugForceAds = false; log("--- ad break ends ---") }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let item = m.player.currentItem
            let date = item?.currentDate()
            let ev = item?.accessLog()?.events.last
            let err = item?.errorLog()?.events.last
            var delta = "n/a"
            if let d = date, let l = lastDate {
                let dd = d.timeIntervalSince(l)
                delta = String(format: "%+.1f", dd)
                if abs(dd) < 0.3 { frozenTicks += 1 }
                if dd > 4 || dd < -0.5 { jumps += 1 }
            }
            lastDate = date
            log(String(format: "t=%02d status=%d tcs=%d videoClockΔ=%@ size=%.0f stalls=%d err=%@",
                       t, item?.status.rawValue ?? -1, m.player.timeControlStatus.rawValue, delta,
                       item?.presentationSize.height ?? 0, ev?.numberOfStalls ?? -1,
                       err.map { "\($0.errorStatusCode) \($0.errorComment ?? "")" } ?? "none"))
        }
        log("SUMMARY \(label): frozen ticks=\(frozenTicks) clock jumps=\(jumps) itemError=\(m.player.currentItem?.error.map { "\($0)" } ?? "none")")
        m.stop()
        AdFilterProxy.debugForceAds = false
    }

    func test1_fixedQuality() async throws { try await run("fixed 720p", pickQuality: true) }
    func test2_auto() async throws { try await run("auto", pickQuality: false) }
}

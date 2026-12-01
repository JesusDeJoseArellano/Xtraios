import XCTest
import AVFoundation
@testable import XtraiOS

@MainActor
final class SyncDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func testChatFollowsVideo() async throws {
        let top = try await TwitchAPI.shared.topStreams(first: 3, after: nil)
        guard let stream = top.items.first else { return log("no live streams") }
        log("channel \(stream.login)")
        let model = PlayerModel(request: stream.request)
        await model.start()
        log("player error: \(model.error ?? "none"), adfilter: \(model.blockingAds)")

        var violations = 0, checked = 0, lastCount = 0
        for second in 1...60 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let video = model.player.currentItem?.currentDate()
            let msgs = model.chat.messages
            // Every message on screen must have been sent at or before the frame on screen.
            for m in msgs.dropFirst(lastCount) {
                checked += 1
                if let v = video, let sent = m.sentAt, sent > v.addingTimeInterval(0.5),
                   Date().timeIntervalSince(m.receivedAt) < 90 { violations += 1 }
            }
            lastCount = msgs.count
            if second % 10 == 0 {
                let ahead = msgs.last?.sentAt.flatMap { s in video.map { s.timeIntervalSince($0) } }
                log(String(format: "t=%2ds playing=%@ videoDate=%@ syncDelay=%@ shown=%d newest-msg-vs-video=%@",
                           second, model.isPlaying ? "y" : "n", video.map { "\($0)" } ?? "nil",
                           model.chat.syncDelay.map { String(format: "%.1fs", $0) } ?? "nil",
                           msgs.count, ahead.map { String(format: "%+.1fs", $0) } ?? "n/a"))
            }
        }
        log("checked \(checked) messages, shown ahead of video: \(violations)")
        model.stop()
        XCTAssertEqual(violations, 0)
    }
}

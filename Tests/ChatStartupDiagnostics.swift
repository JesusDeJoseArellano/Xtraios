import XCTest
@testable import XtraiOS

/// Times how long after opening a stream chat shows its first message, and where the time goes.
@MainActor
final class ChatStartupDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }

    func timeline(_ label: String, index: Int) async throws {
        let top = try await TwitchAPI.shared.topStreams(first: 5, after: nil)
        guard top.items.count > index else { return }
        let stream = top.items[index]
        let start = Date()
        func t() -> String { String(format: "%5.1fs", Date().timeIntervalSince(start)) }
        let m = PlayerModel(request: stream.request)
        let startTask = Task { await m.start() }
        var lastStatus = "", sawEmotes = false, sawPlay = false, firstMsg: Double?
        while Date().timeIntervalSince(start) < 40 {
            if m.chat.status != lastStatus { lastStatus = m.chat.status; log("[\(label)] \(t()) status: \(lastStatus)") }
            if !sawEmotes && m.chat.emoteCount > 0 { sawEmotes = true; log("[\(label)] \(t()) emotes loaded (\(m.chat.emoteCount))") }
            if !sawPlay && m.isPlaying { sawPlay = true; log("[\(label)] \(t()) video playing") }
            if firstMsg == nil && !m.chat.messages.isEmpty {
                firstMsg = Date().timeIntervalSince(start)
                log("[\(label)] \(t()) FIRST MESSAGE SHOWN (\(m.chat.messages.count) at once)")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let ids = m.chat.messages.compactMap(\.twitchId)
        log("[\(label)] duplicates: \(ids.count - Set(ids).count) of \(ids.count); in order: \(zip(m.chat.messages, m.chat.messages.dropFirst()).allSatisfy { ($0.sentAt ?? .distantPast) <= ($1.sentAt ?? .distantFuture) })")
        XCTAssertEqual(ids.count, Set(ids).count)
        for (a, b) in zip(m.chat.messages, m.chat.messages.dropFirst()) {
            if let x = a.sentAt, let y = b.sentAt, y < x {
                log(String(format: "[\(label)]   out of order by %.3fs", x.timeIntervalSince(y)))
            }
        }
        log("[\(label)] \(stream.login): first message after \(firstMsg.map { String(format: "%.1fs", $0) } ?? "never"), shown after 40s: \(m.chat.messages.count)")
        startTask.cancel()
        m.stop()
    }

    func test1() async throws { try await timeline("A", index: 0) }
    
    func test3() async throws { try await timeline("C", index: 2) }
}

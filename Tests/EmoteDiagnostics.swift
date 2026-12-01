import XCTest
import SwiftUI
import UIKit
@testable import XtraiOS

/// Temporary diagnostics: runs the real emote pipeline inside the iOS simulator and writes a report.
@MainActor
final class EmoteDiagnostics: XCTestCase {

    private var dir: URL {
        let path = ProcessInfo.processInfo.environment["DIAG_DIR"] ?? NSTemporaryDirectory()
        return URL(fileURLWithPath: path)
    }

    private func log(_ s: String) {
        print("DIAG: " + s)
        let url = dir.appendingPathComponent("report.txt")
        let line = Data((s + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: url)
        }
    }

    private func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: 1. Providers

    func test1_providers() async throws {
        log("=== 1. Providers ===")
        log("iOS \(UIDevice.current.systemVersion)")
        let global = await EmoteService.shared.emotes(channelId: nil)
        log("global: \(global.count) emotes  [\(await EmoteService.shared.summary)]")
        for login in ["xqc", "forsen"] {
            let id = try? await TwitchAPI.shared.userId(login: login)
            let all = await EmoteService.shared.emotes(channelId: id)
            let zw = all.values.filter(\.zeroWidth).count
            let sized = all.values.filter { $0.aspect != nil }.count
            log("\(login) id=\(id ?? "nil"): \(all.count) total, zeroWidth \(zw), knownSize \(sized)  [\(await EmoteService.shared.summary)]")
        }
        XCTAssertFalse(global.isEmpty, "no global emotes loaded at all")
    }

    // MARK: 2. Download + decode

    func test2_decode() async throws {
        log("=== 2. Download + decode ===")
        let id = try? await TwitchAPI.shared.userId(login: "xqc")
        let all = await EmoteService.shared.emotes(channelId: id)
        var byHost: [String: [(String, URL)]] = [:]
        for (name, info) in all { byHost[info.url.host ?? "?", default: []].append((name, info.url)) }

        var samples: [(String, URL)] = [
            ("Kappa(twitch)", URL(string: "https://static-cdn.jtvnw.net/emoticons/v2/25/default/dark/2.0")!)
        ]
        for host in byHost.keys.sorted() {
            samples += byHost[host]!.sorted { $0.0 < $1.0 }.prefix(20)
        }

        var ok = 0, animated = 0, failed: [String] = []
        for (name, url) in samples {
            let start = Date()
            if let img = await EmoteLoader.shared.load(url) {
                ok += 1
                let frames = img.images?.count ?? 1
                if frames > 1 { animated += 1 }
                log(String(format: "OK   %@ %@ size=%.0fx%.0f frames=%d dur=%.2fs t=%.2fs",
                           name, url.host ?? "", img.size.width, img.size.height, frames, img.duration,
                           Date().timeIntervalSince(start)))
            } else {
                failed.append(name)
                log("FAIL \(name) \(url.absoluteString) -> \(EmoteStats.shared.lastError)")
            }
        }
        log("decode summary: \(ok)/\(samples.count) ok, \(animated) animated, failed: \(failed)")
    }

    // MARK: 3. Render a row and check animation is really running

    func test3_render() async throws {
        log("=== 3. Render ===")
        let id = try? await TwitchAPI.shared.userId(login: "xqc")
        let all = await EmoteService.shared.emotes(channelId: id)
        let names = Array(all.keys.sorted().prefix(12))
        var parts: [ChatPart] = [.word("hello"),
                                 .emote(ChatEmote(name: "Kappa", url: URL(string: "https://static-cdn.jtvnw.net/emoticons/v2/25/default/dark/2.0")!, aspect: 1))]
        for n in names {
            let info = all[n]!
            parts.append(.emote(ChatEmote(name: n, url: info.url, aspect: info.aspect)))
            parts.append(.word("x"))
        }
        let message = ChatMessage(author: "tester", color: .purple, parts: parts, isAction: false)
        let view = ChatRow(message: message).padding().background(Color.black).environment(\.colorScheme, .dark)
        try await snapshot(view, size: CGSize(width: 390, height: 260), name: "row", wait: 10)
    }

    // MARK: 4. Real live chat end to end

    func test4_liveChat() async throws {
        log("=== 4. Live chat ===")
        let top = try await TwitchAPI.shared.topStreams(first: 5, after: nil)
        guard let stream = top.items.first else { log("no live streams"); return }
        log("channel: \(stream.login) id=\(stream.userId) viewers=\(stream.viewers)")
        let chat = ChatClient()
        chat.connect(login: stream.login, userId: stream.userId)
        let view = ChatView(chat: chat).frame(width: 390, height: 800).background(Color(.systemBackground))
        let host = try await snapshot(view, size: CGSize(width: 390, height: 800), name: "live_chat", wait: 45)
        let msgs = chat.messages
        let emoteParts = msgs.flatMap(\.parts).filter { if case .emote = $0 { return true } else { return false } }
        log("status: \(chat.status)")
        log("emotes loaded: \(chat.emoteCount) [\(chat.emoteSummary)]")
        log("messages: \(msgs.count), emote parts: \(emoteParts.count)")
        log("image stats: ok \(EmoteStats.shared.ok) failed \(EmoteStats.shared.failed) last: \(EmoteStats.shared.lastError)")
        for m in msgs.suffix(6) {
            if case .word(let w)? = m.parts.last {
                log("  last word scalars: " + w.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " "))
            }
        }
        for m in msgs.suffix(15) {
            let desc = m.parts.map { p -> String in
                switch p { case .word(let w): return w; case .emote(let e): return "[\(e.name)]" }
            }.joined(separator: " ")
            log("  \(m.author): \(desc)")
        }
        // Landscape overlay, built exactly like PlayerScreen.chatPanel.
        let overlay = ChatView(chat: chat, overlay: true)
            .environment(\.colorScheme, .dark)
            .environment(\.dynamicTypeSize, .large)
            .shadow(color: .black.opacity(0.9), radius: 2, x: 0, y: 0)
            .allowsHitTesting(false)
            .frame(width: 250, height: 380)
            .background(Color(red: 0.2, green: 0.35, blue: 0.3))
        host.isHidden = true
        try await snapshot(overlay, size: CGSize(width: 250, height: 380), name: "overlay", wait: 6)
        chat.stop()
    }

    // MARK: 6. Layout of a plain message, in the same container as ChatView

    func test6_layout() async throws {
        log("=== 6. Layout ===")
        var lines: [String] = []
        FlowLayout.debug = { lines.append($0) }
        let msg = ChatMessage(author: "jjumpinjaqz", color: .blue,
                              parts: [.word("GOODNIGHT"), .word("W"), .word("STREAM")], isAction: false)
        let view = ScrollView { LazyVStack(alignment: .leading, spacing: 4) { ChatRow(message: msg) }.padding(.horizontal, 10) }
            .frame(width: 390, height: 200).background(Color.white)
        try await snapshot(view, size: CGSize(width: 390, height: 200), name: "layout", wait: 2)
        FlowLayout.debug = nil
        for l in lines.prefix(30) { log("  " + l) }
    }

    // MARK: 5. FFZ modifier emotes, raw

    func test5_ffzRaw() async throws {
        log("=== 5. FFZ raw ===")
        let (data, _) = try await URLSession.shared.data(from: URL(string: "https://api.frankerfacez.com/v1/set/global")!)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let sets = obj?["sets"] as? [String: Any] ?? [:]
        for (_, v) in sets {
            for e in (v as? [String: Any])?["emoticons"] as? [[String: Any]] ?? [] {
                let name = e["name"] as? String ?? "?"
                let interesting = (e["modifier"] as? Bool) == true || e["animated"] != nil || name.hasPrefix("ffz")
                guard interesting else { continue }
                log("ffz \(name): modifier=\(e["modifier"] ?? "nil") modifier_flags=\(e["modifier_flags"] ?? "nil") hidden=\(e["hidden"] ?? "nil") animated=\(e["animated"] != nil && !(e["animated"] is NSNull)) urls=\((e["urls"] as? [String: Any])?["1"] ?? "nil")")
            }
        }
    }

    // MARK: Helpers

    @discardableResult
    private func snapshot<V: View>(_ view: V, size: CGSize, name: String, wait: Double) async throws -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIHostingController(rootView: view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        await sleep(wait)
        window.layoutIfNeeded()

        let imageViews = allImageViews(in: window)
        let withImage = imageViews.filter { $0.image != nil }
        let animatedImages = withImage.filter { ($0.image?.images?.count ?? 0) > 1 }
        let animating = animatedImages.filter(\.isAnimating)
        let zeroSize = withImage.filter { $0.bounds.width < 1 || $0.bounds.height < 1 }
        let hidden = withImage.filter { $0.isHidden || $0.alpha < 0.01 || $0.window == nil }
        log("[\(name)] UIImageViews: \(imageViews.count), with image: \(withImage.count), animated images: \(animatedImages.count), actually animating: \(animating.count), zero-size: \(zeroSize.count), hidden/offscreen: \(hidden.count)")
        for v in withImage.prefix(8) {
            log(String(format: "   frame=%@ img=%.0fx%.0f frames=%d animating=%@ layerAnims=%@",
                       NSCoder.string(for: v.convert(v.bounds, to: window)),
                       v.image!.size.width, v.image!.size.height, v.image!.images?.count ?? 1,
                       v.isAnimating ? "yes" : "no", (v.layer.animationKeys() ?? []).joined(separator: ",")))
        }

        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        for i in 0..<2 {
            let png = renderer.pngData { _ in _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try? png.write(to: dir.appendingPathComponent("\(name)_\(i).png"))
            let b64 = png.base64EncodedString()
            var start = b64.startIndex, chunk = 0
            while start < b64.endIndex {
                let end = b64.index(start, offsetBy: 30000, limitedBy: b64.endIndex) ?? b64.endIndex
                print("DIAGPNG \(name)_\(i) \(chunk) \(b64[start..<end])")
                start = end; chunk += 1
            }
            await sleep(0.35)
        }
        return window
    }

    private func allImageViews(in view: UIView) -> [UIImageView] {
        var out: [UIImageView] = []
        if let iv = view as? UIImageView { out.append(iv) }
        for s in view.subviews { out += allImageViews(in: s) }
        return out
    }
}

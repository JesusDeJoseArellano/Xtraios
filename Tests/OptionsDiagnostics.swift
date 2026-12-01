import XCTest
import SwiftUI
import AVFoundation
@testable import XtraiOS

@MainActor
final class OptionsDiagnostics: XCTestCase {
    func log(_ s: String) { print("DIAG: " + s) }
    func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    func state(_ m: PlayerModel, _ label: String) {
        let item = m.player.currentItem
        let url = (item?.asset as? AVURLAsset)?.url.absoluteString ?? "nil"
        log(String(format: "[%@] item=%@ playing=%@ size=%.0fx%.0f audioOnly=%@ chatOnly=%@ detached=%@ chatMsgs=%d syncDelay=%@ url=…%@",
                   label, item == nil ? "nil" : "yes", m.isPlaying ? "y" : "n",
                   item?.presentationSize.width ?? 0, item?.presentationSize.height ?? 0,
                   m.audioOnly ? "y" : "n", m.chatOnly ? "y" : "n", m.videoDetached ? "y" : "n",
                   m.chat.messages.count, m.chat.syncDelay.map { String(format: "%.1f", $0) } ?? "nil",
                   String(url.suffix(40))))
    }

    func testOptions() async throws {
        let top = try await TwitchAPI.shared.topStreams(first: 3, after: nil)
        guard let stream = top.items.first else { return log("no live streams") }
        let m = PlayerModel(request: stream.request)
        await m.start()
        await wait(12)
        log("channel \(stream.login); qualities: \(m.qualities.map(\.name)); video: \(m.videoQualities.map(\.name)); audio: \(m.audioQuality != nil)")
        log("auto label: \(m.autoDescription); adFilter=\(m.adFilterActive) adFree=\(String(describing: m.adFreeToken)) captions=\(m.captionOptions.map(\.displayName))")
        state(m, "start")

        if let q = m.videoQualities.last { m.select(q); await wait(8); state(m, "select \(q.name)") }
        m.select(nil); await wait(8); state(m, "auto")

        m.setAudioOnly(true); await wait(8); state(m, "audio only ON")
        m.setAudioOnly(false); await wait(8); state(m, "audio only OFF")

        let before = m.chat.messages.count
        m.setChatOnly(true); await wait(10); state(m, "chat only ON")
        log("chat kept flowing in chat-only: +\(m.chat.messages.count - before) messages")
        m.setChatOnly(false); await wait(10); state(m, "chat only OFF")

        m.backgroundAudio = true
        log("pip auto start allowed: \(String(describing: m.pip?.canStartPictureInPictureAutomaticallyFromInline))")
        m.enteredBackground(); await wait(8); state(m, "background")
        m.enteredForeground(); await wait(8); state(m, "foreground")
        m.backgroundAudio = false

        // Screenshots: options sheet and the player screen with stats overlays.
        UserDefaults.standard.set(true, forKey: "player.videoStats")
        UserDefaults.standard.set(true, forKey: "player.adStats")
        try await shot(PlayerOptionsSheet(model: m), name: "options", size: CGSize(width: 390, height: 844))
        try await shot(ChatSettingsView(), name: "chat_settings", size: CGSize(width: 390, height: 600))
        try await shot(ZStack { Color.black; PlayerStatsOverlay(model: m, showVideo: true, showAds: true) }.frame(width: 390, height: 220),
                       name: "stats", size: CGSize(width: 390, height: 220))
        UserDefaults.standard.removeObject(forKey: "player.videoStats")
        UserDefaults.standard.removeObject(forKey: "player.adStats")
        m.stop()
    }

    private func shot<V: View>(_ view: V, name: String, size: CGSize) async throws {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        await wait(2.5)
        let png = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let b64 = png.base64EncodedString()
        var start = b64.startIndex, chunk = 0
        while start < b64.endIndex {
            let end = b64.index(start, offsetBy: 30000, limitedBy: b64.endIndex) ?? b64.endIndex
            print("DIAGPNG \(name) \(chunk) \(b64[start..<end])")
            start = end; chunk += 1
        }
        window.isHidden = true
    }
}

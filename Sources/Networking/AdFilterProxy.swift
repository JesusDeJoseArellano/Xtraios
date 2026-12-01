import Foundation
import Network

// MARK: - HLS helpers

struct HLSVariant {
    let name: String
    let bandwidth: Int
    let pixels: Int
    let url: URL
}

enum HLS {
    static func attribute(_ key: String, in line: String) -> String? {
        for needle in [":" + key + "=", "," + key + "="] {
            guard let r = line.range(of: needle) else { continue }
            let rest = line[r.upperBound...]
            if rest.hasPrefix("\"") {
                let body = rest.dropFirst()
                if let end = body.firstIndex(of: "\"") { return String(body[body.startIndex..<end]) }
                return nil
            }
            if let comma = rest.firstIndex(of: ",") { return String(rest[rest.startIndex..<comma]) }
            return String(rest)
        }
        return nil
    }

    static func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func parseVariants(_ text: String) -> [HLSVariant] {
        let all = lines(text)
        var result: [HLSVariant] = []
        for (i, line) in all.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") {
            guard i + 1 < all.count, all[i + 1].hasPrefix("http"), let url = URL(string: all[i + 1]) else { continue }
            let name = attribute("VIDEO", in: line) ?? ""
            let bandwidth = Int(attribute("BANDWIDTH", in: line) ?? "") ?? 0
            var pixels = 0
            if let res = attribute("RESOLUTION", in: line) {
                let p = res.split(separator: "x")
                if p.count == 2, let w = Int(p[0]), let h = Int(p[1]) { pixels = w * h }
            }
            result.append(HLSVariant(name: name, bandwidth: bandwidth, pixels: pixels, url: url))
        }
        return result
    }
}

// MARK: - Backup streams

actor BackupState {
    private let login: String
    private var primary: [HLSVariant] = []
    private var backups: [String: (variants: [HLSVariant], at: Date)] = [:]
    private var blocking = false
    private let types: [(type: String, platform: String)] = [
        ("embed", "web"), ("popout", "web"), ("autoplay", "android")
    ]
    /// The backup that was ad-free last time; tried first on the next refresh.
    private var lastGoodType: String?
    /// One continuous playlist per quality, whatever the source of each refresh.
    private var stitchers: [String: PlaylistStitcher] = [:]

    func stitch(_ text: String, key: String, source: String, adsPresent: Bool) -> String {
        stitchers[key, default: PlaylistStitcher()].update(with: text, source: source, adsPresent: adsPresent)
    }

    init(login: String) { self.login = login }

    func setPrimary(_ variants: [HLSVariant]) { primary = variants }

    /// Returns true when the value changed.
    func setBlocking(_ value: Bool) -> Bool {
        guard value != blocking else { return false }
        blocking = value
        return true
    }

    /// An ad-free playlist for the same quality from another player type, and which type it came from.
    /// Tries the backup that worked last time first, then the others at the same time, so a refresh
    /// during an ad break stays fast enough for AVPlayer (it reloads every ~2 s).
    func cleanPlaylist(matching name: String) async -> (text: String, source: String)? {
        let target = primary.first { $0.name == name }
        if let good = lastGoodType, let entry = types.first(where: { $0.type == good }),
           let hit = await clean(entry, target: target, name: name), hit.exact {
            return (hit.text, good)
        }
        // Ask the others at the same time, then take the best one: the same quality if a backup
        // has it, otherwise the first in priority order (embed, popout, then the low-res autoplay).
        let others = types.filter { $0.type != lastGoodType }
        let results: [(text: String, type: String, exact: Bool)] = await withTaskGroup(of: (String, String, Bool)?.self) { group in
            for entry in others {
                group.addTask { await self.clean(entry, target: target, name: name).map { ($0.text, entry.type, $0.exact) } }
            }
            var all: [(text: String, type: String, exact: Bool)] = []
            for await r in group { if let r { all.append(r) } }
            return all
        }
        let rank = { (t: String) in self.types.firstIndex { $0.type == t } ?? 99 }
        guard let found = results.sorted(by: { ($0.exact ? 0 : 1, rank($0.type)) < ($1.exact ? 0 : 1, rank($1.type)) }).first else {
            lastGoodType = nil
            return nil
        }
        lastGoodType = found.type
        return (found.text, found.type)
    }

    /// An ad-free playlist from one backup type, and whether it's exactly the requested quality.
    private func clean(_ entry: (type: String, platform: String), target: HLSVariant?, name: String) async -> (text: String, exact: Bool)? {
        guard let variants = await variants(type: entry.type, platform: entry.platform),
              let pick = best(in: variants, target: target, name: name),
              let text = try? await AdFilterProxy.fetchText(pick.url),
              !text.contains("stitched") else { return nil }
        return (text, pick.name == name)
    }

    private func variants(type: String, platform: String) async -> [HLSVariant]? {
        if let cached = backups[type], Date().timeIntervalSince(cached.at) < 600 {
            return cached.variants
        }
        guard let master = try? await TwitchAPI.shared.liveMasterURL(login: login, playerType: type, platform: platform),
              let text = try? await AdFilterProxy.fetchText(master) else { return nil }
        let parsed = HLS.parseVariants(text)
        if parsed.isEmpty { return nil }
        backups[type] = (parsed, Date())
        return parsed
    }

    private func best(in variants: [HLSVariant], target: HLSVariant?, name: String) -> HLSVariant? {
        if let exact = variants.first(where: { $0.name == name }) { return exact }
        guard let target = target else { return variants.first }
        if target.pixels > 0 {
            return variants.min { abs($0.pixels - target.pixels) < abs($1.pixels - target.pixels) }
        }
        return variants.min { abs($0.bandwidth - target.bandwidth) < abs($1.bandwidth - target.bandwidth) }
    }
}

// MARK: - Local proxy

private final class OnceBox {
    private let lock = NSLock()
    private var cont: CheckedContinuation<UInt16?, Never>?
    init(_ cont: CheckedContinuation<UInt16?, Never>) { self.cont = cont }
    func resume(_ value: UInt16?) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

/// A tiny HTTP server on 127.0.0.1 that sits between AVPlayer and Twitch.
/// It rewrites playlists so ad segments never reach the player.
final class AdFilterProxy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "adfilter.proxy")
    private var listener: NWListener?
    private var port: UInt16 = 0
    private let state: BackupState
    var onBlockingChange: (@Sendable (Bool) -> Void)?

    init(login: String) {
        state = BackupState(login: login)
    }

    /// Starts listening on a free local port. Returns false if it could not start.
    func start() async -> Bool {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let l = try? NWListener(using: params) else { return false }
        listener = l
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        let assigned: UInt16? = await withCheckedContinuation { (cont: CheckedContinuation<UInt16?, Never>) in
            let box = OnceBox(cont)
            l.stateUpdateHandler = { s in
                switch s {
                case .ready: box.resume(l.port?.rawValue)
                case .failed, .cancelled: box.resume(nil)
                default: break
                }
            }
            l.start(queue: queue)
        }
        guard let p = assigned else { return false }
        port = p
        return true
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: URLs

    private static func encode(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ s: String) -> URL? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let data = Data(base64Encoded: b), let str = String(data: data, encoding: .utf8) else { return nil }
        return URL(string: str)
    }

    func masterURL(for master: URL) -> URL {
        URL(string: "http://127.0.0.1:\(port)/master?u=\(Self.encode(master.absoluteString))")!
    }

    func mediaURL(for media: URL, name: String) -> URL {
        let n = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return URL(string: "http://127.0.0.1:\(port)/media?u=\(Self.encode(media.absoluteString))&n=\(n)")!
    }

    // MARK: Server

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            var buf = buffer
            if let data = data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
                Task { await self.respond(to: head, on: conn) }
            } else if isComplete || error != nil || buf.count > 32768 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func respond(to head: String, on conn: NWConnection) async {
        let first = head.components(separatedBy: "\r\n").first ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2,
              let comps = URLComponents(string: "http://127.0.0.1" + String(parts[1])) else {
            send(conn, status: 400, body: "")
            return
        }
        var items: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            if let v = item.value { items[item.name] = v }
        }
        guard let enc = items["u"], let upstream = Self.decode(enc) else {
            send(conn, status: 400, body: "")
            return
        }
        do {
            switch comps.path {
            case "/master":
                send(conn, status: 200, body: try await masterPlaylist(upstream))
            case "/media":
                send(conn, status: 200, body: try await mediaPlaylist(upstream, name: items["n"] ?? ""))
            default:
                send(conn, status: 404, body: "")
            }
        } catch {
            send(conn, status: 502, body: "")
        }
    }

    private func send(_ conn: NWConnection, status: Int, body: String) {
        let bodyData = Data(body.utf8)
        let reason = status == 200 ? "OK" : "Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(bodyData.count)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(bodyData)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: Playlists

    static func fetchText(_ url: URL) async throws -> String {
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { throw URLError(.badServerResponse) }
        return text
    }

    private func masterPlaylist(_ upstream: URL) async throws -> String {
        let text = try await Self.fetchText(upstream)
        let variants = HLS.parseVariants(text)
        await state.setPrimary(variants)
        var out: [String] = []
        for line in HLS.lines(text) {
            if line.hasPrefix("http"), let u = URL(string: line) {
                let name = variants.first(where: { $0.url == u })?.name ?? ""
                out.append(mediaURL(for: u, name: name).absoluteString)
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// TEMP diagnostics: pretend every primary playlist has ads.
    nonisolated(unsafe) static var debugForceAds = false

    private func mediaPlaylist(_ upstream: URL, name: String) async throws -> String {
        let text = try await Self.fetchText(upstream)
        let key = name.isEmpty ? upstream.path : name
        let hasAds = text.contains("stitched") || Self.debugForceAds
        guard hasAds else {
            await report(false)
            return await state.stitch(text, key: key, source: "primary", adsPresent: false)
        }
        await report(true)
        if let clean = await state.cleanPlaylist(matching: name) {
            return await state.stitch(clean.text, key: key, source: clean.source, adsPresent: false)
        }
        // No ad-free backup right now: keep Twitch's stream with the ad segments cut out.
        return await state.stitch(text, key: key, source: "primary", adsPresent: !Self.debugForceAds)
    }

    private func report(_ blocking: Bool) async {
        if await state.setBlocking(blocking) {
            onBlockingChange?(blocking)
        }
    }
}

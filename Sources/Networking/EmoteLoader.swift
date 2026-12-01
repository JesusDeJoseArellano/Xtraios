import UIKit
import ImageIO

@MainActor
final class EmoteStats: ObservableObject {
    static let shared = EmoteStats()
    @Published var ok = 0
    @Published var failed = 0
    @Published var lastError = ""
}

/// Downloads and decodes emote images (including animated WebP/GIF) once, and shares them
/// with every chat row that shows the same emote.
actor EmoteLoader {
    static let shared = EmoteLoader()

    /// NSCache is thread-safe, so views can read it synchronously while being built.
    private static let cache: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.totalCostLimit = 96 * 1024 * 1024   // decoded bytes
        return c
    }()

    private var inFlight: [URL: Task<UIImage?, Never>] = [:]

    /// Instant, no network. Lets a row that scrolls back into view show its emotes immediately.
    static func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func load(_ url: URL) async -> UIImage? {
        if let hit = Self.cached(url) { return hit }
        // The same emote spammed in 30 messages is downloaded once.
        if let running = inFlight[url] { return await running.value }
        // Detached: a row scrolling away must not cancel a download other rows are waiting for.
        let task = Task.detached(priority: .utility) { await Self.fetch(url) }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        return image
    }

    // MARK: - Download

    /// Original format first (keeps animation), then static fallbacks.
    private static func candidates(for url: URL) -> [URL] {
        let s = url.absoluteString
        guard s.hasSuffix(".webp") else { return [url] }
        let base = String(s.dropLast(5))
        return [url] + [base + ".gif", base + ".png"].compactMap { URL(string: $0) }
    }

    private static func fetch(_ url: URL) async -> UIImage? {
        var lastProblem = ""
        for candidate in candidates(for: url) {
            var request = URLRequest(url: candidate)
            request.timeoutInterval = 15
            request.setValue("XtraiOS/0.1", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else { lastProblem = "HTTP \(code) \(candidate.lastPathComponent)"; continue }
                guard let decoded = decode(data) else { lastProblem = "decode \(candidate.lastPathComponent)"; continue }
                cache.setObject(decoded.image, forKey: url as NSURL, cost: decoded.cost)
                await MainActor.run { EmoteStats.shared.ok += 1 }
                return decoded.image
            } catch {
                lastProblem = (error as NSError).localizedDescription
            }
        }
        let problem = lastProblem
        await MainActor.run {
            EmoteStats.shared.failed += 1
            EmoteStats.shared.lastError = problem
        }
        return nil
    }

    // MARK: - Decode

    private static func decode(_ data: Data) -> (image: UIImage, cost: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)

        if count <= 1 {
            guard let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return (UIImage(cgImage: cg), cg.bytesPerRow * cg.height)
        }

        // Very long animations: keep every Nth frame (adding up the skipped delays) instead of
        // cutting the animation off part way through.
        let step = max(1, Int((Double(count) / 120).rounded(.up)))
        var frames: [(image: UIImage, delay: Int)] = []   // delay in centiseconds
        var cost = 0
        var i = 0
        while i < count {
            var delay = 0
            for j in i..<min(i + step, count) { delay += delayCS(source, j) }
            if let cg = CGImageSourceCreateImageAtIndex(source, i, nil) {
                frames.append((UIImage(cgImage: cg), delay))
                cost += cg.bytesPerRow * cg.height
            }
            i += step
        }
        guard let first = frames.first else { return nil }
        if frames.count == 1 { return (first.image, cost) }

        // UIImage.animatedImage shows every frame for the same time. Emotes often mix frame
        // lengths, so lay the frames on a common time grid by repeating the longer ones.
        // (Repeats reuse the same UIImage, so they cost no extra memory.)
        let unit = frames.map(\.delay).reduce(0, gcd)
        let total = frames.map(\.delay).reduce(0, +)
        var timeline: [UIImage] = []
        if unit > 0, total / unit <= 600 {
            for f in frames { timeline.append(contentsOf: repeatElement(f.image, count: f.delay / unit)) }
        } else {
            timeline = frames.map(\.image)
        }
        guard let animated = UIImage.animatedImage(with: timeline, duration: Double(total) / 100) else { return nil }
        return (animated, cost)
    }

    /// Frame delay in centiseconds, using the same rules as browsers.
    private static func delayCS(_ source: CGImageSource, _ index: Int) -> Int {
        var seconds = 0.1
        if let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] {
            for dictKey in [kCGImagePropertyWebPDictionary, kCGImagePropertyGIFDictionary] {
                guard let dict = props[dictKey] as? [CFString: Any] else { continue }
                let unclamped = dict[kCGImagePropertyWebPUnclampedDelayTime] ?? dict[kCGImagePropertyGIFUnclampedDelayTime]
                let clamped = dict[kCGImagePropertyWebPDelayTime] ?? dict[kCGImagePropertyGIFDelayTime]
                if let d = (unclamped as? Double) ?? (clamped as? Double) { seconds = d }
                break
            }
        }
        // Delays of 0–10 ms mean "as fast as possible" in old GIFs; browsers play them at 100 ms.
        if seconds <= 0.01 { seconds = 0.1 }
        return max(1, Int((seconds * 100).rounded()))
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
}

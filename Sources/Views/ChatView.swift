import SwiftUI
import ImageIO

/// Wraps its children left-to-right and onto new lines, like inline text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x - spacing)
        }
        return CGSize(width: usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

@MainActor
final class EmoteStats: ObservableObject {
    static let shared = EmoteStats()
    @Published var ok = 0
    @Published var failed = 0
    @Published var lastError = ""
}

/// Downloads emote images and decodes them, including animated WebP/GIF.
enum EmoteLoader {
    private static let cache = NSCache<NSURL, UIImage>()

    /// Original format first (keeps animation), then static fallbacks.
    private static func candidates(for url: URL) -> [URL] {
        let s = url.absoluteString
        guard s.hasSuffix(".webp") else { return [url] }
        let base = String(s.dropLast(5))
        return [url] + [base + ".png", base + ".gif"].compactMap { URL(string: $0) }
    }

    static func load(_ url: URL) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        var lastProblem = ""
        for candidate in candidates(for: url) {
            var request = URLRequest(url: candidate)
            request.timeoutInterval = 10
            request.setValue("XtraiOS/0.1", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else { lastProblem = "HTTP \(code) \(candidate.lastPathComponent)"; continue }
                guard let image = decode(data) else { lastProblem = "decode \(candidate.lastPathComponent)"; continue }
                cache.setObject(image, forKey: url as NSURL)
                await MainActor.run { EmoteStats.shared.ok += 1 }
                return image
            } catch {
                if (error as? URLError)?.code == .cancelled { return nil }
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

    private static func decode(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data) }
        let count = CGImageSourceGetCount(source)
        if count <= 1 { return UIImage(data: data) }
        var frames: [UIImage] = []
        var total = 0.0
        for i in 0..<min(count, 80) {
            guard let cg = CGImageSourceCreateImageAtIndex(source, i, nil) else { continue }
            frames.append(UIImage(cgImage: cg))
            total += frameDelay(source, i)
        }
        if frames.count <= 1 { return frames.first ?? UIImage(data: data) }
        return UIImage.animatedImage(with: frames, duration: max(total, 0.1))
    }

    private static func frameDelay(_ source: CGImageSource, _ index: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else { return 0.1 }
        for dictKey in [kCGImagePropertyWebPDictionary, kCGImagePropertyGIFDictionary] {
            guard let dict = props[dictKey] as? [CFString: Any] else { continue }
            let unclamped = dict[kCGImagePropertyWebPUnclampedDelayTime] ?? dict[kCGImagePropertyGIFUnclampedDelayTime]
            let clamped = dict[kCGImagePropertyWebPDelayTime] ?? dict[kCGImagePropertyGIFDelayTime]
            if let d = (unclamped as? Double) ?? (clamped as? Double), d > 0 { return max(d, 0.02) }
        }
        return 0.1
    }
}

struct AnimatedImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = .scaleAspectFit
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        if view.image !== image { view.image = image }
    }
}

struct EmoteImage: View {
    let url: URL
    let name: String
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image = image {
                let ratio = image.size.height > 0 ? image.size.width / image.size.height : 1
                AnimatedImageView(image: image)
                    .frame(width: 22 * min(max(ratio, 0.5), 4), height: 22)
            } else if failed {
                Text(name).font(.footnote).foregroundColor(.orange)
            } else {
                Color.clear.frame(width: 22, height: 22)
            }
        }
        .task(id: url) {
            if let loaded = await EmoteLoader.load(url) {
                image = loaded
            } else if !Task.isCancelled {
                failed = true
            }
        }
    }
}

struct ChatRow: View {
    let message: ChatMessage

    var body: some View {
        FlowLayout(spacing: 4) {
            Text(message.author + ":")
                .font(.footnote.bold())
                .foregroundColor(message.color)
            ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .word(let word):
                    Text(word)
                        .font(.footnote)
                        .italic(message.isAction)
                case .emote(let url, let name):
                    EmoteImage(url: url, name: name)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChatView: View {
    @ObservedObject var chat: ChatClient
    var overlay = false   // true: transparent, for drawing on top of the video
    @ObservedObject private var stats = EmoteStats.shared

    var body: some View {
        VStack(spacing: 0) {
            if !overlay {
                Text("build 5 · emotes \(chat.emoteCount) (\(chat.emoteSummary)) · images ok \(stats.ok) failed \(stats.failed) \(stats.lastError)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(chat.messages) { message in
                            ChatRow(message: message).id(message.id)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .onChange(of: chat.messages.last?.id) { lastId in
                    if let lastId = lastId {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
            .overlay {
                if chat.messages.isEmpty {
                    Text(chat.status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

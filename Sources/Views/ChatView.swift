import SwiftUI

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

enum EmoteLoader {
    private static let cache = NSCache<NSURL, UIImage>()

    /// PNG first (always decodes), then the original, then GIF.
    private static func candidates(for url: URL) -> [URL] {
        let s = url.absoluteString
        guard s.hasSuffix(".webp") else { return [url] }
        let base = String(s.dropLast(5))
        return [base + ".png", s, base + ".gif"].compactMap { URL(string: $0) }
    }

    static func load(_ url: URL) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        for candidate in candidates(for: url) {
            var request = URLRequest(url: candidate)
            request.timeoutInterval = 8
            request.setValue("XtraiOS/0.1", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = UIImage(data: data) else { continue }
            cache.setObject(image, forKey: url as NSURL)
            return image
        }
        return nil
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
                Image(uiImage: image)
                    .resizable()
                    .frame(width: 22 * ratio, height: 22)
            } else if failed {
                Text(name).font(.footnote).foregroundColor(.orange)
            } else {
                Color.clear.frame(width: 22, height: 22)
            }
        }
        .task(id: url) {
            if let loaded = await EmoteLoader.load(url) {
                image = loaded
            } else {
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

    var body: some View {
        VStack(spacing: 0) {
            Text("build 3 · emotes loaded: \(chat.emoteCount) · KEKW: \(chat.hasKEKW ? "yes" : "no")")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)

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

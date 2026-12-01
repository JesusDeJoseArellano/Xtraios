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

struct EmoteImage: View {
    let url: URL
    let name: String
    @State private var attempt = 0

    /// The same emote in other image formats, tried in order if one fails to load.
    private var candidates: [URL] {
        let s = url.absoluteString
        guard s.hasSuffix(".webp") else { return [url] }
        let base = String(s.dropLast(5))
        return [url] + [base + ".png", base + ".gif", base].compactMap { URL(string: $0) }
    }

    var body: some View {
        let options = candidates
        let index = min(attempt, options.count - 1)
        AsyncImage(url: options[index]) { phase in
            if let image = phase.image {
                image.resizable().scaledToFit().frame(height: 22)
            } else if phase.error != nil {
                if index < options.count - 1 {
                    Color.clear
                        .frame(width: 22, height: 22)
                        .onAppear { attempt += 1 }
                } else {
                    // Every format failed: show the emote's name (orange = image failed).
                    Text(name).font(.footnote).foregroundColor(.orange)
                }
            } else {
                Color.clear.frame(width: 22, height: 22)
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
            Text("BTTV/FFZ/7TV emotes loaded: \(chat.emoteCount)")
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

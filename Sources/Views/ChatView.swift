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

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(height: 22)
        .frame(minWidth: 22)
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
                case .emote(let url, _):
                    EmoteImage(url: url)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChatView: View {
    @ObservedObject var chat: ChatClient

    var body: some View {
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

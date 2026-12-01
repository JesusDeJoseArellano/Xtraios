import SwiftUI

/// Lays out children left-to-right and wraps onto new lines like inline text.
/// Items in a row are centered vertically, so emotes line up with the words beside them.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 2

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = makeRows(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in makeRows(maxWidth: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private func makeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (i, subview) in subviews.enumerated() {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > maxWidth {
                // A link or long word wider than the chat: let it wrap inside itself.
                size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            }
            if !row.items.isEmpty && row.width + spacing + size.width > maxWidth {
                rows.append(row)
                row = Row()
            }
            row.width += (row.items.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.items.append((i, size))
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

/// SwiftUI's Image can't play animated images; UIImageView can.
struct AnimatedImageView: UIViewRepresentable {
    let image: UIImage
    var animated = true

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = .scaleAspectFit
        // Let SwiftUI's .frame decide the size, not the image's pixel size.
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            v.setContentHuggingPriority(.defaultLow, for: axis)
            v.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        return v
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        let target = animated ? image : (image.images?.first ?? image)
        if view.image !== target { view.image = target }
    }
}

/// One emote, plus any zero-width emotes stacked on top of it.
struct EmoteImage: View {
    let emote: ChatEmote
    let height: CGFloat

    var body: some View {
        EmoteLayer(name: emote.name, url: emote.url, aspect: emote.aspect, height: height)
            .overlay {
                ForEach(Array(emote.overlays.enumerated()), id: \.offset) { _, o in
                    EmoteLayer(name: o.name, url: o.url, aspect: o.aspect, height: height)
                        .fixedSize()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(([emote.name] + emote.overlays.map(\.name)).joined(separator: " "))
    }
}

private struct EmoteLayer: View {
    let name: String
    let url: URL
    let aspect: CGFloat?
    let height: CGFloat
    @State private var image: UIImage?
    @State private var failed = false
    @AppStorage("chat.animatedEmotes") private var animatedEmotes = true

    init(name: String, url: URL, aspect: CGFloat?, height: CGFloat) {
        self.name = name
        self.url = url
        self.aspect = aspect
        self.height = height
        // Already downloaded? Show it in the very first frame: no blank flash, no row resize.
        _image = State(initialValue: EmoteLoader.cached(url))
    }

    private var width: CGFloat {
        let ratio = image.map { $0.size.height > 0 ? $0.size.width / $0.size.height : 1 } ?? aspect ?? 1
        return height * min(max(ratio, 0.25), 6)
    }

    var body: some View {
        Group {
            if let image {
                AnimatedImageView(image: image, animated: animatedEmotes)
                    .frame(width: width, height: height)
            } else if failed {
                Text(name).font(.footnote).foregroundColor(.orange)
            } else {
                // Reserve the emote's real size so the line doesn't jump when it loads.
                Color.clear.frame(width: width, height: height)
            }
        }
        .task(id: url) {
            guard image == nil else { return }
            if let loaded = await EmoteLoader.shared.load(url) {
                image = loaded
            } else if !Task.isCancelled {
                failed = true
            }
        }
    }
}

struct ChatRow: View {
    let message: ChatMessage
    /// Emotes follow the user's text size setting.
    @ScaledMetric(relativeTo: .footnote) private var emoteHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .footnote) private var badgeSize: CGFloat = 16
    @AppStorage("chat.timestamps") private var timestamps = false

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let name = message.replyName {
                Label {
                    Text("@\(name): \(message.replyBody ?? "")").lineLimit(1)
                } icon: {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            row
        }
        .padding(.vertical, message.mentionsMe ? 3 : 0)
        .padding(.horizontal, message.mentionsMe ? 4 : 0)
        .background(message.mentionsMe ? Color.red.opacity(0.22) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private var row: some View {
        FlowLayout(spacing: 4) {
            if timestamps {
                Text(Self.timeFormat.string(from: message.sentAt ?? message.receivedAt))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(message.badges.enumerated()), id: \.offset) { _, url in
                RemoteImage(url: url, contentMode: .fit)
                    .frame(width: badgeSize, height: badgeSize)
            }
            Text(message.author + ":")
                .font(.footnote.bold())
                .foregroundColor(message.color)
            ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .word(let word):
                    Text(word)
                        .font(.footnote)
                        .italic(message.isAction)
                case .emote(let emote):
                    EmoteImage(emote: emote, height: emoteHeight)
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
    @AppStorage("chat.statusLine") private var statusLine = true
    /// Login of the user whose card is open.
    @State private var cardLogin: String?
    @State private var draft = ""
    @State private var replyingTo: ChatMessage?
    @State private var showEmotes = false

    var body: some View {
        VStack(spacing: 0) {
            if !overlay && statusLine {
                Text("build 11 · sync \(chat.syncDelay.map { String(format: "%.1fs", $0) } ?? "off") · emotes \(chat.emoteCount) (\(chat.emoteSummary)) · images ok \(stats.ok) failed \(stats.failed) \(stats.lastError)")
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
                            ChatRow(message: message)
                                .id(message.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    guard !overlay, !message.login.isEmpty else { return }
                                    withAnimation(.easeOut(duration: 0.2)) { cardLogin = message.login }
                                }
                                .contextMenu {
                                    if !overlay {
                                        if chat.canSend, message.twitchId != nil {
                                            Button { replyingTo = message } label: {
                                                Label("Reply", systemImage: "arrowshape.turn.up.left")
                                            }
                                        }
                                        Button { UIPasteboard.general.string = message.text } label: {
                                            Label("Copy message", systemImage: "doc.on.doc")
                                        }
                                        if !message.login.isEmpty {
                                            Button(role: .destructive) {
                                                ChatFilters.blockedUsers.append(message.login)
                                            } label: {
                                                Label("Hide messages from \(message.author)", systemImage: "hand.raised")
                                            }
                                        }
                                    }
                                }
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
            .safeAreaInset(edge: .bottom) {
                if !overlay && chat.canSend {
                    VStack(spacing: 4) {
                    if let parent = replyingTo {
                        HStack {
                            Text("Replying to @\(parent.author)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button { replyingTo = nil } label: { Image(systemName: "xmark.circle.fill") }
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 8) {
                        Button { showEmotes = true } label: { Image(systemName: "face.smiling") }
                        TextField("Send a message", text: $draft)
                            .textFieldStyle(.roundedBorder)
                            .submitLabel(.send)
                            .onSubmit(sendDraft)
                        Button(action: sendDraft) {
                            Image(systemName: "paperplane.fill")
                        }
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.bar)
                }
            }
            .overlay(alignment: .bottom) {
                if let login = cardLogin {
                    UserCard(chat: chat, login: login) {
                        withAnimation(.easeOut(duration: 0.2)) { cardLogin = nil }
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .sheet(isPresented: $showEmotes) {
            EmotePicker(chat: chat) { name in
                draft += (draft.isEmpty || draft.hasSuffix(" ") ? "" : " ") + name + " "
                RecentEmotes.use(name)
            }
        }
    }
}

/// Grid of emotes to insert into a chat message.
struct EmotePicker: View {
    @ObservedObject var chat: ChatClient
    let onPick: (String) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let all = chat.pickerEmotes()
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    section("Recent", all.recent)
                    section("Twitch (seen in this chat)", all.twitch)
                    section("7TV · BTTV · FFZ", all.thirdParty)
                }
                .padding(12)
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("Emotes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private func section(_ title: String, _ emotes: [ChatEmote]) -> some View {
        let shown = search.isEmpty ? emotes : emotes.filter { $0.name.localizedCaseInsensitiveContains(search) }
        if !shown.isEmpty {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 8) {
                ForEach(shown, id: \.name) { emote in
                    Button { onPick(emote.name) } label: {
                        EmoteImage(emote: emote, height: 32)
                            .frame(width: 44, height: 40)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

extension ChatView {
    private func sendDraft() {
        chat.sendMessage(draft, replyTo: replyingTo)
        draft = ""
        replyingTo = nil
    }
}

/// A chat user's profile and what they said in this chat. Drawn inside the chat (not a sheet)
/// so "View channel" can push onto the player's navigation stack.
struct UserCard: View {
    @ObservedObject var chat: ChatClient
    let login: String
    let close: () -> Void
    @State private var detail: ChannelDetail?

    var body: some View {
        let said = chat.messages(from: login)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Avatar(url: detail?.avatarURL, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(detail?.displayName ?? said.last?.author ?? login).font(.headline)
                    if detail?.stream != nil {
                        Text("Live now").font(.caption).foregroundColor(.red)
                    }
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                NavigationLink(value: ChannelRef(login: login)) {
                    Label("View channel", systemImage: "person.crop.square")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                FollowButton(login: login, displayName: detail?.displayName ?? login, avatarURL: detail?.avatarURL)
            }
            Divider()
            Text(said.isEmpty ? "No messages yet" : "\(said.count) message\(said.count == 1 ? "" : "s") here")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(said.suffix(100)) { ChatRow(message: $0) }
                }
            }
            .frame(maxHeight: 200)
        }
        .padding(14)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 8)
        .padding(8)
        .task(id: login) { detail = try? await TwitchAPI.shared.channel(login: login) }
    }
}

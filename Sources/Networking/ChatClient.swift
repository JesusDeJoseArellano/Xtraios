import Foundation
import SwiftUI

enum ChatPart: Hashable {
    case word(String)
    case emote(ChatEmote)
}

struct ChatEmote: Hashable {
    let name: String
    let url: URL
    /// width / height if known up front; otherwise taken from the image once it loads.
    let aspect: CGFloat?
    /// Zero-width emotes stacked on top of this one.
    var overlays: [ChatEmote] = []
}

struct ChatMessage: Identifiable {
    let id = UUID()
    let author: String
    let color: Color
    let parts: [ChatPart]
    let isAction: Bool
    /// When Twitch received the message (tmi-sent-ts). Used to line chat up with the video.
    var sentAt: Date? = nil
    /// When this app received it, so nothing is held forever if clocks disagree.
    var receivedAt = Date()
    /// Twitch's message id (IRC "id" tag).
    var twitchId: String? = nil
    /// The sender's login (lowercase), for their user card.
    var login: String = ""
    var badges: [URL] = []
    /// Mentions you (your login or a name set in Chat Settings).
    var mentionsMe = false
    /// The message this one replies to.
    var replyName: String? = nil
    var replyBody: String? = nil
    /// Plain text, for word filters and copying.
    var text: String = ""
}

/// Blocked users and words (Chat Settings → Filters).
enum ChatFilters {
    static var blockedUsers: [String] {
        get { UserDefaults.standard.stringArray(forKey: "chat.blockedUsers") ?? [] }
        set { UserDefaults.standard.set(Array(Set(newValue.map { $0.lowercased() })).sorted(), forKey: "chat.blockedUsers") }
    }

    static var blockedWords: [String] {
        (UserDefaults.standard.string(forKey: "chat.blockedWords") ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    static func hides(_ m: ChatMessage) -> Bool {
        if blockedUsers.contains(m.login) { return true }
        let text = m.text.lowercased()
        return blockedWords.contains { text.contains($0) }
    }
}

/// Emotes you used recently (for the emote picker).
enum RecentEmotes {
    private static let key = "chat.recentEmotes"
    static var names: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func use(_ name: String) {
        var list = names.filter { $0 != name }
        list.insert(name, at: 0)
        UserDefaults.standard.set(Array(list.prefix(40)), forKey: key)
    }
}

extension Color {
    init?(hex: String) {
        var h = hex
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255
        )
    }
}

/// Read-only anonymous Twitch chat over IRC-on-WebSocket.
@MainActor
final class ChatClient: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var status = "Connecting to chat…"
    @Published private(set) var emoteCount = 0
    @Published private(set) var emoteSummary = ""
    /// How far chat is being held back to match the video, in seconds (nil = not syncing).
    @Published private(set) var syncDelay: Double?
    /// Logged in and connected as yourself, so messages can be sent.
    @Published private(set) var canSend = false
    /// Login and token for an authenticated connection (nil = anonymous, read-only).
    private var credentials: (login: String, token: String)?

    /// Returns the broadcast time of the frame on screen (AVPlayerItem.currentDate(), from the
    /// stream's #EXT-X-PROGRAM-DATE-TIME tags). When set, each message is shown only once the
    /// video reaches the moment it was sent, so chat matches what you're watching.
    var videoClock: (() -> Date?)?
    /// Safety net: never hold a message longer than this (e.g. video paused or clocks disagree).
    private let maxHold: TimeInterval = 90
    private var connectedAt = Date()

    private var loadTask: Task<Void, Never>?
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var buffer: [ChatMessage] = []
    /// Message ids already shown from history, so the live copy isn't shown twice.
    private var historyIds: Set<String> = []
    private var thirdParty: [String: EmoteInfo] = [:]
    private var badgeMap: [String: URL] = [:]
    /// Twitch emotes that appeared in this chat (name → image), for the emote picker.
    private var seenTwitchEmotes: [String: URL] = [:]
    /// Everything shown in this session (longer than `messages`), for user cards.
    private var log: [ChatMessage] = []
    private let maxLog = 2000
    var hasKEKW: Bool { thirdParty["KEKW"] != nil }
    private var channel = ""
    private var stopped = true
    private let maxMessages = 150

    /// Zero-width / tag characters that render as nothing.
    private static let invisible: Set<UInt32> = [0xE0000, 0x034F, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0x00AD]

    private static let fallbackColors: [Color] = [
        .red, .orange, .green, .blue, .purple, .pink, .teal, .mint, .indigo, .cyan
    ]

    func connect(login: String, userId: String?) {
        stop()
        stopped = false
        connectedAt = Date()
        channel = login.lowercased()
        messages = []
        emoteCount = 0
        status = "Loading emotes…"

        // Load emotes and recent chat history at the same time; emotes first so even the
        // first messages show them.
        let login = channel
        loadTask = Task { [weak self] in
            async let history = Self.recentMessages(login)
            async let badges = BadgeService.shared.badges(channelLogin: login)
            let map = await EmoteService.shared.emotes(channelId: userId)
            let badgeMap = await badges
            guard let self = self, !Task.isCancelled, !self.stopped else { return }
            self.thirdParty = map
            self.badgeMap = badgeMap
            self.emoteCount = map.count
            self.emoteSummary = await EmoteService.shared.summary
            self.status = "Connecting to chat…"
            if let token = await AuthStore.shared.validToken(), let me = AuthStore.shared.login {
                self.credentials = (me.lowercased(), token)
            }
            self.open()

            // Live chat is held back to match the video (~15–20 s behind live), so without
            // history the chat would sit empty that long after joining.
            let lines = await history
            guard !Task.isCancelled, !self.stopped else { return }
            var old: [ChatMessage] = []
            for line in lines {
                if let m = self.message(fromPrivmsg: line) {
                    if let id = m.twitchId { self.historyIds.insert(id) }
                    if !ChatFilters.hides(m) { old.append(m) }
                }
            }
            // Anything live that already arrived and is also in the history: keep one copy.
            self.buffer.removeAll { m in m.twitchId.map { self.historyIds.contains($0) } ?? false }
            self.buffer.insert(contentsOf: old, at: 0)

            self.flushTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    self?.flush()
                }
            }
        }
    }

    func stop() {
        stopped = true
        canSend = false
        credentials = nil
        loadTask?.cancel()
        receiveTask?.cancel()
        flushTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        loadTask = nil
        receiveTask = nil
        flushTask = nil
        buffer.removeAll()
        historyIds.removeAll()
    }

    /// The channel's last messages from recent-messages.robotty.de (the service Chatterino uses),
    /// as raw IRC lines. Empty if it's unreachable.
    private static func recentMessages(_ login: String) async -> [String] {
        guard let url = URL(string: "https://recent-messages.robotty.de/api/v2/recent-messages/\(login)?limit=100") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("XtraiOS/0.1", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let lines = obj["messages"] as? [String] else { return [] }
        return lines.filter { $0.contains(" PRIVMSG #") }
    }

    // MARK: - VOD replay

    /// Comments fetched but not shown yet, with their position in the video (seconds).
    private var replayPending: [(offset: Double, message: ChatMessage)] = []
    private var replayCursor: String?
    private var replayHasNext = false
    /// Position of the last comment fetched so far.
    private var replayFetchedUntil: Double = 0
    /// Ids of comments already queued, since pages can overlap.
    private var replayIds: Set<String> = []

    /// Replays a VOD's chat in step with the video. `position` returns the current playback
    /// position in seconds (nil while there is no video). Seeking is detected from jumps in it.
    func replay(videoId: String, position: @escaping () -> Double?) {
        stop()
        stopped = false
        messages = []
        syncDelay = nil
        emoteCount = 0
        status = "Loading emotes…"

        loadTask = Task { [weak self] in
            let owner = await TwitchAPI.shared.videoOwner(id: videoId)
            async let badges = BadgeService.shared.badges(channelLogin: owner.login)
            let map = await EmoteService.shared.emotes(channelId: owner.id)
            let badgeMap = await badges
            guard let self = self, !Task.isCancelled, !self.stopped else { return }
            self.thirdParty = map
            self.badgeMap = badgeMap
            self.emoteCount = map.count
            self.emoteSummary = await EmoteService.shared.summary
            self.status = "Loading chat replay…"

            var last: Double?
            while !Task.isCancelled, !self.stopped {
                if let now = position() {
                    // First run, a seek backwards, or a jump forward past normal playback.
                    if last == nil || now < last! - 2 || now > last! + 20 {
                        await self.reloadReplay(videoId: videoId, at: now)
                    }
                    last = now
                    self.releaseReplay(upTo: now)
                    // Keep about a minute of chat fetched ahead of the video.
                    if self.replayHasNext, self.replayFetchedUntil - now < 60 {
                        await self.fetchReplayPage(videoId: videoId, offset: nil)
                    }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func reloadReplay(videoId: String, at seconds: Double) async {
        messages = []
        replayPending = []
        replayIds = []
        replayCursor = nil
        replayHasNext = false
        replayFetchedUntil = seconds
        // Start a little earlier so the chat isn't empty right after a seek.
        await fetchReplayPage(videoId: videoId, offset: Int(max(0, seconds - 30)))
    }

    private func fetchReplayPage(videoId: String, offset: Int?) async {
        do {
            let page = try await TwitchAPI.shared.videoComments(
                videoId: videoId, offset: offset, cursor: offset == nil ? replayCursor : nil)
            guard !stopped else { return }
            for node in page.comments {
                guard let item = replayMessage(from: node), !ChatFilters.hides(item.message) else { continue }
                if let id = item.message.twitchId {
                    guard replayIds.insert(id).inserted else { continue }
                }
                replayPending.append(item)
                replayFetchedUntil = max(replayFetchedUntil, item.offset)
            }
            replayCursor = page.cursor
            replayHasNext = page.hasNextPage && page.cursor != nil
            if messages.isEmpty && replayPending.isEmpty {
                status = page.hasNextPage ? "Waiting for messages…" : "No chat messages here."
            }
        } catch {
            replayHasNext = false
            if messages.isEmpty { status = "Chat replay unavailable: \(error.localizedDescription)" }
        }
    }

    private func releaseReplay(upTo seconds: Double) {
        let ready = replayPending.prefix { $0.offset <= seconds }.count
        guard ready > 0 else { return }
        show(replayPending.prefix(ready).map(\.message))
        replayPending.removeFirst(ready)
        if messages.count > maxMessages {
            messages.removeFirst(messages.count - maxMessages)
        }
    }

    private func replayMessage(from node: [String: Any]) -> (offset: Double, message: ChatMessage)? {
        guard let offset = (node["contentOffsetSeconds"] as? NSNumber)?.doubleValue,
              let msg = node["message"] as? [String: Any] else { return nil }
        let commenter = node["commenter"] as? [String: Any]
        let author = (commenter?["displayName"] as? String)
            ?? (commenter?["login"] as? String) ?? "unknown"

        let color: Color
        if let hex = msg["userColor"] as? String, let c = Color(hex: hex) {
            color = c
        } else {
            color = Self.fallbackColors[abs(author.hashValue) % Self.fallbackColors.count]
        }

        let badgeKeys = (msg["userBadges"] as? [[String: Any]] ?? []).compactMap { b -> String? in
            guard let set = b["setID"] as? String, let v = b["version"] as? String else { return nil }
            return "\(set)/\(v)"
        }
        var text = ""
        var parts: [ChatPart] = []
        for fragment in msg["fragments"] as? [[String: Any]] ?? [] {
            let fragmentText = fragment["text"] as? String ?? ""
            text += fragmentText
            if let emote = fragment["emote"] as? [String: Any],
               let id = emote["emoteID"] as? String,
               let url = URL(string: "https://static-cdn.jtvnw.net/emoticons/v2/\(id)/default/dark/2.0") {
                parts.append(.emote(ChatEmote(name: fragmentText, url: url, aspect: 1)))
                seenTwitchEmotes[fragmentText] = url
            } else {
                appendWords(fragmentText, to: &parts)
            }
        }

        let sentAt = (node["createdAt"] as? String).flatMap { PlaylistStitcher.date($0) }
        return (offset, ChatMessage(author: author, color: color, parts: parts, isAction: false,
                                    sentAt: sentAt, twitchId: node["id"] as? String,
                                    login: (commenter?["login"] as? String ?? author).lowercased(),
                                    badges: badgeURLs(badgeKeys),
                                    mentionsMe: Self.isMention(text), text: text))
    }

    // MARK: - Shared

    private func show(_ new: [ChatMessage]) {
        messages.append(contentsOf: new)
        if messages.count > maxMessages {
            messages.removeFirst(messages.count - maxMessages)
        }
        log.append(contentsOf: new)
        if log.count > maxLog { log.removeFirst(log.count - maxLog) }
    }

    /// What this user said while you've been watching, oldest first.
    func messages(from login: String) -> [ChatMessage] {
        log.filter { $0.login == login }
    }

    private func badgeURLs(_ keys: [String]) -> [URL] {
        keys.compactMap { badgeMap[$0] }
    }

    /// Names that count as a mention: your login, plus any set in Chat Settings.
    static var mentionNames: [String] {
        var names = (UserDefaults.standard.string(forKey: "chat.mentionNames") ?? "")
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { $0.lowercased() }
        if let me = UserDefaults.standard.string(forKey: "auth.login"), !me.isEmpty {
            names.append(me.lowercased())
        }
        return names.filter { !$0.isEmpty }
    }

    static func isMention(_ text: String) -> Bool {
        let names = mentionNames
        guard !names.isEmpty else { return false }
        let words = text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
        return words.contains { names.contains(String($0)) }
    }

    // MARK: - Socket

    private func open() {
        guard let url = URL(string: "wss://irc-ws.chat.twitch.tv:443") else { return }
        let t = URLSession.shared.webSocketTask(with: url)
        task = t
        t.resume()
        send("CAP REQ :twitch.tv/tags twitch.tv/commands")
        if let credentials {
            send("PASS oauth:\(credentials.token)")
            send("NICK \(credentials.login)")
        } else {
            send("PASS SCHMOOPIIE")
            send("NICK justinfan\(Int.random(in: 10_000...99_999))")
        }
        send("JOIN #\(channel)")

        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self, let socket = self.task else { return }
                do {
                    let msg = try await socket.receive()
                    if case .string(let s) = msg { self.handle(s) }
                } catch {
                    if !self.stopped {
                        self.status = "Chat disconnected. Reconnecting…"
                        await self.reconnect()
                    }
                    return
                }
            }
        }
    }

    private func reconnect() async {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        if !stopped { open() }
    }

    private var myColor: Color = .accentColor

    /// Sends a chat message as the logged-in user. Twitch doesn't echo it back, so it is
    /// added to the list right away.
    func sendMessage(_ text: String, replyTo parent: ChatMessage? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, let me = credentials?.login, !trimmed.isEmpty else { return }
        let replyTag = parent?.twitchId.map { "@reply-parent-msg-id=\($0) " } ?? ""
        send("\(replyTag)PRIVMSG #\(channel) :\(trimmed)")
        var parts: [ChatPart] = []
        appendWords(trimmed, to: &parts)
        for word in trimmed.split(separator: " ") where thirdParty[String(word)] != nil || seenTwitchEmotes[String(word)] != nil {
            RecentEmotes.use(String(word))
        }
        show([ChatMessage(author: AuthStore.shared.login ?? me, color: myColor, parts: parts,
                          isAction: false, sentAt: Date(), login: me,
                          replyName: parent?.author, replyBody: parent?.text, text: trimmed)])
    }

    /// Emotes for the picker: recently used first, then Twitch emotes seen in this chat,
    /// then 7TV / BTTV / FFZ.
    func pickerEmotes() -> (recent: [ChatEmote], twitch: [ChatEmote], thirdParty: [ChatEmote]) {
        func emote(_ name: String) -> ChatEmote? {
            if let url = seenTwitchEmotes[name] { return ChatEmote(name: name, url: url, aspect: 1) }
            if let info = thirdParty[name], !info.hidden { return ChatEmote(name: name, url: info.url, aspect: info.aspect) }
            return nil
        }
        let recent = RecentEmotes.names.compactMap(emote)
        let twitch = seenTwitchEmotes.keys.sorted { $0.lowercased() < $1.lowercased() }.compactMap(emote)
        let other = thirdParty.filter { !$0.value.hidden && !$0.value.zeroWidth }
            .keys.sorted { $0.lowercased() < $1.lowercased() }.compactMap(emote)
        return (recent, twitch, other)
    }

    /// IRC tag values escape spaces and semicolons.
    private static func unescapeTag(_ v: String) -> String {
        v.replacingOccurrences(of: "\\s", with: " ")
            .replacingOccurrences(of: "\\:", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func tag(_ key: String, in line: String) -> String? {
        guard line.hasPrefix("@"), let end = line.firstIndex(of: " ") else { return nil }
        for pair in line[line.index(after: line.startIndex)..<end].split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == key { return String(kv[1]) }
        }
        return nil
    }

    private func send(_ text: String) {
        task?.send(.string(text)) { _ in }
    }

    private func flush() {
        guard !buffer.isEmpty else { return }
        let now = Date()
        let videoTime = videoClock?()
        if let videoTime { syncDelay = max(0, now.timeIntervalSince(videoTime)) } else { syncDelay = nil }
        // The video is still starting: wait briefly for it rather than racing ahead of it.
        // (If the stream never reports a time, chat falls back to showing messages right away.)
        if videoClock != nil, videoTime == nil, now.timeIntervalSince(connectedAt) < 15 { return }

        // Release messages, oldest first, once the video has reached the moment they were sent.
        var ready = 0
        for m in buffer {
            let reached = videoTime == nil || m.sentAt == nil || m.sentAt! <= videoTime!
            let heldTooLong = now.timeIntervalSince(m.receivedAt) > maxHold
            guard reached || heldTooLong else { break }
            ready += 1
        }
        guard ready > 0 else {
            if messages.isEmpty { status = "Syncing chat with the video…" }
            return
        }
        show(Array(buffer.prefix(ready)))
        buffer.removeFirst(ready)
        if messages.count > maxMessages {
            messages.removeFirst(messages.count - maxMessages)
        }
    }

    // MARK: - Parsing

    private func handle(_ payload: String) {
        // Twitch ends every IRC line with "\r\n". In Swift "\r\n" is ONE Character, so comparing
        // characters to "\r" or "\n" never matches: lines were never split, every message kept a
        // trailing "\r\n" on its last word (so that word never matched an emote and rendered as
        // two lines), and messages arriving together were merged. isNewline covers "\r\n".
        for raw in payload.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("PING") {
                send("PONG :tmi.twitch.tv")
            } else if line.contains(":tmi.twitch.tv NOTICE "),
                      line.contains("Login authentication failed") || line.contains("Improperly formatted auth") {
                // Bad or expired token: carry on read-only.
                credentials = nil
                canSend = false
                status = "Chat login failed; reading anonymously."
            } else if line.contains(":tmi.twitch.tv GLOBALUSERSTATE") {
                canSend = credentials != nil
            } else if line.contains(":tmi.twitch.tv USERSTATE "), let c = Self.tag("color", in: line).flatMap(Color.init(hex:)) {
                myColor = c
            } else if line.contains(" JOIN #") || line.contains(" ROOMSTATE ") {
                status = "Connected. Waiting for messages…"
            } else if line.contains(" PRIVMSG #"), let m = message(fromPrivmsg: line) {
                if let id = m.twitchId, historyIds.contains(id) { continue }
                if ChatFilters.hides(m) { continue }
                buffer.append(m)
            }
        }
    }

    private func message(fromPrivmsg raw: String) -> ChatMessage? {
        var line = Substring(raw)
        var tags: [String: String] = [:]

        if line.hasPrefix("@") {
            guard let sp = line.firstIndex(of: " ") else { return nil }
            let tagString = line[line.index(after: line.startIndex)..<sp]
            for pair in tagString.split(separator: ";") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if kv.count == 2 { tags[String(kv[0])] = String(kv[1]) }
            }
            line = line[line.index(after: sp)...]
        }

        guard line.hasPrefix(":"), let sp1 = line.firstIndex(of: " ") else { return nil }
        let prefix = line[line.index(after: line.startIndex)..<sp1]
        let rest = line[line.index(after: sp1)...]
        guard rest.hasPrefix("PRIVMSG"), let marker = rest.range(of: " :") else { return nil }

        var text = String(rest[marker.upperBound...])
        let nick = prefix.split(separator: "!").first.map(String.init) ?? ""

        var isAction = false
        if text.hasPrefix("\u{01}ACTION ") {
            text = String(text.dropFirst(8))
            if text.hasSuffix("\u{01}") { text.removeLast() }
            isAction = true
        }

        let display = (tags["display-name"] ?? "")
            .replacingOccurrences(of: "\\s", with: " ")
        let author = display.isEmpty ? nick : display

        let color: Color
        if let hex = tags["color"], let c = Color(hex: hex) {
            color = c
        } else {
            let idx = abs(author.hashValue) % Self.fallbackColors.count
            color = Self.fallbackColors[idx]
        }

        return ChatMessage(
            author: author,
            color: color,
            parts: buildParts(text: text, emoteTag: tags["emotes"] ?? ""),
            isAction: isAction,
            sentAt: Double(tags["tmi-sent-ts"] ?? "").map { Date(timeIntervalSince1970: $0 / 1000) },
            twitchId: tags["id"],
            login: nick.lowercased(),
            badges: badgeURLs((tags["badges"] ?? "").split(separator: ",").map(String.init)),
            mentionsMe: Self.isMention(text),
            replyName: tags["reply-parent-display-name"].map(Self.unescapeTag),
            replyBody: tags["reply-parent-msg-body"].map(Self.unescapeTag),
            text: text
        )
    }

    private func buildParts(text: String, emoteTag: String) -> [ChatPart] {
        // Twitch emote ranges are in unicode scalar offsets.
        var ranges: [(start: Int, end: Int, id: String)] = []
        if !emoteTag.isEmpty {
            for group in emoteTag.split(separator: "/") {
                let p = group.split(separator: ":")
                guard p.count == 2 else { continue }
                for r in p[1].split(separator: ",") {
                    let be = r.split(separator: "-")
                    if be.count == 2, let s = Int(be[0]), let e = Int(be[1]) {
                        ranges.append((s, e, String(p[0])))
                    }
                }
            }
            ranges.sort { $0.start < $1.start }
        }

        let scalars = Array(text.unicodeScalars)
        func slice(_ r: Range<Int>) -> String {
            var v = String.UnicodeScalarView()
            v.append(contentsOf: scalars[r])
            return String(v)
        }

        var parts: [ChatPart] = []
        func addText(_ str: String) { appendWords(str, to: &parts) }

        var pos = 0
        for r in ranges {
            guard r.start >= pos, r.start <= r.end, r.end < scalars.count else { continue }
            addText(slice(pos..<r.start))
            let name = slice(r.start..<(r.end + 1))
            if let url = URL(string: "https://static-cdn.jtvnw.net/emoticons/v2/\(r.id)/default/dark/2.0") {
                // Twitch emotes are square.
                parts.append(.emote(ChatEmote(name: name, url: url, aspect: 1)))
                seenTwitchEmotes[name] = url
            }
            pos = r.end + 1
        }
        if pos < scalars.count {
            addText(slice(pos..<scalars.count))
        }
        return parts
    }

    /// Splits plain text into words and third-party (7TV/BTTV/FFZ) emotes.
    private func appendWords(_ str: String, to parts: inout [ChatPart]) {
        for w in str.split(whereSeparator: \.isWhitespace) {
            // Chat clients append invisible characters to dodge Twitch's duplicate-message
            // filter ("KEKW \u{E0000}"). Strip them so emotes still match and nothing blank shows.
            var clean = String.UnicodeScalarView()
            clean.append(contentsOf: w.unicodeScalars.filter { !Self.invisible.contains($0.value) })
            let word = String(clean)
            if word.isEmpty { continue }
            if let info = thirdParty[word] {
                // FFZ "effect" emotes (ffzSpin, ffzRainbow…) are instructions for FFZ's own
                // renderer, not pictures; FFZ hides them, so do the same.
                if info.hidden { continue }
                let emote = ChatEmote(name: word, url: info.url, aspect: info.aspect)
                // Zero-width emotes sit on top of the emote right before them.
                if info.zeroWidth, case .emote(var base)? = parts.last {
                    base.overlays.append(emote)
                    parts[parts.count - 1] = .emote(base)
                } else {
                    parts.append(.emote(emote))
                }
            } else {
                parts.append(.word(word))
            }
        }
    }
}

import Foundation

/// Twitch's realtime event connection (hermes.twitch.tv, what the website uses; Xtra for
/// Android uses it the same way): raids, polls, predictions and channel points.
@MainActor
final class HermesClient: ObservableObject {
    struct Choice: Identifiable, Hashable {
        let id: String
        let title: String
        let votes: Int      // poll votes, or prediction users
        var points = 0      // predictions
        var won = false
    }

    struct Poll: Hashable {
        let id: String
        let title: String
        let status: String  // ACTIVE, COMPLETED, TERMINATED, ARCHIVED
        let choices: [Choice]
        let endsAt: Date?
        var total: Int { choices.map(\.votes).reduce(0, +) }
        var isOpen: Bool { status == "ACTIVE" }
    }

    struct Prediction: Hashable {
        let id: String
        let title: String
        let status: String  // ACTIVE, LOCKED, RESOLVED, CANCELED…
        let outcomes: [Choice]
        let locksAt: Date?
        var totalPoints: Int { outcomes.map(\.points).reduce(0, +) }
    }

    struct Raid: Hashable {
        let id: String
        let targetLogin: String
        let targetName: String
        let targetImage: URL?
        let viewers: Int
        /// The raid has gone out (the channel is now sending viewers to the target).
        var started = false
    }

    @Published var poll: Poll?
    @Published var prediction: Prediction?
    @Published var raid: Raid?
    @Published private(set) var pointsBalance: Int?
    /// e.g. "+50 claimed" for a few seconds.
    @Published private(set) var pointsNote: String?

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var keepalive: TimeInterval = 15
    private var topics: [String: String] = [:]   // subscription id → topic
    private var channelId = ""
    private var channelLogin = ""
    private var stopped = true
    private var auth: (clientId: String, token: String)?
    private var userId: String?
    private var pointsTask: Task<Void, Never>?

    static var autoClaim: Bool { UserDefaults.standard.object(forKey: "chat.autoClaim") as? Bool ?? true }
    static var showPolls: Bool { UserDefaults.standard.object(forKey: "chat.showPolls") as? Bool ?? true }

    func connect(channelId: String, channelLogin: String) {
        stop()
        stopped = false
        self.channelId = channelId
        self.channelLogin = channelLogin
        Task {
            auth = await AuthStore.shared.gqlAuth()
            userId = AuthStore.shared.userId
            guard !stopped else { return }
            open()
            // Check the balance and look for a bonus to claim now and every few minutes
            // (in case the claim-available event is missed).
            pointsTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, !self.stopped else { return }
                    await self.refreshPoints(claim: Self.autoClaim)
                    try? await Task.sleep(nanoseconds: 300_000_000_000)
                }
            }
        }
    }

    func stop() {
        stopped = true
        receiveTask?.cancel()
        watchdog?.cancel()
        pointsTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    // MARK: Socket

    private func open() {
        let client = auth?.clientId ?? AuthStore.webClientId
        guard let url = URL(string: "wss://hermes.twitch.tv/v1?clientId=\(client)") else { return }
        let t = URLSession.shared.webSocketTask(with: url)
        task = t
        t.resume()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let socket = self.task else { return }
                do {
                    if case .string(let s) = try await socket.receive() { self.handle(s) }
                } catch {
                    if !self.stopped {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if !self.stopped { self.open() }
                    }
                    return
                }
            }
        }
    }

    private func resetWatchdog() {
        watchdog?.cancel()
        let limit = keepalive + 5
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.stopped else { return }
            self.task?.cancel(with: .goingAway, reason: nil)   // receive loop reconnects
        }
    }

    private func write(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { _ in }
    }

    private static func newId() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(21))
    }

    private static var now: String { ISO8601DateFormatter().string(from: Date()) }

    private func subscribe() {
        if let auth {
            write(["id": Self.newId(), "type": "authenticate", "timestamp": Self.now,
                   "authenticate": ["token": auth.token]])
        }
        var wanted = ["raid.\(channelId)"]
        if Self.showPolls {
            wanted += ["polls.\(channelId)", "predictions-channel-v1.\(channelId)"]
        }
        if auth != nil, let userId { wanted.append("community-points-user-v1.\(userId)") }
        topics = [:]
        for topic in wanted {
            let sub = Self.newId()
            topics[sub] = topic
            write(["type": "subscribe", "id": Self.newId(), "timestamp": Self.now,
                   "subscribe": ["id": sub, "type": "pubsub", "pubsub": ["topic": topic]]])
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        switch json["type"] as? String {
        case "welcome":
            if let k = ((json["welcome"] as? [String: Any])?["keepaliveSec"] as? NSNumber)?.doubleValue, k > 0 {
                keepalive = k
            }
            resetWatchdog()
            subscribe()
        case "keepalive":
            resetWatchdog()
        case "reconnect":
            task?.cancel(with: .goingAway, reason: nil)
        case "notification":
            resetWatchdog()
            guard let n = json["notification"] as? [String: Any],
                  let sub = (n["subscription"] as? [String: Any])?["id"] as? String,
                  let topic = topics[sub],
                  let raw = (n["pubsub"] as? String)?.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let type = message["type"] as? String else { return }
            route(topic: topic, type: type, message: message)
        default:
            break
        }
    }

    private func route(topic: String, type: String, message: [String: Any]) {
        if topic.hasPrefix("raid.") {
            if type.hasPrefix("raid_update") || type.hasPrefix("raid_go") {
                handleRaid(message, started: type.hasPrefix("raid_go"))
            } else if type.hasPrefix("raid_cancel") {
                raid = nil
            }
        } else if topic.hasPrefix("polls.") {
            handlePoll(message)
        } else if topic.hasPrefix("predictions-channel") {
            handlePrediction(message)
        } else if topic.hasPrefix("community-points-user") {
            if type.hasPrefix("points-earned"),
               let d = message["data"] as? [String: Any],
               let balance = ((d["balance"] as? [String: Any])?["balance"] as? NSNumber)?.intValue {
                pointsBalance = balance
            } else if type.hasPrefix("claim-available"), Self.autoClaim {
                Task { await refreshPoints(claim: true) }
            }
        }
    }

    // MARK: Events

    private func handleRaid(_ message: [String: Any], started: Bool) {
        guard let r = message["raid"] as? [String: Any], let id = r["id"] as? String,
              let login = r["target_login"] as? String else { return }
        let image = (r["target_profile_image"] as? String)?
            .replacingOccurrences(of: "%s", with: "70x70")
        raid = Raid(id: id, targetLogin: login,
                    targetName: r["target_display_name"] as? String ?? login,
                    targetImage: image.flatMap(URL.init(string:)),
                    viewers: (r["viewer_count"] as? NSNumber)?.intValue ?? 0,
                    started: started || raid?.started == true)
        if started, let auth { Task { await Self.joinRaid(id, auth: auth) } }
    }

    private func handlePoll(_ message: [String: Any]) {
        guard let p = (message["data"] as? [String: Any])?["poll"] as? [String: Any],
              let id = p["poll_id"] as? String else { return }
        let status = p["status"] as? String ?? ""
        if status == "ARCHIVED" || status == "MODERATED" { poll = nil; return }
        let choices: [Choice] = (p["choices"] as? [[String: Any]] ?? []).map { c in
            Choice(id: c["choice_id"] as? String ?? UUID().uuidString,
                   title: c["title"] as? String ?? "",
                   votes: ((c["votes"] as? [String: Any])?["total"] as? NSNumber)?.intValue ?? 0)
        }
        let remaining = (p["remaining_duration_milliseconds"] as? NSNumber)?.doubleValue
        poll = Poll(id: id, title: p["title"] as? String ?? "Poll", status: status, choices: choices,
                    endsAt: remaining.map { Date().addingTimeInterval($0 / 1000) })
    }

    private func handlePrediction(_ message: [String: Any]) {
        guard let e = (message["data"] as? [String: Any])?["event"] as? [String: Any],
              let id = e["id"] as? String else { return }
        let status = e["status"] as? String ?? ""
        if status == "CANCELED" { prediction = nil; return }
        let winner = e["winning_outcome_id"] as? String
        let outcomes: [Choice] = (e["outcomes"] as? [[String: Any]] ?? []).map { o in
            let oid = o["id"] as? String ?? UUID().uuidString
            return Choice(id: oid, title: o["title"] as? String ?? "",
                          votes: (o["total_users"] as? NSNumber)?.intValue ?? 0,
                          points: (o["total_points"] as? NSNumber)?.intValue ?? 0,
                          won: oid == winner)
        }
        var locksAt: Date?
        if let created = (e["created_at"] as? String).flatMap(PlaylistStitcher.date),
           let window = (e["prediction_window_seconds"] as? NSNumber)?.doubleValue {
            locksAt = created.addingTimeInterval(window)
        }
        prediction = Prediction(id: id, title: e["title"] as? String ?? "Prediction", status: status,
                                outcomes: outcomes, locksAt: locksAt)
    }

    // MARK: Channel points (Twitch's internal API, as the website does)

    func refreshPoints(claim: Bool) async {
        guard let auth else { return }
        guard let d = try? await Self.persisted(
            "ChannelPointsContext", hash: "33884dcfeab64eb44c2d61255145643cf69ea993e0c6c2ecb0fa46238586a111",
            variables: ["channelLogin": channelLogin], auth: auth) else { return }
        let points = (((d["community"] as? [String: Any])?["channel"] as? [String: Any])?["self"]
                      as? [String: Any])?["communityPoints"] as? [String: Any]
        if let balance = (points?["balance"] as? NSNumber)?.intValue { pointsBalance = balance }
        if claim, let claimId = (points?["availableClaim"] as? [String: Any])?["id"] as? String {
            let result = try? await Self.persisted(
                "ClaimCommunityPoints", hash: "46aaeebe02c99afdf4fc97c7c0cba964124bf6b0af229395f1f6d1feed05b3d0",
                variables: ["input": ["channelID": channelId, "claimID": claimId]], auth: auth)
            let claimData = (result?["claimCommunityPoints"] as? [String: Any])?["claim"] as? [String: Any]
            if let gained = (claimData?["pointsEarnedTotal"] as? NSNumber)?.intValue {
                note("+\(gained) claimed")
                if let b = pointsBalance { pointsBalance = b + gained }
            } else {
                note("Couldn't claim bonus")
            }
        }
    }

    private func note(_ text: String) {
        pointsNote = text
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if pointsNote == text { pointsNote = nil }
        }
    }

    private static func joinRaid(_ raidId: String, auth: (clientId: String, token: String)) async {
        _ = try? await persisted("JoinRaid", hash: "c6a332a86d1087fbbb1a8623aa01bd1313d2386e7c63be60fdb2d1901f01a4ae",
                                 variables: ["input": ["raidID": raidId]], auth: auth)
    }

    private static func persisted(_ op: String, hash: String, variables: [String: Any],
                                  auth: (clientId: String, token: String)) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        req.httpMethod = "POST"
        req.setValue(auth.clientId, forHTTPHeaderField: "Client-ID")
        req.setValue("OAuth \(auth.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "operationName": op, "variables": variables,
            "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]],
        ])
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = root["data"] as? [String: Any] else { throw APIError.malformed }
        return d
    }
}

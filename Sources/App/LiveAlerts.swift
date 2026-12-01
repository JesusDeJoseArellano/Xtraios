import Foundation
import BackgroundTasks
import UserNotifications
import SwiftUI

/// Notifications when followed channels go live.
///
/// iOS wakes the app for a background refresh roughly every 15+ minutes (when and how often
/// is up to iOS, based on how much the app is used), so alerts can arrive a bit late.
@MainActor
final class LiveAlerts: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = LiveAlerts()
    static let taskId = "xtra.golive"

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "alerts.enabled")
            if enabled { requestPermission(); schedule() }
        }
    }
    @Published var permissionDenied = false
    /// A stream to open after tapping a notification.
    @Published var pendingOpen: PlaybackRequest?

    /// login → stream id of the broadcast already known to be live.
    private var known: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "alerts.known") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "alerts.known") }
    }

    private override init() {
        enabled = UserDefaults.standard.bool(forKey: "alerts.enabled")
        super.init()
    }

    /// Call from application(_:didFinishLaunchingWithOptions:).
    func registerAtLaunch() {
        UNUserNotificationCenter.current().delegate = self
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskId, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            Task { @MainActor in LiveAlerts.shared.handle(task) }
        }
    }

    func schedule() {
        guard enabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.taskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in
                LiveAlerts.shared.permissionDenied = !granted
                if !granted { LiveAlerts.shared.enabled = false }
            }
        }
    }

    private func handle(_ task: BGAppRefreshTask) {
        schedule()   // the next one
        let work = Task { await check(notify: true) }
        task.expirationHandler = { work.cancel() }
        Task {
            await work.value
            task.setTaskCompleted(success: !work.isCancelled)
        }
    }

    /// Looks up which followed channels are live; posts a notification for each new broadcast.
    func check(notify: Bool) async {
        let logins = FollowStore.shared.channels.map(\.login)
        guard enabled, !logins.isEmpty else { return }
        guard let live = await TwitchAPI.shared.liveStatus(logins: logins) else { return }

        let firstRun = UserDefaults.standard.object(forKey: "alerts.known") == nil
        let before = known
        var now: [String: String] = [:]
        for stream in live {
            now[stream.login] = stream.id
            if notify, !firstRun, before[stream.login] != stream.id {
                post(stream)
            }
        }
        known = now
    }

    private func post(_ stream: StreamItem) {
        let content = UNMutableNotificationContent()
        content.title = "\(stream.displayName) is live"
        content.body = [stream.gameName, stream.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        content.sound = .default
        content.userInfo = ["login": stream.login, "title": stream.title,
                            "name": stream.displayName, "userId": stream.userId]
        let request = UNNotificationRequest(identifier: "live-\(stream.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let login = info["login"] as? String {
            let request = PlaybackRequest(kind: .live, id: login,
                                          title: info["title"] as? String ?? "",
                                          channelName: info["name"] as? String ?? login,
                                          userId: info["userId"] as? String)
            Task { @MainActor in LiveAlerts.shared.pendingOpen = request }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

extension TwitchAPI {
    /// Which of these channels are live right now (nil if the lookup failed).
    func liveStatus(logins: [String]) async -> [StreamItem]? {
        let q = """
        query($logins: [String!]) {
          users(logins: $logins) {
            id login displayName profileImageURL(width: 70)
            stream { id title viewersCount previewImageURL(width: 640, height: 360) game { displayName } }
          }
        }
        """
        var out: [StreamItem] = []
        for start in stride(from: 0, to: logins.count, by: 100) {
            let batch = Array(logins[start..<min(start + 100, logins.count)])
            guard let d = try? await gql(q, variables: ["logins": batch]) else { return nil }
            for u in d["users"] as? [[String: Any]] ?? [] {
                guard let s = u["stream"] as? [String: Any], let id = s["id"] as? String,
                      let login = u["login"] as? String else { continue }
                out.append(StreamItem(
                    id: id,
                    title: s["title"] as? String ?? "",
                    viewers: (s["viewersCount"] as? NSNumber)?.intValue ?? 0,
                    previewURL: (s["previewImageURL"] as? String).flatMap(URL.init(string:)),
                    userId: u["id"] as? String ?? "",
                    login: login,
                    displayName: u["displayName"] as? String ?? login,
                    avatarURL: (u["profileImageURL"] as? String).flatMap(URL.init(string:)),
                    gameName: (s["game"] as? [String: Any])?["displayName"] as? String
                ))
            }
        }
        return out
    }
}

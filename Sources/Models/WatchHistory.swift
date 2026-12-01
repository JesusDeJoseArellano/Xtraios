import Foundation

/// Where you stopped in each VOD, for resuming and the Continue Watching row.
struct WatchEntry: Codable, Identifiable, Hashable {
    let id: String            // video id
    var title: String
    var channelName: String
    var thumbnail: String?
    var position: Double
    var duration: Double
    var updatedAt: Date

    var progress: Double { duration > 0 ? min(1, position / duration) : 0 }

    var request: PlaybackRequest {
        PlaybackRequest(kind: .vod, id: id, title: title, channelName: channelName,
                        thumbnailURL: thumbnail.flatMap(URL.init(string:)),
                        lengthSeconds: duration > 0 ? Int(duration) : nil)
    }
}

@MainActor
final class WatchHistory: ObservableObject {
    static let shared = WatchHistory()

    @Published private(set) var entries: [String: WatchEntry] = [:]
    private let key = "watchHistory.v1"
    private let maxEntries = 200

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: WatchEntry].self, from: data) {
            entries = decoded
        }
    }

    /// Started but not finished, most recent first.
    var continueWatching: [WatchEntry] {
        entries.values
            .filter { $0.position > 30 && $0.progress < 0.95 }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(20)
            .map { $0 }
    }

    /// Where to resume, or nil to start from the beginning.
    func resumePosition(for id: String) -> Double? {
        guard let e = entries[id], e.position > 30 else { return nil }
        if e.duration > 0 && e.duration - e.position < 30 { return nil }   // finished: start over
        return e.position
    }

    func progress(for id: String) -> Double? {
        guard let e = entries[id], e.position > 30 else { return nil }
        return e.progress
    }

    func record(_ request: PlaybackRequest, position: Double, duration: Double) {
        guard request.kind == .vod, position.isFinite, position >= 0 else { return }
        entries[request.id] = WatchEntry(
            id: request.id,
            title: request.title,
            channelName: request.channelName,
            thumbnail: request.thumbnailURL?.absoluteString ?? entries[request.id]?.thumbnail,
            position: position,
            duration: duration > 0 ? duration : Double(request.lengthSeconds ?? 0),
            updatedAt: Date()
        )
        if entries.count > maxEntries {
            let oldest = entries.values.sorted { $0.updatedAt < $1.updatedAt }.prefix(entries.count - maxEntries)
            for e in oldest { entries[e.id] = nil }
        }
        save()
    }

    func remove(_ id: String) {
        entries[id] = nil
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

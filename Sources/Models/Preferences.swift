import Foundation
import Network

/// Chat timing nudge (Chat Settings): positive shows chat earlier, negative later.
enum ChatTiming {
    static var offset: Double { UserDefaults.standard.double(forKey: "chat.delayOffset") }
}

/// Default quality for Wi-Fi and cellular: "auto", "audio", or a height like "720".
enum QualityPreference {
    static let options: [(value: String, label: String)] = [
        ("auto", "Auto"), ("1080", "1080p"), ("720", "720p"), ("480", "480p"),
        ("360", "360p"), ("160", "160p"), ("audio", "Audio only"),
    ]

    static var current: String {
        let key = Connection.shared.isCellular ? "quality.cellular" : "quality.wifi"
        return UserDefaults.standard.string(forKey: key) ?? "auto"
    }
}

/// Whether the device is on cellular data right now.
final class Connection {
    static let shared = Connection()
    private let monitor = NWPathMonitor()
    private(set) var isCellular = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.isCellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
        }
        monitor.start(queue: DispatchQueue(label: "xtra.connection"))
    }
}

/// VODs saved to watch later.
@MainActor
final class BookmarkStore: ObservableObject {
    static let shared = BookmarkStore()
    @Published private(set) var items: [WatchEntry] = []
    private let key = "bookmarks.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([WatchEntry].self, from: data) {
            items = decoded
        }
    }

    func contains(_ id: String) -> Bool { items.contains { $0.id == id } }

    func toggle(_ request: PlaybackRequest) {
        if contains(request.id) {
            items.removeAll { $0.id == request.id }
        } else {
            items.insert(WatchEntry(id: request.id, title: request.title, channelName: request.channelName,
                                    thumbnail: request.thumbnailURL?.absoluteString, position: 0,
                                    duration: Double(request.lengthSeconds ?? 0), updatedAt: Date()), at: 0)
        }
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: key) }
    }
}

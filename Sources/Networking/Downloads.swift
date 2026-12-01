import Foundation
import AVFoundation

/// A saved VOD or clip for offline viewing.
struct DownloadItem: Codable, Identifiable, Hashable {
    enum State: String, Codable { case downloading, done, failed }

    let id: String            // "vod-<id>" or "clip-<slug>"
    let title: String
    let channelName: String
    let quality: String
    let isClip: Bool
    var thumbnail: String?
    var state: State
    var progress: Double
    /// Path relative to the app's home directory (the container moves between launches).
    var relativePath: String?
    var error: String?
    let createdAt: Date

    var request: PlaybackRequest {
        PlaybackRequest(kind: .offline, id: id, title: title, channelName: channelName)
    }
}

/// Downloads VODs (HLS, via AVAssetDownloadURLSession so they continue in the background) and
/// clips (MP4, via a background URLSession).
@MainActor
final class DownloadStore: NSObject, ObservableObject {
    static let shared = DownloadStore()
    private static let key = "downloads.v1"

    @Published private(set) var items: [DownloadItem] = []

    /// Set by the app delegate when iOS relaunches the app to finish background downloads.
    var backgroundCompletion: (() -> Void)?

    private var hlsSession: AVAssetDownloadURLSession!
    private var fileSession: URLSession!
    /// Task identifier → item id (tasks are matched again by description after a relaunch).
    private var taskItems: [Int: String] = [:]

    private override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            items = decoded
        }
        let delegate = DownloadDelegate()
        hlsSession = AVAssetDownloadURLSession(
            configuration: .background(withIdentifier: "xtra.downloads.hls"),
            assetDownloadDelegate: delegate, delegateQueue: .main)
        fileSession = URLSession(
            configuration: .background(withIdentifier: "xtra.downloads.files"),
            delegate: delegate, delegateQueue: .main)
        // Reconnect to tasks still running from a previous launch.
        hlsSession.getAllTasks { tasks in
            Task { @MainActor in
                for t in tasks { if let id = t.taskDescription { DownloadStore.shared.taskItems[t.taskIdentifier] = id } }
                DownloadStore.shared.markOrphansFailed(running: Set(tasks.compactMap(\.taskDescription)))
            }
        }
        fileSession.getAllTasks { tasks in
            Task { @MainActor in
                for t in tasks { if let id = t.taskDescription { DownloadStore.shared.taskItems[t.taskIdentifier] = id } }
            }
        }
    }

    func item(_ id: String) -> DownloadItem? { items.first { $0.id == id } }

    func isDownloaded(_ id: String) -> Bool { item(id) != nil }

    /// File URL to play a finished download.
    func localURL(_ id: String) -> URL? {
        guard let rel = item(id)?.relativePath else { return nil }
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Start

    func downloadVod(_ request: PlaybackRequest, quality: Quality) {
        let id = "vod-\(request.id)"
        guard !isDownloaded(id) else { return }
        let asset = AVURLAsset(url: quality.url)
        guard let task = hlsSession.makeAssetDownloadTask(
            asset: asset, assetTitle: request.title, assetArtworkData: nil,
            options: [AVAssetDownloadTaskMinimumRequiredMediaBitrateKey: 0]) else { return }
        add(DownloadItem(id: id, title: request.title, channelName: request.channelName,
                         quality: quality.name, isClip: false,
                         thumbnail: request.thumbnailURL?.absoluteString,
                         state: .downloading, progress: 0, createdAt: Date()), task: task)
    }

    func downloadClip(_ request: PlaybackRequest, quality: Quality) {
        let id = "clip-\(request.id)"
        guard !isDownloaded(id) else { return }
        let task = fileSession.downloadTask(with: quality.url)
        add(DownloadItem(id: id, title: request.title, channelName: request.channelName,
                         quality: quality.name, isClip: true,
                         thumbnail: request.thumbnailURL?.absoluteString,
                         state: .downloading, progress: 0, createdAt: Date()), task: task)
    }

    private func add(_ item: DownloadItem, task: URLSessionTask) {
        task.taskDescription = item.id
        taskItems[task.taskIdentifier] = item.id
        items.insert(item, at: 0)
        save()
        task.resume()
    }

    // MARK: Manage

    func delete(_ id: String) {
        for (taskId, itemId) in taskItems where itemId == id {
            hlsSession.getAllTasks { $0.first { $0.taskIdentifier == taskId }?.cancel() }
            fileSession.getAllTasks { $0.first { $0.taskIdentifier == taskId }?.cancel() }
        }
        if let url = localURL(id) { try? FileManager.default.removeItem(at: url) }
        items.removeAll { $0.id == id }
        save()
    }

    private func markOrphansFailed(running: Set<String>) {
        var changed = false
        for i in items.indices where items[i].state == .downloading && !running.contains(items[i].id) && !items[i].isClip {
            items[i].state = .failed
            items[i].error = "Interrupted"
            changed = true
        }
        if changed { save() }
    }

    // MARK: Delegate callbacks

    fileprivate func update(task: URLSessionTask, _ change: (inout DownloadItem) -> Void) {
        guard let id = taskItems[task.taskIdentifier] ?? task.taskDescription,
              let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
        save()
    }

    /// Where a finished clip is kept, relative to the home directory.
    nonisolated static func clipRelativePath(_ id: String) -> String {
        "Documents/Downloads/\(id).mp4"
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

/// Session delegate (kept separate so the store can stay main-actor isolated).
private final class DownloadDelegate: NSObject, AVAssetDownloadDelegate, URLSessionDownloadDelegate {
    private func onMain(_ task: URLSessionTask, _ change: @escaping (inout DownloadItem) -> Void) {
        Task { @MainActor in DownloadStore.shared.update(task: task, change) }
    }

    // HLS
    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                    didLoad timeRange: CMTimeRange, totalTimeRangesLoaded loadedTimeRanges: [NSValue],
                    timeRangeExpectedToLoad: CMTimeRange) {
        let loaded = loadedTimeRanges.map { $0.timeRangeValue.duration.seconds }.reduce(0, +)
        let total = timeRangeExpectedToLoad.duration.seconds
        guard total > 0 else { return }
        onMain(assetDownloadTask) { $0.progress = min(1, loaded / total) }
    }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let rel = location.relativePath
        onMain(assetDownloadTask) { $0.relativePath = rel }
    }

    // Files
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        onMain(downloadTask) { $0.progress = p }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this returns, so move it now.
        guard let id = downloadTask.taskDescription else { return }
        let rel = DownloadStore.clipRelativePath(id)
        let dest = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(rel)
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            onMain(downloadTask) { $0.relativePath = rel }
        } catch {
            let message = error.localizedDescription
            onMain(downloadTask) { $0.state = .failed; $0.error = message }
        }
    }

    // Both
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let failure = error.flatMap { (e: Error) -> String? in
            (e as NSError).code == NSURLErrorCancelled ? nil : e.localizedDescription
        }
        onMain(task) { item in
            if let failure {
                item.state = .failed
                item.error = failure
            } else if error == nil, item.relativePath != nil {
                item.state = .done
                item.progress = 1
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            DownloadStore.shared.backgroundCompletion?()
            DownloadStore.shared.backgroundCompletion = nil
        }
    }
}

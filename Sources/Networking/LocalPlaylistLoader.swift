import Foundation
import AVFoundation

/// Serves playlists the app builds itself (e.g. TwitchNoSub's master playlist) to AVPlayer.
///
/// AVPlayer won't play an HLS master playlist from a file:// URL, so these playlists get a
/// custom-scheme URL and are handed over through an AVAssetResourceLoader delegate. The
/// variant playlists and segments they list are normal https URLs that AVPlayer loads itself.
final class LocalPlaylistLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let shared = LocalPlaylistLoader()
    static let scheme = "xtra-playlist"

    let queue = DispatchQueue(label: "xtra.local-playlist-loader")
    private let lock = NSLock()
    private var playlists: [String: String] = [:]

    /// Stores `text` and returns the URL to play it from.
    func register(_ text: String) -> URL {
        let key = UUID().uuidString
        lock.lock(); playlists[key] = text; lock.unlock()
        return URL(string: "\(Self.scheme)://playlist/\(key).m3u8")!
    }

    /// The stored playlist for a URL from `register`, or nil for any other URL.
    func playlist(for url: URL) -> String? {
        guard url.scheme == Self.scheme else { return nil }
        let key = url.deletingPathExtension().lastPathComponent
        lock.lock(); defer { lock.unlock() }
        return playlists[key]
    }

    /// An AVPlayerItem for `url`, routed through this loader when it is one of its URLs.
    static func playerItem(for url: URL) -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        if url.scheme == scheme {
            asset.resourceLoader.setDelegate(shared, queue: shared.queue)
        }
        return AVPlayerItem(asset: asset)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url,
              let text = playlist(for: url),
              let data = text.data(using: .utf8) else { return false }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "public.m3u-playlist"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = false
        }
        loadingRequest.dataRequest?.respond(with: data)
        loadingRequest.finishLoading()
        return true
    }
}

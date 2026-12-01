import Foundation

struct PageResult<Item> {
    let items: [Item]
    let cursor: String?
}

struct StreamItem: Identifiable, Hashable {
    let id: String
    let title: String
    let viewers: Int
    let previewURL: URL?
    let userId: String
    let login: String
    let displayName: String
    let avatarURL: URL?
    let gameName: String?

    var request: PlaybackRequest {
        PlaybackRequest(
            kind: .live,
            id: login,
            title: title,
            channelName: displayName,
            userId: userId.isEmpty ? nil : userId
        )
    }
}

struct GameItem: Identifiable, Hashable {
    let id: String
    let name: String
    let displayName: String
    let viewers: Int
    let boxArtURL: URL?
}

struct ChannelItem: Identifiable, Hashable {
    let id: String
    let login: String
    let displayName: String
    let avatarURL: URL?
    let isLive: Bool
    let viewers: Int
}

struct ChannelDetail {
    let id: String
    let login: String
    let displayName: String
    let description: String
    let avatarURL: URL?
    let stream: StreamItem?
}

struct VideoItem: Identifiable, Hashable {
    let id: String
    let title: String
    let lengthSeconds: Int
    let viewCount: Int
    let createdAt: Date?
    let thumbnailURL: URL?
    let gameName: String?
    let channelName: String

    var request: PlaybackRequest {
        PlaybackRequest(kind: .vod, id: id, title: title, channelName: channelName,
                        thumbnailURL: thumbnailURL, lengthSeconds: lengthSeconds)
    }
}

struct ClipItem: Identifiable, Hashable {
    let id: String // slug
    let title: String
    let viewCount: Int
    let durationSeconds: Int
    let thumbnailURL: URL?
    let createdAt: Date?
    let channelName: String
    let gameName: String?

    var request: PlaybackRequest {
        PlaybackRequest(kind: .clip, id: id, title: title, channelName: channelName,
                        thumbnailURL: thumbnailURL)
    }
}

struct ChannelRef: Hashable {
    let login: String
}

struct PlaybackRequest: Hashable, Identifiable {
    /// offline: a finished download (id is the DownloadItem id).
    enum Kind: Hashable { case live, vod, clip, offline }
    let kind: Kind
    let id: String          // login for live, video id for vod, slug for clip
    let title: String
    let channelName: String
    var userId: String? = nil
    /// VODs: shown in Continue Watching.
    var thumbnailURL: URL? = nil
    var lengthSeconds: Int? = nil
}

struct Quality: Identifiable, Hashable {
    let id: String
    let name: String
    let url: URL
}

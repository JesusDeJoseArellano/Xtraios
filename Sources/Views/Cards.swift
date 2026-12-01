import SwiftUI

struct StreamCard: View {
    let stream: StreamItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(RemoteImage(url: stream.previewURL))
                .overlay(alignment: .topLeading) {
                    Badge(text: "LIVE", color: .red).padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    Badge(text: "\(Fmt.viewers(stream.viewers)) viewers").padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack(alignment: .top, spacing: 10) {
                Avatar(url: stream.avatarURL)
                VStack(alignment: .leading, spacing: 2) {
                    Text(stream.title.isEmpty ? stream.displayName : stream.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text([stream.displayName, stream.gameName].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

struct GameCard: View {
    let game: GameItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(3 / 4, contentMode: .fit)
                .overlay(RemoteImage(url: game.boxArtURL))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(game.displayName)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text("\(Fmt.viewers(game.viewers)) viewers")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct VideoCard: View {
    let video: VideoItem
    @ObservedObject private var history = WatchHistory.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(RemoteImage(url: video.thumbnailURL))
                .overlay(alignment: .bottomTrailing) {
                    Badge(text: Fmt.duration(video.lengthSeconds)).padding(6)
                }
                .overlay(alignment: .bottom) {
                    if let p = history.progress(for: video.id) { WatchProgressBar(progress: p) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(video.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
            Text(
                [
                    "\(Fmt.viewers(video.viewCount)) views",
                    Fmt.relative(video.createdAt),
                    video.gameName,
                ]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}

struct ClipCard: View {
    let clip: ClipItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(RemoteImage(url: clip.thumbnailURL))
                .overlay(alignment: .bottomTrailing) {
                    Badge(text: Fmt.duration(clip.durationSeconds)).padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(clip.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
            Text(
                [
                    "\(Fmt.viewers(clip.viewCount)) views",
                    Fmt.relative(clip.createdAt),
                    clip.gameName,
                ]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}

/// Red bar along the bottom of a thumbnail showing how much has been watched.
struct WatchProgressBar: View {
    let progress: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.black.opacity(0.5))
                Rectangle().fill(Color.red).frame(width: g.size.width * progress)
            }
        }
        .frame(height: 4)
    }
}

/// Horizontal row of VODs you started but didn't finish.
struct ContinueWatchingRow: View {
    @ObservedObject private var history = WatchHistory.shared

    var body: some View {
        let entries = history.continueWatching
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Continue Watching")
                    .font(.headline)
                    .padding(.horizontal, 14)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(entries) { entry in
                            NavigationLink(value: entry.request) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Color.clear
                                        .aspectRatio(16 / 9, contentMode: .fit)
                                        .overlay(RemoteImage(url: entry.thumbnail.flatMap(URL.init(string:))))
                                        .overlay(alignment: .bottomTrailing) {
                                            Badge(text: Fmt.duration(Int(max(0, entry.duration - entry.position))) + " left")
                                                .padding(6)
                                        }
                                        .overlay(alignment: .bottom) { WatchProgressBar(progress: entry.progress) }
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Text(entry.title)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text(entry.channelName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: 220)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) { history.remove(entry.id) } label: {
                                    Label("Remove", systemImage: "xmark")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
            .padding(.top, 8)
        }
    }
}

/// Horizontal row of VODs saved for later.
struct SavedRow: View {
    @ObservedObject private var store = BookmarkStore.shared

    var body: some View {
        if !store.items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Saved for Later")
                    .font(.headline)
                    .padding(.horizontal, 14)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(store.items) { entry in
                            NavigationLink(value: entry.request) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Color.clear
                                        .aspectRatio(16 / 9, contentMode: .fit)
                                        .overlay(RemoteImage(url: entry.thumbnail.flatMap(URL.init(string:))))
                                        .overlay(alignment: .bottomTrailing) {
                                            if entry.duration > 0 {
                                                Badge(text: Fmt.duration(Int(entry.duration))).padding(6)
                                            }
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Text(entry.title).font(.caption.weight(.semibold)).lineLimit(1)
                                    Text(entry.channelName).font(.caption2).foregroundStyle(.secondary)
                                }
                                .frame(width: 220)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) { store.toggle(entry.request) } label: {
                                    Label("Remove", systemImage: "bookmark.slash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
            .padding(.top, 8)
        }
    }
}

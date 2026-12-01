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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(RemoteImage(url: video.thumbnailURL))
                .overlay(alignment: .bottomTrailing) {
                    Badge(text: Fmt.duration(video.lengthSeconds)).padding(6)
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

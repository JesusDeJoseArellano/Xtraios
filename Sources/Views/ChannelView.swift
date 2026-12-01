import SwiftUI

struct ChannelView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case videos = "Videos"
        case clips = "Clips"
        var id: String { rawValue }
    }

    let login: String
    @State private var detail: ChannelDetail?
    @State private var tab: Tab = .videos
    @StateObject private var videos: PagedList<VideoItem>
    @StateObject private var clips: PagedList<ClipItem>

    init(login: String) {
        self.login = login
        _videos = StateObject(wrappedValue: PagedList<VideoItem> { cursor in
            try await TwitchAPI.shared.videos(login: login, after: cursor)
        })
        _clips = StateObject(wrappedValue: PagedList<ClipItem> { cursor in
            try await TwitchAPI.shared.clips(login: login, after: cursor)
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Picker("Content", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            switch tab {
            case .videos:
                PagedGrid(list: videos, minWidth: 300) { video in
                    NavigationLink(value: video.request) { VideoCard(video: video) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button { BookmarkStore.shared.toggle(video.request) } label: {
                                Label(BookmarkStore.shared.contains(video.id) ? "Remove from Saved" : "Save for later",
                                      systemImage: "bookmark")
                            }
                        }
                }
            case .clips:
                PagedGrid(list: clips, minWidth: 300) { clip in
                    NavigationLink(value: clip.request) { ClipCard(clip: clip) }
                        .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle(detail?.displayName ?? login)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if detail == nil {
                detail = try? await TwitchAPI.shared.channel(login: login)
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if let detail = detail {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Avatar(url: detail.avatarURL, size: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(detail.displayName).font(.title3.weight(.bold))
                        if !detail.description.isEmpty {
                            Text(detail.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                    FollowButton(
                        login: detail.login,
                        displayName: detail.displayName,
                        avatarURL: detail.avatarURL
                    )
                }

                if let stream = detail.stream {
                    NavigationLink(value: stream.request) {
                        HStack {
                            Badge(text: "LIVE", color: .red)
                            Text(stream.title)
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text(Fmt.viewers(stream.viewers))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(Color.red.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
        }
    }
}

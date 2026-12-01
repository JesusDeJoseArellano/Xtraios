import SwiftUI

struct RootView: View {
    @State private var selection = 1   // 0 Live, 1 Following, 2 Games, 3 Search, 4 Downloads
    @ObservedObject private var alerts = LiveAlerts.shared
    @ObservedObject private var mini = MiniPlayer.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $selection) {
            LiveView()
                .tabItem { Label("Live", systemImage: "dot.radiowaves.left.and.right") }
                .tag(0)
            FollowingView()
                .tabItem { Label("Following", systemImage: "heart") }
                .tag(1)
            GamesView()
                .tabItem { Label("Games", systemImage: "gamecontroller") }
                .tag(2)
            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(3)
            DownloadsView()
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                .tag(4)
        }
        .overlay(alignment: .bottomTrailing) { MiniPlayerOverlay() }
        .fullScreenCover(isPresented: Binding(
            get: { mini.isExpanded && mini.model != nil },
            set: { if !$0 { mini.isExpanded = false } })) {
            if let model = mini.model {
                NavigationStack {
                    PlayerScreen(model: model)
                        .xtraDestinations()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { mini.close() }
                            }
                        }
                }
            }
        }
        // Tapped a go-live notification.
        .fullScreenCover(item: $alerts.pendingOpen) { request in
            NavigationStack {
                PlayerScreen(request: request)
                    .xtraDestinations()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { alerts.pendingOpen = nil }
                        }
                    }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                // Note who is live now, so only later broadcasts trigger alerts.
                Task { await LiveAlerts.shared.check(notify: false) }
                LiveAlerts.shared.schedule()
            }
        }
    }
}

struct LiveView: View {
    @State private var filter = StreamFilter()

    var body: some View {
        NavigationStack {
            StreamGrid(game: nil, filter: filter)
                .id(filter)
                .navigationTitle("Live")
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { StreamFilterMenu(filter: $filter) } }
                .xtraDestinations()
        }
    }
}

/// Streams, all or for one game, optionally filtered by language / tag.
struct StreamGrid: View {
    @StateObject private var list: PagedList<StreamItem>

    init(game: String?, filter: StreamFilter) {
        _list = StateObject(wrappedValue: PagedList<StreamItem> { cursor in
            if filter.isActive {
                return try await TwitchAPI.shared.filteredStreams(game: game, filter: filter, after: cursor)
            } else if let game {
                return try await TwitchAPI.shared.gameStreams(name: game, after: cursor)
            } else {
                return try await TwitchAPI.shared.topStreams(after: cursor)
            }
        })
    }

    var body: some View {
        PagedGrid(list: list, minWidth: 320) { stream in
            NavigationLink(value: stream.request) {
                StreamCard(stream: stream)
            }
            .buttonStyle(.plain)
        }
    }
}

struct StreamFilterMenu: View {
    @Binding var filter: StreamFilter
    @State private var askTag = false
    @State private var tagDraft = ""

    var body: some View {
        Menu {
            Picker("Language", selection: $filter.language) {
                ForEach(StreamFilter.languages, id: \.code) { Text($0.name).tag($0.code) }
            }
            Button {
                tagDraft = filter.tag
                askTag = true
            } label: {
                Label(filter.tag.isEmpty ? "Filter by tag…" : "Tag: \(filter.tag)", systemImage: "tag")
            }
            if filter.isActive {
                Button("Clear filters", role: .destructive) { filter = StreamFilter() }
            }
        } label: {
            Image(systemName: filter.isActive
                  ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .alert("Filter by tag", isPresented: $askTag) {
            TextField("e.g. English, Speedrun", text: $tagDraft)
            Button("Apply") { filter.tag = tagDraft }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct GamesView: View {
    @StateObject private var list = PagedList<GameItem> { cursor in
        try await TwitchAPI.shared.topGames(after: cursor)
    }

    var body: some View {
        NavigationStack {
            PagedGrid(list: list, minWidth: 130) { game in
                NavigationLink(value: game) {
                    GameCard(game: game)
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Games")
            .xtraDestinations()
        }
    }
}

struct GameStreamsView: View {
    let game: GameItem
    @State private var filter = StreamFilter()
    @ObservedObject private var follows = GameFollowStore.shared

    var body: some View {
        StreamGrid(game: game.name, filter: filter)
            .id(filter)
            .navigationTitle(game.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    StreamFilterMenu(filter: $filter)
                    Button { follows.toggle(game) } label: {
                        Image(systemName: follows.isFollowing(game.id) ? "heart.fill" : "heart")
                    }
                }
            }
    }
}

struct SearchView: View {
    enum Scope: String, CaseIterable { case channels = "Channels", games = "Games", videos = "Videos" }

    @State private var query = ""
    @State private var scope: Scope = .channels
    @State private var channels: [ChannelItem] = []
    @State private var games: [GameItem] = []
    @State private var videos: [VideoItem] = []
    @State private var isSearching = false

    private var isEmpty: Bool {
        switch scope {
        case .channels: return channels.isEmpty
        case .games: return games.isEmpty
        case .videos: return videos.isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            List {
                switch scope {
                case .channels:
                    ForEach(channels) { channel in
                        NavigationLink(value: ChannelRef(login: channel.login)) {
                            HStack(spacing: 12) {
                                Avatar(url: channel.avatarURL, size: 44)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(channel.displayName).font(.headline)
                                    if channel.isLive {
                                        Text("Live · \(Fmt.viewers(channel.viewers)) viewers")
                                            .font(.caption)
                                            .foregroundColor(.red)
                                    }
                                }
                            }
                        }
                    }
                case .games:
                    ForEach(games) { game in
                        NavigationLink(value: game) {
                            HStack(spacing: 12) {
                                RemoteImage(url: game.boxArtURL)
                                    .frame(width: 40, height: 53)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(game.displayName).font(.headline)
                                    if game.viewers > 0 {
                                        Text("\(Fmt.viewers(game.viewers)) viewers").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                case .videos:
                    ForEach(videos) { video in
                        NavigationLink(value: video.request) {
                            HStack(spacing: 12) {
                                RemoteImage(url: video.thumbnailURL)
                                    .frame(width: 112, height: 63)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                    Text("\(video.channelName) · \(Fmt.duration(video.lengthSeconds))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if isSearching {
                    ProgressView()
                } else if isEmpty && !query.isEmpty {
                    Text("No \(scope.rawValue.lowercased()) found").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Search Twitch")
            .safeAreaInset(edge: .top) {
                Picker("Search for", selection: $scope) {
                    ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.bar)
            }
            .task(id: "\(scope.rawValue)|\(query)") {
                let text = query.trimmingCharacters(in: .whitespaces)
                if text.isEmpty {
                    channels = []; games = []; videos = []
                    isSearching = false
                    return
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled { return }
                isSearching = true
                switch scope {
                case .channels:
                    let found = (try? await TwitchAPI.shared.searchChannels(text)) ?? []
                    if !Task.isCancelled { channels = found }
                case .games:
                    let found = (try? await TwitchAPI.shared.searchGames(text)) ?? []
                    if !Task.isCancelled { games = found }
                case .videos:
                    let found = (try? await TwitchAPI.shared.searchVideos(text)) ?? []
                    if !Task.isCancelled { videos = found }
                }
                if !Task.isCancelled { isSearching = false }
            }
            .xtraDestinations()
        }
    }
}

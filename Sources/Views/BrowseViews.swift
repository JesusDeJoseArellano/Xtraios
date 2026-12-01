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
    @StateObject private var list = PagedList<StreamItem> { cursor in
        try await TwitchAPI.shared.topStreams(after: cursor)
    }

    var body: some View {
        NavigationStack {
            PagedGrid(list: list, minWidth: 320) { stream in
                NavigationLink(value: stream.request) {
                    StreamCard(stream: stream)
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Live")
            .xtraDestinations()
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
    @StateObject private var list: PagedList<StreamItem>

    init(game: GameItem) {
        self.game = game
        let name = game.name
        _list = StateObject(wrappedValue: PagedList<StreamItem> { cursor in
            try await TwitchAPI.shared.gameStreams(name: name, after: cursor)
        })
    }

    var body: some View {
        PagedGrid(list: list, minWidth: 320) { stream in
            NavigationLink(value: stream.request) {
                StreamCard(stream: stream)
            }
            .buttonStyle(.plain)
        }
        .navigationTitle(game.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SearchView: View {
    @State private var query = ""
    @State private var results: [ChannelItem] = []
    @State private var isSearching = false

    var body: some View {
        NavigationStack {
            List(results) { channel in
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
            .overlay {
                if isSearching {
                    ProgressView()
                } else if results.isEmpty && !query.isEmpty {
                    Text("No channels found").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Search channels")
            .task(id: query) {
                let text = query.trimmingCharacters(in: .whitespaces)
                if text.isEmpty {
                    results = []
                    isSearching = false
                    return
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled { return }
                isSearching = true
                let found = (try? await TwitchAPI.shared.searchChannels(text)) ?? []
                if Task.isCancelled { return }
                results = found
                isSearching = false
            }
            .xtraDestinations()
        }
    }
}

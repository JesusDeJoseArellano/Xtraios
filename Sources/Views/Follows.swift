import SwiftUI

// MARK: - Storage (on-device, no Twitch login needed)

struct FollowedChannel: Codable, Identifiable, Hashable {
    let login: String
    var displayName: String
    var avatarURL: String?
    var id: String { login }
}

@MainActor
final class FollowStore: ObservableObject {
    static let shared = FollowStore()

    @Published private(set) var channels: [FollowedChannel] = []
    private let key = "followedChannels.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([FollowedChannel].self, from: data) {
            channels = decoded
        }
    }

    func isFollowing(_ login: String) -> Bool {
        let l = login.lowercased()
        return channels.contains { $0.login == l }
    }

    func toggle(login: String, displayName: String, avatarURL: URL?) {
        let l = login.lowercased()
        if let i = channels.firstIndex(where: { $0.login == l }) {
            channels.remove(at: i)
        } else {
            channels.append(FollowedChannel(
                login: l,
                displayName: displayName,
                avatarURL: avatarURL?.absoluteString
            ))
        }
        save()
    }

    /// Adds channels not followed yet (e.g. imported from Twitch). Returns how many were new.
    @discardableResult
    func add(_ list: [(login: String, name: String)]) -> Int {
        var added = 0
        for c in list where !isFollowing(c.login) {
            channels.append(FollowedChannel(login: c.login.lowercased(), displayName: c.name, avatarURL: nil))
            added += 1
        }
        if added > 0 { save() }
        return added
    }

    /// Fills in names and avatars once we've fetched fresh channel info.
    func updateProfiles(_ details: [ChannelDetail]) {
        var changed = false
        for d in details {
            guard let i = channels.firstIndex(where: { $0.login == d.login.lowercased() }) else { continue }
            let avatar = d.avatarURL?.absoluteString
            if channels[i].displayName != d.displayName || channels[i].avatarURL != avatar {
                channels[i].displayName = d.displayName
                channels[i].avatarURL = avatar
                changed = true
            }
        }
        if changed { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(channels) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - Follow button

struct FollowButton: View {
    let login: String
    let displayName: String
    let avatarURL: URL?
    @ObservedObject private var store = FollowStore.shared

    var body: some View {
        let following = store.isFollowing(login)
        Button {
            store.toggle(login: login, displayName: displayName, avatarURL: avatarURL)
        } label: {
            Label(
                following ? "Following" : "Follow",
                systemImage: following ? "heart.fill" : "heart"
            )
            .font(.footnote.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .tint(following ? Color.gray : Color.pink)
    }
}

// MARK: - Following tab

extension ChannelDetail: Identifiable {}

struct FollowingView: View {
    @ObservedObject private var store = FollowStore.shared
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var bookmarks = BookmarkStore.shared
    @State private var details: [ChannelDetail] = []
    @State private var isLoading = false
    @State private var showAccount = false
    @ObservedObject private var auth = AuthStore.shared

    private var live: [ChannelDetail] {
        details
            .filter { $0.stream != nil }
            .sorted { ($0.stream?.viewers ?? 0) > ($1.stream?.viewers ?? 0) }
    }

    private var offline: [FollowedChannel] {
        let liveLogins = Set(live.map { $0.login.lowercased() })
        return store.channels
            .filter { !liveLogins.contains($0.login) }
            .sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.channels.isEmpty && history.continueWatching.isEmpty && bookmarks.items.isEmpty
                    && GameFollowStore.shared.games.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "heart").font(.largeTitle)
                        Text("No followed channels yet").font(.headline)
                        Text("Open a channel and tap Follow.").font(.footnote)
                    }
                    .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        ContinueWatchingRow()
                        SavedRow()
                        FollowedGamesRow()

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 320), spacing: 14, alignment: .top)],
                            spacing: 18
                        ) {
                            ForEach(live) { detail in
                                if let stream = detail.stream {
                                    NavigationLink(value: stream.request) {
                                        StreamCard(stream: stream)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 8)

                        if isLoading {
                            ProgressView().padding()
                        }

                        if !offline.isEmpty {
                            Text("Offline")
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.top, 18)
                                .padding(.bottom, 4)

                            LazyVStack(spacing: 0) {
                                ForEach(offline) { channel in
                                    NavigationLink(value: ChannelRef(login: channel.login)) {
                                        HStack(spacing: 12) {
                                            Avatar(url: URL(string: channel.avatarURL ?? ""), size: 44)
                                            Text(channel.displayName).font(.headline)
                                            Spacer(minLength: 0)
                                            Image(systemName: "chevron.right")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .refreshable { await load() }
                }
            }
            .navigationTitle("Following")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showAccount = true } label: {
                        Image(systemName: auth.isLoggedIn ? "person.crop.circle.fill" : "person.crop.circle")
                    }
                }
            }
            .sheet(isPresented: $showAccount) { AccountView() }
            .task(id: store.channels.map { $0.login }) { await load() }
            .xtraDestinations()
        }
    }

    private func load() async {
        let logins = store.channels.map { $0.login }
        guard !logins.isEmpty else {
            details = []
            return
        }
        isLoading = true
        defer { isLoading = false }

        let result = await withTaskGroup(of: ChannelDetail?.self) { group -> [ChannelDetail] in
            for login in logins {
                group.addTask { try? await TwitchAPI.shared.channel(login: login) }
            }
            var out: [ChannelDetail] = []
            for await detail in group {
                if let detail = detail { out.append(detail) }
            }
            return out
        }
        details = result
        store.updateProfiles(result)
    }
}

// MARK: - Followed games

@MainActor
final class GameFollowStore: ObservableObject {
    static let shared = GameFollowStore()
    @Published private(set) var games: [FollowedGame] = []
    private let key = "followedGames.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([FollowedGame].self, from: data) {
            games = decoded
        }
    }

    func isFollowing(_ id: String) -> Bool { games.contains { $0.id == id } }

    func toggle(_ game: GameItem) {
        if isFollowing(game.id) {
            games.removeAll { $0.id == game.id }
        } else {
            games.append(FollowedGame(id: game.id, name: game.name, displayName: game.displayName,
                                      boxArt: game.boxArtURL?.absoluteString))
        }
        if let data = try? JSONEncoder().encode(games) { UserDefaults.standard.set(data, forKey: key) }
    }
}

/// Followed games on the Following tab.
struct FollowedGamesRow: View {
    @ObservedObject private var store = GameFollowStore.shared

    var body: some View {
        if !store.games.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Games").font(.headline).padding(.horizontal, 14)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(store.games) { game in
                            NavigationLink(value: game.item) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Color.clear
                                        .aspectRatio(3 / 4, contentMode: .fit)
                                        .overlay(RemoteImage(url: game.boxArt.flatMap(URL.init(string:))))
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                    Text(game.displayName).font(.caption2).lineLimit(1)
                                }
                                .frame(width: 84)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
            .padding(.top, 8)
        }
    }
}

import SwiftUI

// MARK: - Formatting

enum Fmt {
    static func viewers(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    static func duration(_ total: Int) -> String {
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    static func relative(_ date: Date?) -> String {
        guard let date = date else { return "" }
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Small views

struct RemoteImage: View {
    let url: URL?
    var contentMode: ContentMode = .fill

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().aspectRatio(contentMode: contentMode)
            } else {
                Color.gray.opacity(0.2)
            }
        }
    }
}

struct Badge: View {
    let text: String
    var color: Color = Color.black.opacity(0.7)

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

struct Avatar: View {
    let url: URL?
    var size: CGFloat = 36

    var body: some View {
        RemoteImage(url: url)
            .frame(width: size, height: size)
            .clipShape(Circle())
    }
}

// MARK: - Paging

@MainActor
final class PagedList<Item: Identifiable>: ObservableObject where Item.ID: Hashable {
    @Published private(set) var items: [Item] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?

    private var cursor: String?
    private var reachedEnd = false
    private let fetch: (String?) async throws -> PageResult<Item>

    init(fetch: @escaping (String?) async throws -> PageResult<Item>) {
        self.fetch = fetch
    }

    func loadMore() async {
        guard !isLoading, !reachedEnd else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await fetch(cursor)
            let known = Set(items.map { $0.id })
            items.append(contentsOf: page.items.filter { !known.contains($0.id) })
            cursor = page.cursor
            if page.cursor == nil || page.items.isEmpty { reachedEnd = true }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func reload() async {
        items = []
        cursor = nil
        reachedEnd = false
        error = nil
        await loadMore()
    }
}

struct PagedGrid<Item: Identifiable & Hashable, Content: View>: View where Item.ID: Hashable {
    @ObservedObject var list: PagedList<Item>
    let minWidth: CGFloat
    let content: (Item) -> Content

    init(list: PagedList<Item>, minWidth: CGFloat = 300, @ViewBuilder content: @escaping (Item) -> Content) {
        self._list = ObservedObject(wrappedValue: list)
        self.minWidth = minWidth
        self.content = content
    }

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: minWidth), spacing: 14, alignment: .top)],
                spacing: 18
            ) {
                ForEach(list.items) { item in
                    content(item)
                        .onAppear {
                            if item.id == list.items.last?.id {
                                Task { await list.loadMore() }
                            }
                        }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            footer
        }
        .refreshable { await list.reload() }
        .task {
            if list.items.isEmpty { await list.loadMore() }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if list.isLoading {
            ProgressView().padding()
        } else if let message = list.error {
            VStack(spacing: 8) {
                Text(message).font(.footnote).foregroundStyle(.secondary)
                Button("Retry") { Task { await list.loadMore() } }
            }
            .padding()
        }
    }
}

// MARK: - Navigation

extension View {
    /// Registers all push destinations used in the app. Apply inside each NavigationStack.
    func xtraDestinations() -> some View {
        self
            .navigationDestination(for: PlaybackRequest.self) { PlayerScreen(request: $0) }
            .navigationDestination(for: GameItem.self) { GameStreamsView(game: $0) }
            .navigationDestination(for: ChannelRef.self) { ChannelView(login: $0.login) }
    }
}

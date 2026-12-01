import SwiftUI

struct DownloadsView: View {
    @ObservedObject private var store = DownloadStore.shared

    var body: some View {
        NavigationStack {
            Group {
                if store.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle").font(.largeTitle)
                        Text("No downloads").font(.headline)
                        Text("In a VOD or clip, open Options (gear) → Download.")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.secondary)
                    .padding()
                } else {
                    List {
                        ForEach(store.items) { item in
                            if item.state == .done {
                                NavigationLink(value: item.request) { row(item) }
                            } else {
                                row(item)
                            }
                        }
                        .onDelete { offsets in
                            for i in offsets { store.delete(store.items[i].id) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Downloads")
            .xtraDestinations()
        }
    }

    private func row(_ item: DownloadItem) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: item.thumbnail.flatMap(URL.init(string:)))
                .frame(width: 96, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text("\(item.channelName) · \(item.isClip ? "Clip" : "VOD") · \(item.quality)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                switch item.state {
                case .downloading:
                    ProgressView(value: item.progress)
                case .failed:
                    Text(item.error ?? "Failed").font(.caption).foregroundColor(.red)
                case .done:
                    EmptyView()
                }
            }
        }
        .padding(.vertical, 2)
    }
}

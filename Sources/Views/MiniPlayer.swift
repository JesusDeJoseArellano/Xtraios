import SwiftUI

/// Keeps a stream playing in a small window while you browse the app.
@MainActor
final class MiniPlayer: ObservableObject {
    static let shared = MiniPlayer()
    @Published private(set) var model: PlayerModel?
    /// Showing full screen again (from the mini window).
    @Published var isExpanded = false

    func minimize(_ model: PlayerModel) {
        if let old = self.model, old !== model { old.stop() }
        self.model = model
        isExpanded = false
    }

    func close() {
        model?.stop()
        model = nil
        isExpanded = false
    }

    /// Called when a player screen goes away. Returns true if the model should keep playing.
    func keepsPlaying(_ model: PlayerModel) -> Bool {
        self.model === model && !isExpanded
    }
}

struct MiniPlayerOverlay: View {
    @ObservedObject private var mini = MiniPlayer.shared
    @State private var offset: CGSize = .zero
    @State private var dragStart: CGSize = .zero

    var body: some View {
        if let model = mini.model, !mini.isExpanded {
            MiniPlayerWindow(model: model)
                .frame(width: 208, height: 117)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .shadow(radius: 10)
                .offset(offset)
                .gesture(DragGesture()
                    .onChanged { g in
                        offset = CGSize(width: dragStart.width + g.translation.width,
                                        height: dragStart.height + g.translation.height)
                    }
                    .onEnded { _ in dragStart = offset })
                .padding(.trailing, 12)
                .padding(.bottom, 60)
                .transition(.scale.combined(with: .opacity))
        }
    }
}

private struct MiniPlayerWindow: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        ZStack {
            PlayerLayerView(player: model.player) { _ in }
            LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .center)
                .allowsHitTesting(false)
            VStack {
                HStack {
                    Button { MiniPlayer.shared.isExpanded = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    Spacer()
                    Button { model.togglePlay() } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    }
                    Spacer()
                    Button { MiniPlayer.shared.close() } label: { Image(systemName: "xmark") }
                }
                .font(.footnote.weight(.bold))
                .foregroundColor(.white)
                .padding(8)
                Spacer()
            }
        }
        .background(Color.black)
        .contentShape(Rectangle())
        .onTapGesture { MiniPlayer.shared.isExpanded = true }
    }
}

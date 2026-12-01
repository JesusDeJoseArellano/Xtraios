import SwiftUI
import AVKit

// MARK: - AVPlayerViewController wrapper (gives fullscreen + Picture-in-Picture)

struct AVPlayerContainer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.videoGravity = .resizeAspect
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}

// MARK: - Model

@MainActor
final class PlayerModel: ObservableObject {
    let player = AVPlayer()
    let request: PlaybackRequest
    let chat = ChatClient()

    @Published var qualities: [Quality] = []
    @Published var selected: Quality?   // nil means Auto
    @Published var isLoading = true
    @Published var error: String?

    private var master: URL?
    private let api = TwitchAPI.shared

    init(request: PlaybackRequest) {
        self.request = request
    }

    func start() async {
        isLoading = true
        error = nil
        configureAudioSession()
        do {
            switch request.kind {
            case .live:
                let result = try await api.liveMasterURLAdFree(login: request.id)
                let url = result.url
                master = url
                play(url)
                startChat()
                qualities = (try? await api.variants(master: url)) ?? []
            case .vod:
                let url = try await api.vodMasterURL(id: request.id)
                master = url
                play(url)
                qualities = (try? await api.variants(master: url)) ?? []
            case .clip:
                let list = try await api.clipQualities(slug: request.id)
                guard let first = list.first else { throw APIError.malformed }
                qualities = list
                selected = first
                play(first.url)
            }
            isLoading = false
        } catch {
            self.error = error.localizedDescription
            isLoading = false
        }
    }

    func select(_ quality: Quality?) {
        guard let target = quality?.url ?? master else { return }
        selected = quality
        let resumeAt = player.currentTime()
        play(target)
        if request.kind != .live {
            player.seek(to: resumeAt)
        }
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        chat.stop()
    }

    private func play(_ url: URL) {
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        player.play()
    }

    private func startChat() {
        let login = request.id
        let knownId = request.userId
        Task {
            var id = knownId
            if id == nil {
                id = (try? await api.userId(login: login)) ?? nil
            }
            chat.connect(login: login, userId: id)
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }
}

// MARK: - Screen

struct PlayerScreen: View {
    @StateObject private var model: PlayerModel
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(request: PlaybackRequest) {
        _model = StateObject(wrappedValue: PlayerModel(request: request))
    }

    private var isLandscapePhone: Bool { verticalSizeClass == .compact }

    var body: some View {
        Group {
            if isLandscapePhone {
                playerArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 0) {
                    playerArea
                        .aspectRatio(16 / 9, contentMode: .fit)
                    infoBar
                    Divider()
                    if model.request.kind == .live {
                        ChatView(chat: model.chat)
                    } else {
                        Spacer()
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isLandscapePhone ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(isLandscapePhone)
        .task { await model.start() }
        .onDisappear { model.stop() }
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            AVPlayerContainer(player: model.player)
            if model.isLoading {
                ProgressView().tint(.white)
            }
            if let message = model.error {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
    }

    private var infoBar: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.request.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if model.request.kind == .live {
                    NavigationLink(value: ChannelRef(login: model.request.id)) {
                        Text(model.request.channelName)
                            .font(.footnote)
                    }
                } else {
                    Text(model.request.channelName)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)

            if model.request.kind == .live {
                FollowButton(
                    login: model.request.id,
                    displayName: model.request.channelName,
                    avatarURL: nil
                )
            }

            if !model.qualities.isEmpty {
                Menu {
                    if model.request.kind != .clip {
                        Button("Auto") { model.select(nil) }
                    }
                    ForEach(model.qualities) { quality in
                        Button(quality.name) { model.select(quality) }
                    }
                } label: {
                    Label(model.selected?.name ?? "Auto", systemImage: "slider.horizontal.3")
                        .font(.footnote)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

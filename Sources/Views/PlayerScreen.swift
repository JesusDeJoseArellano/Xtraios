import SwiftUI
import AVKit

// MARK: - AVPlayerViewController wrapper (gives fullscreen + Picture-in-Picture)

struct AVPlayerContainer: UIViewControllerRepresentable {
    let player: AVPlayer
    var onFullscreen: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(onFullscreen: onFullscreen) }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.delegate = context.coordinator
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.videoGravity = .resizeAspect
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        context.coordinator.onFullscreen = onFullscreen
        if vc.player !== player { vc.player = player }
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var onFullscreen: (Bool) -> Void
        init(onFullscreen: @escaping (Bool) -> Void) { self.onFullscreen = onFullscreen }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
        ) {
            onFullscreen(true)
        }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
        ) {
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                self?.onFullscreen(false)
                // Keep playing after leaving fullscreen.
                playerViewController.player?.play()
            }
        }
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
    @Published var blockingAds = false
    var inFullscreen = false

    private var master: URL?
    private var proxy: AdFilterProxy?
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
                let filter = AdFilterProxy(login: request.id)
                filter.onBlockingChange = { [weak self] value in
                    Task { @MainActor in self?.blockingAds = value }
                }
                if await filter.start() {
                    proxy = filter
                    master = filter.masterURL(for: url)
                } else {
                    master = url
                }
                play(master ?? url)
                startChat()
                var list = (try? await api.variants(master: url)) ?? []
                if let filter = proxy {
                    list = list.map { Quality(id: $0.id, name: $0.name, url: filter.mediaURL(for: $0.url, name: $0.id)) }
                }
                qualities = list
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

    func stopUnlessFullscreen() {
        guard !inFullscreen else { return }
        stop()
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        chat.stop()
        proxy?.stop()
        proxy = nil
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
        // One layout for both orientations, so the player view is never torn down on rotation
        // (rotating into fullscreen used to destroy it and break playback).
        VStack(spacing: 0) {
            playerArea
                .aspectRatio(isLandscapePhone ? nil : 16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: isLandscapePhone ? .infinity : nil)
                .background(Color.black)
                .ignoresSafeArea(.container, edges: isLandscapePhone ? .all : [])
            if !isLandscapePhone {
                infoBar
                Divider()
                if model.request.kind == .live {
                    ChatView(chat: model.chat)
                } else {
                    Spacer()
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isLandscapePhone ? .hidden : .visible, for: .navigationBar)
        .toolbar(isLandscapePhone ? .hidden : .visible, for: .tabBar)
        .statusBarHidden(isLandscapePhone)
        .task { await model.start() }
        .onDisappear { model.stopUnlessFullscreen() }
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            AVPlayerContainer(player: model.player, onFullscreen: { [model] value in model.inFullscreen = value })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    if model.blockingAds {
                        Text("Blocking ads")
                            .font(.caption2)
                            .foregroundStyle(.green)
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

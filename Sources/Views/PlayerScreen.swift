import SwiftUI
import AVKit
import Combine

// MARK: - Plain video layer (no AVPlayerViewController, so it always follows the view's size)

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let onPiPReady: (AVPictureInPictureController) -> Void

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        if AVPictureInPictureController.isPictureInPictureSupported(),
           let pip = AVPictureInPictureController(playerLayer: view.playerLayer) {
            pip.canStartPictureInPictureAutomaticallyFromInline = true
            onPiPReady(pip)
        }
        return view
    }

    func updateUIView(_ view: PlayerUIView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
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
    @Published var isPlaying = false
    @Published var notice: String?
    @Published var pip: AVPictureInPictureController?
    private var cancellables = Set<AnyCancellable>()

    private var master: URL?
    private var proxy: AdFilterProxy?
    private let api = TwitchAPI.shared

    init(request: PlaybackRequest) {
        self.request = request
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in self?.isPlaying = (status != .paused) }
            .store(in: &cancellables)
    }

    func togglePlay() {
        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
    }

    func goLive() {
        if let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue {
            player.seek(to: range.end)
        }
        player.play()
    }

    func togglePiP() {
        guard let pip = pip else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { pip.startPictureInPicture() }
    }

    func setOrientation(landscape: Bool) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let mask: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self] error in
            Task { @MainActor in self?.notice = "Rotate failed: \(error.localizedDescription)" }
        }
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
    @State private var showControls = true
    @State private var showChat = false
    private let chatPanelWidth: CGFloat = 320
    @State private var hideTask: Task<Void, Never>?

    init(request: PlaybackRequest) {
        _model = StateObject(wrappedValue: PlayerModel(request: request))
    }

    private var isLandscapePhone: Bool { verticalSizeClass == .compact }

    var body: some View {
        // One layout for both orientations, so the player view is never torn down on rotation
        // (rotating into fullscreen used to destroy it and break playback).
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 0) {
                playerArea
                    .frame(
                        width: geo.size.width,
                        height: isLandscapePhone ? geo.size.height : geo.size.width * 9 / 16
                    )
                    .background(Color.black)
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
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .overlay(alignment: .bottomTrailing) {
                if isLandscapePhone && showChat && model.request.kind == .live {
                    // Transparent chat drawn over the video; taps pass through to the video.
                    ChatView(chat: model.chat, overlay: true)
                        .environment(\.colorScheme, .dark)
                        .shadow(color: .black.opacity(0.9), radius: 2, x: 0, y: 0)
                        .frame(width: chatPanelWidth, height: geo.size.height * 0.6)
                        .padding(.trailing, 28)
                        .padding(.bottom, 56)
                        .allowsHitTesting(false)
                }
            }
        }
        .ignoresSafeArea(.container, edges: isLandscapePhone ? .all : [])
        .background(Color.black.opacity(isLandscapePhone ? 1 : 0))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isLandscapePhone ? .hidden : .visible, for: .navigationBar)
        .toolbar(isLandscapePhone ? .hidden : .visible, for: .tabBar)
        .statusBarHidden(isLandscapePhone)
        .task { await model.start() }
        .onAppear { scheduleHide() }
        .onDisappear { model.stop() }
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            PlayerLayerView(player: model.player) { pip in DispatchQueue.main.async { model.pip = pip } }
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
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { toggleControls() }
            if let notice = model.notice {
                Text(notice)
                    .font(.caption2)
                    .foregroundColor(.white)
                    .padding(6)
                    .background(Color.red.opacity(0.8))
                    .cornerRadius(6)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 8)
            }
            if showControls { controls }
        }
        .clipped()
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard showControls else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if Task.isCancelled { return }
            withAnimation(.easeInOut(duration: 0.2)) { showControls = false }
        }
    }

    private var controls: some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.45), .clear, .black.opacity(0.45)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)

            Button {
                model.togglePlay()
                scheduleHide()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 36))
                    .foregroundColor(.white)
                    .frame(width: 80, height: 80)
            }

            VStack {
                Spacer()
                HStack(spacing: 18) {
                    if model.request.kind == .live {
                        Button { model.goLive(); scheduleHide() } label: {
                            Label("Live", systemImage: "dot.radiowaves.left.and.right")
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    Spacer()
                    if isLandscapePhone && !model.qualities.isEmpty {
                        Menu {
                            if model.request.kind != .clip {
                                Button("Auto") { model.select(nil) }
                            }
                            ForEach(model.qualities) { quality in
                                Button(quality.name) { model.select(quality) }
                            }
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                    }
                    if isLandscapePhone && model.request.kind == .live {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { showChat.toggle() }
                            scheduleHide()
                        } label: {
                            Image(systemName: showChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                        }
                    }
                    if model.pip != nil {
                        Button { model.togglePiP() } label: {
                            Image(systemName: "pip.enter")
                        }
                    }
                    Button {
                        model.setOrientation(landscape: !isLandscapePhone)
                        scheduleHide()
                    } label: {
                        Image(systemName: isLandscapePhone
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                    }
                }
                .font(.title3)
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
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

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
            // Hold each chat message until the video shows the moment it was sent.
            chat.videoClock = { [weak self] in self?.player.currentItem?.currentDate() }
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
    @State private var editingChat = false
    @State private var dragOrigin: CGPoint?
    @State private var sizeOrigin: CGSize?
    // Chat overlay layout, remembered between launches. x/y: 0 = left/top, 1 = right/bottom.
    @AppStorage("chat.x") private var chatX = 1.0
    @AppStorage("chat.y") private var chatY = 1.0
    @AppStorage("chat.w") private var chatW = 0.30   // fraction of screen width
    @AppStorage("chat.h") private var chatH = 0.60   // fraction of screen height
    @AppStorage("chat.text") private var chatText = 1   // 0 small, 1 medium, 2 large
    private let insetX: CGFloat = 50
    private let insetY: CGFloat = 16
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
            .overlay(alignment: .topLeading) {
                if isLandscapePhone && showChat && model.request.kind == .live {
                    chatPanel(in: geo.size)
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

    private func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v, lo), hi) }

    private var chatTextSize: DynamicTypeSize {
        switch chatText {
        case 0: return .small
        case 2: return .xxxLarge
        default: return .large
        }
    }

    @ViewBuilder
    private func chatPanel(in size: CGSize) -> some View {
        let pw = size.width * chatW
        let ph = size.height * chatH
        let rangeW = max(size.width - 2 * insetX - pw, 1)
        let rangeH = max(size.height - 2 * insetY - ph, 1)
        let ox = insetX + rangeW * chatX
        let oy = insetY + rangeH * chatY

        ZStack(alignment: .bottomTrailing) {
            ChatView(chat: model.chat, overlay: true)
                .environment(\.colorScheme, .dark)
                .environment(\.dynamicTypeSize, chatTextSize)
                .shadow(color: .black.opacity(0.9), radius: 2, x: 0, y: 0)
                .allowsHitTesting(false)

            if editingChat {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    .foregroundColor(.white)
                    .background(Color.black.opacity(0.25))
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.footnote.weight(.bold))
                    .foregroundColor(.black)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.white))
                    .padding(4)
                    .gesture(
                        DragGesture()
                            .onChanged { g in
                                let start = sizeOrigin ?? CGSize(width: chatW, height: chatH)
                                sizeOrigin = start
                                chatW = clamp(start.width + g.translation.width / size.width, 0.15, 0.7)
                                chatH = clamp(start.height + g.translation.height / size.height, 0.2, 0.9)
                            }
                            .onEnded { _ in sizeOrigin = nil }
                    )
            }
        }
        .frame(width: pw, height: ph)
        .contentShape(Rectangle())
        .gesture(
            DragGesture()
                .onChanged { g in
                    guard editingChat else { return }
                    let start = dragOrigin ?? CGPoint(x: chatX, y: chatY)
                    dragOrigin = start
                    chatX = clamp(start.x + g.translation.width / rangeW, 0, 1)
                    chatY = clamp(start.y + g.translation.height / rangeH, 0, 1)
                }
                .onEnded { _ in dragOrigin = nil },
            including: editingChat ? .all : .subviews
        )
        .allowsHitTesting(editingChat)
        .offset(x: ox, y: oy)
    }

    private var chatMenu: some View {
        Menu {
            Button(editingChat ? "Done adjusting" : "Drag & resize") { editingChat.toggle() }
            Menu("Position") {
                Button("Top left") { chatX = 0; chatY = 0 }
                Button("Top") { chatX = 0.5; chatY = 0 }
                Button("Top right") { chatX = 1; chatY = 0 }
                Button("Left") { chatX = 0; chatY = 0.5 }
                Button("Center") { chatX = 0.5; chatY = 0.5 }
                Button("Right") { chatX = 1; chatY = 0.5 }
                Button("Bottom left") { chatX = 0; chatY = 1 }
                Button("Bottom") { chatX = 0.5; chatY = 1 }
                Button("Bottom right") { chatX = 1; chatY = 1 }
            }
            Menu("Box size") {
                Button("Small") { chatW = 0.22; chatH = 0.40 }
                Button("Medium") { chatW = 0.30; chatH = 0.60 }
                Button("Large") { chatW = 0.42; chatH = 0.80 }
            }
            Menu("Text size") {
                Button("Small") { chatText = 0 }
                Button("Medium") { chatText = 1 }
                Button("Large") { chatText = 2 }
            }
            Button("Reset") { chatX = 1; chatY = 1; chatW = 0.30; chatH = 0.60; chatText = 1 }
        } label: {
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
        }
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
        guard showControls, !editingChat else { return }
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
                        if showChat { chatMenu }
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

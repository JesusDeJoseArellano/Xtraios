import SwiftUI
import AVKit
import Combine

// MARK: - Plain video layer (no AVPlayerViewController, so it always follows the view's size)

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerLayerView: UIViewRepresentable {
    /// nil detaches the video layer, which lets audio keep playing in the background.
    let player: AVPlayer?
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

// MARK: - Settings

enum PlayerSettings {
    /// Low Latency (Options): play closer to live. On by default.
    static var lowLatency: Bool {
        UserDefaults.standard.object(forKey: "player.lowLatency") as? Bool ?? true
    }
    /// How many of Twitch's prefetch segments to use with Low Latency. Measured on live streams:
    /// 0 → ~8 s behind live, 1 → ~5 s, 2 → ~3–4 s but with stalls and CoreMedia errors.
    static let prefetchCount = 1
}

// MARK: - Model

@MainActor
final class PlayerModel: ObservableObject {
    let player = AVPlayer()
    let request: PlaybackRequest
    let chat = ChatClient()
    let hermes = HermesClient()

    @Published var qualities: [Quality] = []
    @Published var selected: Quality?   // nil means Auto
    @Published var isLoading = true
    @Published var error: String?
    @Published var blockingAds = false
    @Published var isPlaying = false
    @Published var notice: String?
    /// Playback position and length in seconds, used by the seek bar. For live streams these
    /// cover the rewindable window: 0 is the oldest point kept, `duration` is live.
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    /// Where the seekable range starts in the item's own timeline (non-zero for live).
    private var seekStart: Double = 0
    /// While the user drags the seek bar, the periodic observer doesn't move the thumb.
    var isScrubbing = false
    private var timeObserver: Any?
    private var lastHistorySave = Date.distantPast

    // VOD extras
    @Published private(set) var chapters: [VodChapter] = []
    @Published private(set) var storyboard: Storyboard?

    // Playback speed and sleep timer
    @Published private(set) var rate: Float = 1
    @Published private(set) var sleepEndsAt: Date?
    private var sleepTask: Task<Void, Never>?
    @Published var pip: AVPictureInPictureController? {
        didSet { applyPiPPolicy() }
    }

    // Options sheet
    @Published private(set) var chatOnly = false
    @Published private(set) var audioOnly = false
    /// Video layer detached while the app is in the background (Background Audio).
    @Published private(set) var videoDetached = false
    @Published private(set) var adFreeToken: Bool?
    @Published private(set) var adBreaksBlocked = 0
    @Published private(set) var captionOptions: [AVMediaSelectionOption] = []
    @Published private(set) var selectedCaption: AVMediaSelectionOption?
    private var captionGroup: AVMediaSelectionGroup?
    private var switchedToAudioForBackground = false
    var backgroundAudio: Bool {
        get { UserDefaults.standard.bool(forKey: "player.backgroundAudio") }
        set { UserDefaults.standard.set(newValue, forKey: "player.backgroundAudio"); applyPiPPolicy(); objectWillChange.send() }
    }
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
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in self?.updateTime(time) }
        }
    }

    private func updateTime(_ time: CMTime) {
        guard let item = player.currentItem else { return }
        if request.kind == .live {
            guard let range = item.seekableTimeRanges.last?.timeRangeValue,
                  range.start.isNumeric, range.duration.isNumeric else { return }
            seekStart = range.start.seconds
            let total = range.duration.seconds
            if total.isFinite, abs(total - duration) > 0.25 { duration = total }
        } else {
            var total = item.duration.isNumeric ? item.duration.seconds : 0
            // VODs that are still being recorded have no fixed length; use what can be reached.
            if total <= 0, let range = item.seekableTimeRanges.last?.timeRangeValue {
                total = range.end.seconds
            }
            if total.isFinite, total > 0, total != duration { duration = total }
        }
        if !isScrubbing, time.isNumeric { currentTime = min(max(0, time.seconds - seekStart), max(duration, 0)) }

        if request.kind == .vod, isPlaying, Date().timeIntervalSince(lastHistorySave) > 10 {
            saveHistory()
        }
    }

    private func saveHistory() {
        guard request.kind == .vod, currentTime > 0 else { return }
        lastHistorySave = Date()
        WatchHistory.shared.record(request, position: currentTime, duration: duration)
    }

    /// Live streams can be rewound once enough has been kept; VODs and clips once loaded.
    var canSeek: Bool {
        request.kind == .live ? duration > 60 : duration > 0
    }

    /// Seconds behind live (live streams only).
    var behindLive: Double { max(0, duration - currentTime) }

    func seek(to seconds: Double) {
        let target = min(max(0, seconds), duration > 0 ? duration : seconds)
        currentTime = target
        let time = CMTime(seconds: target + seekStart, preferredTimescale: 600)
        // A seek with a completion handler throws if the item isn't ready yet.
        guard player.currentItem?.status == .readyToPlay else {
            player.seek(to: time)
            isScrubbing = false
            return
        }
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.isScrubbing = false }
        }
    }

    /// Seeks without waiting (synchronous, so it's safe before the item is ready).
    private func jump(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
    }

    func skip(by seconds: Double) {
        seek(to: currentTime + seconds)
    }

    func setRate(_ value: Float) {
        rate = value
        player.defaultRate = value
        if player.timeControlStatus != .paused { player.rate = value }
    }

    /// Pauses playback after `minutes`; nil turns the timer off.
    func setSleepTimer(minutes: Int?) {
        sleepTask?.cancel()
        guard let minutes else { sleepEndsAt = nil; return }
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepEndsAt = end
        sleepTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.player.pause()
            self.sleepEndsAt = nil
        }
    }

    /// The chapter playing at `seconds`, if the VOD has chapters.
    func chapter(at seconds: Double) -> VodChapter? {
        chapters.last { $0.start <= seconds }
    }

    func togglePlay() {
        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
    }

    func goLive() {
        if let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue {
            player.seek(to: range.end)
            currentTime = duration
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

    private var started = false

    func start() async {
        // A minimized player re-opened keeps playing; don't start it again.
        guard !started else { return }
        started = true
        isLoading = true
        error = nil
        configureAudioSession()
        do {
            switch request.kind {
            case .live:
                let result = try await api.liveMasterURLAdFree(login: request.id)
                let url = result.url
                adFreeToken = result.adFree
                let filter = AdFilterProxy(login: request.id)
                filter.onBlockingChange = { [weak self] value in
                    Task { @MainActor in
                        guard let self else { return }
                        if value && !self.blockingAds { self.adBreaksBlocked += 1 }
                        self.blockingAds = value
                    }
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
                applyPreferredQuality()
            case .vod:
                let url = try await api.vodMasterURL(id: request.id)
                master = url
                play(url)
                if let resume = WatchHistory.shared.resumePosition(for: request.id) {
                    jump(to: resume)
                }
                startReplayChat()
                let id = request.id
                Task { [weak self] in
                    let extras = await TwitchAPI.shared.vodExtras(id: id)
                    self?.chapters = extras.chapters
                    if let url = extras.storyboard {
                        self?.storyboard = await Storyboard.load(from: url)
                    }
                }
                qualities = (try? await api.variants(master: url)) ?? []
                applyPreferredQuality()
            case .offline:
                guard let url = DownloadStore.shared.localURL(request.id) else {
                    throw DownloadError.missing
                }
                play(url)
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
        selected = quality
        audioOnly = false
        chatOnly = false
        reloadSelected()
    }

    /// Plays the chosen quality (or Auto), keeping the position for VODs.
    private func reloadSelected() {
        guard let target = selected?.url ?? master else { return }
        switchTo(target)
    }

    private func switchTo(_ url: URL) {
        let resumeAt = player.currentTime()
        play(url)
        if request.kind != .live, resumeAt.isValid, resumeAt.seconds > 0 {
            player.seek(to: resumeAt)
        }
    }

    /// Live streams have live chat; VODs have chat replay. Clips have none.
    var hasChat: Bool { request.kind == .live || request.kind == .vod }

    /// The selectable video qualities (audio-only has its own switch).
    var adFilterActive: Bool { proxy != nil }

    var videoQualities: [Quality] { qualities.filter { $0.id != "audio_only" } }
    var audioQuality: Quality? { qualities.first { $0.id == "audio_only" } }

    /// What Auto is currently showing, e.g. "720p60" → shown as "Auto (720p)".
    var autoDescription: String {
        let h = Int(player.currentItem?.presentationSize.height ?? 0)
        return h > 0 ? "Auto (\(h)p)" : "Auto"
    }

    // MARK: Options

    func setAudioOnly(_ on: Bool) {
        guard on != audioOnly else { return }
        if on {
            guard let audio = audioQuality else { return }
            chatOnly = false
            audioOnly = true
            switchTo(audio.url)
        } else {
            audioOnly = false
            reloadSelected()
        }
    }

    /// Stops the video (and its data use) and keeps chat running. Chat is no longer held
    /// back to match the video while it's off.
    func setChatOnly(_ on: Bool) {
        guard on != chatOnly else { return }
        chatOnly = on
        if on {
            audioOnly = false
            player.pause()
            player.replaceCurrentItem(with: nil)
        } else {
            reloadSelected()
        }
    }

    func selectCaption(_ option: AVMediaSelectionOption?) {
        guard let item = player.currentItem, let group = captionGroup else { return }
        item.select(option, in: group)
        selectedCaption = option
    }

    /// Reads which caption tracks the current stream offers (most Twitch streams have none).
    func refreshCaptions() async {
        guard let asset = player.currentItem?.asset,
              let group = try? await asset.loadMediaSelectionGroup(for: .legible) else {
            captionGroup = nil; captionOptions = []; return
        }
        captionGroup = group
        captionOptions = group.options
        selectedCaption = player.currentItem?.currentMediaSelection.selectedMediaOption(in: group)
    }

    // MARK: Background audio

    /// With Background Audio on, leaving the app keeps the stream playing as audio:
    /// the video layer is detached (iOS would otherwise pause it) and the stream switches
    /// to its audio-only version to save data. Coming back restores the video.
    func enteredBackground() {
        guard backgroundAudio, !chatOnly, player.timeControlStatus != .paused,
              pip?.isPictureInPictureActive != true else { return }
        videoDetached = true
        if !audioOnly, let audio = audioQuality {
            switchedToAudioForBackground = true
            switchTo(audio.url)
        }
        player.play()
    }

    func enteredForeground() {
        guard videoDetached else { return }
        videoDetached = false
        if switchedToAudioForBackground {
            switchedToAudioForBackground = false
            reloadSelected()
        }
    }

    private func applyPiPPolicy() {
        // Background Audio replaces automatic Picture in Picture when leaving the app.
        pip?.canStartPictureInPictureAutomaticallyFromInline = !backgroundAudio
    }

    func stop() {
        saveHistory()
        sleepTask?.cancel()
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        chat.stop()
        hermes.stop()
        proxy?.stop()
        proxy = nil
    }

    private func play(_ url: URL) {
        player.replaceCurrentItem(with: LocalPlaylistLoader.playerItem(for: url))
        player.play()
        captionOptions = []
        selectedCaption = nil
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await self?.refreshCaptions()
        }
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
            chat.videoClock = { [weak self] in
                guard let self, !self.chatOnly else { return nil }
                // Positive offset: show chat earlier.
                return self.player.currentItem?.currentDate()?.addingTimeInterval(ChatTiming.offset)
            }
            chat.connect(login: login, userId: id)
            if let id { hermes.connect(channelId: id, channelLogin: login) }
        }
    }

    /// VOD chat replay, following the playback position (so seeking moves the chat too).
    private func startReplayChat() {
        chat.replay(videoId: request.id) { [weak self] in
            guard let self, self.player.currentItem != nil else { return nil }
            let t = self.player.currentTime()
            return t.isNumeric ? t.seconds + ChatTiming.offset : nil
        }
    }

    /// Picks the quality set for the current connection (Wi-Fi or cellular) in Settings.
    private func applyPreferredQuality() {
        let pref = QualityPreference.current
        switch pref {
        case "auto":
            return
        case "audio":
            setAudioOnly(true)
        default:
            guard let limit = Int(pref) else { return }
            func height(_ q: Quality) -> Int {
                Int(q.name.prefix { $0.isNumber }) ?? (q.id == "chunked" ? 10_000 : 0)
            }
            let options = videoQualities.filter { height($0) > 0 }
            let fit = options.filter { height($0) <= limit }.max { height($0) < height($1) }
                ?? options.min { height($0) < height($1) }
            if let fit, fit != selected { select(fit) }
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }
}

enum DownloadError: LocalizedError {
    case missing
    var errorDescription: String? { "This download is missing or not finished." }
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
    @AppStorage("player.videoStats") private var videoStats = false
    @AppStorage("player.adStats") private var adStats = false
    @State private var showOptions = false
    /// A raid target to open (Join button, or automatically).
    @State private var raidTarget: PlaybackRequest?
    @Environment(\.scenePhase) private var scenePhase
    private let insetX: CGFloat = 50
    private let insetY: CGFloat = 16
    @State private var hideTask: Task<Void, Never>?
    /// Seek bar position while dragging (nil when not dragging).
    @State private var scrubTime: Double?
    @State private var previewImage: UIImage?
    /// Double-tap skip indicator: true = forward, false = back.
    @State private var skipFlash: Bool?
    @State private var skipFlashTask: Task<Void, Never>?

    init(request: PlaybackRequest) {
        _model = StateObject(wrappedValue: PlayerModel(request: request))
    }

    /// Re-opens a player that is already running (from the mini player).
    init(model: PlayerModel) {
        _model = StateObject(wrappedValue: model)
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var bookmarks = BookmarkStore.shared

    private var isLandscapePhone: Bool { verticalSizeClass == .compact }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private let sideChatWidth: CGFloat = 340

    private func sideChat(_ size: CGSize) -> Bool {
        horizontalSizeClass == .regular && !isLandscapePhone && model.hasChat && !model.chatOnly
            && size.width > size.height && size.width >= 900
    }

    var body: some View {
        // One layout for both orientations, so the player view is never torn down on rotation
        // (rotating into fullscreen used to destroy it and break playback).
        GeometryReader { geo in
            // iPad (and other wide, regular-width screens): chat beside the video.
            let side = sideChat(geo.size)
            let videoWidth = side ? geo.size.width - sideChatWidth : geo.size.width
            HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                if model.chatOnly {
                    chatOnlyBar
                } else {
                    playerArea
                        .frame(
                            width: videoWidth,
                            height: isLandscapePhone ? geo.size.height : min(videoWidth * 9 / 16, geo.size.height - 80)
                        )
                        .background(Color.black)
                }
                if !isLandscapePhone || model.chatOnly {
                    infoBar
                    Divider()
                    if !side {
                        if model.request.kind == .live {
                            EventBanner(hermes: model.hermes) { openRaid($0) }
                        }
                        if model.hasChat {
                            ChatView(chat: model.chat)
                                .environment(\.dynamicTypeSize, chatTextSize)
                        } else {
                            Spacer()
                        }
                    } else {
                        Spacer()
                    }
                }
            }
            .frame(width: videoWidth)
            if side {
                Divider()
                VStack(spacing: 0) {
                    if model.request.kind == .live {
                        EventBanner(hermes: model.hermes) { openRaid($0) }
                    }
                    ChatView(chat: model.chat)
                        .environment(\.dynamicTypeSize, chatTextSize)
                }
                .frame(width: sideChatWidth)
            }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .overlay(alignment: .topLeading) {
                if isLandscapePhone && showChat && model.hasChat && !model.chatOnly {
                    chatPanel(in: geo.size)
                }
            }
        }
        .sheet(isPresented: $showOptions) {
            PlayerOptionsSheet(model: model)
        }
        .navigationDestination(isPresented: Binding(
            get: { raidTarget != nil },
            set: { if !$0 { raidTarget = nil } })) {
            if let target = raidTarget { PlayerScreen(request: target) }
        }
        .onChange(of: model.chatOnly) { on in
            if on && isLandscapePhone { model.setOrientation(landscape: false) }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .background: model.enteredBackground()
            case .active: model.enteredForeground()
            default: break
            }
        }
        .ignoresSafeArea(.container, edges: isLandscapePhone ? .all : [])
        .background(Color.black.opacity(isLandscapePhone ? 1 : 0))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(isLandscapePhone ? .hidden : .visible, for: .navigationBar)
        .toolbar(isLandscapePhone ? .hidden : .visible, for: .tabBar)
        .statusBarHidden(isLandscapePhone)
        .task {
            // Opening another stream replaces the mini player.
            if let mini = MiniPlayer.shared.model, mini !== model { MiniPlayer.shared.close() }
            await model.start()
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if model.request.kind == .vod {
                    Button { bookmarks.toggle(model.request) } label: {
                        Image(systemName: bookmarks.contains(model.request.id) ? "bookmark.fill" : "bookmark")
                    }
                }
                if model.request.kind != .offline {
                    Button {
                        MiniPlayer.shared.minimize(model)
                        if MiniPlayer.shared.isExpanded == false { dismiss() }
                    } label: {
                        Image(systemName: "rectangle.bottomhalf.inset.filled")
                    }
                }
            }
        }
        .onAppear { scheduleHide() }
        .onDisappear {
            if !MiniPlayer.shared.keepsPlaying(model) { model.stop() }
        }
    }

    private func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v, lo), hi) }

    private func openRaid(_ raid: HermesClient.Raid) {
        model.hermes.raid = nil
        raidTarget = PlaybackRequest(kind: .live, id: raid.targetLogin, title: "", channelName: raid.targetName)
    }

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

    private var chatOnlyBar: some View {
        HStack {
            Label("Chat only", systemImage: "bubble.left.and.bubble.right.fill")
                .font(.footnote.weight(.semibold))
            Spacer()
            Button("Resume video") { model.setChatOnly(false) }
                .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            PlayerLayerView(player: model.videoDetached ? nil : model.player) { pip in DispatchQueue.main.async { model.pip = pip } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.audioOnly {
                Label("Audio only", systemImage: "speaker.wave.2.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.white.opacity(0.85))
            }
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
            // Tap: show/hide controls. Double-tap the left or right half: skip 10 s.
            HStack(spacing: 0) {
                tapZone(forward: false)
                tapZone(forward: true)
            }
            if let forward = skipFlash {
                Label("10s", systemImage: forward ? "goforward.10" : "gobackward.10")
                    .font(.headline)
                    .foregroundColor(.white)
                    .padding(12)
                    .background(Circle().fill(Color.black.opacity(0.45)))
                    .frame(maxWidth: .infinity, alignment: forward ? .trailing : .leading)
                    .padding(.horizontal, 40)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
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
            if videoStats || (adStats && model.request.kind == .live) {
                PlayerStatsOverlay(model: model, showVideo: videoStats, showAds: adStats && model.request.kind == .live)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(isLandscapePhone ? 16 : 8)
            }
            if showControls { controls }
            if isLandscapePhone && model.request.kind == .live {
                EventBanner(hermes: model.hermes, raidOnly: true) { openRaid($0) }
                    .frame(maxWidth: 420)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 8)
            }
        }
        .clipped()
    }

    private func tapZone(forward: Bool) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                guard model.canSeek else { toggleControls(); return }
                model.skip(by: forward ? 10 : -10)
                skipFlashTask?.cancel()
                withAnimation(.easeOut(duration: 0.15)) { skipFlash = forward }
                skipFlashTask = Task {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    if Task.isCancelled { return }
                    withAnimation(.easeOut(duration: 0.25)) { skipFlash = nil }
                }
            }
            .onTapGesture { toggleControls() }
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

            HStack(spacing: 28) {
                if canSeek {
                    Button { model.skip(by: -10); scheduleHide() } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 56, height: 56)
                    }
                }
                Button {
                    model.togglePlay()
                    scheduleHide()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 36))
                        .foregroundColor(.white)
                        .frame(width: 80, height: 80)
                }
                if canSeek {
                    Button { model.skip(by: 10); scheduleHide() } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 56, height: 56)
                    }
                }
            }

            VStack(spacing: 4) {
                Spacer()
                if canSeek { seekBar }
                HStack(spacing: 18) {
                    if model.request.kind == .live {
                        Button { model.goLive(); scheduleHide() } label: {
                            Label(model.behindLive > 10 ? "Go live" : "Live", systemImage: "dot.radiowaves.left.and.right")
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    Spacer()
                    if isLandscapePhone {
                        Button { showOptions = true } label: {
                            Image(systemName: "gearshape")
                        }
                    }
                    if isLandscapePhone && model.hasChat {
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

    private var canSeek: Bool { model.canSeek }

    private var seekBar: some View {
        let shown = scrubTime ?? model.currentTime
        let live = model.request.kind == .live
        return HStack(spacing: 10) {
            // Live: how far behind live you are.
            Text(live ? "-" + formatTime(model.duration - shown) : formatTime(shown))
            Slider(
                value: Binding(
                    get: { scrubTime ?? model.currentTime },
                    set: { scrubTime = $0 }
                ),
                in: 0...max(model.duration, 1),
                onEditingChanged: { editing in
                    if editing {
                        model.isScrubbing = true
                        hideTask?.cancel()
                    } else {
                        if let target = scrubTime {
                            model.seek(to: target)
                        } else {
                            model.isScrubbing = false
                        }
                        scrubTime = nil
                        scheduleHide()
                    }
                }
            )
            .tint(.white)
            .overlay { chapterTicks.allowsHitTesting(false) }
            .overlay { scrubPreview.allowsHitTesting(false) }
            Text(live ? "LIVE" : formatTime(model.duration))
        }
        .font(.caption.monospacedDigit())
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .onChange(of: scrubTime) { time in
            guard let time, let storyboard = model.storyboard else { previewImage = nil; return }
            Task {
                let image = await storyboard.thumbnail(at: time)
                if scrubTime != nil { previewImage = image }
            }
        }
    }

    /// The slider's track is inset by about the thumb's radius at each end.
    private let thumbInset: CGFloat = 14

    private func trackX(_ seconds: Double, width: CGFloat) -> CGFloat {
        guard model.duration > 0 else { return thumbInset }
        let f = min(max(seconds / model.duration, 0), 1)
        return thumbInset + (width - 2 * thumbInset) * f
    }

    /// Marks where each chapter starts.
    private var chapterTicks: some View {
        GeometryReader { g in
            ForEach(model.chapters.filter { $0.start > 1 }) { c in
                Capsule()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: 2, height: 10)
                    .position(x: trackX(c.start, width: g.size.width), y: g.size.height / 2)
            }
        }
    }

    /// Thumbnail and chapter name above the thumb while dragging.
    @ViewBuilder
    private var scrubPreview: some View {
        if let time = scrubTime, model.request.kind == .vod,
           previewImage != nil || model.chapter(at: time) != nil {
            GeometryReader { g in
                let width: CGFloat = 160
                VStack(spacing: 4) {
                    if let image = previewImage {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: width, height: width * 9 / 16)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white, lineWidth: 1.5))
                    }
                    if let chapter = model.chapter(at: time) {
                        Text(chapter.title)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.black.opacity(0.6)))
                    }
                }
                .frame(width: width)
                .position(
                    x: min(max(trackX(time, width: g.size.width), width / 2), g.size.width - width / 2),
                    y: -(previewImage != nil ? 62 : 14)
                )
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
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

            Button { showOptions = true } label: {
                Label(model.audioOnly ? "Audio" : (model.selected?.name ?? "Auto"), systemImage: "gearshape")
                    .font(.footnote)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

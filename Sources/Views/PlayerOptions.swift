import SwiftUI
import AVFoundation

// MARK: - Options sheet (modeled on the Twitch app's player options)

struct PlayerOptionsSheet: View {
    @ObservedObject var model: PlayerModel
    @AppStorage("player.videoStats") private var videoStats = false
    @AppStorage("player.adStats") private var adStats = false
    @AppStorage("player.lowLatency") private var lowLatency = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.hasChat {
                    Section {
                        NavigationLink {
                            ChatSettingsView()
                        } label: {
                            Label("Chat Settings", systemImage: "gearshape")
                        }
                    }
                }

                if !model.videoQualities.isEmpty {
                    Section("Video & Audio Options") {
                        if model.request.kind != .clip {
                            qualityRow(model.autoDescription,
                                       checked: model.selected == nil && !model.audioOnly && !model.chatOnly) {
                                model.select(nil)
                            }
                        }
                        ForEach(model.videoQualities) { q in
                            qualityRow(q.name,
                                       checked: model.selected?.id == q.id && !model.audioOnly && !model.chatOnly) {
                                model.select(q)
                            }
                        }
                    }
                }

                Section("Playback") {
                    if model.request.kind != .live {
                        Picker("Speed", selection: Binding(
                            get: { model.rate },
                            set: { model.setRate($0) })) {
                            ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { r in
                                Text(r == 1 ? "Normal" : String(format: "%g×", r)).tag(r)
                            }
                        }
                    }
                    Picker(selection: Binding(
                        get: { model.sleepEndsAt == nil ? 0 : -1 },
                        set: { model.setSleepTimer(minutes: $0 > 0 ? $0 : nil) })) {
                        Text("Off").tag(0)
                        if model.sleepEndsAt != nil { Text("On").tag(-1) }
                        ForEach([15, 30, 45, 60, 90, 120], id: \.self) { m in
                            Text(m < 60 ? "\(m) minutes" : (m == 60 ? "1 hour" : String(format: "%g hours", Double(m) / 60))).tag(m)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sleep Timer")
                            if let end = model.sleepEndsAt {
                                Text(timerInterval: Date()...max(end, Date()), countsDown: true)
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !model.chapters.isEmpty {
                        NavigationLink {
                            ChaptersView(model: model)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Chapters")
                                Text(model.chapter(at: model.currentTime)?.title ?? "\(model.chapters.count)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Viewing Options") {
                    if model.request.kind == .live {
                        Toggle("Chat Only", isOn: Binding(
                            get: { model.chatOnly },
                            set: { model.setChatOnly($0) }))
                    }
                    if model.audioQuality != nil {
                        Toggle("Audio Only", isOn: Binding(
                            get: { model.audioOnly },
                            set: { model.setAudioOnly($0) }))
                    }
                    NavigationLink {
                        CaptionsView(model: model)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Closed Captions")
                            Text(model.selectedCaption?.displayName ?? "Off")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if model.request.kind == .live {
                        Toggle(isOn: $lowLatency) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Low Latency")
                                Text("Plays about 5 seconds behind live instead of about 17, so chat lines up sooner. Turn off if the video pauses to load on a weak connection. Applies when the stream reloads.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Toggle("Video Stats", isOn: $videoStats)
                    if model.request.kind == .live {
                        Toggle("Ad Stats", isOn: $adStats)
                    }
                }

                if (model.request.kind == .vod || model.request.kind == .clip), !model.videoQualities.isEmpty {
                    DownloadSection(model: model)
                }

                Section("External Playback Options") {
                    Toggle(isOn: Binding(
                        get: { model.backgroundAudio },
                        set: { model.backgroundAudio = $0 })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Background Audio")
                            Text("When the device's Lock or Home button is pressed, automatically switch to Audio-Only mode and continue playback in the background.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func qualityRow(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if checked {
                    Image(systemName: "checkmark")
                }
            }
            .contentShape(Rectangle())
        }
        .foregroundColor(.primary)
    }
}

// MARK: - Chat settings

struct ChatSettingsView: View {
    @AppStorage("chat.text") private var chatText = 1   // 0 small, 1 medium, 2 large
    @AppStorage("chat.timestamps") private var timestamps = false
    @AppStorage("chat.animatedEmotes") private var animatedEmotes = true
    @AppStorage("chat.statusLine") private var statusLine = true
    @AppStorage("chat.mentionNames") private var mentionNames = ""
    @AppStorage("chat.blockedWords") private var blockedWords = ""
    @AppStorage("chat.delayOffset") private var delayOffset = 0.0
    @AppStorage("chat.autoClaim") private var autoClaim = true
    @AppStorage("chat.followRaids") private var followRaids = false
    @AppStorage("chat.showPolls") private var showPolls = true
    @State private var blockedUsers = ChatFilters.blockedUsers

    var body: some View {
        List {
            Section {
                TextField("Your name, nicknames…", text: $mentionNames)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Highlight Mentions")
            } footer: {
                Text("Messages containing any of these words are highlighted. Separate with commas. Your Twitch name is included automatically when you're logged in.")
            }
            Section {
                TextField("Words or phrases to hide", text: $blockedWords)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                ForEach(blockedUsers, id: \.self) { login in
                    Label(login, systemImage: "person.crop.circle.badge.xmark")
                }
                .onDelete { offsets in
                    blockedUsers.remove(atOffsets: offsets)
                    ChatFilters.blockedUsers = blockedUsers
                }
            } header: {
                Text("Filters")
            } footer: {
                Text("Messages containing these words (comma-separated) are hidden. To hide a user, long-press one of their messages. Swipe a user here to show them again.")
            }
            Section("Text Size") {
                Picker("Text Size", selection: $chatText) {
                    Text("Small").tag(0)
                    Text("Medium").tag(1)
                    Text("Large").tag(2)
                }
                .pickerStyle(.segmented)
            }
            Section {
                Toggle("Show Timestamps", isOn: $timestamps)
                Toggle("Animated Emotes", isOn: $animatedEmotes)
            }
            Section {
                Stepper(value: $delayOffset, in: -15...15, step: 0.5) {
                    Text(delayOffset == 0 ? "In sync" : String(format: "%+.1f s (%@)", delayOffset,
                                                               delayOffset > 0 ? "earlier" : "later"))
                        .monospacedDigit()
                }
            } header: {
                Text("Chat timing")
            } footer: {
                Text("If chat is ahead of or behind the video, nudge it here. Applies to live chat and VOD replay.")
            }
            Section {
                Toggle("Auto-claim channel points bonus", isOn: $autoClaim)
                Toggle("Follow raids automatically", isOn: $followRaids)
                Toggle("Show polls & predictions", isOn: $showPolls)
            } header: {
                Text("Live events")
            } footer: {
                Text("Channel points need you to be logged in. Twitch may refuse claims from apps other than its own; Xtra shows \"Couldn't claim bonus\" when that happens.")
            }
            Section {
                Toggle("Show Status Line", isOn: $statusLine)
            } footer: {
                Text("The small line above chat with sync and emote loading details.")
            }
        }
        .navigationTitle("Chat Settings")
    }
}

// MARK: - Download

struct DownloadSection: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject private var downloads = DownloadStore.shared

    private var itemId: String {
        (model.request.kind == .clip ? "clip-" : "vod-") + model.request.id
    }

    var body: some View {
        Section {
            if let item = downloads.item(itemId) {
                HStack {
                    Text(item.state == .done ? "Downloaded" : item.state == .failed ? "Download failed" : "Downloading…")
                    Spacer()
                    Text(item.state == .downloading ? "\(Int(item.progress * 100))%" : item.quality)
                        .foregroundStyle(.secondary)
                }
                Button("Remove download", role: .destructive) { downloads.delete(itemId) }
            } else {
                Menu {
                    ForEach(model.videoQualities) { q in
                        Button(q.name) {
                            if model.request.kind == .clip {
                                downloads.downloadClip(model.request, quality: q)
                            } else {
                                downloads.downloadVod(model.request, quality: q)
                            }
                        }
                    }
                } label: {
                    Label("Download for offline", systemImage: "arrow.down.circle")
                }
            }
        } header: {
            Text("Download")
        } footer: {
            if model.request.kind == .vod {
                Text("Long VODs are large: about 1–3 GB per hour at 720p–1080p. Downloads continue in the background. Find them in the Downloads tab.")
            }
        }
    }
}

// MARK: - Chapters

struct ChaptersView: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(model.chapters) { chapter in
            Button {
                model.seek(to: chapter.start)
                dismiss()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(chapter.title)
                        Text(Fmt.duration(Int(chapter.start)) +
                             (chapter.duration > 0 ? " · " + Fmt.duration(Int(chapter.duration)) : ""))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.chapter(at: model.currentTime) == chapter {
                        Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .foregroundColor(.primary)
        }
        .navigationTitle("Chapters")
    }
}

// MARK: - Closed captions

struct CaptionsView: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if model.captionOptions.isEmpty {
                Section {
                    Text("Off").foregroundStyle(.secondary)
                } footer: {
                    Text("This stream doesn't include captions.")
                }
            } else {
                row("Off", checked: model.selectedCaption == nil) { model.selectCaption(nil) }
                ForEach(model.captionOptions, id: \.self) { option in
                    row(option.displayName, checked: model.selectedCaption == option) { model.selectCaption(option) }
                }
            }
        }
        .navigationTitle("Closed Captions")
        .task { await model.refreshCaptions() }
    }

    private func row(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            HStack {
                Text(title)
                Spacer()
                if checked { Image(systemName: "checkmark") }
            }
            .contentShape(Rectangle())
        }
        .foregroundColor(.primary)
    }
}

// MARK: - Stats overlays

struct PlayerStatsOverlay: View {
    @ObservedObject var model: PlayerModel
    let showVideo: Bool
    let showAds: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 6) {
                if showVideo { panel(videoLines) }
                if showAds { panel(adLines) }
            }
        }
        .allowsHitTesting(false)
    }

    private func panel(_ lines: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(lines, id: \.0) { line in
                HStack(spacing: 6) {
                    Text(line.0).foregroundStyle(.white.opacity(0.7))
                    Text(line.1).foregroundStyle(.white)
                }
            }
        }
        .font(.system(size: 10, design: .monospaced))
        .padding(6)
        .background(Color.black.opacity(0.65))
        .cornerRadius(6)
    }

    private var videoLines: [(String, String)] {
        let item = model.player.currentItem
        let event = item?.accessLog()?.events.last
        let size = item?.presentationSize ?? .zero
        var lines: [(String, String)] = []
        lines.append(("Resolution", size.height > 0 ? "\(Int(size.width))×\(Int(size.height))" : "—"))
        lines.append(("Quality", model.audioOnly ? "Audio only" : (model.selected?.name ?? "Auto")))
        if let e = event, e.indicatedBitrate > 0 {
            lines.append(("Bitrate", String(format: "%.0f kbps", e.indicatedBitrate / 1000)))
        }
        if let e = event, e.observedBitrate > 0 {
            lines.append(("Bandwidth", String(format: "%.1f Mbps", e.observedBitrate / 1_000_000)))
        }
        if let item, let range = item.loadedTimeRanges.last?.timeRangeValue {
            let ahead = range.end.seconds - item.currentTime().seconds
            if ahead.isFinite { lines.append(("Buffer", String(format: "%.1f s", max(0, ahead)))) }
        }
        if model.request.kind == .live, let date = item?.currentDate() {
            lines.append(("Latency", String(format: "%.1f s", max(0, Date().timeIntervalSince(date)))))
        }
        if let e = event {
            lines.append(("Dropped frames", "\(max(0, e.numberOfDroppedVideoFrames))"))
            lines.append(("Stalls", "\(max(0, e.numberOfStalls))"))
        }
        return lines
    }

    private var adLines: [(String, String)] {
        [
            ("Ad blocking", !model.adFilterActive ? "off" : (model.blockingAds ? "blocking now" : "on")),
            ("Ad-free stream", model.adFreeToken.map { $0 ? "yes" : "no (ads filtered)" } ?? "—"),
            ("Ad breaks blocked", "\(model.adBreaksBlocked)"),
        ]
    }
}

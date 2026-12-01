import SwiftUI

/// Twitch login (for sending chat and importing follows) and app-wide settings.
struct AccountView: View {
    @ObservedObject private var auth = AuthStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var code: AuthStore.DeviceCode?
    @State private var loginTask: Task<Void, Never>?
    @State private var message: String?
    @State private var importing = false
    @State private var showWebLogin = false
    @State private var showAdvanced = !AuthStore.shared.clientId.isEmpty

    var body: some View {
        NavigationStack {
            List {
                if auth.isLoggedIn {
                    loggedIn
                } else {
                    loggedOut
                }
                SettingsSections()
            }
            .navigationTitle("Account & Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onDisappear { loginTask?.cancel() }
    }

    @ViewBuilder
    private var loggedIn: some View {
        Section {
            Label(auth.login ?? "", systemImage: "person.crop.circle.fill")
                .font(.headline)
            Button {
                importing = true
                Task {
                    do {
                        let list = try await auth.followedChannels()
                        let added = FollowStore.shared.add(list)
                        message = "Imported \(added) new channel\(added == 1 ? "" : "s") (\(list.count) followed on Twitch)."
                    } catch {
                        message = error.localizedDescription
                    }
                    importing = false
                }
            } label: {
                HStack {
                    Label("Import follows from Twitch", systemImage: "square.and.arrow.down")
                    if importing { Spacer(); ProgressView() }
                }
            }
            .disabled(importing)
            Button("Log out", role: .destructive) { auth.logout() }
        } header: {
            Text("Twitch account")
        } footer: {
            Text(message ?? "You can send chat messages in live streams. Mentions of your name are highlighted.")
        }
    }

    @ViewBuilder
    private var loggedOut: some View {
        Section {
            if let code {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Enter this code on Twitch:")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(code.userCode)
                        .font(.title.monospaced().bold())
                        .textSelection(.enabled)
                    Button("Open Twitch to approve") { openURL(code.verificationURL) }
                        .buttonStyle(.borderedProminent)
                    HStack(spacing: 6) {
                        ProgressView()
                        Text("Waiting for approval…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                Button("Cancel", role: .cancel) { cancelLogin() }
            } else {
                Button { startLogin() } label: {
                    Label("Log in with Twitch", systemImage: "qrcode")
                }
                Button { showWebLogin = true } label: {
                    Label("Sign in on twitch.tv", systemImage: "globe")
                }
            }
        } header: {
            Text("Log in")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let message { Text(message).foregroundColor(.red) }
                Text("**Log in with Twitch** shows a code to approve on twitch.tv (in Safari or the Twitch app). **Sign in on twitch.tv** opens Twitch's login page here. Either one lets you chat and import your follows.")
            }
        }

        Section {
            DisclosureGroup("Use my own Twitch app", isExpanded: $showAdvanced) {
                TextField("Client ID (optional)", text: $auth.clientId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                Text("If Twitch blocks the app ID Xtra uses, register your own: dev.twitch.tv/console → Register application, OAuth Redirect URL http://localhost, Client Type **Public**. Paste its Client ID here and use **Log in with Twitch**.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Link("Open dev.twitch.tv", destination: URL(string: "https://dev.twitch.tv/console/apps/create")!)
                    .font(.footnote)
            }
        }
        .sheet(isPresented: $showWebLogin) {
            NavigationStack {
                WebLoginView { token in
                    Task {
                        do {
                            try await auth.loginWithWebToken(token)
                            message = nil
                        } catch {
                            message = error.localizedDescription
                        }
                        showWebLogin = false
                    }
                }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Sign in to Twitch")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showWebLogin = false } }
                }
            }
        }
    }

    private func startLogin() {
        message = nil
        loginTask?.cancel()
        loginTask = Task {
            do {
                let c = try await auth.startLogin()
                code = c
                openURL(c.verificationURL)
                try await auth.finishLogin(c)
                code = nil
            } catch is CancellationError {
                code = nil
            } catch {
                code = nil
                message = error.localizedDescription
            }
        }
    }

    private func cancelLogin() {
        loginTask?.cancel()
        code = nil
    }
}

/// Settings that aren't about a single stream.
struct SettingsSections: View {
    @ObservedObject private var alerts = LiveAlerts.shared
    @AppStorage("quality.wifi") private var wifiQuality = "auto"
    @AppStorage("quality.cellular") private var cellQuality = "auto"
    @AppStorage("theme.appearance") private var appearance = 0
    @AppStorage("theme.accent") private var accent = "purple"

    var body: some View {
        Section("Appearance") {
            Picker("Theme", selection: $appearance) {
                Text("System").tag(0)
                Text("Light").tag(1)
                Text("Dark (black)").tag(2)
            }
            Picker("Accent color", selection: $accent) {
                ForEach(Theme.accents, id: \.id) { a in
                    Label { Text(a.name) } icon: { Image(systemName: "circle.fill").foregroundColor(a.color) }
                        .tag(a.id)
                }
            }
        }
        Section {
            Picker("On Wi-Fi", selection: $wifiQuality) {
                ForEach(QualityPreference.options, id: \.value) { Text($0.label).tag($0.value) }
            }
            Picker("On cellular", selection: $cellQuality) {
                ForEach(QualityPreference.options, id: \.value) { Text($0.label).tag($0.value) }
            }
        } header: {
            Text("Default quality")
        } footer: {
            Text("Streams and VODs start at this quality (or the closest below it). You can still change it in the player.")
        }
        Section {
            Toggle("Go-live alerts", isOn: $alerts.enabled)
        } header: {
            Text("Notifications")
        } footer: {
            if alerts.permissionDenied {
                Text("Notifications are off for Xtra. Turn them on in iOS Settings → Notifications → Xtra.")
                    .foregroundColor(.red)
            } else {
                Text("Notifies you when a channel you follow goes live. iOS decides when Xtra can check in the background (usually every 15–60 minutes, more often the more you use the app), so alerts can be late. Background App Refresh must be on.")
            }
        }
    }
}

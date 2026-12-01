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
            TextField("Client ID", text: $auth.clientId)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())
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
                Button("Log in with Twitch") { startLogin() }
                    .disabled(auth.clientId.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Log in")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let message { Text(message).foregroundColor(.red) }
                Text("Logging in lets you send chat messages and import your Twitch follows. It uses your own free Twitch developer app:")
                Text("1. Go to dev.twitch.tv/console and register an application.\n2. Name: anything (e.g. \"My Xtra\"). OAuth Redirect URL: http://localhost. Category: Application Integration. Client Type: **Public**.\n3. Open the app, copy its Client ID, and paste it above.")
                Link("Open dev.twitch.tv", destination: URL(string: "https://dev.twitch.tv/console/apps/create")!)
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

    var body: some View {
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

import SwiftUI
import UIKit

/// Checks GitHub for a newer build of the app.
///
/// Every push to main builds an IPA and publishes it as a GitHub Release tagged "build-<n>",
/// where <n> is the workflow run number. The same number is baked into the app as
/// CFBundleVersion, so a release with a higher number is a newer build.
@MainActor
final class UpdateChecker: ObservableObject {
    struct Update: Identifiable {
        let id: Int          // build number
        let notes: String    // the commit message it was built from
        let ipaURL: URL
    }

    static let repo = "JesusDeJoseArellano/Xtraios"
    static let flareStoreSigner = URL(string: "https://flarestore.app/signer")!

    @Published var available: Update?
    private var lastCheck: Date?
    /// "Later" hides this build until the app is relaunched.
    private var dismissedBuild = 0

    var currentBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    func check() async {
        // At most every 10 minutes (GitHub allows 60 unauthenticated API calls an hour).
        if let last = lastCheck, Date().timeIntervalSince(last) < 600 { return }
        lastCheck = Date()

        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let build = Int(tag.replacingOccurrences(of: "build-", with: "")),
              build > currentBuild, build > dismissedBuild,
              let assets = json["assets"] as? [[String: Any]],
              let ipa = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".ipa") == true }),
              let link = ipa["browser_download_url"] as? String,
              let url = URL(string: link) else { return }

        let notes = (json["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        available = Update(id: build, notes: notes, ipaURL: url)
    }

    /// Copies the IPA link and opens FlareStore's signer, where it goes in the URL field.
    func installWithFlareStore(_ update: Update) {
        UIPasteboard.general.string = update.ipaURL.absoluteString
        UIApplication.shared.open(Self.flareStoreSigner)
    }

    func copyLink(_ update: Update) {
        UIPasteboard.general.string = update.ipaURL.absoluteString
    }

    func dismiss(_ update: Update) {
        dismissedBuild = update.id
        available = nil
    }
}

/// Shows the "Update available" prompt and checks on launch and whenever the app comes back.
struct UpdatePrompt: ViewModifier {
    @StateObject private var updater = UpdateChecker()
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task { await updater.check() }
            .onChange(of: scenePhase) { phase in
                if phase == .active { Task { await updater.check() } }
            }
            .alert(
                "Update available",
                isPresented: Binding(
                    get: { updater.available != nil },
                    set: { if !$0 { updater.available = nil } }
                ),
                presenting: updater.available
            ) { update in
                Button("Install with FlareStore") { updater.installWithFlareStore(update) }
                Button("Copy IPA link") { updater.copyLink(update) }
                Button("Later", role: .cancel) { updater.dismiss(update) }
            } message: { update in
                let changes = update.notes.isEmpty ? "" : "\n\n\(update.notes)"
                Text("Build \(update.id) is ready (you have \(updater.currentBuild)).\(changes)\n\nInstall copies the IPA link and opens FlareStore's signer: tap URL and paste it.")
            }
    }
}

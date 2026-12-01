import SwiftUI
import UIKit

/// Explicitly allows rotation, so it doesn't depend on what the generated Info.plist contains.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        LiveAlerts.shared.registerAtLaunch()
        _ = DownloadStore.shared   // reconnect to background downloads
        return true
    }

    /// iOS relaunched the app to deliver finished background downloads.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        DownloadStore.shared.backgroundCompletion = completionHandler
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        .allButUpsideDown
    }
}

@main
struct XtraApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Bigger image cache so thumbnails and emotes don't reload constantly.
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 256 * 1024 * 1024
        )
    }

    var body: some Scene {
        WindowGroup {
            ThemedRoot()
        }
    }
}

/// Applies Appearance and Accent color from Settings.
struct ThemedRoot: View {
    @AppStorage("theme.appearance") private var appearance = 0   // 0 system, 1 light, 2 dark
    @AppStorage("theme.accent") private var accent = "purple"

    var body: some View {
        RootView()
            .modifier(UpdatePrompt())
            .preferredColorScheme(appearance == 1 ? .light : appearance == 2 ? .dark : nil)
            .tint(Theme.color(accent))
    }
}

enum Theme {
    static let accents: [(id: String, name: String, color: Color)] = [
        ("purple", "Twitch purple", Color(red: 0.57, green: 0.27, blue: 1.0)),
        ("blue", "Blue", .blue), ("teal", "Teal", .teal), ("green", "Green", .green),
        ("orange", "Orange", .orange), ("pink", "Pink", .pink), ("red", "Red", .red),
    ]

    static func color(_ id: String) -> Color {
        accents.first { $0.id == id }?.color ?? accents[0].color
    }
}

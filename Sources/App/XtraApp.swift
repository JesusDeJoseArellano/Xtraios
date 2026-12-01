import SwiftUI
import UIKit

/// Explicitly allows rotation, so it doesn't depend on what the generated Info.plist contains.
final class AppDelegate: NSObject, UIApplicationDelegate {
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
            RootView()
                .modifier(UpdatePrompt())
        }
    }
}

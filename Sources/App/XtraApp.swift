import SwiftUI

@main
struct XtraApp: App {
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
        }
    }
}

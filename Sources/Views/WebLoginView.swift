import SwiftUI
import WebKit

/// Twitch's own login page. Once you're signed in, the site sets an "auth-token" cookie
/// (an OAuth token for twitch.tv), which is handed back to the app.
struct WebLoginView: UIViewRepresentable {
    let onToken: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onToken: onToken) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Fresh, private session each time, so an old login isn't picked up.
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        context.coordinator.start(watching: view)
        view.load(URLRequest(url: URL(string: "https://www.twitch.tv/login")!))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onToken: (String) -> Void
        private var timer: Timer?
        private var delivered = false

        init(onToken: @escaping (String) -> Void) { self.onToken = onToken }

        func start(watching view: WKWebView) {
            // The cookie can appear without a page load (the login form uses XHR), so poll.
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak view] _ in
                guard let view else { return }
                self?.check(view)
            }
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            check(webView)
        }

        private func check(_ view: WKWebView) {
            guard !delivered else { return }
            view.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.delivered,
                      let cookie = cookies.first(where: { $0.name == "auth-token" && $0.domain.hasSuffix("twitch.tv") }),
                      !cookie.value.isEmpty else { return }
                self.delivered = true
                self.stop()
                self.onToken(cookie.value)
            }
        }
    }
}

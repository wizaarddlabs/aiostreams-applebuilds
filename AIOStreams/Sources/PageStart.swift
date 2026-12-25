import Foundation
import WebKit

/// Where the page starts: the bundled web app, the address it believes it has, and what it had saved.
enum PageStart {
    /// The app's links (`aiostreams://...`), which the page opens (AppDelegate, RootViewController.openLink).
    static let linkScheme = "aiostreams"
    /// The address the page believes it has, as upstream's Apple app gives it: `.invalid` never resolves, so
    /// nothing leaves for it.
    static let address = "https://ios.aiostreams.invalid/index.html"

    /// The standalone web app, copied in by scripts/build-web.sh.
    static var folder: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("web", isDirectory: true)
    }

    /// Where the renderer keeps the page's saved data (RendererView: Application Support/page).
    static var dataFolder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("page", isDirectory: true)
    }
}

/**
 * Sign-ins and settings the page saved while a web view drew it (up to 1.5.x), at the web view's origin
 * `aiostreams://localhost`. The renderer keeps its own, so on the first start with it they're read from WebKit
 * once and put back before the page reads them; without this, an update would sign everyone out.
 */
@MainActor
enum WebKitStorage {
    private static let movedKey = "renderer.webkitStorageMoved"
    private static let origin = URL(string: "aiostreams://localhost/blank.html")!

    /// Saved data still to put back, as a script that runs before the page's own; nil once moved.
    static func seedScript() async -> String? {
        guard !UserDefaults.standard.bool(forKey: movedKey) else { return nil }
        guard let kept = await read(), !kept.isEmpty, let json = JSON.encode(["v": kept]) else {
            // Nothing there: a new install, or already empty.
            UserDefaults.standard.set(true, forKey: movedKey)
            return nil
        }
        AppLog.info("app", "putting back \(kept.count) saved values from the web view")
        return """
        (() => {
          try {
            if (localStorage.length > 0) return;
            const kept = \(json).v;
            for (const key of Object.keys(kept)) localStorage.setItem(key, kept[key]);
          } catch (error) {
            console.warn('saved data: ' + error);
          }
        })();
        """
    }

    /**
     * The page has started with the data put back. The renderer writes localStorage a moment after a change, so
     * this is marked a while later; WebKit's copy is left where it is, in case.
     */
    static func moved() {
        guard !UserDefaults.standard.bool(forKey: movedKey) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            UserDefaults.standard.set(true, forKey: movedKey)
        }
    }

    /// localStorage at the old origin, read in a web view that loads an empty page there.
    private static func read() async -> [String: String]? {
        let reader = Reader()
        return await reader.read(origin)
    }

    @MainActor
    private final class Reader: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        private var webView: WKWebView?
        private var done: CheckedContinuation<[String: String]?, Never>?

        func read(_ url: URL) async -> [String: String]? {
            await withCheckedContinuation { continuation in
                done = continuation
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .default()
                configuration.setURLSchemeHandler(self, forURLScheme: url.scheme ?? PageStart.linkScheme)
                let webView = WKWebView(frame: .zero, configuration: configuration)
                webView.navigationDelegate = self
                self.webView = webView
                webView.load(URLRequest(url: url))
                // An answer, or none, within a few seconds: the page doesn't wait on WebKit for long.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finish(nil) }
            }
        }

        private func finish(_ kept: [String: String]?) {
            guard let done else { return }
            self.done = nil
            webView?.navigationDelegate = nil
            webView = nil
            done.resume(returning: kept)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let script = """
            JSON.stringify(Object.fromEntries(
              Array.from({ length: localStorage.length }, (_, i) => localStorage.key(i))
                .map((key) => [key, localStorage.getItem(key)])))
            """
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                let text = result as? String
                let kept = text.flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
                self?.finish(kept)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finish(nil)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(nil)
        }

        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            guard let url = task.request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "text/html; charset=utf-8"])
            else { return task.didFailWithError(URLError(.badURL)) }
            task.didReceive(response)
            task.didReceive(Data("<!doctype html><title></title>".utf8))
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    }
}

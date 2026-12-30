import UIKit
import WebKit

private final class WeakTVMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// Renders the dedicated full-bleed 16:9 TV experience (Standby / Video-only / Time-Up)
/// on an HDMI-connected external display, reusing the cached 2-layer YouTube ad blocker.
final class ExternalDisplayViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let instanceID = UUID()

    private var tvWebView: WKWebView?
    private(set) var isPageReady = false
    private var isTornDown = false
    private var didStartSetup = false

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        // Defer WKWebView setup onto the next runloop turn so UIKit finishes attaching
        // the external display scene before WebKit allocates GPU/media surfaces.
        DispatchQueue.main.async { [weak self] in
            self?.setupTVWebViewIfNeeded()
        }
    }

    deinit {
        // Never call ExternalDisplayManager or retain self during deinit!
        // Teardown is performed explicitly from ExternalDisplaySceneDelegate.sceneDidDisconnect.
        tvWebView?.navigationDelegate = nil
        tvWebView?.uiDelegate = nil
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        isPageReady = false

        if let wv = tvWebView {
            wv.stopLoading()
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "tvBridge")
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.loadHTMLString("", baseURL: nil)
            wv.removeFromSuperview()
            tvWebView = nil
        }
    }

    private func setupTVWebViewIfNeeded() {
        guard !didStartSetup, !isTornDown else { return }
        didStartSetup = true

        ExternalDisplayManager.shared.attachTV(self)

        let contentController = WKUserContentController()

        // Same Layer 2 YouTube Ad Blocker for all frames on TV
        let ytAdBlockScript = WKUserScript(
            source: YouTubeAdBlocker.adBlockUserScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        contentController.addUserScript(ytAdBlockScript)
        contentController.add(WeakTVMessageHandler(self), name: "tvBridge")

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = .recommended

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.isUserInteractionEnabled = false

        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        self.tvWebView = wv

        let group = DispatchGroup()
        var compiledRules: WKContentRuleList?
        var tvURL = LocalWebServer.shared.tvURL

        group.enter()
        YouTubeAdBlocker.compileRuleList { ruleList in
            compiledRules = ruleList
            group.leave()
        }

        group.enter()
        LocalWebServer.shared.start { _ in
            tvURL = LocalWebServer.shared.tvURL
            group.leave()
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self, !self.isTornDown, let webView = self.tvWebView else { return }
            if let rules = compiledRules {
                webView.configuration.userContentController.add(rules)
            }
            let req = URLRequest(url: tvURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            webView.load(req)
        }
    }

    func dispatchCommand(_ payload: [String: Any]) {
        guard !isTornDown, let webView = tvWebView else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        let js = "if (window.__handleTVCommand) { window.__handleTVCommand(\(json)); }"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard !isTornDown,
              message.name == "tvBridge",
              let body = message.body as? [String: Any] else {
            return
        }
        if let event = body["event"] as? String, event == "ready" {
            isPageReady = true
            ExternalDisplayManager.shared.markTVReady(instanceID: instanceID)
            return
        }
        ExternalDisplayManager.shared.forwardEventToIPad(body)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard !isTornDown, let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()

        if scheme == "about" || scheme == "blob" || scheme == "data" {
            decisionHandler(.allow)
            return
        }

        if navigationAction.targetFrame?.isMainFrame == true {
            decisionHandler((host == "localhost" || host == "127.0.0.1") ? .allow : .cancel)
            return
        }

        for adFrag in YouTubeAdBlocker.blockedAdHostFragments {
            if host.contains(adFrag) {
                decisionHandler(.cancel)
                return
            }
        }

        let allowedSubframeSuffixes = [
            "localhost",
            "127.0.0.1",
            "youtube.com",
            "youtube-nocookie.com",
            "youtu.be",
            "googlevideo.com",
            "ytimg.com",
            "google.com",
            "gstatic.com",
            "ggpht.com"
        ]
        let isAllowed = allowedSubframeSuffixes.contains { host == $0 || host.hasSuffix(".\($0)") }
        decisionHandler(isAllowed ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isTornDown else { return }
        isPageReady = false
        LocalWebServer.shared.ensureRunning()
        let req = URLRequest(url: LocalWebServer.shared.tvURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        webView.load(req)
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        return nil
    }
}

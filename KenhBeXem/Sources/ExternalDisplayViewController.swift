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
    private var nativeTimeUpOverlay: UIView?
    private var isNativeTimeUpVisible = false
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
        isNativeTimeUpVisible = false

        nativeTimeUpOverlay?.removeFromSuperview()
        nativeTimeUpOverlay = nil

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

    private func setupNativeTimeUpOverlayIfNeeded() {
        guard nativeTimeUpOverlay == nil else { return }

        let overlay = UIView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.backgroundColor = UIColor(red: 11.0/255.0, green: 22.0/255.0, blue: 40.0/255.0, alpha: 1.0)
        // Keep mounted and pre-laid-out at alpha 0 while unlocked so showing it during
        // lock-screen HDMI background execution requires only an alpha change (no CATransaction.flush).
        overlay.isHidden = false
        overlay.alpha = 0.0
        overlay.isUserInteractionEnabled = false

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = UIColor(red: 19.0/255.0, green: 35.0/255.0, blue: 62.0/255.0, alpha: 0.96)
        card.layer.cornerRadius = 32
        card.layer.borderWidth = 2
        card.layer.borderColor = UIColor(red: 255.0/255.0, green: 140.0/255.0, blue: 26.0/255.0, alpha: 0.45).cgColor
        overlay.addSubview(card)

        let iconLbl = UILabel()
        iconLbl.translatesAutoresizingMaskIntoConstraints = false
        iconLbl.text = "⏰"
        iconLbl.font = UIFont.systemFont(ofSize: 88)
        iconLbl.textAlignment = .center

        let titleLbl = UILabel()
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        titleLbl.text = "Hết giờ xem rồi!"
        titleLbl.font = UIFont.systemFont(ofSize: 48, weight: .heavy)
        titleLbl.textColor = .white
        titleLbl.textAlignment = .center
        titleLbl.numberOfLines = 0

        let subLbl = UILabel()
        subLbl.translatesAutoresizingMaskIntoConstraints = false
        subLbl.text = "Đã hết thời gian xem video của bé.\nNhờ bố mẹ mở khóa trên iPad để xem tiếp nhé!"
        subLbl.font = UIFont.systemFont(ofSize: 26, weight: .semibold)
        subLbl.textColor = UIColor(white: 1.0, alpha: 0.84)
        subLbl.textAlignment = .center
        subLbl.numberOfLines = 0

        let badgeLbl = UILabel()
        badgeLbl.translatesAutoresizingMaskIntoConstraints = false
        badgeLbl.text = "  🔒 Chờ bố mẹ nhập mã PIN trên iPad  "
        badgeLbl.font = UIFont.systemFont(ofSize: 22, weight: .bold)
        badgeLbl.textColor = UIColor(red: 255.0/255.0, green: 214.0/255.0, blue: 153.0/255.0, alpha: 1.0)
        badgeLbl.backgroundColor = UIColor(red: 255.0/255.0, green: 140.0/255.0, blue: 26.0/255.0, alpha: 0.20)
        badgeLbl.layer.cornerRadius = 18
        badgeLbl.clipsToBounds = true
        badgeLbl.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [iconLbl, titleLbl, subLbl, badgeLbl])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 20
        stack.setCustomSpacing(28, after: subLbl)
        card.addSubview(stack)

        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            card.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            card.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, multiplier: 0.78),
            card.widthAnchor.constraint(greaterThanOrEqualToConstant: 560),

            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 48),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -48),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 48),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -48),

            badgeLbl.heightAnchor.constraint(equalToConstant: 48)
        ])

        view.layoutIfNeeded()
        self.nativeTimeUpOverlay = overlay
    }

    /// Shows the native UIKit Time-Up screen directly on the HDMI display and suspends
    /// WebKit media playback at the native layer — works immediately even while the iPad screen is locked.
    /// IMPORTANT: Always pass non-nil `{}` completionHandlers to WKWebView media APIs; WebKit on iOS/iPadOS 15-17
    /// crashes with EXC_BAD_ACCESS (NULL block dereference) when `completionHandler: nil` is passed.
    func showNativeTimeUpOverlay() {
        let block: () -> Void = { [weak self] in
            guard let self = self, !self.isTornDown else { return }
            self.setupNativeTimeUpOverlayIfNeeded()
            if let overlay = self.nativeTimeUpOverlay {
                overlay.isHidden = false
                overlay.alpha = 1.0
                self.view.bringSubviewToFront(overlay)
                self.view.setNeedsLayout()
                self.view.setNeedsDisplay()
            }
            let wasAlreadyVisible = self.isNativeTimeUpVisible
            self.isNativeTimeUpVisible = true
            if !wasAlreadyVisible {
                if let wv = self.tvWebView {
                    if #available(iOS 15.0, *) {
                        wv.pauseAllMediaPlayback(completionHandler: {})
                        wv.setAllMediaPlaybackSuspended(true, completionHandler: {})
                        wv.closeAllMediaPresentations(completionHandler: {})
                    }
                }
                self.dispatchCommand(["type": "timeUp"])
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// Hides the native UIKit Time-Up screen and resumes WebKit media capability.
    func hideNativeTimeUpOverlay() {
        let block: () -> Void = { [weak self] in
            guard let self = self, !self.isTornDown else { return }
            let wasVisible = self.isNativeTimeUpVisible
            self.isNativeTimeUpVisible = false
            self.nativeTimeUpOverlay?.alpha = 0.0
            self.view.setNeedsDisplay()
            if wasVisible, let wv = self.tvWebView {
                if #available(iOS 15.0, *) {
                    wv.setAllMediaPlaybackSuspended(false, completionHandler: {})
                }
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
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
        setupNativeTimeUpOverlayIfNeeded()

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

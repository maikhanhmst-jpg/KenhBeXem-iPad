import Foundation
import UIKit
import WebKit

/// Weak trampoline to prevent WKUserContentController from retaining MobileHLSStreamExtractor.
private final class WeakExtractorMessageHandler: NSObject, WKScriptMessageHandler {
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

/// v40 (Hướng 1 — iPad Background Audio Fix):
/// On iPadOS, the visible WKWebView runs in Desktop mode (MSE `blob:` streams) so users get full manual
/// 1080p/2K/4K resolution controls. However, MSE `blob:` streams cannot be handed off to native AVPlayer.
/// When InnerTube API cannot provide a clean playable stream for the active video on iPad, this lightweight
/// off-screen Mobile-mode WKWebView (with MediaSource disabled, muted, zero audio output) loads the same
/// YouTube embed origin for ~1-2 seconds, captures the signed iOS HLS `.m3u8` URL (identical to iPhone),
/// and immediately resets to `about:blank` so RAM/CPU stay minimal and foreground playback is untouched.
final class MobileHLSStreamExtractor: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = MobileHLSStreamExtractor()

    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1"

    private weak var hostContainerView: UIView?
    private var webView: WKWebView?
    private var activeExtractionId = UUID()
    private var activeVideoId = ""
    private var activeCompletion: ((URL, String) -> Void)?
    private var timeoutWorkItem: DispatchWorkItem?
    private var hostRetryCount = 0

    private override init() {
        super.init()
    }

    func attachHostView(_ view: UIView) {
        let block: () -> Void = { [weak self] in
            self?.hostContainerView = view
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func cancel() {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.activeExtractionId = UUID()
            self.activeVideoId = ""
            self.activeCompletion = nil
            self.timeoutWorkItem?.cancel()
            self.timeoutWorkItem = nil
            self.resetWebViewToBlank()
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// Extracts a genuine signed HLS `.m3u8` URL for `videoId` silently in the background while user watches in foreground.
    func extractHLS(videoId: String, completion: @escaping (URL, String) -> Void) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            guard videoId.count == 11, let hostView = self.hostContainerView else { return }

            // Avoid restarting if already extracting the exact same video
            if self.activeVideoId == videoId, self.timeoutWorkItem != nil {
                self.activeCompletion = completion
                return
            }

            let extractionId = UUID()
            self.activeExtractionId = extractionId
            self.activeVideoId = videoId
            self.activeCompletion = completion
            self.hostRetryCount = 0
            self.timeoutWorkItem?.cancel()

            let wv = self.ensureWebView(in: hostView)
            self.loadEmbedPage(videoId: videoId, useStandardHost: false, in: wv)

            // If nocookie has not emitted an HLS URL after 3.5s, retry standard youtube.com once
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                guard let self = self,
                      self.activeExtractionId == extractionId,
                      self.activeVideoId == videoId,
                      self.hostRetryCount == 0,
                      let currentWV = self.webView else {
                    return
                }
                self.hostRetryCount = 1
                self.loadEmbedPage(videoId: videoId, useStandardHost: true, in: currentWV)
            }

            // Self-destruct after 8 seconds so hidden WebView never lingers or wastes battery
            let timeout = DispatchWorkItem { [weak self] in
                guard let self = self, self.activeExtractionId == extractionId else { return }
                self.activeVideoId = ""
                self.activeCompletion = nil
                self.timeoutWorkItem = nil
                self.resetWebViewToBlank()
            }
            self.timeoutWorkItem = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: timeout)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func ensureWebView(in hostView: UIView) -> WKWebView {
        if let existing = webView {
            if existing.superview !== hostView {
                existing.removeFromSuperview()
                hostView.insertSubview(existing, at: 0)
            }
            return existing
        }

        let ucc = WKUserContentController()
        let script = WKUserScript(
            source: Self.extractorScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        ucc.addUserScript(script)
        ucc.add(WeakExtractorMessageHandler(self), name: "hlsExtractBridge")

        let cfg = WKWebViewConfiguration()
        // v41 FIX: Isolate mobile extractor storage so mobile cookies/prefs NEVER pollute iPad Desktop MSE quality!
        cfg.websiteDataStore = .nonPersistent()
        cfg.userContentController = ucc
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsAirPlayForMediaPlayback = false
        cfg.allowsPictureInPictureMediaPlayback = false
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        // CRITICAL: Force Mobile mode so YouTube serves native iOS HLS `.m3u8` instead of Desktop MSE `blob:`
        cfg.defaultWebpagePreferences.preferredContentMode = .mobile

        let wv = WKWebView(frame: CGRect(x: -4, y: -4, width: 2, height: 2), configuration: cfg)
        wv.customUserAgent = Self.mobileUserAgent
        wv.navigationDelegate = self
        wv.alpha = 0.01
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.isUserInteractionEnabled = false
        hostView.insertSubview(wv, at: 0)
        self.webView = wv
        return wv
    }

    private func loadEmbedPage(videoId: String, useStandardHost: Bool, in wv: WKWebView) {
        let baseURL = LocalWebServer.shared.baseURL
        let origin = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let host = useStandardHost ? "https://www.youtube.com" : "https://www.youtube-nocookie.com"
        let encodedOrigin = origin.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? origin
        let embedSrc = "\(host)/embed/\(videoId)?autoplay=1&mute=1&playsinline=1&controls=0&rel=0&iv_load_policy=3&enablejsapi=1&origin=\(encodedOrigin)"
        let html = """
        <!DOCTYPE html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head>
        <body style="margin:0;padding:0;background:#000;">
        <iframe src="\(embedSrc)" width="2" height="2" frameborder="0" allow="autoplay; encrypted-media" playsinline></iframe>
        </body></html>
        """
        wv.loadHTMLString(html, baseURL: baseURL)
    }

    private func resetWebViewToBlank() {
        guard let wv = webView else { return }
        if #available(iOS 15.0, *) {
            wv.pauseAllMediaPlayback(completionHandler: {})
        }
        wv.stopLoading()
        wv.loadHTMLString("<!DOCTYPE html><html><body></body></html>", baseURL: nil)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "hlsExtractBridge",
              let body = message.body as? [String: Any],
              let urlStr = body["url"] as? String,
              urlStr.hasPrefix("https://"),
              !urlStr.contains("ump=1"),
              !urlStr.contains("sabr=1"),
              let url = URL(string: urlStr) else {
            return
        }

        let isHLS = urlStr.contains(".m3u8") || urlStr.contains("manifest.googlevideo.com")
        guard isHLS else { return }

        let reportedVid = (body["videoId"] as? String) ?? ""
        guard !activeVideoId.isEmpty else { return }
        if reportedVid.count == 11 && reportedVid != activeVideoId {
            return
        }

        let ua = (body["userAgent"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.mobileUserAgent
        let cb = activeCompletion
        activeExtractionId = UUID()
        activeVideoId = ""
        activeCompletion = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        resetWebViewToBlank()
        cb?(url, ua)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()
        if scheme == "about" || scheme == "data" || scheme == "blob" {
            decisionHandler(.allow)
            return
        }
        for adFrag in YouTubeAdBlocker.blockedAdHostFragments {
            if host.contains(adFrag) {
                decisionHandler(.cancel)
                return
            }
        }
        let allowed = [
            "127.0.0.1", "localhost",
            "youtube.com", "youtube-nocookie.com",
            "googlevideo.com", "ytimg.com",
            "google.com", "gstatic.com", "ggpht.com"
        ]
        let ok = allowed.contains { host == $0 || host.hasSuffix(".\($0)") }
        decisionHandler(ok ? .allow : .cancel)
    }

    // MARK: - Silent Mobile HLS Extractor Script

    private static let extractorScriptSource: String = #"""
    (function () {
      'use strict';
      var host = '';
      try { host = (location.hostname || '').toLowerCase(); } catch (e) {}
      if (!/(^|\.)youtube(-nocookie)?\.com$/.test(host)) return;
      if (window.__kbxHlsExtractorLoaded) return;
      window.__kbxHlsExtractorLoaded = true;

      // 1) Disable MSE so YouTube embed MUST deliver native iOS HLS (.m3u8) instead of blob: streams
      try {
        Object.defineProperty(window, 'MediaSource', { configurable: true, get: function () { return undefined; } });
        Object.defineProperty(window, 'ManagedMediaSource', { configurable: true, get: function () { return undefined; } });
      } catch (e) {}

      // 2) Keep page visible & force strict mute so extractor never emits sound or disrupts foreground audio
      try {
        Object.defineProperty(document, 'hidden', { configurable: true, get: function () { return false; } });
        Object.defineProperty(document, 'visibilityState', { configurable: true, get: function () { return 'visible'; } });
      } catch (e) {}

      var sent = false;
      var foundVid = '';

      function isValidId(id) {
        return typeof id === 'string' && /^[a-zA-Z0-9_-]{11}$/.test(id);
      }

      function detectVid() {
        if (isValidId(foundVid)) return foundVid;
        try {
          var pm = (location.pathname || '').match(/\/embed\/([a-zA-Z0-9_-]{11})/);
          if (pm && pm[1]) return pm[1];
        } catch (e) {}
        return '';
      }

      function emitHLS(rawUrl, vid) {
        if (sent) return;
        if (typeof rawUrl !== 'string' || rawUrl.indexOf('https://') !== 0) return;
        if (rawUrl.indexOf('.m3u8') === -1 && rawUrl.indexOf('manifest.googlevideo.com') === -1) return;
        if (rawUrl.indexOf('ump=1') !== -1 || rawUrl.indexOf('sabr=1') !== -1) return;
        sent = true;
        try {
          var vids = document.querySelectorAll('video, audio');
          for (var i = 0; i < vids.length; i++) {
            try { vids[i].muted = true; vids[i].volume = 0; vids[i].pause(); } catch (e) {}
          }
        } catch (e) {}
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hlsExtractBridge) {
            window.webkit.messageHandlers.hlsExtractBridge.postMessage({
              url: rawUrl,
              videoId: isValidId(vid) ? vid : detectVid(),
              userAgent: navigator.userAgent || ''
            });
          }
        } catch (e) {}
      }

      function inspectObj(obj) {
        if (sent || !obj || typeof obj !== 'object') return;
        try {
          if (obj.videoDetails && isValidId(obj.videoDetails.videoId)) {
            foundVid = obj.videoDetails.videoId;
          }
          if (obj.streamingData && typeof obj.streamingData.hlsManifestUrl === 'string') {
            emitHLS(obj.streamingData.hlsManifestUrl, foundVid);
          }
          if (obj.playerResponse && typeof obj.playerResponse === 'object') {
            inspectObj(obj.playerResponse);
          }
        } catch (e) {}
      }

      // Hook ytInitialPlayerResponse & JSON.parse
      try {
        var initResp = window.ytInitialPlayerResponse;
        if (initResp) inspectObj(initResp);
        Object.defineProperty(window, 'ytInitialPlayerResponse', {
          configurable: true,
          get: function () { return initResp; },
          set: function (v) { initResp = v; inspectObj(v); }
        });
      } catch (e) {}

      try {
        var origParse = JSON.parse;
        JSON.parse = function () {
          var res = origParse.apply(this, arguments);
          if (!sent && res && typeof res === 'object' && (res.streamingData || res.playerResponse)) {
            inspectObj(res);
          }
          return res;
        };
      } catch (e) {}

      // Hook fetch & XHR for .m3u8 manifests or /youtubei/v1/player
      try {
        var origFetch = window.fetch;
        if (typeof origFetch === 'function') {
          window.fetch = function (input) {
            var u = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            if (u) emitHLS(u, '');
            var p = origFetch.apply(this, arguments);
            if (!sent && u && u.indexOf('/youtubei/v1/player') !== -1) {
              p.then(function (resp) {
                try {
                  resp.clone().text().then(function (t) {
                    if (t && t.indexOf('hlsManifestUrl') !== -1) {
                      try { inspectObj(JSON.parse(t)); } catch (e) {}
                    }
                  }).catch(function () {});
                } catch (e) {}
              }).catch(function () {});
            }
            return p;
          };
        }
      } catch (e) {}

      try {
        var origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (m, u) {
          if (typeof u === 'string') emitHLS(u, '');
          return origOpen.apply(this, arguments);
        };
      } catch (e) {}

      // Hook HTMLMediaElement src & play so we catch HLS URL instantly and stay 100% muted
      try {
        var srcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (srcDesc && srcDesc.set) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            get: function () { return srcDesc.get.call(this); },
            set: function (val) {
              try { this.muted = true; this.volume = 0; } catch (e) {}
              if (typeof val === 'string') emitHLS(val, '');
              return srcDesc.set.call(this, val);
            }
          });
        }
        var origPlay = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function () {
          try {
            this.muted = true;
            this.volume = 0;
            var s = this.currentSrc || this.src || '';
            if (s) emitHLS(s, '');
            if (sent) {
              this.pause();
              return Promise.resolve();
            }
          } catch (e) {}
          return origPlay.apply(this, arguments);
        };
      } catch (e) {}

      function scanVideos() {
        if (sent) return;
        var vids = document.querySelectorAll('video');
        for (var i = 0; i < vids.length; i++) {
          var v = vids[i];
          try {
            v.muted = true;
            v.volume = 0;
            var s = v.currentSrc || v.src || '';
            if (s) emitHLS(s, '');
          } catch (e) {}
        }
      }

      setInterval(scanVideos, 200);
    })();
    """#
}

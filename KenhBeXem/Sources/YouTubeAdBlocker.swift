import Foundation
import WebKit

/// Two-layer native YouTube Ad Blocker for WKWebView:
/// - Layer 1 (WKContentRuleList): Blocks ad/tracking network endpoints & hides ad overlays natively in WebKit.
/// - Layer 2 (WKUserScript): Strips ad metadata from YouTube player JSON/fetch/XHR responses + fast-forwards/skips any fallback video ads.
enum YouTubeAdBlocker {
    static let ruleListIdentifier = "com.kenhbexem.youtube.adblock.v26"

    static let blockedAdHostFragments: [String] = [
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "adservice.google."
    ]

    static let contentRuleListJSON: String = """
    [
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*doubleclick\\\\.net/" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*googlesyndication\\\\.com/" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*googleadservices\\\\.com/" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*google-analytics\\\\.com/" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*googletagmanager\\\\.com/" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*adservice\\\\.google\\\\." },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*youtube(-nocookie)?\\\\.com/pagead/" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*youtube(-nocookie)?\\\\.com/api/stats/ads" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*youtube(-nocookie)?\\\\.com/api/stats/atr" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*youtube(-nocookie)?\\\\.com/get_midroll_info" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^https?://([a-z0-9-]+\\\\.)*youtube(-nocookie)?\\\\.com/ptracking" },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": ".*",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": {
          "type": "css-display-none",
          "selector": ".ytp-ad-overlay-container, .ytp-ad-text-overlay, .ytp-ad-player-overlay, .ytp-ad-player-overlay-layout, .ytp-ad-image-overlay, .ytp-ad-module, .video-ads, .ytp-ce-element, .ytp-pause-overlay, .ytp-scroll-min, .ytp-watermark, .ytp-show-tiles"
        }
      }
    ]
    """

    static let adBlockUserScriptSource: String = #"""
    (function () {
      'use strict';
      var host = '';
      try { host = (location.hostname || '').toLowerCase(); } catch (e) {}
      if (!/(^|\.)youtube(-nocookie)?\.com$/.test(host)) return;
      if (window.__kbxYtAdBlockLoaded) return;
      window.__kbxYtAdBlockLoaded = true;

      // v37: Prevent YouTube from pausing playback when screen locks or app enters background
      try {
        Object.defineProperty(document, 'hidden', { configurable: true, get: function () { return false; } });
        Object.defineProperty(document, 'visibilityState', { configurable: true, get: function () { return 'visible'; } });
        Object.defineProperty(document, 'webkitHidden', { configurable: true, get: function () { return false; } });
        Object.defineProperty(document, 'webkitVisibilityState', { configurable: true, get: function () { return 'visible'; } });
        var origDocAdd = Document.prototype.addEventListener;
        Document.prototype.addEventListener = function (type) {
          if (type === 'visibilitychange' || type === 'webkitvisibilitychange') return;
          return origDocAdd.apply(this, arguments);
        };
        var origWinAdd = Window.prototype.addEventListener;
        Window.prototype.addEventListener = function (type) {
          if (type === 'visibilitychange' || type === 'webkitvisibilitychange' || type === 'pagehide') return;
          return origWinAdd.apply(this, arguments);
        };
        window.addEventListener('message', function (ev) {
          try {
            var d = ev && ev.data;
            if (d && d.__kbxCmd === 'resumeBgAudio') {
              var vids = document.querySelectorAll('video');
              for (var i = 0; i < vids.length; i++) {
                var v = vids[i];
                if (v && v.paused && !v.ended) {
                  var p = v.play();
                  if (p && typeof p.catch === 'function') p.catch(function () {});
                }
              }
            }
          } catch (e) {}
        });
      } catch (e) {}

      var AD_KEYS = ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams'];

      function pruneAds(obj) {
        if (!obj || typeof obj !== 'object') return obj;
        try {
          for (var i = 0; i < AD_KEYS.length; i++) {
            var k = AD_KEYS[i];
            if (Object.prototype.hasOwnProperty.call(obj, k)) {
              obj[k] = Array.isArray(obj[k]) ? [] : undefined;
            }
          }
          if (obj.playerResponse && typeof obj.playerResponse === 'object') {
            pruneAds(obj.playerResponse);
          }
        } catch (e) {}
        return obj;
      }

      // 1) Trap window.ytInitialPlayerResponse
      try {
        var initialVal = window.ytInitialPlayerResponse;
        if (initialVal) pruneAds(initialVal);
        Object.defineProperty(window, 'ytInitialPlayerResponse', {
          configurable: true,
          get: function () { return initialVal; },
          set: function (v) { initialVal = pruneAds(v); }
        });
      } catch (e) {}

      // 2) Prune player ad structures inside JSON.parse
      try {
        var origParse = JSON.parse;
        JSON.parse = function () {
          var parsed = origParse.apply(this, arguments);
          if (parsed && typeof parsed === 'object') {
            if (parsed.adPlacements || parsed.playerAds || parsed.adSlots || parsed.playerResponse) {
              pruneAds(parsed);
            }
          }
          return parsed;
        };
      } catch (e) {}

      // 3) Intercept fetch() for /youtubei/v1/player and /get_video_info
      try {
        var origFetch = window.fetch;
        if (typeof origFetch === 'function') {
          window.fetch = function (input, init) {
            var url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            var isPlayerApi = url.indexOf('/youtubei/v1/player') !== -1 || url.indexOf('/get_video_info') !== -1;
            var p = origFetch.apply(this, arguments);
            if (!isPlayerApi) return p;
            return p.then(function (resp) {
              try {
                var clone = resp.clone();
                return clone.text().then(function (txt) {
                  if (txt.indexOf('adPlacements') === -1 && txt.indexOf('playerAds') === -1 && txt.indexOf('adSlots') === -1) {
                    return resp;
                  }
                  var data = JSON.parse(txt);
                  pruneAds(data);
                  var headers = new Headers(resp.headers);
                  headers.delete('content-length');
                  return new Response(JSON.stringify(data), {
                    status: resp.status,
                    statusText: resp.statusText,
                    headers: headers
                  });
                }).catch(function () { return resp; });
              } catch (e) {
                return resp;
              }
            });
          };
        }
      } catch (e) {}

      // 4) Intercept XMLHttpRequest for /youtubei/v1/player
      try {
        var origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          this.__kbxUrl = typeof url === 'string' ? url : '';
          return origOpen.apply(this, arguments);
        };
        var textDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, 'responseText');
        if (textDesc && textDesc.get) {
          Object.defineProperty(XMLHttpRequest.prototype, 'responseText', {
            configurable: true,
            get: function () {
              var raw = textDesc.get.call(this);
              if (this.__kbxUrl && this.__kbxUrl.indexOf('/youtubei/v1/player') !== -1 && typeof raw === 'string') {
                if (raw.indexOf('adPlacements') !== -1 || raw.indexOf('playerAds') !== -1 || raw.indexOf('adSlots') !== -1) {
                  try {
                    return JSON.stringify(pruneAds(JSON.parse(raw)));
                  } catch (e) {}
                }
              }
              return raw;
            }
          });
        }
      } catch (e) {}

      // 5) Inject clean CSS inside YouTube iframe
      function injectCleanCss() {
        if (document.getElementById('kbx-yt-clean-css')) return;
        var st = document.createElement('style');
        st.id = 'kbx-yt-clean-css';
        st.textContent =
          '.ytp-ad-overlay-container,.ytp-ad-text-overlay,.ytp-ad-player-overlay,' +
          '.ytp-ad-player-overlay-layout,.ytp-ad-image-overlay,.ytp-ad-module,' +
          '.video-ads,.ytp-ce-element,.ytp-pause-overlay,.ytp-scroll-min,' +
          '.ytp-watermark,.ytp-show-tiles,.ytp-endscreen-content{display:none!important;opacity:0!important;pointer-events:none!important;}';
        (document.head || document.documentElement).appendChild(st);
      }

      // 6) Fallback watchdog: if an inline ad still starts, mute + fast-forward + click skip
      var inAd = false;
      var savedMuted = false;
      var SKIP_SELECTORS = [
        '.ytp-ad-skip-button',
        '.ytp-ad-skip-button-modern',
        '.ytp-skip-ad-button',
        '.ytp-ad-skip-button-slot button',
        '.ytp-ad-overlay-close-button'
      ].join(',');

      function sweepAds() {
        var player = document.querySelector('.html5-video-player');
        var video = document.querySelector('video.html5-main-video') || document.querySelector('video');
        var adActive = Boolean(
          (player && (player.classList.contains('ad-showing') || player.classList.contains('ad-interrupting'))) ||
          document.querySelector('.ytp-ad-player-overlay, .ytp-ad-player-overlay-layout, .ytp-ad-preview-container')
        );

        if (adActive) {
          if (!inAd && video) {
            inAd = true;
            savedMuted = Boolean(video.muted);
          }
          if (video) {
            try {
              video.muted = true;
              if (isFinite(video.duration) && video.duration > 0.2) {
                video.currentTime = Math.max(video.currentTime, video.duration - 0.05);
              }
              if (video.playbackRate < 16) video.playbackRate = 16;
            } catch (e) {}
          }
          var skipBtns = document.querySelectorAll(SKIP_SELECTORS);
          for (var i = 0; i < skipBtns.length; i++) {
            try { skipBtns[i].click(); } catch (e) {}
          }
        } else if (inAd) {
          inAd = false;
          if (video) {
            try {
              video.playbackRate = 1;
              video.muted = savedMuted;
            } catch (e) {}
          }
        }
      }

      function startObservers() {
        injectCleanCss();
        sweepAds();
        try {
          var mo = new MutationObserver(function () {
            injectCleanCss();
            sweepAds();
          });
          mo.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class'] });
        } catch (e) {}
        setInterval(sweepAds, 250);
      }

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', startObservers, { once: true });
      } else {
        startObservers();
      }
    })();
    """#

    private static var cachedRuleList: WKContentRuleList?
    private static var pendingCompletions: [(WKContentRuleList?) -> Void] = []
    private static var isCompiling = false

    static func compileRuleList(completion: @escaping (WKContentRuleList?) -> Void) {
        DispatchQueue.main.async {
            if let cached = cachedRuleList {
                completion(cached)
                return
            }
            pendingCompletions.append(completion)
            guard !isCompiling else { return }
            isCompiling = true

            var didFinish = false
            let finish: (WKContentRuleList?) -> Void = { list in
                DispatchQueue.main.async {
                    guard !didFinish else { return }
                    didFinish = true
                    self.cachedRuleList = list
                    self.isCompiling = false
                    let callbacks = self.pendingCompletions
                    self.pendingCompletions.removeAll()
                    callbacks.forEach { $0(list) }
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                if !didFinish {
                    finish(nil)
                }
            }

            WKContentRuleListStore.default().lookUpContentRuleList(forIdentifier: ruleListIdentifier) { existing, _ in
                if let existing = existing {
                    finish(existing)
                    return
                }
                WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: ruleListIdentifier,
                    encodedContentRuleList: contentRuleListJSON
                ) { ruleList, _ in
                    finish(ruleList)
                }
            }
        }
    }
}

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

      // v37/v38: Prevent YouTube JS from pausing prematurely during brief screen-lock transition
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
      } catch (e) {}

      // v38: Passive stream URL observer for native AVPlayer background audio handoff
      var reportedStreamUrls = {};
      var currentIframeVideoId = '';

      function isValidYtId(id) {
        return typeof id === 'string' && /^[a-zA-Z0-9_-]{11}$/.test(id);
      }

      function detectCurrentVideoId() {
        try {
          var player = document.querySelector('.html5-video-player');
          if (player && typeof player.getVideoData === 'function') {
            var vd = player.getVideoData();
            if (vd && isValidYtId(vd.video_id)) {
              currentIframeVideoId = vd.video_id;
              return vd.video_id;
            }
          }
        } catch (e) {}
        try {
          var link = document.querySelector('a.ytp-title-link[href*="v="]');
          if (link && link.href) {
            var m = link.href.match(/[?&]v=([a-zA-Z0-9_-]{11})/);
            if (m && m[1]) {
              currentIframeVideoId = m[1];
              return m[1];
            }
          }
        } catch (e) {}
        if (isValidYtId(currentIframeVideoId)) return currentIframeVideoId;
        try {
          var pm = (location.pathname || '').match(/\/embed\/([a-zA-Z0-9_-]{11})/);
          if (pm && pm[1]) return pm[1];
        } catch (e) {}
        return '';
      }

      function reportStreamCandidate(rawUrl, kind, explicitVid, fromVideoElement) {
        try {
          if (typeof rawUrl !== 'string' || rawUrl.indexOf('https://') !== 0) return;
          if (rawUrl.indexOf('ump=1') !== -1 || rawUrl.indexOf('sabr=1') !== -1) return;
          if (rawUrl.indexOf('doubleclick.net') !== -1 || rawUrl.indexOf('&oad=') !== -1) return;
          var vid = isValidYtId(explicitVid) ? explicitVid : detectCurrentVideoId();
          var dedupKey = (vid || '_') + '|' + kind + '|' + (fromVideoElement ? '1' : '0') + '|' + rawUrl.slice(0, 160);
          if (reportedStreamUrls[dedupKey]) return;
          reportedStreamUrls[dedupKey] = true;
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nativeBridge) {
            window.webkit.messageHandlers.nativeBridge.postMessage({
              action: 'captureMediaStream',
              videoId: vid || '',
              url: rawUrl,
              kind: kind || 'video_src',
              userAgent: navigator.userAgent || '',
              fromVideoElement: Boolean(fromVideoElement)
            });
          }
        } catch (e) {}
      }

      function cleanSniffedGooglevideoUrl(rawUrl) {
        try {
          if (typeof rawUrl !== 'string' || rawUrl.indexOf('https://') !== 0) return;
          if (rawUrl.indexOf('manifest.googlevideo.com') !== -1 && rawUrl.indexOf('.m3u8') !== -1) {
            reportStreamCandidate(rawUrl, 'hls', '');
            return;
          }
          if (rawUrl.indexOf('.googlevideo.com/videoplayback') === -1) return;
          if (rawUrl.indexOf('ump=1') !== -1 || rawUrl.indexOf('sabr=1') !== -1) return;
          var low = rawUrl.toLowerCase();
          var isAudioMp4 = low.indexOf('mime=audio%2fmp4') !== -1 || low.indexOf('mime=audio/mp4') !== -1;
          if (!isAudioMp4) return;
          var parsed = new URL(rawUrl);
          parsed.searchParams.delete('range');
          parsed.searchParams.delete('rn');
          parsed.searchParams.delete('rbuf');
          reportStreamCandidate(parsed.toString(), 'audio_sniffed', '');
        } catch (e) {}
      }

      function inspectPlayerResponseStreams(obj) {
        try {
          if (!obj || typeof obj !== 'object') return;
          var vd = obj.videoDetails;
          var vid = (vd && isValidYtId(vd.videoId)) ? vd.videoId : '';
          if (vid) currentIframeVideoId = vid;
          var sd = obj.streamingData;
          if (!sd || typeof sd !== 'object') return;
          if (typeof sd.hlsManifestUrl === 'string' && sd.hlsManifestUrl.indexOf('https://') === 0) {
            reportStreamCandidate(sd.hlsManifestUrl, 'hls', vid);
          }
          if (Array.isArray(sd.adaptiveFormats)) {
            var bestAudio = null;
            var bestScore = -1;
            for (var i = 0; i < sd.adaptiveFormats.length; i++) {
              var f = sd.adaptiveFormats[i];
              if (!f || typeof f.url !== 'string' || f.url.indexOf('https://') !== 0) continue;
              if (f.url.indexOf('ump=1') !== -1 || f.url.indexOf('sabr=1') !== -1) continue;
              var mime = String(f.mimeType || '').toLowerCase();
              if (mime.indexOf('audio/mp4') !== 0) continue;
              var sc = 100;
              if (f.audioTrack) {
                sc += f.audioTrack.audioIsDefault ? 50 : -30;
              } else {
                sc += 50;
              }
              if (f.itag === 140) sc += 30;
              if (sc > bestScore) {
                bestScore = sc;
                bestAudio = f.url;
              }
            }
            if (bestAudio) reportStreamCandidate(bestAudio, 'audio_mp4', vid);
          }
          if (Array.isArray(sd.formats)) {
            for (var j = 0; j < sd.formats.length; j++) {
              var mf = sd.formats[j];
              if (!mf || typeof mf.url !== 'string' || mf.url.indexOf('https://') !== 0) continue;
              if (mf.url.indexOf('ump=1') !== -1 || mf.url.indexOf('sabr=1') !== -1) continue;
              if (String(mf.mimeType || '').toLowerCase().indexOf('video/mp4') === 0) {
                reportStreamCandidate(mf.url, 'mux_mp4', vid);
                break;
              }
            }
          }
        } catch (e) {}
      }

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
          if (obj.streamingData) {
            inspectPlayerResponseStreams(obj);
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
            if (parsed.adPlacements || parsed.playerAds || parsed.adSlots || parsed.playerResponse || parsed.streamingData) {
              pruneAds(parsed);
            }
          }
          return parsed;
        };
      } catch (e) {}

      // 3) Intercept fetch() for /youtubei/v1/player, /get_video_info, and passive googlevideo audio sniff
      try {
        var origFetch = window.fetch;
        if (typeof origFetch === 'function') {
          window.fetch = function (input, init) {
            var url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
            if (url && url.indexOf('googlevideo.com') !== -1) {
              cleanSniffedGooglevideoUrl(url);
            }
            var isPlayerApi = url.indexOf('/youtubei/v1/player') !== -1 || url.indexOf('/get_video_info') !== -1;
            var p = origFetch.apply(this, arguments);
            if (!isPlayerApi) return p;
            return p.then(function (resp) {
              try {
                var clone = resp.clone();
                return clone.text().then(function (txt) {
                  var hasAds = txt.indexOf('adPlacements') !== -1 || txt.indexOf('playerAds') !== -1 || txt.indexOf('adSlots') !== -1;
                  var hasStream = txt.indexOf('streamingData') !== -1;
                  if (!hasAds && !hasStream) return resp;
                  var data = JSON.parse(txt);
                  pruneAds(data);
                  if (!hasAds) return resp;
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

      // 4) Intercept XMLHttpRequest for /youtubei/v1/player & passive googlevideo audio sniff
      try {
        var origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          this.__kbxUrl = typeof url === 'string' ? url : '';
          if (this.__kbxUrl && this.__kbxUrl.indexOf('googlevideo.com') !== -1) {
            cleanSniffedGooglevideoUrl(this.__kbxUrl);
          }
          return origOpen.apply(this, arguments);
        };
        var textDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, 'responseText');
        if (textDesc && textDesc.get) {
          Object.defineProperty(XMLHttpRequest.prototype, 'responseText', {
            configurable: true,
            get: function () {
              var raw = textDesc.get.call(this);
              if (this.__kbxUrl && this.__kbxUrl.indexOf('/youtubei/v1/player') !== -1 && typeof raw === 'string') {
                var hasAds = raw.indexOf('adPlacements') !== -1 || raw.indexOf('playerAds') !== -1 || raw.indexOf('adSlots') !== -1;
                var hasStream = raw.indexOf('streamingData') !== -1;
                if (hasAds || hasStream) {
                  try {
                    var parsed = pruneAds(JSON.parse(raw));
                    if (hasAds) return JSON.stringify(parsed);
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

      // 6) v42/v43: Clear any leftover yt-player-quality localStorage override from v39-v41, and support
      //    automatic Device-MAX ABR ceiling (iPad Pro: hd1440, HDMI TV: hd2160) with zero floor lock on weak Wi-Fi.
      try { window.localStorage.removeItem('yt-player-quality'); } catch (e) {}

      var QUALITY_RANK = ['highres', 'hd2160', 'hd1440', 'hd1080', 'hd720', 'large', 'medium', 'small', 'tiny'];
      var HD_LEVELS = { highres: true, hd2160: true, hd1440: true, hd1080: true, hd720: true };
      var maxQualityCeiling = '';
      var maxQualityVideoId = '';
      var maxQualityAttempts = 0;
      var maxQualityRelaxed = false;
      var maxQualityStallTimer = null;
      var maxQualityTargetApplied = '';

      function pickTargetMaxQuality(levels, ceiling) {
        if (!Array.isArray(levels) || levels.length === 0) return '';
        var hasHD = false;
        for (var i = 0; i < levels.length; i++) {
          if (HD_LEVELS[levels[i]]) { hasHD = true; break; }
        }
        if (!hasHD) return '';
        var ceilIdx = QUALITY_RANK.indexOf(ceiling);
        if (ceilIdx < 0) ceilIdx = QUALITY_RANK.indexOf('hd1080');
        var bestIdx = 999;
        var bestLevel = '';
        for (var j = 0; j < levels.length; j++) {
          var idx = QUALITY_RANK.indexOf(levels[j]);
          if (idx >= 0 && idx >= ceilIdx && idx < bestIdx) {
            bestIdx = idx;
            bestLevel = levels[j];
          }
        }
        if (bestLevel) return bestLevel;
        // If all available levels are somehow above ceiling, pick lowest available HD level
        for (var k = QUALITY_RANK.length - 1; k >= 0; k--) {
          if (HD_LEVELS[QUALITY_RANK[k]] && levels.indexOf(QUALITY_RANK[k]) !== -1) {
            return QUALITY_RANK[k];
          }
        }
        return '';
      }

      function pickLowestAvailableQuality(levels) {
        if (!Array.isArray(levels) || levels.length === 0) return 'tiny';
        for (var i = QUALITY_RANK.length - 1; i >= 0; i--) {
          if (levels.indexOf(QUALITY_RANK[i]) !== -1) return QUALITY_RANK[i];
        }
        return 'tiny';
      }

      function resetMaxQualityForVideo(vid) {
        if (vid && vid !== maxQualityVideoId) {
          maxQualityVideoId = vid;
          maxQualityAttempts = 0;
          maxQualityRelaxed = false;
          maxQualityTargetApplied = '';
          clearTimeout(maxQualityStallTimer);
          maxQualityStallTimer = null;
        }
      }

      function applyAutoMaxQualityIfReady(forceTry) {
        if (!maxQualityCeiling || inAd) return;
        try {
          var player = document.querySelector('.html5-video-player');
          if (!player || typeof player.getAvailableQualityLevels !== 'function') return;
          var vid = detectCurrentVideoId();
          resetMaxQualityForVideo(vid);
          if (maxQualityRelaxed) return;
          if (!forceTry && maxQualityAttempts >= 6) return;

          var levels = player.getAvailableQualityLevels();
          var target = pickTargetMaxQuality(levels, maxQualityCeiling);
          if (!target) return;

          var curQ = typeof player.getPlaybackQuality === 'function' ? player.getPlaybackQuality() : '';
          if (curQ === target && maxQualityTargetApplied === target) return;

          maxQualityAttempts++;
          maxQualityTargetApplied = target;
          if (typeof player.setPlaybackQualityRange === 'function') {
            player.setPlaybackQualityRange(target, target);
          }
          if (typeof player.setPlaybackQuality === 'function') {
            player.setPlaybackQuality(target);
          }
        } catch (e) {}
      }

      function bindMaxQualityStallGuard(video) {
        if (!video || video.__kbxMaxQBound) return;
        video.__kbxMaxQBound = true;
        function clearStall() {
          clearTimeout(maxQualityStallTimer);
          maxQualityStallTimer = null;
        }
        video.addEventListener('playing', function () {
          clearStall();
          applyAutoMaxQualityIfReady(false);
        }, { passive: true });
        video.addEventListener('loadeddata', function () {
          clearStall();
          applyAutoMaxQualityIfReady(false);
        }, { passive: true });
        video.addEventListener('timeupdate', clearStall, { passive: true });
        video.addEventListener('waiting', function () {
          if (!maxQualityTargetApplied || maxQualityRelaxed || inAd) return;
          if (maxQualityStallTimer) return;
          maxQualityStallTimer = setTimeout(function () {
            maxQualityStallTimer = null;
            if (!maxQualityTargetApplied || maxQualityRelaxed || inAd) return;
            try {
              var player = document.querySelector('.html5-video-player');
              if (!player || typeof player.setPlaybackQualityRange !== 'function') return;
              var levels = typeof player.getAvailableQualityLevels === 'function' ? player.getAvailableQualityLevels() : [];
              var low = pickLowestAvailableQuality(levels);
              maxQualityRelaxed = true;
              player.setPlaybackQualityRange(low, maxQualityTargetApplied);
            } catch (e) {}
          }, 6500);
        }, { passive: true });
      }

      window.addEventListener('message', function (ev) {
        try {
          var d = ev && ev.data;
          if (!d || typeof d !== 'object' || d.__kbxCmd !== 'setMaxQuality') return;
          var ceil = String(d.ceiling || '');
          if (QUALITY_RANK.indexOf(ceil) === -1) return;
          if (maxQualityCeiling !== ceil) {
            maxQualityCeiling = ceil;
            maxQualityAttempts = 0;
            maxQualityRelaxed = false;
            maxQualityTargetApplied = '';
          }
          applyAutoMaxQualityIfReady(true);
        } catch (e) {}
      });

      // 7) Fallback watchdog: if an inline ad still starts, mute + fast-forward + click skip;
      //    when normal video is active, passively capture video.currentSrc (direct HLS/MP4 on iPhone iOS 15-16).
      var inAd = false;
      var savedMuted = false;
      var SKIP_SELECTORS = [
        '.ytp-ad-skip-button',
        '.ytp-ad-skip-button-modern',
        '.ytp-skip-ad-button',
        '.ytp-ad-skip-button-slot button',
        '.ytp-ad-overlay-close-button'
      ].join(',');

      function captureLiveVideoElementSrc(video) {
        if (!video) return;
        try {
          var src = video.currentSrc || video.src || '';
          if (src && src.indexOf('https://') === 0) {
            var kind = src.indexOf('.m3u8') !== -1 ? 'hls' : 'video_src';
            reportStreamCandidate(src, kind, detectCurrentVideoId(), true);
          }
          if (!video.__kbxSrcBound) {
            video.__kbxSrcBound = true;
            ['loadedmetadata', 'loadeddata', 'play', 'playing'].forEach(function (evName) {
              video.addEventListener(evName, function () {
                if (!inAd) {
                  var s = video.currentSrc || video.src || '';
                  if (s && s.indexOf('https://') === 0) {
                    reportStreamCandidate(s, s.indexOf('.m3u8') !== -1 ? 'hls' : 'video_src', detectCurrentVideoId(), true);
                  }
                }
              }, { passive: true });
            });
          }
        } catch (e) {}
      }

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
        } else {
          if (inAd) {
            inAd = false;
            if (video) {
              try {
                video.playbackRate = 1;
                video.muted = savedMuted;
              } catch (e) {}
            }
          }
          if (video) {
            captureLiveVideoElementSrc(video);
            bindMaxQualityStallGuard(video);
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
        setInterval(function () { applyAutoMaxQualityIfReady(false); }, 1200);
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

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

      // 6) v39: YouTube Resolution Controller (Auto = prioritize highest available for network + Manual override)
      var QUALITY_ORDER = ['highres', 'hd2160', 'hd1440', 'hd1080', 'hd720', 'large', 'medium', 'small', 'tiny'];
      var VALID_QUALITIES = {
        auto: true, highres: true, hd2160: true, hd1440: true,
        hd1080: true, hd720: true, large: true, medium: true, small: true, tiny: true
      };
      var desiredQuality = 'auto';
      var lastQualityVid = '';
      var lastAppliedQualityKey = '';
      var qualityAppliedCount = 0;
      var lastQualityReportSig = '';
      var lastQualityTickAt = 0;

      function normalizeQualityPref(q) {
        var s = String(q || 'auto').toLowerCase().trim();
        return VALID_QUALITIES[s] ? s : 'auto';
      }

      function writeYtStorageQuality(q) {
        if (!q || q === 'auto') return;
        try {
          var now = Date.now();
          var payload = JSON.stringify({
            data: q,
            expiration: now + 30 * 24 * 60 * 60 * 1000,
            creation: now
          });
          window.localStorage.setItem('yt-player-quality', payload);
        } catch (e) {}
      }

      function getCleanAvailableQualities(player) {
        try {
          if (!player || typeof player.getAvailableQualityLevels !== 'function') return [];
          var raw = player.getAvailableQualityLevels();
          if (!Array.isArray(raw)) return [];
          var out = [];
          for (var i = 0; i < raw.length; i++) {
            var lv = String(raw[i] || '').toLowerCase();
            if (lv && out.indexOf(lv) === -1) out.push(lv);
          }
          return out;
        } catch (e) {
          return [];
        }
      }

      function pickHighestAvailableQuality(avail) {
        if (!Array.isArray(avail) || !avail.length) return '';
        for (var i = 0; i < QUALITY_ORDER.length; i++) {
          if (avail.indexOf(QUALITY_ORDER[i]) !== -1) return QUALITY_ORDER[i];
        }
        for (var j = 0; j < avail.length; j++) {
          if (avail[j] !== 'auto') return avail[j];
        }
        return '';
      }

      function pickClosestAvailableQuality(target, avail) {
        if (!Array.isArray(avail) || !avail.length) return target;
        if (avail.indexOf(target) !== -1) return target;
        var idx = QUALITY_ORDER.indexOf(target);
        if (idx === -1) return pickHighestAvailableQuality(avail) || target;
        for (var d = idx + 1; d < QUALITY_ORDER.length; d++) {
          if (avail.indexOf(QUALITY_ORDER[d]) !== -1) return QUALITY_ORDER[d];
        }
        for (var u = idx - 1; u >= 0; u--) {
          if (avail.indexOf(QUALITY_ORDER[u]) !== -1) return QUALITY_ORDER[u];
        }
        return pickHighestAvailableQuality(avail) || target;
      }

      function reportQualityInfo(force) {
        try {
          if (!window.parent || window.parent === window) return;
          var player = document.querySelector('.html5-video-player');
          var video = document.querySelector('video.html5-main-video') || document.querySelector('video');
          var avail = getCleanAvailableQualities(player);
          var cur = '';
          try {
            if (player && typeof player.getPlaybackQuality === 'function') {
              cur = String(player.getPlaybackQuality() || '').toLowerCase();
            }
          } catch (e) {}
          var actualHeight = (video && isFinite(video.videoHeight) && video.videoHeight > 0) ? Math.round(video.videoHeight) : 0;
          var vid = detectCurrentVideoId();
          var sig = vid + '|' + desiredQuality + '|' + cur + '|' + actualHeight + '|' + avail.join(',');
          if (!force && sig === lastQualityReportSig) return;
          lastQualityReportSig = sig;
          window.parent.postMessage({
            __kbxEvt: 'ytQualityInfo',
            videoId: vid,
            desired: desiredQuality,
            current: cur,
            actualHeight: actualHeight,
            available: avail
          }, '*');
        } catch (e) {}
      }

      var HD_QUALITIES = { highres: true, hd2160: true, hd1440: true, hd1080: true, hd720: true };

      function applyDesiredQuality(force) {
        try {
          var player = document.querySelector('.html5-video-player');
          if (!player) return;
          var vid = detectCurrentVideoId();
          if (vid && vid !== lastQualityVid) {
            lastQualityVid = vid;
            qualityAppliedCount = 0;
            lastAppliedQualityKey = '';
          }
          var avail = getCleanAvailableQualities(player);
          var key = (vid || '_') + '|' + desiredQuality + '|' + avail.join(',');
          if (!force && key === lastAppliedQualityKey && qualityAppliedCount >= 3) {
            return;
          }
          var hasConcreteLevels = avail.some(function (lv) { return lv !== 'auto'; });

          if (desiredQuality === 'auto') {
            // v41 FIX: Never cap Auto ceiling down to 360p ('medium')/480p ('large') during initial load!
            // Always keep the upper bound at HD (>= hd720) or 'hd2160' so YouTube upgrades to 720p/1080p/4K as soon as ready.
            var highest = pickHighestAvailableQuality(avail);
            var ceiling = (highest && HD_QUALITIES[highest]) ? highest : 'hd2160';
            writeYtStorageQuality(ceiling);
            if (typeof player.setPlaybackQualityRange === 'function') {
              try { player.setPlaybackQualityRange('small', ceiling); } catch (e) {}
            }
            if (typeof player.setPlaybackQuality === 'function' && highest && HD_QUALITIES[highest]) {
              try { player.setPlaybackQuality(highest); } catch (e) {}
            }
          } else {
            var target = hasConcreteLevels ? pickClosestAvailableQuality(desiredQuality, avail) : desiredQuality;
            writeYtStorageQuality(target);
            if (typeof player.setPlaybackQualityRange === 'function') {
              try { player.setPlaybackQualityRange(target, target); } catch (e) {}
            }
            if (typeof player.setPlaybackQuality === 'function') {
              try { player.setPlaybackQuality(target); } catch (e) {}
            }
          }

          lastAppliedQualityKey = key;
          qualityAppliedCount += 1;
          reportQualityInfo(Boolean(force));
        } catch (e) {}
      }

      try {
        window.addEventListener('message', function (ev) {
          var d = ev && ev.data;
          if (!d || typeof d !== 'object') return;
          if (d.__kbxCmd === 'setYtQuality') {
            desiredQuality = normalizeQualityPref(d.quality);
            qualityAppliedCount = 0;
            lastAppliedQualityKey = '';
            applyDesiredQuality(true);
            setTimeout(function () { applyDesiredQuality(false); reportQualityInfo(true); }, 650);
            setTimeout(function () { applyDesiredQuality(false); reportQualityInfo(true); }, 1800);
          } else if (d.__kbxCmd === 'queryYtQuality') {
            reportQualityInfo(true);
          }
        });
      } catch (e) {}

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
            ['loadedmetadata', 'loadeddata', 'play', 'playing', 'resize'].forEach(function (evName) {
              video.addEventListener(evName, function () {
                if (!inAd) {
                  var s = video.currentSrc || video.src || '';
                  if (s && s.indexOf('https://') === 0) {
                    reportStreamCandidate(s, s.indexOf('.m3u8') !== -1 ? 'hls' : 'video_src', detectCurrentVideoId(), true);
                  }
                  if (evName === 'playing' || evName === 'loadeddata') {
                    applyDesiredQuality(false);
                  }
                  reportQualityInfo(false);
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
          }
          var now = Date.now();
          if (now - lastQualityTickAt >= 1200) {
            lastQualityTickAt = now;
            applyDesiredQuality(false);
            reportQualityInfo(false);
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

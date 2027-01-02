import AVFoundation
import Foundation
import MediaPlayer
import UIKit

/// Native AVPlayer background audio handoff engine (iOS 15.0+ compatible: iPhone 7 Plus, XS Max, iPad Pro).
/// v39 (Hướng 1):
/// - Pre-warms a muted, paused AVPlayer in foreground (zero AVAudioSession touch, zero extra data streaming)
///   so TLS connection & HLS/MP4 headers are already ready before the user locks the screen.
/// - Starts a silent pre-seek at `sceneWillResignActive` (300–500ms head-start during lock/swipe animation).
/// - Promotes the warm AVPlayer immediately at `sceneDidEnterBackground` via `playImmediately(atRate: 1.0)`
///   with relaxed seek tolerance, slashing handoff gap from ~1.5–2s down to ~0.05–0.25s (~0ms offline).
final class BackgroundAudioManager {
    static let shared = BackgroundAudioManager()

    struct QueueTrack {
        let itemId: String
        let type: String
        let mediaKey: String
        let ytId: String
        let title: String
        let channel: String
    }

    struct PlaybackSnapshot {
        let itemId: String
        let type: String
        let mediaKey: String
        let ytId: String
        let title: String
        let channel: String
        let currentTime: Double
        let duration: Double
        let updatedAt: Date
        let isPlaying: Bool
        let isLooping: Bool
        let autoPlayNext: Bool
        let bgAudioAllowed: Bool
        let isKidMode: Bool
    }

    struct ReturnSnapshot {
        let itemId: String
        let currentTime: Double
        let playing: Bool
        let elapsedBgSec: Double
        let switchedTrack: Bool
    }

    private struct StreamCandidate {
        let url: URL
        let kind: String
        let userAgent: String
        let capturedAt: Date
        let priority: Int
    }

    private struct PlaybackSource {
        let url: URL
        let headers: [String: String]?
        let isHLS: Bool
        let isLocal: Bool
    }

    private(set) var isActive = false

    var isWarmPlayerReady: Bool {
        warmPlayer != nil && (warmIsReady || warmItem?.status == .readyToPlay)
    }

    private var currentSnapshot: PlaybackSnapshot?
    private var queue: [QueueTrack] = []
    private var capturedStreamsByVideoId: [String: [StreamCandidate]] = [:]
    private var failedURLs: Set<String> = []
    private var preResolveWorkItem: DispatchWorkItem?
    private var preResolveInFlightIds: Set<String> = []
    private var mobileExtractWorkItem: DispatchWorkItem?
    private var mobileExtractAttemptedIds: Set<String> = []

    // v39/v40 Hướng 1: Pre-warmed muted, paused AVPlayer (completely silent & idle in foreground)
    private var warmPlayer: AVPlayer?
    private var warmItem: AVPlayerItem?
    private var warmStatusObs: NSKeyValueObservation?
    private var warmItemId: String = ""
    private var warmSourceURL: URL?
    private var warmIsLocal = false
    private var warmIsHLS = false
    private var warmIsReady = false
    private var warmReadyDuration: Double = 0
    private var warmPreSeekedAt: Date?
    private var warmPreSeekTargetSec: Double = 0
    // v45 FIX: Freeze playing state at sceneWillResignActive so iOS auto-pause on direct screen lock
    // never overwrites snap.isPlaying = false before sceneDidEnterBackground hands off audio!
    private var resignWasPlaying = false
    private var resignMarkedAt: Date?
    private var lastPlayingAt: Date?
    private var lastPlayingItemId: String = ""

    // Active background AVPlayer state
    private var player: AVPlayer?
    private var itemStatusObs: NSKeyValueObservation?
    private var timeControlObs: NSKeyValueObservation?
    private var itemEndObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var stallPolicyWorkItem: DispatchWorkItem?
    private var onPlaybackStartedCallback: (() -> Void)?
    private var remoteTargetsInstalled = false
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var bgTaskTimeoutWorkItem: DispatchWorkItem?

    private var activeSessionId = UUID()
    private var activeItemId: String = ""
    private var activeTitle: String = "Kênh Bé Xem"
    private var activeChannel: String = "Kênh Bé Xem"
    private var activeDuration: Double = 0
    private var activeTargetSeekSec: Double = 0
    private var activeLastKnownSec: Double = 0
    private var activeBgAccumulatedSec: Double = 0
    private var activePlayStartedAt: Date?
    private var userPausedInBg = false
    private var switchedTrackInBg = false
    private var activeLooping = false
    private var activeAutoPlayNext = true

    private var candidateSources: [PlaybackSource] = []
    private var candidateIndex = 0
    private var activeYtIdForFallback: String = ""
    private var didTryInnerTubeFallback = false

    private init() {}

    // MARK: - Foreground State, Passive Stream Capture & Pre-warming (Zero AVAudioSession calls)

    func updatePlaybackSnapshot(_ body: [String: Any]) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            let active = (body["active"] as? Bool) ?? false
            if !active {
                self.currentSnapshot = nil
                self.resignWasPlaying = false
                self.resignMarkedAt = nil
                self.lastPlayingAt = nil
                self.lastPlayingItemId = ""
                self.queue.removeAll()
                self.preResolveWorkItem?.cancel()
                self.preResolveWorkItem = nil
                self.teardownWarmPlayer()
                return
            }

            let itemId = (body["itemId"] as? String) ?? ""
            let type = (body["type"] as? String) ?? "video"
            let mediaKey = (body["mediaKey"] as? String) ?? itemId
            let ytId = (body["ytId"] as? String) ?? ""
            let title = (body["title"] as? String) ?? "Đang phát video"
            let channel = (body["channel"] as? String) ?? "Kênh Bé Xem"
            let currentTime = (body["currentTime"] as? NSNumber)?.doubleValue ?? 0
            let duration = (body["duration"] as? NSNumber)?.doubleValue ?? 0
            let rawIsPlaying = (body["playing"] as? Bool) ?? false
            let userPaused = (body["userPaused"] as? Bool) ?? false
            let isLooping = (body["isLooping"] as? Bool) ?? false
            let autoPlayNext = (body["autoPlayNext"] as? Bool) ?? true
            let bgAudioAllowed = (body["bgAudioAllowed"] as? Bool) ?? false
            let isKidMode = (body["isKidMode"] as? Bool) ?? false

            if rawIsPlaying {
                self.lastPlayingAt = Date()
                self.lastPlayingItemId = itemId
            } else if userPaused {
                self.lastPlayingAt = nil
                self.lastPlayingItemId = ""
                self.resignWasPlaying = false
                self.resignMarkedAt = nil
            }

            let inResignWindow = !userPaused
                && self.resignWasPlaying
                && (self.resignMarkedAt.map { Date().timeIntervalSince($0) < 3.5 } == true)
                && (self.currentSnapshot?.itemId == itemId)
            let isPlaying = rawIsPlaying || inResignWindow

            let snap = PlaybackSnapshot(
                itemId: itemId,
                type: type,
                mediaKey: mediaKey,
                ytId: ytId,
                title: title,
                channel: channel,
                currentTime: max(0, currentTime),
                duration: max(0, duration),
                updatedAt: Date(),
                isPlaying: isPlaying,
                isLooping: isLooping,
                autoPlayNext: autoPlayNext,
                bgAudioAllowed: bgAudioAllowed,
                isKidMode: isKidMode
            )
            self.currentSnapshot = snap

            if let rawQueue = body["queue"] as? [[String: Any]] {
                self.queue = rawQueue.compactMap { entry in
                    guard let qId = entry["id"] as? String, !qId.isEmpty else { return nil }
                    return QueueTrack(
                        itemId: qId,
                        type: (entry["type"] as? String) ?? "video",
                        mediaKey: (entry["mediaKey"] as? String) ?? qId,
                        ytId: (entry["ytId"] as? String) ?? "",
                        title: (entry["title"] as? String) ?? "Đang phát video",
                        channel: (entry["channel"] as? String) ?? "Kênh Bé Xem"
                    )
                }
            }

            if !bgAudioAllowed || ExternalDisplayManager.shared.isConnected {
                self.teardownWarmPlayer()
                return
            }

            if !self.isActive && isPlaying {
                self.prewarmCurrentTrackIfNeeded()
                if type != "local" && ytId.count == 11 {
                    self.scheduleLazyPreResolveIfNeeded(videoId: ytId)
                    self.scheduleMobileHLSExtractFallbackIfNeeded(videoId: ytId)
                }
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func updateBackgroundAudioAllowed(_ allowed: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self, let s = self.currentSnapshot else { return }
            self.currentSnapshot = PlaybackSnapshot(
                itemId: s.itemId,
                type: s.type,
                mediaKey: s.mediaKey,
                ytId: s.ytId,
                title: s.title,
                channel: s.channel,
                currentTime: s.currentTime,
                duration: s.duration,
                updatedAt: s.updatedAt,
                isPlaying: s.isPlaying,
                isLooping: s.isLooping,
                autoPlayNext: s.autoPlayNext,
                bgAudioAllowed: allowed,
                isKidMode: s.isKidMode
            )
            if !allowed {
                self.teardownWarmPlayer()
            } else if !self.isActive && s.isPlaying {
                self.prewarmCurrentTrackIfNeeded()
                if s.type != "local" && s.ytId.count == 11 {
                    self.scheduleLazyPreResolveIfNeeded(videoId: s.ytId)
                    self.scheduleMobileHLSExtractFallbackIfNeeded(videoId: s.ytId)
                }
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func recordCapturedStream(videoId: String, urlString: String, kind: String, userAgent: String, fromVideoElement: Bool = false) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            guard urlString.hasPrefix("https://"),
                  !urlString.contains("ump=1"),
                  !urlString.contains("sabr=1"),
                  !self.failedURLs.contains(urlString),
                  let url = URL(string: urlString) else {
                return
            }

            let effectiveVid: String
            if fromVideoElement, let cur = self.currentSnapshot, cur.type != "local", cur.ytId.count == 11 {
                effectiveVid = cur.ytId
            } else if videoId.count == 11 {
                effectiveVid = videoId
            } else if let cur = self.currentSnapshot, cur.type != "local", cur.ytId.count == 11 {
                effectiveVid = cur.ytId
            } else {
                return
            }

            let priority = Self.priorityForKind(kind, urlString: urlString)
            let cand = StreamCandidate(
                url: url,
                kind: kind,
                userAgent: userAgent,
                capturedAt: Date(),
                priority: priority
            )

            var list = (self.capturedStreamsByVideoId[effectiveVid] ?? []).filter {
                Date().timeIntervalSince($0.capturedAt) < 4 * 3600 && $0.url.absoluteString != urlString
            }
            list.append(cand)
            list.sort {
                if $0.priority != $1.priority { return $0.priority > $1.priority }
                return $0.capturedAt > $1.capturedAt
            }
            if list.count > 6 {
                list = Array(list.prefix(6))
            }
            self.capturedStreamsByVideoId[effectiveVid] = list

            if self.capturedStreamsByVideoId.count > 32 {
                let oldestKeys = self.capturedStreamsByVideoId.keys.filter { $0 != effectiveVid && $0 != self.currentSnapshot?.ytId }
                for k in oldestKeys.prefix(8) {
                    self.capturedStreamsByVideoId.removeValue(forKey: k)
                }
            }

            // Immediately pre-warm the top stream while user is watching in foreground (muted & paused)
            if !self.isActive,
               let cur = self.currentSnapshot,
               cur.bgAudioAllowed,
               cur.isPlaying,
               cur.type != "local",
               cur.ytId == effectiveVid {
                self.prewarmCurrentTrackIfNeeded()
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private static func priorityForKind(_ kind: String, urlString: String) -> Int {
        if kind == "hls" || urlString.contains(".m3u8") { return 100 }
        switch kind {
        case "video_src": return 95
        case "audio_mp4": return 85
        case "mux_mp4": return 75
        case "audio_sniffed": return 70
        case "innertube": return 60
        default: return 50
        }
    }

    private func markURLFailed(_ urlString: String) {
        guard !urlString.isEmpty else { return }
        if failedURLs.count > 128 {
            failedURLs.removeAll()
        }
        failedURLs.insert(urlString)
        for (vid, list) in capturedStreamsByVideoId {
            let filtered = list.filter { $0.url.absoluteString != urlString }
            if filtered.count != list.count {
                capturedStreamsByVideoId[vid] = filtered
            }
        }
    }

    private func freshCandidates(for videoId: String) -> [StreamCandidate] {
        guard !videoId.isEmpty else { return [] }
        let now = Date()
        return (capturedStreamsByVideoId[videoId] ?? []).filter {
            now.timeIntervalSince($0.capturedAt) < 4 * 3600 && !failedURLs.contains($0.url.absoluteString)
        }
    }

    private func hasHLSCandidate(for videoId: String) -> Bool {
        freshCandidates(for: videoId).contains {
            $0.kind == "hls" || $0.url.absoluteString.contains(".m3u8")
        }
    }

    private func scheduleLazyPreResolveIfNeeded(videoId: String, delay: TimeInterval = 0.8) {
        if hasHLSCandidate(for: videoId) || isWarmPlayerReady { return }
        if preResolveInFlightIds.contains(videoId) { return }
        preResolveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  !self.isActive,
                  let cur = self.currentSnapshot,
                  cur.bgAudioAllowed,
                  cur.isPlaying,
                  cur.ytId == videoId,
                  !self.hasHLSCandidate(for: videoId),
                  !self.isWarmPlayerReady,
                  !self.preResolveInFlightIds.contains(videoId) else {
                return
            }
            self.preResolveInFlightIds.insert(videoId)
            YouTubeDiscoverService.shared.resolveAudioStreamURL(videoId: videoId) { [weak self] resolved in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.preResolveInFlightIds.remove(videoId)
                    if let r = resolved, !self.failedURLs.contains(r.url.absoluteString) {
                        self.recordCapturedStream(
                            videoId: videoId,
                            urlString: r.url.absoluteString,
                            kind: r.isHLS ? "hls" : "innertube",
                            userAgent: r.userAgent
                        )
                    } else if let curSnap = self.currentSnapshot, curSnap.ytId == videoId, curSnap.bgAudioAllowed, curSnap.isPlaying {
                        self.scheduleMobileHLSExtractFallbackIfNeeded(videoId: videoId, delay: 0.15)
                    }
                }
            }
        }
        preResolveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// v40 (Hướng 1 — iPad Desktop MSE Fallback):
    /// On iPad, the visible WKWebView plays Desktop MSE (`blob:`), so if neither passive capture nor
    /// InnerTube API yields a ready AVPlayer stream within ~1.6s, silently extract a signed Mobile HLS `.m3u8`
    /// URL via MobileHLSStreamExtractor and pre-warm it while the user watches in foreground.
    private func scheduleMobileHLSExtractFallbackIfNeeded(videoId: String, delay: TimeInterval? = nil) {
        if hasHLSCandidate(for: videoId) || isWarmPlayerReady { return }
        if mobileExtractAttemptedIds.contains(videoId) { return }
        mobileExtractWorkItem?.cancel()
        let effectiveDelay = delay ?? (UIDevice.current.userInterfaceIdiom == .pad ? 1.5 : 3.0)
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  !self.isActive,
                  !ExternalDisplayManager.shared.isConnected,
                  let cur = self.currentSnapshot,
                  cur.bgAudioAllowed,
                  cur.isPlaying,
                  cur.type != "local",
                  cur.ytId == videoId,
                  !self.hasHLSCandidate(for: videoId),
                  !self.isWarmPlayerReady,
                  !self.mobileExtractAttemptedIds.contains(videoId) else {
                return
            }
            if self.mobileExtractAttemptedIds.count > 48 {
                self.mobileExtractAttemptedIds.removeAll()
            }
            self.mobileExtractAttemptedIds.insert(videoId)
            MobileHLSStreamExtractor.shared.extractHLS(videoId: videoId) { [weak self] hlsURL, ua in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.recordCapturedStream(
                        videoId: videoId,
                        urlString: hlsURL.absoluteString,
                        kind: "hls",
                        userAgent: ua,
                        fromVideoElement: false
                    )
                }
            }
        }
        mobileExtractWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: work)
    }

    // MARK: - v39/v40 Hướng 1: Pre-warm & Early ResignActive Pre-seek

    private func prewarmCurrentTrackIfNeeded() {
        guard !isActive,
              !ExternalDisplayManager.shared.isConnected,
              let snap = currentSnapshot,
              snap.bgAudioAllowed,
              snap.isPlaying,
              !snap.itemId.isEmpty else {
            return
        }

        let sources = buildPlaybackSources(type: snap.type, mediaKey: snap.mediaKey, itemId: snap.itemId, ytId: snap.ytId)
        guard let best = sources.first else { return }

        // Already pre-warmed for this exact item & stream URL
        if warmPlayer != nil,
           warmItemId == snap.itemId,
           warmSourceURL == best.url,
           warmItem?.status != .failed {
            return
        }

        teardownWarmPlayer(cancelExtractor: false)

        let asset: AVURLAsset
        if let hdrs = best.headers, !hdrs.isEmpty {
            asset = AVURLAsset(url: best.url, options: ["AVURLAssetHTTPHeaderFieldsKey": hdrs])
        } else {
            asset = AVURLAsset(url: best.url)
        }
        let item = AVPlayerItem(asset: asset)
        // Small forward buffer so pre-warm doesn't waste cellular/Wi-Fi data or RAM on iPhone 7 Plus
        item.preferredForwardBufferDuration = 2.0

        let p = AVPlayer(playerItem: item)
        if #available(iOS 15.0, *) {
            p.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        p.automaticallyWaitsToMinimizeStalling = false
        p.isMuted = true
        p.volume = 0.0
        // CRITICAL: Never call p.play() while pre-warming in foreground (zero AVAudioSession contention!)

        warmPlayer = p
        warmItem = item
        warmItemId = snap.itemId
        warmSourceURL = best.url
        warmIsLocal = best.isLocal
        warmIsHLS = best.isHLS
        warmIsReady = false
        warmReadyDuration = 0
        warmPreSeekedAt = nil
        warmPreSeekTargetSec = 0

        let capturedItemId = snap.itemId
        let capturedURL = best.url
        warmStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self,
                      self.warmItem === observedItem,
                      self.warmItemId == capturedItemId,
                      self.warmSourceURL == capturedURL else {
                    return
                }
                if observedItem.status == .readyToPlay {
                    self.warmIsReady = true
                    self.mobileExtractWorkItem?.cancel()
                    self.mobileExtractWorkItem = nil
                    MobileHLSStreamExtractor.shared.cancel()
                    if best.isLocal || !best.isHLS {
                        for track in observedItem.tracks where track.assetTrack?.mediaType == .video {
                            track.isEnabled = false
                        }
                    }
                    let d = observedItem.duration.isNumeric ? observedItem.duration.seconds : 0
                    if d.isFinite && d > 0 {
                        self.warmReadyDuration = d
                    }
                } else if observedItem.status == .failed {
                    // v40 FIX: Evict failed URL so we never loop on a broken Desktop MSE URL;
                    // immediately advance to next candidate or trigger InnerTube + Mobile HLS extractor!
                    self.markURLFailed(capturedURL.absoluteString)
                    self.teardownWarmPlayer(cancelExtractor: false)
                    self.prewarmCurrentTrackIfNeeded()
                    if let cur = self.currentSnapshot,
                       cur.bgAudioAllowed,
                       cur.isPlaying,
                       cur.type != "local",
                       cur.ytId.count == 11,
                       !self.isWarmPlayerReady {
                        self.scheduleLazyPreResolveIfNeeded(videoId: cur.ytId, delay: 0.1)
                        self.scheduleMobileHLSExtractFallbackIfNeeded(videoId: cur.ytId, delay: 0.35)
                    }
                }
            }
        }
    }

    private func teardownWarmPlayer(cancelExtractor: Bool = true) {
        if cancelExtractor {
            mobileExtractWorkItem?.cancel()
            mobileExtractWorkItem = nil
            MobileHLSStreamExtractor.shared.cancel()
        }
        warmStatusObs?.invalidate()
        warmStatusObs = nil
        warmPlayer?.pause()
        warmPlayer?.replaceCurrentItem(with: nil)
        warmPlayer = nil
        warmItem = nil
        warmItemId = ""
        warmSourceURL = nil
        warmIsLocal = false
        warmIsHLS = false
        warmIsReady = false
        warmReadyDuration = 0
        warmPreSeekedAt = nil
        warmPreSeekTargetSec = 0
    }

    /// Called at `sceneWillResignActive` (300–500ms BEFORE `sceneDidEnterBackground`).
    /// Silently pre-seeks the muted warmPlayer to the exact live timestamp during the iOS lock/swipe animation
    /// WITHOUT touching AVAudioSession or interrupting WKWebView (safe even if user just pulled Control Center!).
    func prepareForImminentBackground() {
        let block: () -> Void = { [weak self] in
            guard let self = self,
                  !self.isActive,
                  self.shouldHandoffOnBackground(),
                  let snap = self.currentSnapshot else {
                return
            }

            self.resignWasPlaying = true
            self.resignMarkedAt = Date()
            self.prewarmCurrentTrackIfNeeded()
            guard let wp = self.warmPlayer, self.warmItemId == snap.itemId else { return }

            let age = max(0, min(3.0, Date().timeIntervalSince(snap.updatedAt)))
            // Lead slightly (+0.25s) to compensate for lock/swipe animation duration so audio picks up seamlessly
            let estimated = snap.currentTime + age + 0.25
            let targetSec = max(0, snap.duration > 1.5 ? min(snap.duration - 0.5, estimated) : estimated)

            wp.isMuted = true
            wp.volume = 0.0
            self.warmPreSeekedAt = Date()
            self.warmPreSeekTargetSec = targetSec

            if targetSec > 0.5 {
                let cm = CMTime(seconds: targetSec, preferredTimescale: 600)
                let tol = CMTime(seconds: 0.4, preferredTimescale: 600)
                wp.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol)
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// Called at `sceneDidBecomeActive` if the user only opened Control Center / Notification Center and returned.
    func cancelImminentBackgroundPrep() {
        let block: () -> Void = { [weak self] in
            guard let self = self, !self.isActive else { return }
            self.resignWasPlaying = false
            self.resignMarkedAt = nil
            self.warmPreSeekedAt = nil
            self.warmPreSeekTargetSec = 0
            self.warmPlayer?.pause()
            self.warmPlayer?.isMuted = true
            self.warmPlayer?.volume = 0.0
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    // MARK: - Background Handoff Lifecycle

    func shouldHandoffOnBackground() -> Bool {
        guard !ExternalDisplayManager.shared.isConnected else { return false }
        guard let snap = currentSnapshot else { return false }
        let frozenPlaying = resignWasPlaying && (resignMarkedAt.map { Date().timeIntervalSince($0) < 3.5 } == true)
        let recentPlaying = (lastPlayingItemId == snap.itemId)
            && (lastPlayingAt.map { Date().timeIntervalSince($0) < 1.5 } == true)
        return snap.bgAudioAllowed && (snap.isPlaying || frozenPlaying || recentPlaying) && !snap.itemId.isEmpty
    }

    /// Starts native AVPlayer audio-only playback when the app enters background / screen locks.
    /// Promotes the pre-warmed AVPlayer for near-instant (<250ms) handoff whenever available.
    @discardableResult
    func beginBackgroundHandoff(onPlaybackStarted: (() -> Void)? = nil) -> Bool {
        guard Thread.isMainThread else {
            var ok = false
            DispatchQueue.main.sync { ok = self.beginBackgroundHandoff(onPlaybackStarted: onPlaybackStarted) }
            return ok
        }
        guard !isActive, shouldHandoffOnBackground(), let snap = currentSnapshot else {
            return false
        }

        preResolveWorkItem?.cancel()
        preResolveWorkItem = nil
        mobileExtractWorkItem?.cancel()
        mobileExtractWorkItem = nil
        MobileHLSStreamExtractor.shared.cancel()

        let age = max(0, min(4.0, Date().timeIntervalSince(snap.updatedAt)))
        let estimated = snap.currentTime + age
        let startSec = max(0, snap.duration > 1.5 ? min(snap.duration - 0.5, estimated) : estimated)

        let sources = buildPlaybackSources(type: snap.type, mediaKey: snap.mediaKey, itemId: snap.itemId, ytId: snap.ytId)

        if snap.type == "local" && sources.isEmpty {
            return false
        }
        if snap.type != "local" && sources.isEmpty && snap.ytId.count != 11 {
            return false
        }

        beginHandoffBackgroundTask()
        AppDelegate.activateExclusiveBackgroundAudioSession()
        installRemoteCommandsAndObservers()

        isActive = true
        activeSessionId = UUID()
        activeItemId = snap.itemId
        activeTitle = snap.title
        activeChannel = snap.channel
        activeDuration = snap.duration
        activeTargetSeekSec = startSec
        activeLastKnownSec = startSec
        activeBgAccumulatedSec = 0
        activePlayStartedAt = nil
        userPausedInBg = false
        switchedTrackInBg = false
        activeLooping = snap.isLooping
        activeAutoPlayNext = snap.autoPlayNext
        activeYtIdForFallback = (snap.type != "local") ? snap.ytId : ""
        didTryInnerTubeFallback = false
        onPlaybackStartedCallback = onPlaybackStarted

        candidateSources = sources
        candidateIndex = 0

        publishNowPlayingInfo(playing: true, elapsed: startSec, duration: snap.duration)

        // v39 Fast Path: Promote pre-warmed AVPlayer directly if it matches the active item & top source!
        if let best = sources.first,
           let wp = warmPlayer,
           let wi = warmItem,
           warmItemId == snap.itemId,
           warmSourceURL == best.url,
           wi.status != .failed {
            promoteWarmPlayer(
                wp: wp,
                wi: wi,
                src: best,
                startSec: startSec,
                wasReady: warmIsReady,
                readyDuration: warmReadyDuration,
                preSeekedAt: warmPreSeekedAt,
                preSeekTarget: warmPreSeekTargetSec
            )
            return true
        }

        teardownWarmPlayer()

        if !candidateSources.isEmpty {
            startCandidateAtCurrentIndex()
        } else {
            tryInnerTubeFallbackAndPlay(sessionId: activeSessionId)
        }
        return true
    }

    private func promoteWarmPlayer(
        wp: AVPlayer,
        wi: AVPlayerItem,
        src: PlaybackSource,
        startSec: Double,
        wasReady: Bool,
        readyDuration: Double,
        preSeekedAt: Date?,
        preSeekTarget: Double
    ) {
        // Detach from warm slot without tearing down the player/item
        warmStatusObs?.invalidate()
        warmStatusObs = nil
        warmPlayer = nil
        warmItem = nil
        warmItemId = ""
        warmSourceURL = nil
        warmIsReady = false
        warmReadyDuration = 0
        warmPreSeekedAt = nil
        warmPreSeekTargetSec = 0

        let sessionId = activeSessionId
        cleanupCurrentPlayerOnly()

        self.player = wp
        if readyDuration > 0 {
            self.activeDuration = readyDuration
        }

        // Allow slightly larger forward buffer once in background for rock-solid streaming
        wi.preferredForwardBufferDuration = 0
        wp.automaticallyWaitsToMinimizeStalling = false
        wp.isMuted = false
        wp.volume = 1.0

        // Check if sceneWillResignActive pre-seek already positioned us right on target
        let preSeekFresh = (preSeekedAt != nil)
            && Date().timeIntervalSince(preSeekedAt!) < 2.0
            && abs(preSeekTarget - startSec) < 1.5

        if preSeekFresh {
            activeTargetSeekSec = 0
        }

        attachActivePlayerObservers(player: wp, item: wi, src: src, sessionId: sessionId)

        if wasReady || wi.status == .readyToPlay {
            if src.isLocal || !src.isHLS {
                for track in wi.tracks where track.assetTrack?.mediaType == .video {
                    track.isEnabled = false
                }
            }
            if activeTargetSeekSec > 0.5 {
                let target = activeDuration > 1.0 ? min(activeDuration - 0.5, activeTargetSeekSec) : activeTargetSeekSec
                activeTargetSeekSec = 0
                let cm = CMTime(seconds: max(0, target), preferredTimescale: 600)
                let tol = CMTime(seconds: 0.4, preferredTimescale: 600)
                wp.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self = self, self.isActive, self.activeSessionId == sessionId, !self.userPausedInBg else { return }
                        wp.playImmediately(atRate: 1.0)
                    }
                }
            } else {
                wp.playImmediately(atRate: 1.0)
            }
        } else {
            // Item still finishing initial header parse (already started earlier!) -> seek if needed and start immediately once ready
            if activeTargetSeekSec > 0.5 && src.isLocal {
                let cm = CMTime(seconds: activeTargetSeekSec, preferredTimescale: 600)
                let tol = CMTime(seconds: 0.4, preferredTimescale: 600)
                activeTargetSeekSec = 0
                wp.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol)
                wp.playImmediately(atRate: 1.0)
            } else if activeTargetSeekSec <= 0.5 {
                wp.playImmediately(atRate: 1.0)
            }
        }

        scheduleRestoreStallBufferingPolicy(sessionId: sessionId)
    }

    private func scheduleRestoreStallBufferingPolicy(sessionId: UUID) {
        stallPolicyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
            self.player?.automaticallyWaitsToMinimizeStalling = true
        }
        stallPolicyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    func stopForForegroundReturn() -> ReturnSnapshot? {
        guard Thread.isMainThread else {
            var snap: ReturnSnapshot?
            DispatchQueue.main.sync { snap = self.stopForForegroundReturn() }
            return snap
        }
        guard isActive else { return nil }

        let finalSec = readCurrentLiveSeconds()
        accumulateActivePlayTime()
        let wasPlaying = !userPausedInBg
        let result = ReturnSnapshot(
            itemId: activeItemId,
            currentTime: finalSec,
            playing: wasPlaying,
            elapsedBgSec: activeBgAccumulatedSec,
            switchedTrack: switchedTrackInBg
        )

        resignWasPlaying = false
        resignMarkedAt = nil
        lastPlayingAt = nil
        lastPlayingItemId = ""
        teardownNativePlayer(restoreForegroundAudioSession: true)
        return result
    }

    func stopImmediatelyForTimerExpired() {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.resignWasPlaying = false
            self.resignMarkedAt = nil
            self.lastPlayingAt = nil
            self.lastPlayingItemId = ""
            self.teardownWarmPlayer()
            guard self.isActive else { return }
            self.teardownNativePlayer(restoreForegroundAudioSession: true)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    // MARK: - Native AVPlayer Setup & Candidate Fallback

    private func buildPlaybackSources(type: String, mediaKey: String, itemId: String, ytId: String) -> [PlaybackSource] {
        if type == "local" {
            let fileURL = OfflineMediaManager.shared.mediaURL(forKey: mediaKey)
                ?? OfflineMediaManager.shared.mediaURL(forKey: itemId)
            guard let url = fileURL else { return [] }
            return [PlaybackSource(url: url, headers: nil, isHLS: false, isLocal: true)]
        }

        let cands = freshCandidates(for: ytId)
        var out: [PlaybackSource] = []
        for c in cands {
            let isHLS = c.kind == "hls" || c.url.absoluteString.contains(".m3u8")
            var hdrs: [String: String] = [:]
            if !c.userAgent.isEmpty {
                hdrs["User-Agent"] = c.userAgent
            }
            if !isHLS {
                hdrs["Origin"] = "https://www.youtube.com"
                hdrs["Referer"] = "https://www.youtube.com/"
            }
            if !hdrs.isEmpty {
                out.append(PlaybackSource(
                    url: c.url,
                    headers: hdrs,
                    isHLS: isHLS,
                    isLocal: false
                ))
            }
            out.append(PlaybackSource(
                url: c.url,
                headers: nil,
                isHLS: isHLS,
                isLocal: false
            ))
        }
        return out
    }

    private func attachActivePlayerObservers(
        player newPlayer: AVPlayer,
        item: AVPlayerItem,
        src: PlaybackSource,
        sessionId: UUID
    ) {
        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
                switch observedItem.status {
                case .readyToPlay:
                    if src.isLocal || !src.isHLS {
                        for track in observedItem.tracks where track.assetTrack?.mediaType == .video {
                            track.isEnabled = false
                        }
                    }
                    let durSec = observedItem.duration.isNumeric ? observedItem.duration.seconds : 0
                    if durSec.isFinite && durSec > 0 {
                        self.activeDuration = durSec
                    }
                    if self.activeTargetSeekSec > 0.5 {
                        let seekTarget = self.activeDuration > 1.0
                            ? min(self.activeDuration - 0.5, self.activeTargetSeekSec)
                            : self.activeTargetSeekSec
                        let cm = CMTime(seconds: max(0, seekTarget), preferredTimescale: 600)
                        let tol = CMTime(seconds: 0.4, preferredTimescale: 600)
                        self.activeTargetSeekSec = 0
                        newPlayer.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                            DispatchQueue.main.async {
                                guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
                                if !self.userPausedInBg {
                                    newPlayer.playImmediately(atRate: 1.0)
                                }
                                self.publishNowPlayingInfo(
                                    playing: !self.userPausedInBg,
                                    elapsed: self.readCurrentLiveSeconds(),
                                    duration: self.activeDuration
                                )
                            }
                        }
                    } else if !self.userPausedInBg {
                        newPlayer.playImmediately(atRate: 1.0)
                    }
                    self.publishNowPlayingInfo(
                        playing: !self.userPausedInBg,
                        elapsed: self.readCurrentLiveSeconds(),
                        duration: self.activeDuration
                    )

                case .failed:
                    if !src.isLocal {
                        self.markURLFailed(src.url.absoluteString)
                    }
                    self.candidateIndex += 1
                    self.startCandidateAtCurrentIndex()

                default:
                    break
                }
            }
        }

        timeControlObs = newPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
                switch p.timeControlStatus {
                case .playing:
                    if self.activePlayStartedAt == nil {
                        self.activePlayStartedAt = Date()
                    }
                    if let cb = self.onPlaybackStartedCallback {
                        self.onPlaybackStartedCallback = nil
                        cb()
                    }
                    self.activeLastKnownSec = self.readCurrentLiveSeconds()
                    self.publishNowPlayingInfo(playing: true, elapsed: self.activeLastKnownSec, duration: self.activeDuration)
                    self.endHandoffBackgroundTask()
                case .paused:
                    self.accumulateActivePlayTime()
                    self.activeLastKnownSec = self.readCurrentLiveSeconds()
                    self.publishNowPlayingInfo(playing: false, elapsed: self.activeLastKnownSec, duration: self.activeDuration)
                default:
                    break
                }
            }
        }

        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
            self.handleTrackEndedInBackground()
        }
    }

    private func startCandidateAtCurrentIndex() {
        guard isActive else { return }
        guard candidateIndex < candidateSources.count else {
            if !didTryInnerTubeFallback && activeYtIdForFallback.count == 11 {
                tryInnerTubeFallbackAndPlay(sessionId: activeSessionId)
            } else {
                teardownNativePlayer(restoreForegroundAudioSession: false)
            }
            return
        }

        let src = candidateSources[candidateIndex]
        let sessionId = activeSessionId

        cleanupCurrentPlayerOnly()

        let asset: AVURLAsset
        if let hdrs = src.headers, !hdrs.isEmpty {
            asset = AVURLAsset(url: src.url, options: ["AVURLAssetHTTPHeaderFieldsKey": hdrs])
        } else {
            asset = AVURLAsset(url: src.url)
        }
        let item = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: item)
        if #available(iOS 15.0, *) {
            newPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        newPlayer.automaticallyWaitsToMinimizeStalling = false
        self.player = newPlayer

        attachActivePlayerObservers(player: newPlayer, item: item, src: src, sessionId: sessionId)

        if activeTargetSeekSec > 0.5 && src.isLocal {
            let cm = CMTime(seconds: activeTargetSeekSec, preferredTimescale: 600)
            let tol = CMTime(seconds: 0.4, preferredTimescale: 600)
            activeTargetSeekSec = 0
            newPlayer.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol)
            newPlayer.playImmediately(atRate: 1.0)
        } else if activeTargetSeekSec <= 0.5 {
            newPlayer.playImmediately(atRate: 1.0)
        }

        scheduleRestoreStallBufferingPolicy(sessionId: sessionId)
    }

    private func tryInnerTubeFallbackAndPlay(sessionId: UUID) {
        didTryInnerTubeFallback = true
        let vid = activeYtIdForFallback
        guard vid.count == 11 else {
            teardownNativePlayer(restoreForegroundAudioSession: false)
            return
        }
        beginHandoffBackgroundTask()
        YouTubeDiscoverService.shared.resolveAudioStreamURL(videoId: vid) { [weak self] resolved in
            DispatchQueue.main.async {
                guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
                guard let r = resolved else {
                    self.teardownNativePlayer(restoreForegroundAudioSession: false)
                    return
                }
                self.recordCapturedStream(
                    videoId: vid,
                    urlString: r.url.absoluteString,
                    kind: r.isHLS ? "hls" : "innertube",
                    userAgent: r.userAgent
                )
                self.candidateSources = [
                    PlaybackSource(url: r.url, headers: ["User-Agent": r.userAgent], isHLS: r.isHLS, isLocal: false),
                    PlaybackSource(url: r.url, headers: nil, isHLS: r.isHLS, isLocal: false)
                ]
                self.candidateIndex = 0
                self.startCandidateAtCurrentIndex()
            }
        }
    }

    private func handleTrackEndedInBackground() {
        accumulateActivePlayTime()
        if activeLooping, let p = player {
            activeLastKnownSec = 0
            p.seek(to: .zero) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self, self.isActive, !self.userPausedInBg else { return }
                    p.play()
                    self.publishNowPlayingInfo(playing: true, elapsed: 0, duration: self.activeDuration)
                }
            }
            return
        }
        if activeAutoPlayNext && queue.count > 1 {
            skipTrackInBackground(delta: 1)
            return
        }
        userPausedInBg = true
        publishNowPlayingInfo(playing: false, elapsed: activeDuration, duration: activeDuration)
    }

    private func skipTrackInBackground(delta: Int) {
        guard isActive, queue.count > 1 else {
            if let p = player {
                p.seek(to: .zero)
                if !userPausedInBg { p.play() }
                publishNowPlayingInfo(playing: !userPausedInBg, elapsed: 0, duration: activeDuration)
            }
            return
        }

        let curIdx = queue.firstIndex(where: { $0.itemId == activeItemId }) ?? 0
        let nextIdx = (curIdx + delta + queue.count) % queue.count
        let track = queue[nextIdx]

        accumulateActivePlayTime()
        beginHandoffBackgroundTask()
        activeSessionId = UUID()
        activeItemId = track.itemId
        activeTitle = track.title
        activeChannel = track.channel
        activeDuration = 0
        activeTargetSeekSec = 0
        activeLastKnownSec = 0
        userPausedInBg = false
        switchedTrackInBg = true
        activeYtIdForFallback = (track.type != "local") ? track.ytId : ""
        didTryInnerTubeFallback = false

        candidateSources = buildPlaybackSources(
            type: track.type,
            mediaKey: track.mediaKey,
            itemId: track.itemId,
            ytId: track.ytId
        )
        candidateIndex = 0
        publishNowPlayingInfo(playing: true, elapsed: 0, duration: 0)

        if !candidateSources.isEmpty {
            startCandidateAtCurrentIndex()
        } else if activeYtIdForFallback.count == 11 {
            tryInnerTubeFallbackAndPlay(sessionId: activeSessionId)
        } else {
            teardownNativePlayer(restoreForegroundAudioSession: false)
        }
    }

    // MARK: - Lock Screen Now Playing & Remote Commands (Active ONLY in Background)

    private func installRemoteCommandsAndObservers() {
        if !remoteTargetsInstalled {
            remoteTargetsInstalled = true
            let center = MPRemoteCommandCenter.shared()

            center.playCommand.isEnabled = true
            center.playCommand.addTarget { [weak self] _ in
                guard let self = self, self.isActive else { return .commandFailed }
                AppDelegate.activateExclusiveBackgroundAudioSession()
                self.userPausedInBg = false
                self.player?.play()
                self.publishNowPlayingInfo(playing: true, elapsed: self.readCurrentLiveSeconds(), duration: self.activeDuration)
                return .success
            }

            center.pauseCommand.isEnabled = true
            center.pauseCommand.addTarget { [weak self] _ in
                guard let self = self, self.isActive else { return .commandFailed }
                self.userPausedInBg = true
                self.accumulateActivePlayTime()
                self.player?.pause()
                self.publishNowPlayingInfo(playing: false, elapsed: self.readCurrentLiveSeconds(), duration: self.activeDuration)
                return .success
            }

            center.togglePlayPauseCommand.isEnabled = true
            center.togglePlayPauseCommand.addTarget { [weak self] _ in
                guard let self = self, self.isActive else { return .commandFailed }
                if self.userPausedInBg || self.player?.timeControlStatus == .paused {
                    AppDelegate.activateExclusiveBackgroundAudioSession()
                    self.userPausedInBg = false
                    self.player?.play()
                    self.publishNowPlayingInfo(playing: true, elapsed: self.readCurrentLiveSeconds(), duration: self.activeDuration)
                } else {
                    self.userPausedInBg = true
                    self.accumulateActivePlayTime()
                    self.player?.pause()
                    self.publishNowPlayingInfo(playing: false, elapsed: self.readCurrentLiveSeconds(), duration: self.activeDuration)
                }
                return .success
            }

            let hasMultiple = queue.count > 1
            center.nextTrackCommand.isEnabled = hasMultiple
            center.nextTrackCommand.addTarget { [weak self] _ in
                guard let self = self, self.isActive else { return .commandFailed }
                self.skipTrackInBackground(delta: 1)
                return .success
            }

            center.previousTrackCommand.isEnabled = hasMultiple
            center.previousTrackCommand.addTarget { [weak self] _ in
                guard let self = self, self.isActive else { return .commandFailed }
                self.skipTrackInBackground(delta: -1)
                return .success
            }

            center.changePlaybackPositionCommand.isEnabled = true
            center.changePlaybackPositionCommand.addTarget { [weak self] event in
                guard let self = self, self.isActive,
                      let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                    return .commandFailed
                }
                let target = max(0, posEvent.positionTime)
                let cm = CMTime(seconds: target, preferredTimescale: 600)
                let tol = CMTime(seconds: 0.4, preferredTimescale: 600)
                self.activeLastKnownSec = target
                self.player?.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol)
                self.publishNowPlayingInfo(playing: !self.userPausedInBg, elapsed: target, duration: self.activeDuration)
                return .success
            }
        }

        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notif in
                guard let self = self, self.isActive,
                      let info = notif.userInfo,
                      let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
                    return
                }
                if type == .began {
                    self.accumulateActivePlayTime()
                    self.player?.pause()
                    self.publishNowPlayingInfo(playing: false, elapsed: self.readCurrentLiveSeconds(), duration: self.activeDuration)
                } else if type == .ended {
                    let optVal = (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                    let opts = AVAudioSession.InterruptionOptions(rawValue: optVal)
                    if opts.contains(.shouldResume) && !self.userPausedInBg {
                        AppDelegate.activateExclusiveBackgroundAudioSession()
                        self.player?.play()
                        self.publishNowPlayingInfo(playing: true, elapsed: self.readCurrentLiveSeconds(), duration: self.activeDuration)
                    }
                }
            }
        }

        if routeChangeObserver == nil {
            routeChangeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] notif in
                guard let self = self, self.isActive,
                      let info = notif.userInfo,
                      let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else {
                    return
                }
                if reason == .oldDeviceUnavailable {
                    self.userPausedInBg = true
                    self.accumulateActivePlayTime()
                    self.player?.pause()
                    self.publishNowPlayingInfo(playing: false, elapsed: self.readCurrentLiveSeconds(), duration: self.activeDuration)
                }
            }
        }
    }

    private func uninstallRemoteCommandsAndObservers() {
        if remoteTargetsInstalled {
            remoteTargetsInstalled = false
            let center = MPRemoteCommandCenter.shared()
            let cmds: [MPRemoteCommand] = [
                center.playCommand,
                center.pauseCommand,
                center.togglePlayPauseCommand,
                center.nextTrackCommand,
                center.previousTrackCommand,
                center.changePlaybackPositionCommand
            ]
            for c in cmds {
                c.removeTarget(nil)
                c.isEnabled = false
            }
        }
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
        if let obs = routeChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            routeChangeObserver = nil
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func publishNowPlayingInfo(playing: Bool, elapsed: Double, duration: Double) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: activeTitle,
            MPMediaItemPropertyArtist: activeChannel,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, elapsed)
        ]
        if duration.isFinite && duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - Helpers & Teardown

    private func readCurrentLiveSeconds() -> Double {
        if let p = player {
            let t = p.currentTime()
            if t.isNumeric && t.seconds.isFinite && t.seconds >= 0 {
                return t.seconds
            }
        }
        return activeLastKnownSec
    }

    private func accumulateActivePlayTime() {
        if let started = activePlayStartedAt {
            let delta = Date().timeIntervalSince(started)
            if delta > 0 && delta < 43200 {
                activeBgAccumulatedSec += delta
            }
            activePlayStartedAt = nil
        }
    }

    private func beginHandoffBackgroundTask() {
        endHandoffBackgroundTask()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "KenhBeXem-BgAudioHandoff") { [weak self] in
            self?.endHandoffBackgroundTask()
        }
        guard taskId != .invalid else { return }
        bgTaskId = taskId
        let work = DispatchWorkItem { [weak self] in
            self?.endHandoffBackgroundTask()
        }
        bgTaskTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 14.0, execute: work)
    }

    private func endHandoffBackgroundTask() {
        bgTaskTimeoutWorkItem?.cancel()
        bgTaskTimeoutWorkItem = nil
        if bgTaskId != .invalid {
            let id = bgTaskId
            bgTaskId = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func cleanupCurrentPlayerOnly() {
        stallPolicyWorkItem?.cancel()
        stallPolicyWorkItem = nil
        itemStatusObs?.invalidate()
        itemStatusObs = nil
        timeControlObs?.invalidate()
        timeControlObs = nil
        if let obs = itemEndObserver {
            NotificationCenter.default.removeObserver(obs)
            itemEndObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func teardownNativePlayer(restoreForegroundAudioSession: Bool) {
        isActive = false
        activeSessionId = UUID()
        onPlaybackStartedCallback = nil
        cleanupCurrentPlayerOnly()
        uninstallRemoteCommandsAndObservers()
        endHandoffBackgroundTask()
        candidateSources.removeAll()
        candidateIndex = 0
        activePlayStartedAt = nil

        if restoreForegroundAudioSession {
            AppDelegate.configureForegroundAudioSession(deactivateFirst: true)
        }
    }
}

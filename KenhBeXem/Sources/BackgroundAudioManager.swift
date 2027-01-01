import AVFoundation
import Foundation
import MediaPlayer
import UIKit

/// Native AVPlayer background audio handoff engine (iOS 15.0+ compatible: iPhone 7 Plus, XS Max, iPad Pro).
/// - Completely IDLE in foreground so it NEVER interferes with WKWebView's media process or AVAudioSession.
/// - Takes ownership ONLY when the app enters background / screen locks with background audio enabled (and no HDMI TV).
/// - Plays offline videos directly from disk and YouTube videos via passively captured iframe stream URLs
///   (with on-device InnerTube fallback), providing full Lock Screen / Control Center Now Playing controls,
///   background auto-loop / auto-next, and seamless timestamp sync back to WKWebView on foreground return.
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

    private var currentSnapshot: PlaybackSnapshot?
    private var queue: [QueueTrack] = []
    private var capturedStreamsByVideoId: [String: [StreamCandidate]] = [:]
    private var preResolveWorkItem: DispatchWorkItem?
    private var preResolveInFlightIds: Set<String> = []

    // Active background AVPlayer state
    private var player: AVPlayer?
    private var itemStatusObs: NSKeyValueObservation?
    private var timeControlObs: NSKeyValueObservation?
    private var itemEndObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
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

    // MARK: - Foreground State & Passive Stream Capture (Zero AVAudioSession calls)

    func updatePlaybackSnapshot(_ body: [String: Any]) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            let active = (body["active"] as? Bool) ?? false
            if !active {
                self.currentSnapshot = nil
                self.queue.removeAll()
                self.preResolveWorkItem?.cancel()
                self.preResolveWorkItem = nil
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
            let isPlaying = (body["playing"] as? Bool) ?? false
            let isLooping = (body["isLooping"] as? Bool) ?? false
            let autoPlayNext = (body["autoPlayNext"] as? Bool) ?? true
            let bgAudioAllowed = (body["bgAudioAllowed"] as? Bool) ?? false
            let isKidMode = (body["isKidMode"] as? Bool) ?? false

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

            // On iPadOS MSE where iframe may use blob: + UMP, lazily pre-warm InnerTube audio URL
            // only if iframe hasn't reported any direct stream URL after 2.5s.
            if bgAudioAllowed && isPlaying && type != "local" && ytId.count == 11 {
                self.scheduleLazyPreResolveIfNeeded(videoId: ytId)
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
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func recordCapturedStream(videoId: String, urlString: String, kind: String, userAgent: String, fromVideoElement: Bool = false) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            guard urlString.hasPrefix("https://"),
                  !urlString.contains("ump=1"),
                  !urlString.contains("sabr=1"),
                  let url = URL(string: urlString) else {
                return
            }

            let effectiveVid: String
            if fromVideoElement, let cur = self.currentSnapshot, cur.type != "local", cur.ytId.count == 11 {
                // The currently playing <video> element inside the iframe ALWAYS belongs to currentSnapshot.ytId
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

            // Keep cache bounded
            if self.capturedStreamsByVideoId.count > 32 {
                let oldestKeys = self.capturedStreamsByVideoId.keys.filter { $0 != effectiveVid && $0 != self.currentSnapshot?.ytId }
                for k in oldestKeys.prefix(8) {
                    self.capturedStreamsByVideoId.removeValue(forKey: k)
                }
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

    private func freshCandidates(for videoId: String) -> [StreamCandidate] {
        guard !videoId.isEmpty else { return [] }
        let now = Date()
        return (capturedStreamsByVideoId[videoId] ?? []).filter {
            now.timeIntervalSince($0.capturedAt) < 4 * 3600
        }
    }

    private func scheduleLazyPreResolveIfNeeded(videoId: String) {
        if !freshCandidates(for: videoId).isEmpty { return }
        if preResolveInFlightIds.contains(videoId) { return }
        preResolveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  !self.isActive,
                  let cur = self.currentSnapshot,
                  cur.bgAudioAllowed,
                  cur.isPlaying,
                  cur.ytId == videoId,
                  self.freshCandidates(for: videoId).isEmpty,
                  !self.preResolveInFlightIds.contains(videoId) else {
                return
            }
            self.preResolveInFlightIds.insert(videoId)
            YouTubeDiscoverService.shared.resolveAudioStreamURL(videoId: videoId) { [weak self] resolved in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.preResolveInFlightIds.remove(videoId)
                    if let r = resolved {
                        self.recordCapturedStream(
                            videoId: videoId,
                            urlString: r.url.absoluteString,
                            kind: r.isHLS ? "hls" : "innertube",
                            userAgent: r.userAgent
                        )
                    }
                }
            }
        }
        preResolveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // MARK: - Background Handoff Lifecycle

    func shouldHandoffOnBackground() -> Bool {
        guard !ExternalDisplayManager.shared.isConnected else { return false }
        guard let snap = currentSnapshot else { return false }
        return snap.bgAudioAllowed && snap.isPlaying && !snap.itemId.isEmpty
    }

    /// Starts native AVPlayer audio-only playback when the app enters background / screen locks.
    /// Returns true if background handoff has been initiated.
    @discardableResult
    func beginBackgroundHandoff() -> Bool {
        guard Thread.isMainThread else {
            var ok = false
            DispatchQueue.main.sync { ok = self.beginBackgroundHandoff() }
            return ok
        }
        guard !isActive, shouldHandoffOnBackground(), let snap = currentSnapshot else {
            return false
        }

        preResolveWorkItem?.cancel()
        preResolveWorkItem = nil

        let age = max(0, min(4.0, Date().timeIntervalSince(snap.updatedAt)))
        let estimated = snap.currentTime + age
        let startSec = max(0, snap.duration > 1.5 ? min(snap.duration - 0.5, estimated) : estimated)

        let sources = buildPlaybackSources(type: snap.type, mediaKey: snap.mediaKey, itemId: snap.itemId, ytId: snap.ytId)

        // If local video has no file on disk, abort cleanly
        if snap.type == "local" && sources.isEmpty {
            return false
        }
        // If YouTube has neither captured sources nor a valid 11-char ytId, abort cleanly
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

        candidateSources = sources
        candidateIndex = 0

        publishNowPlayingInfo(playing: true, elapsed: startSec, duration: snap.duration)

        if !candidateSources.isEmpty {
            startCandidateAtCurrentIndex()
        } else {
            // No iframe stream captured yet -> fetch via InnerTube while holding bg task
            tryInnerTubeFallbackAndPlay(sessionId: activeSessionId)
        }
        return true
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

        teardownNativePlayer(restoreForegroundAudioSession: true)
        return result
    }

    func stopImmediatelyForTimerExpired() {
        let block: () -> Void = { [weak self] in
            guard let self = self, self.isActive else { return }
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
            if !c.userAgent.isEmpty {
                out.append(PlaybackSource(
                    url: c.url,
                    headers: ["User-Agent": c.userAgent],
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

    private func startCandidateAtCurrentIndex() {
        guard isActive else { return }
        guard candidateIndex < candidateSources.count else {
            if !didTryInnerTubeFallback && activeYtIdForFallback.count == 11 {
                tryInnerTubeFallbackAndPlay(sessionId: activeSessionId)
            } else {
                // Exhausted all sources cleanly without crashing or leaking background tasks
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
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        self.player = newPlayer

        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
                switch observedItem.status {
                case .readyToPlay:
                    // Disable video decoding tracks on MP4/local files to minimize CPU/battery on iPhone 7 Plus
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
                        self.activeTargetSeekSec = 0
                        newPlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] _ in
                            DispatchQueue.main.async {
                                guard let self = self, self.isActive, self.activeSessionId == sessionId else { return }
                                if !self.userPausedInBg {
                                    newPlayer.play()
                                }
                                self.publishNowPlayingInfo(
                                    playing: !self.userPausedInBg,
                                    elapsed: self.readCurrentLiveSeconds(),
                                    duration: self.activeDuration
                                )
                            }
                        }
                    } else if !self.userPausedInBg {
                        newPlayer.play()
                    }
                    self.publishNowPlayingInfo(
                        playing: !self.userPausedInBg,
                        elapsed: self.readCurrentLiveSeconds(),
                        duration: self.activeDuration
                    )

                case .failed:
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
                    self.activeLastKnownSec = self.readCurrentLiveSeconds()
                    self.publishNowPlayingInfo(playing: true, elapsed: self.activeLastKnownSec, duration: self.activeDuration)
                    // AVPlayer is actively producing audio now -> OS keeps us alive via UIBackgroundModes: audio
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

        if activeTargetSeekSec > 0.5 && src.isLocal {
            let cm = CMTime(seconds: activeTargetSeekSec, preferredTimescale: 600)
            activeTargetSeekSec = 0
            newPlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
            newPlayer.play()
        } else if activeTargetSeekSec <= 0.5 {
            newPlayer.play()
        }
        // When seeking a remote stream (>0.5s), wait for .readyToPlay -> seek -> play() while holding bgTaskId (avoids 0:00 blip)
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
                self.activeLastKnownSec = target
                self.player?.seek(to: cm, toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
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
                    // Headphones unplugged -> pause cleanly (standard iOS UX)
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
        cleanupCurrentPlayerOnly()
        uninstallRemoteCommandsAndObservers()
        endHandoffBackgroundTask()
        candidateSources.removeAll()
        candidateIndex = 0
        activePlayStartedAt = nil

        if restoreForegroundAudioSession {
            // Deactivate exclusive session & restore .mixWithOthers BEFORE WKWebView resumes!
            AppDelegate.configureForegroundAudioSession(deactivateFirst: true)
        }
    }
}

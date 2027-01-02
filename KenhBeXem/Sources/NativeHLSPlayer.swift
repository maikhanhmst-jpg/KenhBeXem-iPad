import AVFoundation
import Foundation
import UIKit
import WebKit

private final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }
}

/// v43 (Phương án 2): Native AVPlayerLayer HLS HD player for iPhone (iPhone 7 Plus 1080p, iPhone XS Max 1440p/1080p).
/// Plays signed YouTube HLS `.m3u8` directly via AVURLAsset with matching User-Agent header (never via 127.0.0.1 proxy
/// or HTML5 `<video>`), bypassing iOS 15–16 WKWebView's lack of MSE (which otherwise caps YouTube IFrame to 360p).
/// - Fullscreen: sits behind transparent `#playerVideoStage` so all WebView HUD/sidebar/modals stay cleanly on top.
/// - Mini Player: floats above WebView with `isUserInteractionEnabled = false` and rounded corners so taps pass through.
/// - Never calls AVAudioSession.setCategory/setActive in foreground (preserves system volume HUD & audio routing).
final class NativeHLSPlayer {
    private weak var hostView: UIView?
    private weak var webView: WKWebView?
    private let onEvent: ([String: Any]) -> Void

    private let fullscreenBackdropView: UIView = {
        let v = UIView()
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        v.isHidden = true
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return v
    }()

    private let videoHostView: PlayerLayerHostView = {
        let v = PlayerLayerHostView()
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        v.isHidden = true
        v.clipsToBounds = true
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.backgroundColor = UIColor.black.cgColor
        return v
    }()

    private var player: AVPlayer?
    private var currentItem: AVPlayerItem?
    private var itemStatusObs: NSKeyValueObservation?
    private var timeControlObs: NSKeyValueObservation?
    private var periodicTimeObserver: Any?
    private var didPlayToEndObserver: NSObjectProtocol?
    private var failedToEndObserver: NSObjectProtocol?
    private var readyWatchdogWorkItem: DispatchWorkItem?

    private var sessionToken = UUID()
    private(set) var isActive = false
    private(set) var activeVideoId = ""
    private var pendingStartSec: Double = 0
    private var pendingStartPaused = false
    private var isMutedState = false
    private var lastFrame: CGRect = .zero
    private var isMiniMode = false
    private var isExternallyHidden = false
    private var hasReportedReady = false
    private var lastStateSent = ""
    private var resolvedMaxHeight = 0
    private var resolvedSourceLabel = ""
    // v45 FIX (Apple QA1668): Detach playerLayer & suppress synthetic OS pause on direct screen lock
    private var isSuspendingForBackground = false

    init(hostView: UIView, webView: WKWebView, onEvent: @escaping ([String: Any]) -> Void) {
        self.hostView = hostView
        self.webView = webView
        self.onEvent = onEvent
        attachViewsIfNeeded()
    }

    deinit {
        stop(silent: true)
    }

    private func attachViewsIfNeeded() {
        guard let host = hostView, let wv = webView else { return }
        if fullscreenBackdropView.superview !== host {
            fullscreenBackdropView.frame = host.bounds
            host.insertSubview(fullscreenBackdropView, belowSubview: wv)
        }
        if videoHostView.superview !== host {
            host.insertSubview(videoHostView, aboveSubview: fullscreenBackdropView)
        }
    }

    private static func deviceMaxResolution() -> CGSize {
        let bounds = UIScreen.main.nativeBounds
        let maxDim = max(bounds.width, bounds.height)
        // iPhone XS Max (2688x1242) and higher-res Pro Max iPhones: up to 1440p (2560x1440).
        // iPhone 7 Plus (1920x1080) and standard 1080p screens: cap cleanly at 1080p for A10 smoothness.
        if maxDim >= 2400 {
            return CGSize(width: 2560, height: 1440)
        }
        return CGSize(width: 1920, height: 1080)
    }

    func play(videoId: String, startSec: Double, paused: Bool, muted: Bool, frame: CGRect?, isMini: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            let trimmed = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count == 11 else {
                self.stop(silent: true)
                self.onEvent(["event": "error", "videoId": trimmed, "reason": "invalid_video_id"])
                return
            }

            self.teardownPlayerOnly()
            self.sessionToken = UUID()
            let token = self.sessionToken

            self.isActive = true
            self.activeVideoId = trimmed
            self.pendingStartSec = max(0, startSec)
            self.pendingStartPaused = paused
            self.isMutedState = muted
            self.isMiniMode = isMini
            self.isExternallyHidden = false
            self.hasReportedReady = false
            self.lastStateSent = ""
            self.resolvedMaxHeight = 0
            self.resolvedSourceLabel = ""
            if let rect = frame, rect.width >= 8, rect.height >= 8 {
                self.lastFrame = rect
            }

            self.attachViewsIfNeeded()
            self.applyLayout()
            self.onEvent(["event": "loading", "videoId": trimmed])

            let maxH = Int(Self.deviceMaxResolution().height)
            YouTubeDiscoverService.shared.resolveNativeVideoStream(videoId: trimmed, maxHeight: maxH) { [weak self] resolved in
                DispatchQueue.main.async {
                    guard let self = self, self.sessionToken == token, self.isActive else { return }
                    guard let resolved = resolved else {
                        self.stop(silent: true)
                        self.onEvent(["event": "error", "videoId": trimmed, "reason": "native_hd_resolve_failed"])
                        return
                    }
                    self.resolvedMaxHeight = resolved.maxHeight
                    self.resolvedSourceLabel = resolved.sourceLabel
                    if let bgUrl = resolved.bgAudioURL {
                        let bgKind = bgUrl.absoluteString.contains(".m3u8") ? "hls" : "audio_mp4"
                        BackgroundAudioManager.shared.recordCapturedStream(
                            videoId: trimmed,
                            urlString: bgUrl.absoluteString,
                            kind: bgKind,
                            userAgent: resolved.userAgent,
                            fromVideoElement: false
                        )
                    }
                    self.startAVPlayer(videoId: trimmed, url: resolved.url, userAgent: resolved.userAgent, token: token)
                }
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func startAVPlayer(videoId: String, url: URL, userAgent: String, token: UUID) {
        teardownPlayerOnly()

        let headers: [String: String] = userAgent.isEmpty ? [:] : ["User-Agent": userAgent]
        let asset: AVURLAsset
        if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }

        let item = AVPlayerItem(asset: asset)
        item.preferredMaximumResolution = Self.deviceMaxResolution()
        item.preferredPeakBitRate = 0
        if #available(iOS 15.0, *) {
            item.preferredForwardBufferDuration = 8.0
        }

        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        avPlayer.isMuted = isMutedState
        avPlayer.actionAtItemEnd = .pause

        self.currentItem = item
        self.player = avPlayer
        self.videoHostView.playerLayer.player = avPlayer

        // Watchdog: if AVPlayerItem never reaches readyToPlay within 8.5s, fall back cleanly to YouTube IFrame
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self = self, self.sessionToken == token, self.isActive, !self.hasReportedReady else { return }
            YouTubeDiscoverService.shared.invalidateHLSCache(videoId: videoId)
            self.stop(silent: true)
            self.onEvent(["event": "error", "videoId": videoId, "reason": "hls_ready_timeout"])
        }
        self.readyWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.5, execute: watchdog)

        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.sessionToken == token, self.isActive else { return }
                switch observedItem.status {
                case .readyToPlay:
                    self.readyWatchdogWorkItem?.cancel()
                    self.readyWatchdogWorkItem = nil
                    guard !self.hasReportedReady else { return }
                    self.hasReportedReady = true

                    let dur = self.safeDuration(of: observedItem)
                    let targetSeek = self.pendingStartSec
                    self.pendingStartSec = 0

                    let beginPlayback: () -> Void = { [weak self] in
                        guard let self = self, self.sessionToken == token, self.isActive, let p = self.player else { return }
                        if self.pendingStartPaused {
                            p.pause()
                            self.emitEvent(event: "ready", playing: false)
                            self.emitState("paused", playing: false)
                        } else {
                            p.play()
                            self.emitEvent(event: "ready", playing: true)
                        }
                    }

                    if targetSeek >= 1.0 {
                        let clamped = dur > 1.0 ? min(dur - 0.5, targetSeek) : targetSeek
                        let cm = CMTime(seconds: max(0, clamped), preferredTimescale: 600)
                        let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
                        avPlayer.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { _ in
                            DispatchQueue.main.async { beginPlayback() }
                        }
                    } else {
                        beginPlayback()
                    }

                case .failed:
                    self.readyWatchdogWorkItem?.cancel()
                    self.readyWatchdogWorkItem = nil
                    YouTubeDiscoverService.shared.invalidateHLSCache(videoId: videoId)
                    let errMsg = observedItem.error?.localizedDescription ?? "item_failed"
                    self.stop(silent: true)
                    self.onEvent(["event": "error", "videoId": videoId, "reason": errMsg])

                default:
                    break
                }
            }
        }

        timeControlObs = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self, self.sessionToken == token, self.isActive, self.hasReportedReady else { return }
                if self.isSuspendingForBackground { return }
                switch p.timeControlStatus {
                case .playing:
                    self.emitState("playing", playing: true)
                case .waitingToPlayAtSpecifiedRate:
                    self.emitState("buffering", playing: false)
                case .paused:
                    self.emitState("paused", playing: false)
                @unknown default:
                    break
                }
            }
        }

        periodicTimeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.sessionToken == token, self.isActive, self.hasReportedReady else { return }
            let playing = (self.player?.timeControlStatus == .playing)
            self.emitEvent(event: "time", playing: playing)
        }

        didPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.sessionToken == token, self.isActive else { return }
            self.lastStateSent = "ended"
            self.emitEvent(event: "ended", playing: false)
        }

        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.sessionToken == token, self.isActive else { return }
            YouTubeDiscoverService.shared.invalidateHLSCache(videoId: videoId)
            self.stop(silent: true)
            self.onEvent(["event": "error", "videoId": videoId, "reason": "failed_to_end"])
        }
    }

    func prepareForBackgroundTransition() {
        let block: () -> Void = { [weak self] in
            guard let self = self, self.isActive else { return }
            self.isSuspendingForBackground = true
            // Detach playerLayer per Apple QA1668 so iOS does not auto-pause AVPlayer at lock-screen transition
            self.videoHostView.playerLayer.player = nil
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func restoreAfterForegroundReturn() {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.isSuspendingForBackground = false
            if self.isActive, let p = self.player {
                self.videoHostView.playerLayer.player = p
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func pause() {
        let block: () -> Void = { [weak self] in
            guard let self = self, self.isActive else { return }
            self.pendingStartPaused = true
            self.player?.pause()
            if self.hasReportedReady {
                self.emitState("paused", playing: false)
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func resume() {
        let block: () -> Void = { [weak self] in
            guard let self = self, self.isActive else { return }
            self.pendingStartPaused = false
            self.player?.play()
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func pauseForBackgroundHandoff() {
        let block: () -> Void = { [weak self] in
            guard let self = self, self.isActive else { return }
            self.player?.pause()
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func seek(to seconds: Double) {
        let block: () -> Void = { [weak self] in
            guard let self = self, self.isActive else { return }
            let target = max(0, seconds)
            guard let p = self.player, let item = self.currentItem, self.hasReportedReady else {
                self.pendingStartSec = target
                return
            }
            let dur = self.safeDuration(of: item)
            let clamped = dur > 0.5 ? min(dur - 0.2, target) : target
            let cm = CMTime(seconds: max(0, clamped), preferredTimescale: 600)
            let tol = CMTime(seconds: 0.25, preferredTimescale: 600)
            p.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self, self.isActive else { return }
                    let playing = (self.player?.timeControlStatus == .playing)
                    self.emitEvent(event: "time", playing: playing)
                }
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func setMuted(_ muted: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.isMutedState = muted
            self.player?.isMuted = muted
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func updateFrame(_ rect: CGRect, isMini: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.isMiniMode = isMini
            if rect.width >= 8 && rect.height >= 8 {
                self.lastFrame = rect
            }
            self.applyLayout()
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func setExternallyHidden(_ hidden: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.isExternallyHidden = hidden
            self.applyLayout()
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func stop(silent: Bool = false) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.sessionToken = UUID()
            self.isActive = false
            self.activeVideoId = ""
            self.hasReportedReady = false
            self.lastStateSent = ""
            self.teardownPlayerOnly()
            self.fullscreenBackdropView.isHidden = true
            self.videoHostView.isHidden = true
            if !silent {
                self.onEvent(["event": "stopped"])
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func teardownPlayerOnly() {
        readyWatchdogWorkItem?.cancel()
        readyWatchdogWorkItem = nil
        itemStatusObs?.invalidate()
        itemStatusObs = nil
        timeControlObs?.invalidate()
        timeControlObs = nil
        if let obs = periodicTimeObserver, let p = player {
            p.removeTimeObserver(obs)
        }
        periodicTimeObserver = nil
        if let obs = didPlayToEndObserver {
            NotificationCenter.default.removeObserver(obs)
            didPlayToEndObserver = nil
        }
        if let obs = failedToEndObserver {
            NotificationCenter.default.removeObserver(obs)
            failedToEndObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        videoHostView.playerLayer.player = nil
        player = nil
        currentItem = nil
    }

    private func applyLayout() {
        guard let host = hostView, let wv = webView else { return }
        attachViewsIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if !isActive || isExternallyHidden {
            fullscreenBackdropView.isHidden = true
            videoHostView.isHidden = true
            return
        }

        let validRect = lastFrame.width >= 8 && lastFrame.height >= 8
        if isMiniMode {
            fullscreenBackdropView.isHidden = true
            if videoHostView.superview === host {
                host.insertSubview(videoHostView, aboveSubview: wv)
            }
            videoHostView.layer.cornerRadius = 10
            if validRect {
                videoHostView.frame = lastFrame
                videoHostView.isHidden = false
            } else {
                videoHostView.isHidden = true
            }
        } else {
            fullscreenBackdropView.frame = host.bounds
            host.insertSubview(fullscreenBackdropView, belowSubview: wv)
            host.insertSubview(videoHostView, aboveSubview: fullscreenBackdropView)
            fullscreenBackdropView.isHidden = false
            videoHostView.layer.cornerRadius = 0
            videoHostView.frame = validRect ? lastFrame : host.bounds
            videoHostView.isHidden = false
        }
    }

    private func safeDuration(of item: AVPlayerItem?) -> Double {
        guard let item = item else { return 0 }
        let d = CMTimeGetSeconds(item.duration)
        return (d.isFinite && d > 0) ? d : 0
    }

    private func safeCurrentTime() -> Double {
        guard let p = player else { return 0 }
        let c = CMTimeGetSeconds(p.currentTime())
        return (c.isFinite && c >= 0) ? c : 0
    }

    private func currentVideoHeight() -> Int {
        if let item = currentItem {
            let h = item.presentationSize.height
            if h.isFinite && h > 0 {
                return Int(round(h))
            }
        }
        return resolvedMaxHeight
    }

    private func emitState(_ state: String, playing: Bool) {
        if lastStateSent == state { return }
        lastStateSent = state
        emitEvent(event: "state", state: state, playing: playing)
    }

    private func emitEvent(event: String, state: String? = nil, playing: Bool) {
        var payload: [String: Any] = [
            "event": event,
            "videoId": activeVideoId,
            "cur": safeCurrentTime(),
            "dur": safeDuration(of: currentItem),
            "playing": playing,
            "height": currentVideoHeight(),
            "source": resolvedSourceLabel
        ]
        if let st = state {
            payload["state"] = st
        }
        onEvent(payload)
    }
}

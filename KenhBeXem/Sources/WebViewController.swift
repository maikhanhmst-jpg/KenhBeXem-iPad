import AVFoundation
import MediaPlayer
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Weak trampoline to prevent WKUserContentController from retaining WebViewController.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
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

final class WebViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate {
    private static let processLaunchId = UUID().uuidString
    private var webView: WKWebView!
    private var bootSpinner: UIActivityIndicatorView?
    private var hasLoadedApp = false
    private var hasFinishedInitialLoad = false
    private var loadFallbackStage = 0
    private var loadWatchdogWorkItem: DispatchWorkItem?
    // v38/v39: Local (non-HDMI) native Kid timer watchdog & BackgroundAudioManager handoff coordination
    private var isMediaSuspendedByLocalTimer = false
    private var returningFromNativeBgAudio = false
    private var localKidDeadlineEpochMs: Double = 0
    private var localKidWatchdogTimer: DispatchSourceTimer?
    private var localTimeUpBgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var localTimeUpBgEndWorkItem: DispatchWorkItem?
    // v45: Real hardware speaker volume controller (AVSystemController primary + ephemeral off-screen MPVolumeView fallback).
    // MPVolumeView is NEVER kept attached permanently, so iOS/iPadOS ALWAYS shows the native System Volume HUD
    // on both hardware buttons and in-app - / + buttons across iPhone 7 Plus, iPhone XS Max, and iPad Pro.
    private var hiddenVolumeView: MPVolumeView?
    private var volumeObserver: NSKeyValueObservation?
    private var systemVolumeObservers: [NSObjectProtocol] = []
    private var lastKnownSystemVolume: Float = 1.0
    private var hasReceivedVolumeEvent = false
    private var lastUiVolumeSetAt: Date?
    private var ephemeralVolumeRemoveWorkItem: DispatchWorkItem?
    private var volumeVerifyWorkItem: DispatchWorkItem?
    private var bgPauseFallbackWorkItem: DispatchWorkItem?
    // v43 (Phương án 2): Native AVPlayerLayer HLS HD player for iPhone (1080p iPhone 7 Plus, 1440p/1080p XS Max)
    private var nativeHLSPlayer: NativeHLSPlayer?

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 15.0/255.0, green: 36.0/255.0, blue: 56.0/255.0, alpha: 1.0)
        ExternalDisplayManager.shared.ipadController = self
        MobileHLSStreamExtractor.shared.attachHostView(view)
        setupSystemVolumeController()
        setupAndLoadWebView()
    }

    deinit {
        loadWatchdogWorkItem?.cancel()
        bgPauseFallbackWorkItem?.cancel()
        ephemeralVolumeRemoveWorkItem?.cancel()
        volumeVerifyWorkItem?.cancel()
        hiddenVolumeView?.removeFromSuperview()
        cancelLocalKidWatchdogTimer()
        endBriefLocalTimeUpBgTask()
        volumeObserver?.invalidate()
        volumeObserver = nil
        for obs in systemVolumeObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        systemVolumeObservers.removeAll()
        nativeHLSPlayer?.stop(silent: true)
        MobileHLSStreamExtractor.shared.cancel()
        BackgroundAudioManager.shared.stopImmediatelyForTimerExpired()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "nativeBridge")
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func setupSystemVolumeController() {
        // v45 FIX: Do NOT attach MPVolumeView to view hierarchy at startup!
        // Keeping MPVolumeView detached lets iOS/iPadOS ALWAYS display the native System Volume HUD.
        let volView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        volView.alpha = 0.01
        volView.isUserInteractionEnabled = false
        volView.layoutIfNeeded()
        self.hiddenVolumeView = volView
        self.lastKnownSystemVolume = max(0.0, min(1.0, AVAudioSession.sharedInstance().outputVolume))

        if let slider = currentVolumeSlider() {
            slider.addTarget(self, action: #selector(handleVolumeSliderChanged(_:)), for: .valueChanged)
        }

        // Layer 1: iOS 15+ SystemVolumeDidChange & legacy AVSystemController_SystemVolumeDidChangeNotification
        let notifNames: [NSNotification.Name] = [
            NSNotification.Name("SystemVolumeDidChange"),
            NSNotification.Name("AVSystemController_SystemVolumeDidChangeNotification")
        ]
        for name in notifNames {
            let obs = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self = self else { return }
                let info = note.userInfo ?? [:]
                if let cat = (info["Category"] as? String) ?? (info["AVSystemController_AudioCategoryNotificationParameter"] as? String),
                   cat.lowercased().contains("ringtone") {
                    return
                }
                if let num = (info["Volume"] as? NSNumber) ?? (info["AVSystemController_AudioVolumeNotificationParameter"] as? NSNumber) {
                    self.recordAndPushSystemVolume(num.floatValue)
                } else {
                    self.recordAndPushSystemVolume(AVAudioSession.sharedInstance().outputVolume)
                }
            }
            systemVolumeObservers.append(obs)
        }

        // Layer 2: Read-only KVO on AVAudioSession.outputVolume (never calls setCategory/setActive!)
        volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] session, _ in
            self?.recordAndPushSystemVolume(session.outputVolume)
        }
    }

    @objc private func handleVolumeSliderChanged(_ slider: UISlider) {
        recordAndPushSystemVolume(slider.value)
    }

    private func currentVolumeSlider() -> UISlider? {
        guard let v = hiddenVolumeView else { return nil }
        for sub in v.subviews {
            if let slider = sub as? UISlider { return slider }
        }
        return nil
    }

    private func currentLiveSystemVolume() -> Float {
        if let lastSet = lastUiVolumeSetAt, Date().timeIntervalSince(lastSet) < 0.35 {
            return max(0.0, min(1.0, lastKnownSystemVolume))
        }
        let sessionVol = AVAudioSession.sharedInstance().outputVolume
        if sessionVol >= 0.0 && sessionVol <= 1.0 {
            return sessionVol
        }
        return max(0.0, min(1.0, lastKnownSystemVolume))
    }

    private func recordAndPushSystemVolume(_ rawVolume: Float) {
        let clamped = max(0.0, min(1.0, rawVolume))
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.lastKnownSystemVolume = clamped
            self.hasReceivedVolumeEvent = true
            self.pushNativeVolumeToJS(volume: clamped)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func pushNativeVolumeToJS(volume: Float) {
        let clamped = max(0.0, min(1.0, volume))
        let pct = Int(round(clamped * 100.0))
        dispatchJS(functionName: "__onNativeVolumeChanged", payload: [
            "volume": pct,
            "hdmiLocked": ExternalDisplayManager.shared.isConnected
        ])
    }

    /// Primary real-hardware speaker volume setter via AVSystemController (works on iOS 15-17 TrollStore,
    /// changes true speaker volume AND triggers the native System Volume HUD automatically).
    private func setHardwareVolumeViaAVSystemController(_ volume: Float) -> Bool {
        let clamped = max(0.0, min(1.0, volume))
        guard let cls = NSClassFromString("AVSystemController") as? NSObject.Type else {
            return false
        }
        let sharedSel = NSSelectorFromString("sharedAVSystemController")
        guard cls.responds(to: sharedSel),
              let controller = cls.perform(sharedSel)?.takeUnretainedValue() else {
            return false
        }
        let setSel = NSSelectorFromString("setVolumeTo:forCategory:")
        guard let objCls = object_getClass(controller),
              let method = class_getInstanceMethod(objCls, setSel) else {
            return false
        }
        typealias SetVolumeIMP = @convention(c) (AnyObject, Selector, Float, NSString) -> Bool
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: SetVolumeIMP.self)
        return fn(controller, setSel, clamped, "Audio/Video" as NSString)
    }

    /// Fallback real-hardware volume setter: briefly attaches MPVolumeView off-screen so MPVolumeSlider
    /// connects to mediaserverd, applies the volume, then detaches after 450ms so hardware buttons keep System HUD.
    private func setHardwareVolumeViaEphemeralSlider(_ volume: Float) {
        guard let volView = hiddenVolumeView, isViewLoaded else { return }
        let clamped = max(0.0, min(1.0, volume))
        ephemeralVolumeRemoveWorkItem?.cancel()
        if volView.superview == nil {
            volView.frame = CGRect(x: -1000, y: -1000, width: 1, height: 1)
            volView.alpha = 0.01
            volView.isUserInteractionEnabled = false
            view.addSubview(volView)
            volView.layoutIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self, let slider = self.currentVolumeSlider() else { return }
            slider.setValue(clamped, animated: false)
            slider.sendActions(for: .valueChanged)
            slider.sendActions(for: .touchUpInside)
        }
        let removeWork = DispatchWorkItem { [weak self] in
            self?.hiddenVolumeView?.removeFromSuperview()
            self?.ephemeralVolumeRemoveWorkItem = nil
        }
        ephemeralVolumeRemoveWorkItem = removeWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: removeWork)
    }

    private func adjustSystemVolume(delta: Float) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            if ExternalDisplayManager.shared.isConnected {
                self.pushNativeVolumeToJS(volume: self.currentLiveSystemVolume())
                return
            }
            let current = self.currentLiveSystemVolume()
            let next = max(0.0, min(1.0, current + delta))
            self.lastKnownSystemVolume = next
            self.hasReceivedVolumeEvent = true
            self.lastUiVolumeSetAt = Date()

            let applied = self.setHardwareVolumeViaAVSystemController(next)
            if !applied {
                self.setHardwareVolumeViaEphemeralSlider(next)
            }
            self.pushNativeVolumeToJS(volume: next)

            // Verify actual hardware outputVolume after 140ms; if AVSystemController didn't move it, trigger fallback
            self.volumeVerifyWorkItem?.cancel()
            let verifyWork = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let actual = AVAudioSession.sharedInstance().outputVolume
                if applied && abs(actual - next) > 0.06 && abs(actual - current) < 0.015 {
                    self.setHardwareVolumeViaEphemeralSlider(next)
                } else if actual >= 0.0 && actual <= 1.0 && abs(actual - self.lastKnownSystemVolume) > 0.02 {
                    self.recordAndPushSystemVolume(actual)
                }
            }
            self.volumeVerifyWorkItem = verifyWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: verifyWork)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func setupAndLoadWebView() {
        let contentController = WKUserContentController()

        // Inject native app flags into main frame before index.html scripts execute
        let isPadFlag = (UIDevice.current.userInterfaceIdiom == .pad) ? "true" : "false"
        let nativeFlagsScript = WKUserScript(
            source: """
            window.__KENH_BE_XEM_NATIVE__ = true;
            window.__KENH_BE_XEM_IS_IPAD__ = \(isPadFlag);
            window.__KENH_BE_XEM_APP_VERSION__ = '45';
            window.__KENH_BE_XEM_LAUNCH_ID__ = '\(Self.processLaunchId)';
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(nativeFlagsScript)

        // Layer 2 YouTube Ad Blocker injected into all frames (activates only on YouTube domains)
        let ytAdBlockScript = WKUserScript(
            source: YouTubeAdBlocker.adBlockUserScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        contentController.addUserScript(ytAdBlockScript)

        contentController.add(WeakScriptMessageHandler(self), name: "nativeBridge")

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // v43: Force Desktop mode on iPad so YouTube IFrame ALWAYS uses full Desktop MSE (1080p/1440p/4K),
        // while keeping iPhone on .recommended (iPhone HD is handled natively by NativeHLSPlayer AVPlayerLayer).
        config.defaultWebpagePreferences.preferredContentMode = (UIDevice.current.userInterfaceIdiom == .pad) ? .desktop : .recommended

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.bounces = false
        wv.scrollView.alwaysBounceVertical = false
        wv.scrollView.alwaysBounceHorizontal = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.allowsBackForwardNavigationGestures = false
        wv.allowsLinkPreview = false

        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        self.webView = wv
        self.nativeHLSPlayer = NativeHLSPlayer(hostView: view, webView: wv) { [weak self] payload in
            self?.dispatchJS(functionName: "__onNativeHLSEvent", payload: payload)
        }

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.startAnimating()
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        self.bootSpinner = spinner

        // Compile Layer 1 WKContentRuleList and boot loopback server before initial load
        let group = DispatchGroup()
        var compiledRules: WKContentRuleList?
        var serverURL: URL = LocalWebServer.shared.baseURL

        group.enter()
        YouTubeAdBlocker.compileRuleList { ruleList in
            compiledRules = ruleList
            group.leave()
        }

        group.enter()
        LocalWebServer.shared.start { url in
            serverURL = url
            group.leave()
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            if let rules = compiledRules {
                self.webView.configuration.userContentController.add(rules)
            }
            self.loadFallbackStage = 0
            self.loadApp(url: serverURL)
        }
    }

    private func scheduleLoadWatchdog() {
        loadWatchdogWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.hasFinishedInitialLoad else { return }
            self.advanceLoadFallback()
        }
        loadWatchdogWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    private func advanceLoadFallback() {
        guard !hasFinishedInitialLoad else { return }
        loadFallbackStage += 1
        if loadFallbackStage == 1 {
            // Stage 1: Restart loopback server & retry via explicit IPv4 127.0.0.1 (bypasses iOS 15 IPv6 localhost quirks)
            LocalWebServer.shared.ensureRunning()
            scheduleLoadWatchdog()
            let req = URLRequest(url: LocalWebServer.shared.ipBaseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            webView.load(req)
        } else if loadFallbackStage == 2 {
            // Stage 2: Load bundled HTML directly with localhost baseURL so UI always renders instead of black screen
            loadWatchdogWorkItem?.cancel()
            loadWatchdogWorkItem = nil
            webView.loadHTMLString(LocalWebServer.shared.bundledIndexHTMLString, baseURL: LocalWebServer.shared.baseURL)
        }
    }

    private func loadApp(url: URL) {
        hasLoadedApp = true
        scheduleLoadWatchdog()
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        webView.load(req)
    }

    // MARK: - v38: Local Kid Timer Watchdog & Native Background Audio Handoff

    private func cancelLocalKidWatchdogTimer() {
        localKidWatchdogTimer?.cancel()
        localKidWatchdogTimer = nil
    }

    private func endBriefLocalTimeUpBgTask() {
        localTimeUpBgEndWorkItem?.cancel()
        localTimeUpBgEndWorkItem = nil
        if localTimeUpBgTaskId != .invalid {
            let id = localTimeUpBgTaskId
            localTimeUpBgTaskId = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func beginBriefLocalTimeUpBgTask() {
        endBriefLocalTimeUpBgTask()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "KenhBeXem-LocalBgAudioTimeUp") { [weak self] in
            self?.endBriefLocalTimeUpBgTask()
        }
        guard taskId != .invalid else { return }
        localTimeUpBgTaskId = taskId
        let work = DispatchWorkItem { [weak self] in
            self?.endBriefLocalTimeUpBgTask()
        }
        localTimeUpBgEndWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func triggerLocalKidTimerExpired() {
        beginBriefLocalTimeUpBgTask()
        cancelLocalKidWatchdogTimer()
        localKidDeadlineEpochMs = 0
        isMediaSuspendedByLocalTimer = true
        nativeHLSPlayer?.stop(silent: true)
        BackgroundAudioManager.shared.stopImmediatelyForTimerExpired()

        if let wv = self.webView {
            if #available(iOS 15.0, *) {
                // Always pass non-nil {} completionHandlers to avoid iOS 15-17 WebKit NULL block crash
                wv.pauseAllMediaPlayback(completionHandler: {})
                wv.setAllMediaPlaybackSuspended(true, completionHandler: {})
            }
        }
        dispatchJS(functionName: "__onLocalNativeTimerExpired", payload: [:])
    }

    private func updateLocalKidTimerDeadline(ms: Double, unlock: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            if unlock || ms > Date().timeIntervalSince1970 * 1000.0 {
                if self.isMediaSuspendedByLocalTimer {
                    self.isMediaSuspendedByLocalTimer = false
                    if let wv = self.webView {
                        if #available(iOS 15.0, *) {
                            wv.setAllMediaPlaybackSuspended(false, completionHandler: {})
                        }
                    }
                }
            }
            if ms <= 0 {
                self.cancelLocalKidWatchdogTimer()
                self.localKidDeadlineEpochMs = 0
                return
            }
            self.localKidDeadlineEpochMs = ms
            let nowMs = Date().timeIntervalSince1970 * 1000.0
            if nowMs >= ms {
                if !ExternalDisplayManager.shared.isConnected {
                    self.triggerLocalKidTimerExpired()
                }
                return
            }
            if self.localKidWatchdogTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(150))
                timer.setEventHandler { [weak self] in
                    guard let self = self else { return }
                    guard self.localKidDeadlineEpochMs > 0 else {
                        self.cancelLocalKidWatchdogTimer()
                        return
                    }
                    if ExternalDisplayManager.shared.isConnected {
                        // HDMI ExternalDisplayManager owns the TV timer watchdog when HDMI is plugged in
                        return
                    }
                    let curMs = Date().timeIntervalSince1970 * 1000.0
                    if curMs >= self.localKidDeadlineEpochMs {
                        self.triggerLocalKidTimerExpired()
                    }
                }
                self.localKidWatchdogTimer = timer
                timer.resume()
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func handleWillResignActive() {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            if !self.isMediaSuspendedByLocalTimer && !ExternalDisplayManager.shared.isConnected {
                // v45 (Apple QA1668): Detach AVPlayerLayer BEFORE iOS locks screen so AVPlayer doesn't auto-pause
                // and emit a synthetic paused state that would cancel BackgroundAudioManager handoff.
                self.nativeHLSPlayer?.prepareForBackgroundTransition()
                BackgroundAudioManager.shared.prepareForImminentBackground()
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func handleDidEnterBackground() {
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            self.returningFromNativeBgAudio = false
            self.bgPauseFallbackWorkItem?.cancel()
            self.bgPauseFallbackWorkItem = nil

            if !self.isMediaSuspendedByLocalTimer,
               !ExternalDisplayManager.shared.isConnected,
               BackgroundAudioManager.shared.shouldHandoffOnBackground() {
                let pauseCeiling: TimeInterval = BackgroundAudioManager.shared.isWarmPlayerReady ? 0.15 : 0.45
                var didPauseWebView = false
                let pauseWebViewOnce: () -> Void = { [weak self] in
                    guard !didPauseWebView else { return }
                    didPauseWebView = true
                    self?.bgPauseFallbackWorkItem?.cancel()
                    self?.bgPauseFallbackWorkItem = nil
                    self?.nativeHLSPlayer?.pauseForBackgroundHandoff()
                    if #available(iOS 15.0, *) {
                        self?.webView?.pauseAllMediaPlayback(completionHandler: {})
                    }
                }
                let started = BackgroundAudioManager.shared.beginBackgroundHandoff(onPlaybackStarted: pauseWebViewOnce)
                if started {
                    // Adaptive ceiling fallback (150ms warm / 450ms cold): keeps iPadOS audio alive until AVPlayer starts
                    let fallback = DispatchWorkItem { pauseWebViewOnce() }
                    self.bgPauseFallbackWorkItem = fallback
                    DispatchQueue.main.asyncAfter(deadline: .now() + pauseCeiling, execute: fallback)
                }
                let js = "if (window.__onAppLifecycle) { window.__onAppLifecycle('background', { nativeBgAudio: \(started ? "true" : "false") }); }"
                wv.evaluateJavaScript(js, completionHandler: nil)
                return
            }

            let js = "if (window.__onAppLifecycle) { window.__onAppLifecycle('background', { nativeBgAudio: false }); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func handleWillEnterForeground() {
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            self.bgPauseFallbackWorkItem?.cancel()
            self.bgPauseFallbackWorkItem = nil
            self.nativeHLSPlayer?.restoreAfterForegroundReturn()
            if let ret = BackgroundAudioManager.shared.stopForForegroundReturn() {
                self.returningFromNativeBgAudio = true
                // Wait 90ms for restored .mixWithOthers AVAudioSession to settle before WKWebView seeks & resumes
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
                    guard let self = self else { return }
                    self.returningFromNativeBgAudio = false
                    self.dispatchJS(functionName: "__onNativeBgAudioReturn", payload: [
                        "itemId": ret.itemId,
                        "currentTime": ret.currentTime,
                        "playing": ret.playing,
                        "elapsedBgSec": ret.elapsedBgSec,
                        "switchedTrack": ret.switchedTrack
                    ])
                }
                return
            }

            let js = "if (window.__onAppLifecycle) { window.__onAppLifecycle('foreground'); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func handleDidBecomeActive() {
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            self.bgPauseFallbackWorkItem?.cancel()
            self.bgPauseFallbackWorkItem = nil
            self.nativeHLSPlayer?.restoreAfterForegroundReturn()
            BackgroundAudioManager.shared.cancelImminentBackgroundPrep()
            // Resync system volume in case hardware buttons were pressed while in background or lock screen
            let freshSessionVol = AVAudioSession.sharedInstance().outputVolume
            if freshSessionVol >= 0 && freshSessionVol <= 1 {
                self.lastKnownSystemVolume = freshSessionVol
            }
            self.pushNativeVolumeToJS(volume: self.currentLiveSystemVolume())
            if self.returningFromNativeBgAudio || BackgroundAudioManager.shared.isActive {
                return
            }
            let js = "if (window.__onAppLifecycle) { window.__onAppLifecycle('active'); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func notifyExternalDisplayChanged(connected: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            if connected {
                self.nativeHLSPlayer?.stop(silent: true)
                BackgroundAudioManager.shared.stopImmediatelyForTimerExpired()
            }
            let js = "if (window.__onExternalDisplayChanged) { window.__onExternalDisplayChanged(\(connected ? "true" : "false")); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
            self.pushNativeVolumeToJS(volume: self.currentLiveSystemVolume())
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func dispatchTVEvent(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            let js = "if (window.__onTVEvent) { window.__onTVEvent(\(json)); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func dispatchJS(functionName: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            let js = "if (window.\(functionName)) { window.\(functionName)(\(json)); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    // MARK: - Native JS Bridge

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "nativeBridge",
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else {
            return
        }

        switch action {
        case "exportBackup":
            let filename = (body["filename"] as? String) ?? "kenh-be-xem-v45-backup.json"
            let content = (body["content"] as? String) ?? "{}"
            exportBackupFile(filename: filename, content: content)

        case "exportFullZipBackup":
            let filename = (body["filename"] as? String) ?? "kenh-be-xem-v45-full-backup.zip"
            let backupJson = (body["backupJson"] as? String) ?? "{}"
            let mediaKeys = (body["mediaKeys"] as? [String]) ?? []
            exportFullZipBackup(filename: filename, backupJson: backupJson, mediaKeys: mediaKeys)

        case "pickRestoreFile":
            presentRestoreDocumentPicker()

        case "readClipboard":
            let cbId = (body["callbackId"] as? String) ?? ""
            let text = UIPasteboard.general.string ?? ""
            deliverClipboard(callbackId: cbId, text: text)

        case "setIdleTimer":
            let disabled = (body["disabled"] as? Bool) ?? false
            UIApplication.shared.isIdleTimerDisabled = disabled

        case "setBackgroundAudioMode":
            let enabled = (body["enabled"] as? Bool) ?? false
            BackgroundAudioManager.shared.updateBackgroundAudioAllowed(enabled)

        case "syncPlaybackState":
            BackgroundAudioManager.shared.updatePlaybackSnapshot(body)

        case "captureMediaStream":
            let vid = (body["videoId"] as? String) ?? ""
            let urlStr = (body["url"] as? String) ?? ""
            let kind = (body["kind"] as? String) ?? "video_src"
            let ua = (body["userAgent"] as? String) ?? ""
            let fromVideoEl = (body["fromVideoElement"] as? Bool) ?? false
            BackgroundAudioManager.shared.recordCapturedStream(videoId: vid, urlString: urlStr, kind: kind, userAgent: ua, fromVideoElement: fromVideoEl)

        case "syncLocalKidTimer":
            let ms = (body["deadlineMs"] as? NSNumber)?.doubleValue ?? 0
            let unlock = (body["unlock"] as? Bool) ?? false
            updateLocalKidTimerDeadline(ms: ms, unlock: unlock)

        case "adjustVolume":
            let delta = (body["delta"] as? NSNumber)?.floatValue ?? 0
            adjustSystemVolume(delta: delta)

        case "queryVolume":
            pushNativeVolumeToJS(volume: currentLiveSystemVolume())

        case "nativeHLSPlay":
            let videoId = (body["videoId"] as? String) ?? ""
            let startSec = (body["startSec"] as? NSNumber)?.doubleValue ?? 0
            let paused = (body["paused"] as? Bool) ?? false
            let muted = (body["muted"] as? Bool) ?? false
            let isMini = (body["isMini"] as? Bool) ?? false
            var rect: CGRect? = nil
            if let f = body["frame"] as? [String: Any],
               let x = (f["x"] as? NSNumber)?.doubleValue,
               let y = (f["y"] as? NSNumber)?.doubleValue,
               let w = (f["w"] as? NSNumber)?.doubleValue,
               let h = (f["h"] as? NSNumber)?.doubleValue {
                rect = CGRect(x: x, y: y, width: w, height: h)
            }
            nativeHLSPlayer?.play(videoId: videoId, startSec: startSec, paused: paused, muted: muted, frame: rect, isMini: isMini)

        case "nativeHLSPause":
            nativeHLSPlayer?.pause()

        case "nativeHLSResume":
            nativeHLSPlayer?.resume()

        case "nativeHLSSeek":
            let time = (body["time"] as? NSNumber)?.doubleValue ?? 0
            nativeHLSPlayer?.seek(to: time)

        case "nativeHLSStop":
            nativeHLSPlayer?.stop(silent: true)

        case "nativeHLSFrame":
            let x = (body["x"] as? NSNumber)?.doubleValue ?? 0
            let y = (body["y"] as? NSNumber)?.doubleValue ?? 0
            let w = (body["w"] as? NSNumber)?.doubleValue ?? 0
            let h = (body["h"] as? NSNumber)?.doubleValue ?? 0
            let isMini = (body["isMini"] as? Bool) ?? false
            nativeHLSPlayer?.updateFrame(CGRect(x: x, y: y, width: w, height: h), isMini: isMini)

        case "nativeHLSMute":
            let muted = (body["muted"] as? Bool) ?? false
            nativeHLSPlayer?.setMuted(muted)

        case "nativeHLSHidden":
            let hidden = (body["hidden"] as? Bool) ?? false
            nativeHLSPlayer?.setExternallyHidden(hidden)

        case "ytDiscover":
            let cbId = (body["callbackId"] as? String) ?? ""
            let seeds = (body["seeds"] as? [String]) ?? []
            let token = body["token"] as? String
            let mode = body["mode"] as? String
            let audience = (body["audience"] as? String) ?? "kid"
            YouTubeDiscoverService.shared.discover(seeds: seeds, token: token, mode: mode, audience: audience) { [weak self] result in
                self?.dispatchJS(functionName: "__onNativeYTResponse", payload: [
                    "callbackId": cbId,
                    "data": result
                ])
            }

        case "ytSearch":
            let cbId = (body["callbackId"] as? String) ?? ""
            let query = (body["query"] as? String) ?? ""
            let token = body["token"] as? String
            YouTubeDiscoverService.shared.search(query: query, token: token) { [weak self] result in
                self?.dispatchJS(functionName: "__onNativeYTResponse", payload: [
                    "callbackId": cbId,
                    "data": result
                ])
            }

        case "ytMeta":
            let cbId = (body["callbackId"] as? String) ?? ""
            let ids = (body["ids"] as? [String]) ?? []
            YouTubeDiscoverService.shared.fetchVideoMetadata(videoIds: ids) { [weak self] items in
                self?.dispatchJS(functionName: "__onNativeYTResponse", payload: [
                    "callbackId": cbId,
                    "data": ["ok": true, "items": items]
                ])
            }

        case "tvCommand":
            if let payload = body["payload"] as? [String: Any] {
                ExternalDisplayManager.shared.sendCommandToTV(payload)
            }

        case "queryExternalDisplay":
            notifyExternalDisplayChanged(connected: ExternalDisplayManager.shared.isConnected)

        default:
            break
        }
    }

    private func presentShareSheet(for fileURL: URL) {
        let activityVC = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(
                x: view.bounds.midX,
                y: view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        present(activityVC, animated: true)
    }

    private func exportBackupFile(filename: String, content: String) {
        let safeName = filename.replacingOccurrences(of: "/", with: "_")
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)
        do {
            try Data(content.utf8).write(to: tempURL, options: .atomic)
            presentShareSheet(for: tempURL)
        } catch {
            dispatchJS(functionName: "__onNativeBackupResult", payload: [
                "ok": false,
                "message": "Không thể tạo tệp sao lưu tạm trên iPad."
            ])
        }
    }

    private func exportFullZipBackup(filename: String, backupJson: String, mediaKeys: [String]) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let zipURL = try OfflineMediaManager.shared.createFullBackupZip(
                    filename: filename,
                    backupJson: backupJson,
                    mediaKeys: mediaKeys
                )
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.presentShareSheet(for: zipURL)
                    self.dispatchJS(functionName: "__onNativeBackupResult", payload: [
                        "ok": true,
                        "kind": "zip",
                        "message": "Đã đóng gói tệp sao lưu đầy đủ (.zip)!"
                    ])
                }
            } catch {
                DispatchQueue.main.async {
                    self?.dispatchJS(functionName: "__onNativeBackupResult", payload: [
                        "ok": false,
                        "kind": "zip",
                        "message": error.localizedDescription
                    ])
                }
            }
        }
    }

    private func presentRestoreDocumentPicker() {
        let types: [UTType] = [.json, .zip]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    // MARK: - UIDocumentPickerDelegate

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        dispatchJS(functionName: "__onNativeRestoreResult", payload: [
            "ok": false,
            "cancelled": true
        ])
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let ext = url.pathExtension.lowercased()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let access = url.startAccessingSecurityScopedResource()
            defer {
                if access { url.stopAccessingSecurityScopedResource() }
            }

            if ext == "zip" {
                do {
                    let result = try OfflineMediaManager.shared.restoreFromBackupZip(zipURL: url)
                    self?.dispatchJS(functionName: "__onNativeRestoreResult", payload: [
                        "ok": true,
                        "kind": "zip",
                        "backupJson": result.backupJson,
                        "restoredMediaCount": result.restoredMediaCount
                    ])
                } catch {
                    self?.dispatchJS(functionName: "__onNativeRestoreResult", payload: [
                        "ok": false,
                        "kind": "zip",
                        "message": error.localizedDescription
                    ])
                }
            } else {
                do {
                    let data = try Data(contentsOf: url)
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw NSError(domain: "Restore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Tệp .json không phải định dạng UTF-8 hợp lệ."])
                    }
                    self?.dispatchJS(functionName: "__onNativeRestoreResult", payload: [
                        "ok": true,
                        "kind": "json",
                        "backupJson": text,
                        "restoredMediaCount": 0
                    ])
                } catch {
                    self?.dispatchJS(functionName: "__onNativeRestoreResult", payload: [
                        "ok": false,
                        "kind": "json",
                        "message": error.localizedDescription
                    ])
                }
            }
        }
    }

    private func deliverClipboard(callbackId: String, text: String) {
        guard let idJson = try? JSONSerialization.data(withJSONObject: [callbackId]),
              let idStr = String(data: idJson, encoding: .utf8),
              let txtJson = try? JSONSerialization.data(withJSONObject: [text]),
              let txtStr = String(data: txtJson, encoding: .utf8) else {
            return
        }
        let js = "if (window.__nativeClipboardCallback) { window.__nativeClipboardCallback((\(idStr))[0], (\(txtStr))[0]); }"
        webView.evaluateJavaScript(js, completionHandler: nil)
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

        // Always allow internal schemes used for thumbnails/offline videos/blank frames
        if scheme == "about" || scheme == "blob" || scheme == "data" {
            decisionHandler(.allow)
            return
        }

        // Main frame: stay strictly locked to our loopback app server so kids cannot leave the app
        if navigationAction.targetFrame?.isMainFrame == true {
            if host == "127.0.0.1" || host == "localhost" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
            return
        }

        // Subframes: block ad domains, allow YouTube embed & media hosts
        for adFrag in YouTubeAdBlocker.blockedAdHostFragments {
            if host.contains(adFrag) {
                decisionHandler(.cancel)
                return
            }
        }

        let allowedSubframeSuffixes = [
            "127.0.0.1",
            "localhost",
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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasFinishedInitialLoad = true
        loadWatchdogWorkItem?.cancel()
        loadWatchdogWorkItem = nil
        bootSpinner?.stopAnimating()
        bootSpinner?.removeFromSuperview()
        bootSpinner = nil
        pushNativeVolumeToJS(volume: AVAudioSession.sharedInstance().outputVolume)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        // Ignore benign cancellation errors triggered by starting a newer navigation
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            return
        }
        if !hasFinishedInitialLoad {
            advanceLoadFallback()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            return
        }
        if !hasFinishedInitialLoad {
            advanceLoadFallback()
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        LocalWebServer.shared.ensureRunning()
        if hasLoadedApp {
            hasFinishedInitialLoad = false
            loadFallbackStage = 0
            loadApp(url: LocalWebServer.shared.baseURL)
        }
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Block all popups / target="_blank" links from YouTube iframes
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = UIAlertController(title: "Kênh Bé Xem", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = UIAlertController(title: "Kênh Bé Xem", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Hủy", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "Đồng ý", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }
}

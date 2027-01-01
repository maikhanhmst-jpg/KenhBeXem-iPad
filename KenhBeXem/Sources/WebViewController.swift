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
    // v37: Background audio & local (non-HDMI) native Kid timer watchdog
    private var isBackgroundAudioAllowed = false
    private var isMediaSuspendedByLocalTimer = false
    private var bgAudioNudgeWorkItems: [DispatchWorkItem] = []
    private var localKidDeadlineEpochMs: Double = 0
    private var localKidWatchdogTimer: DispatchSourceTimer?
    private var localTimeUpBgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var localTimeUpBgEndWorkItem: DispatchWorkItem?

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 15.0/255.0, green: 36.0/255.0, blue: 56.0/255.0, alpha: 1.0)
        ExternalDisplayManager.shared.ipadController = self
        setupRemoteCommandCenter()
        setupAndLoadWebView()
    }

    deinit {
        loadWatchdogWorkItem?.cancel()
        cancelBackgroundAudioNudges()
        cancelLocalKidWatchdogTimer()
        endBriefLocalTimeUpBgTask()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "nativeBridge")
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func setupAndLoadWebView() {
        let contentController = WKUserContentController()

        // Inject native app flags into main frame before index.html scripts execute
        let isPadFlag = (UIDevice.current.userInterfaceIdiom == .pad) ? "true" : "false"
        let nativeFlagsScript = WKUserScript(
            source: """
            window.__KENH_BE_XEM_NATIVE__ = true;
            window.__KENH_BE_XEM_IS_IPAD__ = \(isPadFlag);
            window.__KENH_BE_XEM_APP_VERSION__ = '37';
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
        config.defaultWebpagePreferences.preferredContentMode = .recommended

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

    // MARK: - v37: Background Audio, Lock Screen Now Playing & Local Kid Timer Watchdog

    private func setupRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            AppDelegate.ensureAudioSessionActive()
            self?.dispatchJS(functionName: "__onNativeRemoteCommand", payload: ["cmd": "play"])
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            self?.dispatchJS(functionName: "__onNativeRemoteCommand", payload: ["cmd": "pause"])
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            AppDelegate.ensureAudioSessionActive()
            self?.dispatchJS(functionName: "__onNativeRemoteCommand", payload: ["cmd": "toggle"])
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.dispatchJS(functionName: "__onNativeRemoteCommand", payload: ["cmd": "next"])
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.dispatchJS(functionName: "__onNativeRemoteCommand", payload: ["cmd": "prev"])
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            self?.dispatchJS(functionName: "__onNativeRemoteCommand", payload: [
                "cmd": "seek",
                "position": posEvent.positionTime
            ])
            return .success
        }
    }

    private func updateNowPlayingInfo(_ body: [String: Any]) {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            let active = (body["active"] as? Bool) ?? false
            if !active {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                return
            }
            if let allowBg = body["bgAudioAllowed"] as? Bool {
                self.isBackgroundAudioAllowed = allowBg
            }
            let title = (body["title"] as? String) ?? "Kênh Bé Xem"
            let channel = (body["channel"] as? String) ?? "Kênh Bé Xem"
            let duration = (body["duration"] as? NSNumber)?.doubleValue ?? 0
            let currentTime = (body["currentTime"] as? NSNumber)?.doubleValue ?? 0
            let playing = (body["playing"] as? Bool) ?? false

            var info: [String: Any] = [
                MPMediaItemPropertyTitle: title,
                MPMediaItemPropertyArtist: channel,
                MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
            ]
            if duration > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = duration
            }
            if currentTime >= 0 {
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
            }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func cancelBackgroundAudioNudges() {
        bgAudioNudgeWorkItems.forEach { $0.cancel() }
        bgAudioNudgeWorkItems.removeAll()
    }

    private func scheduleBackgroundAudioNudges() {
        cancelBackgroundAudioNudges()
        let delays: [TimeInterval] = [0.18, 0.55, 1.15]
        for delay in delays {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self,
                      self.isBackgroundAudioAllowed,
                      !self.isMediaSuspendedByLocalTimer,
                      !ExternalDisplayManager.shared.isConnected,
                      let wv = self.webView else {
                    return
                }
                AppDelegate.ensureAudioSessionActive()
                let js = "if (window.__kbxEnsureBackgroundAudioPlaying) { window.__kbxEnsureBackgroundAudioPlaying(); }"
                wv.evaluateJavaScript(js, completionHandler: nil)
            }
            bgAudioNudgeWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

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
        cancelBackgroundAudioNudges()
        cancelLocalKidWatchdogTimer()
        localKidDeadlineEpochMs = 0
        isMediaSuspendedByLocalTimer = true
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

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

    func prepareForBackgroundTransition() {
        let block: () -> Void = { [weak self] in
            guard let self = self else { return }
            if self.isBackgroundAudioAllowed || ExternalDisplayManager.shared.isConnected {
                AppDelegate.ensureAudioSessionActive()
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func notifyExternalDisplayChanged(connected: Bool) {
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            let js = "if (window.__onExternalDisplayChanged) { window.__onExternalDisplayChanged(\(connected ? "true" : "false")); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func notifyAppLifecycle(event: String) {
        let block: () -> Void = { [weak self] in
            guard let self = self, let wv = self.webView else { return }
            if event == "background" {
                if self.isBackgroundAudioAllowed && !self.isMediaSuspendedByLocalTimer && !ExternalDisplayManager.shared.isConnected {
                    AppDelegate.ensureAudioSessionActive()
                }
            } else if event == "foreground" || event == "active" {
                self.cancelBackgroundAudioNudges()
            }
            let js = "if (window.__onAppLifecycle) { window.__onAppLifecycle('\(event)'); }"
            wv.evaluateJavaScript(js, completionHandler: nil)
            if event == "background",
               self.isBackgroundAudioAllowed,
               !self.isMediaSuspendedByLocalTimer,
               !ExternalDisplayManager.shared.isConnected {
                self.scheduleBackgroundAudioNudges()
            }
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
            let filename = (body["filename"] as? String) ?? "kenh-be-xem-v37-backup.json"
            let content = (body["content"] as? String) ?? "{}"
            exportBackupFile(filename: filename, content: content)

        case "exportFullZipBackup":
            let filename = (body["filename"] as? String) ?? "kenh-be-xem-v37-full-backup.zip"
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
            isBackgroundAudioAllowed = (body["enabled"] as? Bool) ?? false
            if isBackgroundAudioAllowed {
                AppDelegate.ensureAudioSessionActive()
            } else {
                cancelBackgroundAudioNudges()
            }

        case "updateNowPlaying":
            updateNowPlayingInfo(body)

        case "syncLocalKidTimer":
            let ms = (body["deadlineMs"] as? NSNumber)?.doubleValue ?? 0
            let unlock = (body["unlock"] as? Bool) ?? false
            updateLocalKidTimerDeadline(ms: ms, unlock: unlock)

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

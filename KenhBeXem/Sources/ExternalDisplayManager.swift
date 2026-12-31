import Foundation
import UIKit

/// Coordinates real-time playback commands and events between the iPad WebViewController
/// and the HDMI External Display (TV) ExternalDisplayViewController.
/// Never retains a deallocating view controller; detaches by UUID synchronously on main queue.
final class ExternalDisplayManager {
    static let shared = ExternalDisplayManager()

    weak var ipadController: WebViewController?
    private weak var tvController: ExternalDisplayViewController?
    private var activeTVId: UUID?
    private var pendingCommands: [[String: Any]] = []
    private var disconnectWorkItem: DispatchWorkItem?
    private var kidTimerDeadlineEpochMs: Double = 0
    private var nativeWatchdogTimer: DispatchSourceTimer?
    private var timeUpBgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var timeUpBgEndWorkItem: DispatchWorkItem?

    var isConnected: Bool {
        activeTVId != nil && tvController != nil
    }

    private init() {}

    private func cancelNativeWatchdogTimer() {
        nativeWatchdogTimer?.cancel()
        nativeWatchdogTimer = nil
    }

    private func endBriefTimeUpBackgroundTask() {
        timeUpBgEndWorkItem?.cancel()
        timeUpBgEndWorkItem = nil
        if timeUpBgTaskId != .invalid {
            let id = timeUpBgTaskId
            timeUpBgTaskId = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    /// Holds a brief ~2.5s background execution window when Kid timer expires while iPad is locked,
    /// so iPadOS does not immediately suspend the process after audio stops before HDMI presents the
    /// Time-Up screen and iPad JS persists `timerLocked = true`.
    private func beginBriefTimeUpBackgroundTask() {
        endBriefTimeUpBackgroundTask()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "KenhBeXem-HDMITimeUp") { [weak self] in
            self?.endBriefTimeUpBackgroundTask()
        }
        guard taskId != .invalid else { return }
        timeUpBgTaskId = taskId
        let work = DispatchWorkItem { [weak self] in
            self?.endBriefTimeUpBackgroundTask()
        }
        timeUpBgEndWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func triggerNativeKidTimerExpired() {
        beginBriefTimeUpBackgroundTask()
        cancelNativeWatchdogTimer()
        kidTimerDeadlineEpochMs = 0
        tvController?.showNativeTimeUpOverlay()
        ipadController?.dispatchTVEvent(["event": "timerExpired"])
    }

    private func updateNativeKidTimerDeadline(ms: Double) {
        if ms <= 0 {
            cancelNativeWatchdogTimer()
            kidTimerDeadlineEpochMs = 0
            return
        }
        kidTimerDeadlineEpochMs = ms
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        if nowMs >= ms {
            triggerNativeKidTimerExpired()
            return
        }
        guard activeTVId != nil, tvController != nil else { return }
        if nativeWatchdogTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(150))
            timer.setEventHandler { [weak self] in
                guard let self = self else { return }
                guard self.kidTimerDeadlineEpochMs > 0 else {
                    self.cancelNativeWatchdogTimer()
                    return
                }
                let curMs = Date().timeIntervalSince1970 * 1000.0
                if curMs >= self.kidTimerDeadlineEpochMs {
                    self.triggerNativeKidTimerExpired()
                }
            }
            nativeWatchdogTimer = timer
            timer.resume()
        }
    }

    private func extractDeadlineMs(from payload: [String: Any]) -> Double? {
        if let n = payload["deadlineMs"] as? NSNumber { return n.doubleValue }
        if let n = payload["kidTimerDeadlineMs"] as? NSNumber { return n.doubleValue }
        return nil
    }

    func attachTV(_ vc: ExternalDisplayViewController) {
        let block: () -> Void = {
            self.disconnectWorkItem?.cancel()
            self.disconnectWorkItem = nil

            // Clean up any stale TV controller if iPadOS re-connected quickly
            if let old = self.tvController, old !== vc {
                old.teardown()
            }
            self.tvController = vc
            self.activeTVId = vc.instanceID
            self.pendingCommands.removeAll()
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func markTVReady(instanceID: UUID) {
        let block: () -> Void = {
            guard self.activeTVId == instanceID, let tv = self.tvController else { return }
            let queued = self.pendingCommands
            self.pendingCommands.removeAll()
            for cmd in queued {
                self.applyNativeEffectsAndDispatch(cmd, to: tv)
            }
            if self.kidTimerDeadlineEpochMs > 0 {
                self.updateNativeKidTimerDeadline(ms: self.kidTimerDeadlineEpochMs)
            }
            // Tell iPad HDMI is ready so it smoothly switches to black stage & hands off playback
            self.ipadController?.notifyExternalDisplayChanged(connected: true)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// Safe to call from sceneDidDisconnect without capturing or retaining the view controller.
    func detachTV(instanceID: UUID) {
        let block: () -> Void = {
            guard self.activeTVId == instanceID else { return }
            self.cancelNativeWatchdogTimer()
            self.endBriefTimeUpBackgroundTask()
            self.activeTVId = nil
            self.tvController = nil
            self.pendingCommands.removeAll()

            // Give iPadOS 250ms to finish switching audio & display hardware back to iPad before resuming video
            self.disconnectWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, self.activeTVId == nil else { return }
                self.ipadController?.notifyExternalDisplayChanged(connected: false)
            }
            self.disconnectWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func applyNativeEffectsAndDispatch(_ payload: [String: Any], to tv: ExternalDisplayViewController) {
        let type = (payload["type"] as? String) ?? ""

        if type == "timeUp" {
            cancelNativeWatchdogTimer()
            kidTimerDeadlineEpochMs = 0
            tv.showNativeTimeUpOverlay()
            return
        }

        if type == "clearTimeUp" {
            tv.hideNativeTimeUpOverlay()
            if let ms = extractDeadlineMs(from: payload) {
                updateNativeKidTimerDeadline(ms: ms)
            } else {
                updateNativeKidTimerDeadline(ms: 0)
            }
            tv.dispatchCommand(payload)
            return
        }

        if type == "play" {
            tv.hideNativeTimeUpOverlay()
            if let ms = extractDeadlineMs(from: payload) {
                updateNativeKidTimerDeadline(ms: ms)
            }
            tv.dispatchCommand(payload)
            return
        }

        if type == "syncTimer" || type == "stop" {
            if let ms = extractDeadlineMs(from: payload) {
                updateNativeKidTimerDeadline(ms: ms)
            }
            tv.dispatchCommand(payload)
            return
        }

        tv.dispatchCommand(payload)
    }

    func sendCommandToTV(_ payload: [String: Any]) {
        let block: () -> Void = {
            if let type = payload["type"] as? String {
                if type == "timeUp" {
                    self.cancelNativeWatchdogTimer()
                    self.kidTimerDeadlineEpochMs = 0
                } else if type == "syncTimer" || type == "clearTimeUp" || type == "play" || type == "stop" {
                    if let ms = self.extractDeadlineMs(from: payload) {
                        self.kidTimerDeadlineEpochMs = ms > 0 ? ms : 0
                        if ms <= 0 { self.cancelNativeWatchdogTimer() }
                    }
                }
            }

            guard let tv = self.tvController, self.activeTVId != nil else { return }
            if tv.isPageReady {
                self.applyNativeEffectsAndDispatch(payload, to: tv)
            } else {
                if let type = payload["type"] as? String {
                    if type == "timeUp" {
                        tv.showNativeTimeUpOverlay()
                    } else if type == "clearTimeUp" || type == "play" {
                        tv.hideNativeTimeUpOverlay()
                    }
                    if type == "play" || type == "stop" || type == "timeUp" || type == "clearTimeUp" {
                        self.pendingCommands.removeAll()
                    }
                }
                self.pendingCommands.append(payload)
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func forwardEventToIPad(_ payload: [String: Any]) {
        let block: () -> Void = {
            if let ev = payload["event"] as? String, ev == "timerExpired" {
                self.beginBriefTimeUpBackgroundTask()
                self.cancelNativeWatchdogTimer()
                self.kidTimerDeadlineEpochMs = 0
                self.tvController?.showNativeTimeUpOverlay()
            }
            self.ipadController?.dispatchTVEvent(payload)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }
}

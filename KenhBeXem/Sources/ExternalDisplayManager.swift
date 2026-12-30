import Foundation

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

    var isConnected: Bool {
        activeTVId != nil && tvController != nil
    }

    private init() {}

    func attachTV(_ vc: ExternalDisplayViewController) {
        let block = {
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
        let block = {
            guard self.activeTVId == instanceID, let tv = self.tvController else { return }
            let queued = self.pendingCommands
            self.pendingCommands.removeAll()
            for cmd in queued {
                tv.dispatchCommand(cmd)
            }
            // Tell iPad HDMI is ready so it smoothly switches to black stage & hands off playback
            self.ipadController?.notifyExternalDisplayChanged(connected: true)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// Safe to call from sceneDidDisconnect without capturing or retaining the view controller.
    func detachTV(instanceID: UUID) {
        let block = {
            guard self.activeTVId == instanceID else { return }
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

    func sendCommandToTV(_ payload: [String: Any]) {
        let block = {
            guard let tv = self.tvController, self.activeTVId != nil else { return }
            if tv.isPageReady {
                tv.dispatchCommand(payload)
            } else {
                if let type = payload["type"] as? String,
                   type == "play" || type == "stop" || type == "timeUp" || type == "clearTimeUp" {
                    self.pendingCommands.removeAll()
                }
                self.pendingCommands.append(payload)
            }
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    func forwardEventToIPad(_ payload: [String: Any]) {
        let block: () -> Void = {
            self.ipadController?.dispatchTVEvent(payload)
        }
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }
}

import Foundation

/// Coordinates real-time playback commands and events between the iPad WebViewController
/// and the HDMI External Display (TV) ExternalDisplayViewController.
final class ExternalDisplayManager {
    static let shared = ExternalDisplayManager()

    weak var ipadController: WebViewController?
    private weak var tvController: ExternalDisplayViewController?
    private var pendingCommands: [[String: Any]] = []

    var isConnected: Bool {
        tvController != nil
    }

    private init() {}

    func attachTV(_ vc: ExternalDisplayViewController) {
        DispatchQueue.main.async {
            self.tvController = vc
            self.ipadController?.notifyExternalDisplayChanged(connected: true)
        }
    }

    func detachTV(_ vc: ExternalDisplayViewController) {
        DispatchQueue.main.async {
            guard self.tvController === vc else { return }
            self.tvController = nil
            self.pendingCommands.removeAll()
            self.ipadController?.notifyExternalDisplayChanged(connected: false)
        }
    }

    func markTVReady(_ vc: ExternalDisplayViewController) {
        DispatchQueue.main.async {
            guard self.tvController === vc else { return }
            let queued = self.pendingCommands
            self.pendingCommands.removeAll()
            for cmd in queued {
                vc.dispatchCommand(cmd)
            }
            // Re-sync current iPad state once TV page finishes booting
            self.ipadController?.notifyExternalDisplayChanged(connected: true)
        }
    }

    func sendCommandToTV(_ payload: [String: Any]) {
        DispatchQueue.main.async {
            guard let tv = self.tvController else { return }
            if tv.isPageReady {
                tv.dispatchCommand(payload)
            } else {
                // Keep latest state-changing command queued until tv.html finishes loading
                if let type = payload["type"] as? String,
                   type == "play" || type == "stop" || type == "timeUp" || type == "clearTimeUp" {
                    self.pendingCommands.removeAll()
                }
                self.pendingCommands.append(payload)
            }
        }
    }

    func forwardEventToIPad(_ payload: [String: Any]) {
        DispatchQueue.main.async {
            self.ipadController?.dispatchTVEvent(payload)
        }
    }
}

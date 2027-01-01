import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        Self.ensureAudioSessionActive()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        return true
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        Self.ensureAudioSessionActive()
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        if type == .ended {
            Self.ensureAudioSessionActive()
        }
    }

    static func ensureAudioSessionActive() {
        do {
            let session = AVAudioSession.sharedInstance()
            // Omit .mixWithOthers so iOS grants exclusive background audio priority + Lock Screen / Control Center Now Playing controls
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            // Audio still works via WebKit default session if configuration fails
        }
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if #available(iOS 16.0, *),
           connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            let config = UISceneConfiguration(
                name: "External Display",
                sessionRole: connectingSceneSession.role
            )
            config.sceneClass = UIWindowScene.self
            config.delegateClass = ExternalDisplaySceneDelegate.self
            return config
        }
        if connectingSceneSession.role == .windowExternalDisplay {
            let config = UISceneConfiguration(
                name: "External Display Legacy",
                sessionRole: connectingSceneSession.role
            )
            config.sceneClass = UIWindowScene.self
            config.delegateClass = ExternalDisplaySceneDelegate.self
            return config
        }
        let config = UISceneConfiguration(
            name: "Default Configuration",
            sessionRole: connectingSceneSession.role
        )
        config.sceneClass = UIWindowScene.self
        config.delegateClass = SceneDelegate.self
        return config
    }
}

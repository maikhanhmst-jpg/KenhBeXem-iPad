import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Configure .mixWithOthers once at launch so UIProcess NEVER interrupts WKWebView's separate media process.
        Self.configureForegroundAudioSession(deactivateFirst: false)
        return true
    }

    static func configureForegroundAudioSession(deactivateFirst: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        do {
            if deactivateFirst {
                try? session.setActive(false, options: [])
            }
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // Audio still works via WebKit default session if configuration fails
        }
    }

    /// Called ONLY by BackgroundAudioManager when handing off playback to native AVPlayer in background
    /// (after WKWebView media has already been paused), granting full Lock Screen Now Playing & background execution.
    static func activateExclusiveBackgroundAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            // Fallback to existing playback session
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

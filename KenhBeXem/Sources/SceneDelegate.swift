import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var rootWebVC: WebViewController?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let vc = WebViewController()
        let window = UIWindow(windowScene: windowScene)
        window.frame = windowScene.coordinateSpace.bounds
        window.backgroundColor = UIColor(red: 15.0/255.0, green: 36.0/255.0, blue: 56.0/255.0, alpha: 1.0)
        window.rootViewController = vc
        self.rootWebVC = vc
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        rootWebVC?.prepareForBackgroundTransition()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        rootWebVC?.notifyAppLifecycle(event: "background")
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        LocalWebServer.shared.ensureRunning()
        rootWebVC?.notifyAppLifecycle(event: "foreground")
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        LocalWebServer.shared.ensureRunning()
        rootWebVC?.notifyAppLifecycle(event: "active")
    }
}

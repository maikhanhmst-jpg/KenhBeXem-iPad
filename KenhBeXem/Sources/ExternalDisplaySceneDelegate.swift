import UIKit

final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var tvVC: ExternalDisplayViewController?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let vc = ExternalDisplayViewController()
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = .black
        window.rootViewController = vc
        window.isHidden = false
        window.makeKeyAndVisible()

        self.tvVC = vc
        self.window = window
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        if let vc = tvVC {
            ExternalDisplayManager.shared.detachTV(vc)
        }
        tvVC = nil
        window = nil
    }
}

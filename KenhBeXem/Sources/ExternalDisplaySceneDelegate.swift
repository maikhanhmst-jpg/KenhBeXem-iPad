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
        let tvWindow = UIWindow(windowScene: windowScene)
        tvWindow.frame = windowScene.coordinateSpace.bounds
        tvWindow.backgroundColor = .black
        tvWindow.rootViewController = vc
        // IMPORTANT on iPadOS 16: Never call makeKeyAndVisible() on a non-interactive external display window.
        // Only reveal it via isHidden = false so the iPad window remains the key interactive window.
        tvWindow.isHidden = false

        self.tvVC = vc
        self.window = tvWindow
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        if let vc = tvVC {
            let id = vc.instanceID
            vc.teardown()
            ExternalDisplayManager.shared.detachTV(instanceID: id)
        }
        window?.isHidden = true
        window?.rootViewController = nil
        tvVC = nil
        window = nil
    }
}

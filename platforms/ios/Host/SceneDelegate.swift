import UIKit

/// iOS 27 requires scenes for apps linked against its SDK. The window and file
/// delivery belong to the connected scene, not the process-wide app delegate.
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    private enum PendingRoute { case voice, settings, dicts, phrases, devices, tools, file(URL) }

    var window: UIWindow?
    private var pendingRoute: PendingRoute?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard session.role == .windowApplication, let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.tintColor = LianaPalette.ink
        window.rootViewController = ViewController()
        self.window = window
        for context in connectionOptions.urlContexts {
            enqueue(url: context.url)
        }
        window.makeKeyAndVisible()
        deliverPendingRoute()
    }

    func sceneDidBecomeActive(_ scene: UIScene) { deliverPendingRoute() }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        for context in contexts {
            enqueue(url: context.url)
        }
        if scene.activationState == .foregroundActive || window?.rootViewController?.viewIfLoaded?.window != nil {
            deliverPendingRoute()
        }
    }

    private func enqueue(url: URL) {
        if url.scheme?.lowercased() == "liana" {
            switch url.host?.lowercased() {
            case "voice":
                pendingRoute = .voice
                return
            case "settings":
                pendingRoute = .settings
                return
            case "dicts":
                pendingRoute = .dicts
                return
            case "phrases":
                pendingRoute = .phrases
                return
            case "devices":
                pendingRoute = .devices
                return
            case "tools":
                pendingRoute = .tools
                return
            default:
                break
            }
        }
        if url.isFileURL {
            pendingRoute = .file(url)
        }
    }

    private func deliverPendingRoute() {
        guard let route = pendingRoute, let controller = window?.rootViewController as? ViewController else { return }
        pendingRoute = nil
        // Avoid presenting a navigation controller before the new scene's root
        // controller has joined a visible window, including cold deep-link launches.
        DispatchQueue.main.async { [weak self, weak controller] in
            guard let self, let controller else { return }
            guard controller.viewIfLoaded?.window != nil else {
                self.pendingRoute = route
                return
            }
            switch route {
            case .voice:
                controller.startVoiceFromKeyboard()
            case .settings:
                controller.openToolsFromKeyboard()
            case .dicts:
                controller.openDictsFromKeyboard()
            case .phrases:
                controller.openPhrasesFromKeyboard()
            case .devices:
                controller.openDevicesFromKeyboard()
            case .tools:
                controller.openUtilitiesFromKeyboard()
            case .file(let url):
                controller.showMacLink(file: url)
            }
        }
    }
}

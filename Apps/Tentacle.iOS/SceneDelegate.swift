import UIKit
import TentacleKit
import ConnectAPI
import MultiPlatformKit
import TerminalUI

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        DevicePlatform.refreshCachedDeviceName()
        NetworkPathMonitor.shared.start()
        EmbeddedTailscaleManager.shared.restoreIfEnabled()
        let window = UIWindow(windowScene: windowScene)
        AppAppearanceManager.shared.apply(to: window)
        window.rootViewController = WorkspaceSplitViewController()
        self.window = window
        window.makeKeyAndVisible()
        NotificationCenter.default.addObserver(self, selector: #selector(routeNotification),
            name: TerminalNotificationRouter.route, object: nil)
        routeNotification()
        if let activity = connectionOptions.userActivities.first { self.scene(scene, continue: activity) }
        if let url = connectionOptions.urlContexts.first?.url { handleIncomingURL(url) }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let rawURL = env["TENTACLE_UI_TEST_DIRECT_URL"],
           let baseURL = URL(string: rawURL),
           let token = env["TENTACLE_UI_TEST_DIRECT_TOKEN"],
           let pin = env["TENTACLE_UI_TEST_DIRECT_PIN"],
           let sessionID = env["TENTACLE_UI_TEST_DIRECT_SESSION_ID"] {
            let hostID = env["TENTACLE_UI_TEST_DIRECT_HOST_ID"] ?? "ui-test-host"
            let sessionCwd = env["TENTACLE_UI_TEST_DIRECT_CWD"] ?? ""
            let sessionTitle = env["TENTACLE_UI_TEST_DIRECT_TITLE"] ?? "Claude Code"
            let connection = HostConnection(
                hostId: hostID,
                baseURL: baseURL,
                token: token,
                certificateSHA256: pin,
                displayName: "Local Test Mac"
            )
            let remoteSession = RemoteSession(
                id: sessionID,
                title: sessionTitle,
                cwd: sessionCwd,
                gitBranch: "develop",
                agent: "claude",
                state: "running",
                createdAt: "",
                exitCode: nil,
                cols: 120,
                rows: 36
            )
            let terminalVC = RemoteTerminalViewController(
                connection: connection,
                session: remoteSession,
                workspace: nil,
                autoFocusKeyboard: false
            )
            let nav = UINavigationController(rootViewController: terminalVC)
            window.rootViewController = nav
        }
        if let target = ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_OPEN_SESSION"],
           let split = window.rootViewController as? WorkspaceSplitViewController {
            let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    split.continueSession(hostID: parts[0], sessionID: parts[1])
                }
            }
        }
        if let raw = ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_PREVIEW_URL"],
           let url = URL(string: raw),
           let split = window.rootViewController as? WorkspaceSplitViewController {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let controller: UIViewController
                if TerminalLinkResolver.isLikelyImageURL(url), !TerminalLinkResolver.isLoopbackURL(url) {
                    controller = TerminalRemoteImagePreviewViewController(url: url)
                } else {
                    controller = TerminalWebPreviewViewController(url: url)
                }
                let navigation = UINavigationController(rootViewController: controller)
                navigation.modalPresentationStyle = .pageSheet
                split.present(navigation, animated: true)
            }
        }
        if let rawPort = ProcessInfo.processInfo.environment["TENTACLE_UI_TEST_LOCALHOST_PORT"],
           let port = UInt16(rawPort),
           let split = window.rootViewController as? WorkspaceSplitViewController {
            Task { @MainActor in
                do {
                    let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==") ?? Data()
                    let baseURL = URL(string: "http://localhost:\(port)")!
                    let proxy = LocalhostPreviewProxy(baseURL: baseURL) { request in
                        if request.url.contains("/image.png") {
                            return RemoteProxyResponse(
                                status: 200,
                                headers: ["Content-Type": ["image/png"]],
                                body: png
                            )
                        }
                        let html = """
                        <html><head><meta name="viewport" content="width=device-width"></head>
                        <body style="font-family:-apple-system;padding:24px">
                        <h1>Localhost proxy works</h1>
                        <p>This page and its relative resources were served through the local proxy.</p>
                        <img src="/image.png" alt="pixel" style="width:120px;image-rendering:pixelated">
                        <p><a href="/hello?q=1">Relative link</a></p>
                        </body></html>
                        """
                        return RemoteProxyResponse(
                            status: 200,
                            headers: ["Content-Type": ["text/html; charset=utf-8"]],
                            body: Data(html.utf8)
                        )
                    }
                    try await proxy.start(port: port)
                    let controller = TerminalWebPreviewViewController(
                        url: URL(string: "http://localhost:\(port)/")!,
                        localhostProxy: proxy
                    )
                    let navigation = UINavigationController(rootViewController: controller)
                    navigation.modalPresentationStyle = .pageSheet
                    split.present(navigation, animated: true)
                } catch {
                    print("localhost proxy test failed: \(error)")
                }
            }
        }
        #endif
    }

    @objc private func routeNotification() {
        guard let route = TerminalNotificationRouter.shared.pending,
              let split = window?.rootViewController as? WorkspaceSplitViewController else { return }
        TerminalNotificationRouter.shared.consume()
        split.dismiss(animated: false)
        split.continueSession(hostID: route.host, sessionID: route.session)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        EmbeddedTailscaleManager.shared.handleDidEnterBackground()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        DevicePlatform.refreshCachedDeviceName()
        Task { @MainActor in
            await EmbeddedTailscaleManager.shared.handleForegroundResume()
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        handleIncomingURL(url)
    }

    private func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "tentacle",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let split = window?.rootViewController as? WorkspaceSplitViewController else { return }
        if url.host?.lowercased() == "session" {
            let items = components.queryItems ?? []
            if let hostID = items.first(where: { $0.name == "hostId" })?.value,
               let sessionID = items.first(where: { $0.name == "sessionId" })?.value,
               !hostID.isEmpty, !sessionID.isEmpty {
                split.continueSession(hostID: hostID, sessionID: sessionID)
            }
        }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        guard userActivity.activityType == "com.tentacle.session",
              let hostID = userActivity.userInfo?["hostId"] as? String,
              let sessionID = userActivity.userInfo?["sessionId"] as? String,
              let split = window?.rootViewController as? WorkspaceSplitViewController else { return }
        split.continueSession(hostID: hostID, sessionID: sessionID)
    }
}

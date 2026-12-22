//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import QuartzCore
import UIKit

/// The game's view controller: it owns the `CAMetalLayer` the loop draws into, sized to its view in pixels.
@MainActor
public final class A3GameViewController: UIViewController {
    public let metalLayer = CAMetalLayer()

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.accessibilityIdentifier = "a3.game"
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        view.layer.addSublayer(metalLayer)
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let scale = view.window?.windowScene?.screen.scale ?? (view.traitCollection.displayScale > 0 ? view.traitCollection.displayScale : 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = view.bounds
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, view.bounds.width * scale), height: max(1, view.bounds.height * scale))
        CATransaction.commit()
    }

    /// The display's highest refresh rate: what a 120 Hz request can get at most.
    public var screenMaximumFramesPerSecond: Int {
        if let screen = view.window?.windowScene?.screen { return screen.maximumFramesPerSecond }
        return UIScreen.main.maximumFramesPerSecond
    }
}

/// Where the game goes: a window of its own above the app's, so the scenarios need nothing from the app shell. In the app
/// the window is on the active scene and the system draws it; in a test runner, with no app and no scene, it is a bare
/// window no scene shows, and the loop still draws into the layer's drawables.
@MainActor
public final class A3Stage {
    public static let shared = A3Stage()

    private var window: UIWindow?

    /// Whether the game is on a scene the system draws (the app), or only laid out (a test runner).
    public private(set) var isOnScreen = false

    /// Shows `controller`, replacing what was shown, and lays it out.
    public func present(_ controller: UIViewController) {
        dismiss()
        let window: UIWindow
        if let scene = Self.activeScene() {
            window = UIWindow(windowScene: scene)
            isOnScreen = true
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
            isOnScreen = false
        }
        window.windowLevel = .normal + 1
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
    }

    public func dismiss() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        isOnScreen = false
    }

    /// The app's active window scene; nil in a test runner, which is no app (`UIApplication.shared` would trap there).
    static func activeScene() -> UIWindowScene? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

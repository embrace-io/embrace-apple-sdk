//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import ProfilingHarness
import SwiftUI
import UIKit

/// Where a scenario's SwiftUI views go: a window of their own above the app's, so the scenarios need nothing from the
/// app shell. In the app the window is on the active scene and the system draws it. In a test runner, with no app and
/// no scene, it is a bare window: nothing draws it, so a scenario calls ``render()`` to make SwiftUI update its view
/// graph on the spot; the app calls it too, so both run the same work.
@MainActor
public final class A2Stage {
    public static let shared = A2Stage()

    private var window: UIWindow?
    private var controller: UIViewController?

    /// Whether the views are on a scene the system draws (the app), or only laid out (a test runner).
    public private(set) var isOnScreen = false

    /// Shows `content`, replacing what was shown.
    public func present<Content: View>(_ content: Content) {
        dismiss()
        let controller = UIHostingController(rootView: content)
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
        self.window = window
        self.controller = controller
        render()
    }

    /// Shows `content`, and records in the run's details whether it is on a scene the system draws
    /// (`viewsOnScreen`), when the views go up rather than at the run's end, which the report could miss.
    public func present<Content: View>(_ content: Content, for context: ScenarioContext) {
        present(content)
        context.setDetail("viewsOnScreen", isOnScreen ? "yes" : "no (laid out in a window no scene draws)")
    }

    /// Lays the view out now, so SwiftUI applies every pending change to its graph and the views' bodies run.
    public func render() {
        guard let view = controller?.view else { return }
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    public func dismiss() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        controller = nil
        isOnScreen = false
    }

    /// The app's active window scene; nil in a test runner, which is no app (`UIApplication.shared` would trap there).
    static func activeScene() -> UIWindowScene? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

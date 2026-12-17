//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceIO
import Foundation
import UserNotifications
import WatchKit

/// Logs every `WKApplicationDelegate` callback and handles the background tasks scheduled from
/// the Triggers screen.
final class AppDelegate: NSObject, WKApplicationDelegate {

    func applicationDidFinishLaunching() {
        LifecycleLog.shared.applicationReady = true
        LifecycleLog.shared.record(.delegate, "applicationDidFinishLaunching")
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
        SDKStarter.startIfNeeded(at: .didFinishLaunching)
    }

    func applicationDidBecomeActive() {
        LifecycleLog.shared.record(.delegate, "applicationDidBecomeActive")
    }

    func applicationWillResignActive() {
        LifecycleLog.shared.record(.delegate, "applicationWillResignActive")
    }

    func applicationWillEnterForeground() {
        LifecycleLog.shared.record(.delegate, "applicationWillEnterForeground")
    }

    func applicationDidEnterBackground() {
        LifecycleLog.shared.record(.delegate, "applicationDidEnterBackground")
    }

    func handle(_ userActivity: NSUserActivity) {
        LifecycleLog.shared.record(.delegate, "handle(userActivity:)", userActivity.activityType)
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            BackgroundTriggers.shared.handle(task)
        }
    }
}

/// Logs local notifications being shown or tapped.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {

    static let shared = NotificationDelegate()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        LifecycleLog.shared.record(.background, "notification willPresent (app in foreground)", notification.request.identifier)
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        LifecycleLog.shared.record(
            .background,
            "notification didReceive (user interacted)",
            "\(response.notification.request.identifier) action=\(response.actionIdentifier)"
        )
        completionHandler()
    }
}

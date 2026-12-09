//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceIO
import Foundation
import UserNotifications
import WatchKit

/// Ways to make watchOS run or launch the app in the background, plus the handling of the
/// resulting background tasks.
///
/// None of these need extra entitlements. watchOS decides when background work actually runs:
/// requested dates are hints, and the simulator doesn't reproduce the device's scheduling.
final class BackgroundTriggers: NSObject {

    static let shared = BackgroundTriggers()

    /// When on, each background app refresh also creates a span, a log and a network request
    /// before completing, to see what the SDK does with work done in the background.
    var doWorkInBackgroundRefresh: Bool {
        get { UserDefaults.standard.object(forKey: "triggers.bgWork") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "triggers.bgWork") }
    }

    private let backgroundSessionId = "io.embrace.watchos-testapp.background-download"
    private var backgroundSession: URLSession?
    private var pendingURLSessionTasks: [WKURLSessionRefreshBackgroundTask] = []

    // MARK: - Triggers

    func scheduleBackgroundRefresh(in seconds: TimeInterval) {
        let date = Date().addingTimeInterval(seconds)
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: date, userInfo: nil) { error in
            LifecycleLog.shared.record(
                .background,
                "scheduled background refresh",
                error.map { "error: \($0.localizedDescription)" } ?? "preferred date in \(Int(seconds))s"
            )
        }
    }

    /// Starts a download on a background `URLSession`. When it finishes while the app isn't
    /// running, watchOS wakes or launches the app with a `WKURLSessionRefreshBackgroundTask`.
    func startBackgroundDownload() {
        var request = URLRequest(url: URL(string: "https://httpbin.org/delay/5")!)
        request.httpMethod = "GET"
        let task = session().downloadTask(with: request)
        task.earliestBeginDate = Date().addingTimeInterval(10)
        task.resume()
        LifecycleLog.shared.record(.background, "started background URLSession download", "earliest begin in 10s, server delays 5s")
    }

    func scheduleLocalNotification(in seconds: TimeInterval) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            guard granted else {
                LifecycleLog.shared.record(.background, "notification permission denied", error?.localizedDescription)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "Embrace lifecycle test"
            content.body = "Scheduled \(Int(seconds))s ago"
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
            let request = UNNotificationRequest(identifier: "lifecycle-\(UUID().uuidString.prefix(4))", content: content, trigger: trigger)
            center.add(request) { error in
                LifecycleLog.shared.record(
                    .background,
                    "scheduled local notification",
                    error.map { "error: \($0.localizedDescription)" } ?? "\(request.identifier) in \(Int(seconds))s"
                )
            }
        }
    }

    // MARK: - Background tasks

    func handle(_ task: WKRefreshBackgroundTask) {
        let log = LifecycleLog.shared
        switch task {
        case let refresh as WKApplicationRefreshBackgroundTask:
            log.record(.background, "background task: app refresh", "bgWork=\(doWorkInBackgroundRefresh)")
            if doWorkInBackgroundRefresh {
                doBackgroundWork { refresh.setTaskCompletedWithSnapshot(false) }
            } else {
                refresh.setTaskCompletedWithSnapshot(false)
            }

        case let snapshot as WKSnapshotRefreshBackgroundTask:
            log.record(.background, "background task: snapshot", "reason=\(snapshot.reasonForSnapshot.rawValue)")
            snapshot.setTaskCompleted(restoredDefaultState: true, estimatedSnapshotExpiration: .distantFuture, userInfo: nil)

        case let urlSessionTask as WKURLSessionRefreshBackgroundTask:
            log.record(.background, "background task: URLSession", urlSessionTask.sessionIdentifier)
            if urlSessionTask.sessionIdentifier == backgroundSessionId {
                // Recreating the session reconnects it; the task completes in urlSessionDidFinishEvents.
                _ = session()
                pendingURLSessionTasks.append(urlSessionTask)
            } else {
                urlSessionTask.setTaskCompletedWithSnapshot(false)
            }

        case let connectivity as WKWatchConnectivityRefreshBackgroundTask:
            log.record(.background, "background task: WatchConnectivity")
            connectivity.setTaskCompletedWithSnapshot(false)

        case let shortcut as WKRelevantShortcutRefreshBackgroundTask:
            log.record(.background, "background task: relevant shortcut")
            shortcut.setTaskCompletedWithSnapshot(false)

        case let intent as WKIntentDidRunRefreshBackgroundTask:
            log.record(.background, "background task: intent did run")
            intent.setTaskCompletedWithSnapshot(false)

        default:
            log.record(.background, "background task: \(type(of: task))")
            task.setTaskCompletedWithSnapshot(false)
        }
    }

    private func doBackgroundWork(completion: @escaping () -> Void) {
        let span = EmbraceIO.shared.createSpan(name: "watch-bg-refresh-work")
        EmbraceIO.shared.log("watch background refresh ran", severity: .info, attributes: ["source": "bg-refresh"])

        let request = URLRequest(url: URL(string: "https://httpbin.org/get?source=bg-refresh")!, timeoutInterval: 15)
        URLSession.shared.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            LifecycleLog.shared.record(
                .background,
                "background refresh work done",
                error.map { "error: \($0.localizedDescription)" } ?? "GET status=\(status.map(String.init) ?? "-")"
            )
            span?.end()
            DispatchQueue.main.async(execute: completion)
        }.resume()
    }

    private func session() -> URLSession {
        if let backgroundSession { return backgroundSession }
        let config = URLSessionConfiguration.background(withIdentifier: backgroundSessionId)
        config.sessionSendsLaunchEvents = true
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        backgroundSession = session
        return session
    }
}

extension BackgroundTriggers: URLSessionDownloadDelegate {

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
        LifecycleLog.shared.record(.background, "background download finished", "status=\(status.map(String.init) ?? "-")")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            LifecycleLog.shared.record(.background, "background download failed", error.localizedDescription)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [self] in
            LifecycleLog.shared.record(.background, "background URLSession did finish events", "completing \(pendingURLSessionTasks.count) task(s)")
            pendingURLSessionTasks.forEach { $0.setTaskCompletedWithSnapshot(false) }
            pendingURLSessionTasks.removeAll()
        }
    }
}

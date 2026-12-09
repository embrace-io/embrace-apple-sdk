//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceIO
import Foundation
import WatchKit

/// Observes every notification that matters for the SDK's lifecycle handling on watchOS.
///
/// Some of these are expected never to fire on watchOS. They're observed anyway because the SDK
/// (or KSCrash) relies on them, and a missing entry in the timeline is the answer.
final class SystemObservers {

    static let shared = SystemObservers()

    private var tokens: [NSObjectProtocol] = []
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var explicitNames: Set<String> = []

    func start() {
        // WKApplication lifecycle notifications (watchOS 7+).
        observe(WKApplication.didFinishLaunchingNotification, "WKApplication.didFinishLaunching")
        observe(WKApplication.didBecomeActiveNotification, "WKApplication.didBecomeActive")
        observe(WKApplication.willResignActiveNotification, "WKApplication.willResignActive")
        observe(WKApplication.willEnterForegroundNotification, "WKApplication.willEnterForeground")
        observe(WKApplication.didEnterBackgroundNotification, "WKApplication.didEnterBackground")

        // WKExtension lifecycle notifications: the ones the SDK's session lifecycle listens to.
        observe(WKExtension.applicationDidFinishLaunchingNotification, "WKExtension.applicationDidFinishLaunching")
        observe(WKExtension.applicationDidBecomeActiveNotification, "WKExtension.applicationDidBecomeActive")
        observe(WKExtension.applicationWillResignActiveNotification, "WKExtension.applicationWillResignActive")
        observe(WKExtension.applicationWillEnterForegroundNotification, "WKExtension.applicationWillEnterForeground")
        observe(WKExtension.applicationDidEnterBackgroundNotification, "WKExtension.applicationDidEnterBackground")

        // UIKit notification names the SDK hardcodes as strings (remote config refresh, low
        // memory warning capture). Expected never to fire on watchOS.
        observe("UIApplicationDidBecomeActiveNotification", "UIApplicationDidBecomeActive (string)")
        observe("UIApplicationDidEnterBackgroundNotification", "UIApplicationDidEnterBackground (string)")
        observe("UIApplicationWillTerminateNotification", "UIApplicationWillTerminate (string)")
        observe("UIApplicationDidReceiveMemoryWarningNotification", "UIApplicationDidReceiveMemoryWarning (string)")

        // Notifications KSCrash uses to track app state on watchOS.
        observe("NSExtensionHostDidBecomeActiveNotification", "NSExtensionHostDidBecomeActive")
        observe("NSExtensionHostWillResignActiveNotification", "NSExtensionHostWillResignActive")
        observe("NSExtensionHostDidEnterBackgroundNotification", "NSExtensionHostDidEnterBackground")
        observe("NSExtensionHostWillEnterForegroundNotification", "NSExtensionHostWillEnterForeground")

        // System state.
        observe(.NSProcessInfoPowerStateDidChange, "power state changed") {
            "lowPowerMode=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
        }
        observe(ProcessInfo.thermalStateDidChangeNotification, "thermal state changed") {
            "thermalState=\(ProcessInfo.processInfo.thermalState.rawValue)"
        }

        // Embrace SDK session notifications.
        observe(.embraceUserSessionDidStart, "SDK user session did start", category: .sdk, describeObject: true)
        observe(.embraceUserSessionDidEnd, "SDK user session did end", category: .sdk, describeObject: true)
        observe(.embraceSessionPartDidStart, "SDK session part did start", category: .sdk, describeObject: true)
        observe(.embraceSessionPartWillEnd, "SDK session part will end", category: .sdk, describeObject: true)

        startMemoryPressureSource()
        startDiscoveryObserver()
    }

    // MARK: - Helpers

    private func observe(
        _ name: String,
        _ label: String,
        category: LifecycleEntry.Category = .notification,
        describeObject: Bool = false,
        detail: (() -> String)? = nil
    ) {
        observe(Notification.Name(name), label, category: category, describeObject: describeObject, detail: detail)
    }

    private func observe(
        _ name: Notification.Name,
        _ label: String,
        category: LifecycleEntry.Category = .notification,
        describeObject: Bool = false,
        detail: (() -> String)? = nil
    ) {
        explicitNames.insert(name.rawValue)
        // `queue: nil` delivers on the posting thread, so the timeline shows which thread posted it.
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
            var text = detail?()
            if describeObject, let object = note.object {
                text = Self.summarize(object)
            }
            LifecycleLog.shared.record(category, label, text)
        }
        tokens.append(token)
    }

    /// Picks the interesting fields of the SDK's session snapshots.
    ///
    /// The snapshots are internal types and reach the observer boxed in the notification's
    /// `object`, so the fields are read from their description instead of through `Mirror`.
    private static func summarize(_ object: Any) -> String {
        let text = String(describing: object)
        let keys = ["state", "coldStart", "cleanExit", "appTerminated", "partIndex", "userSessionPartIndex", "isBackgroundOnly", "terminationReason", "endTime"]
        let fields = keys.compactMap { key -> String? in
            guard let range = text.range(of: "\\b\(key): ([^,)]+)", options: .regularExpression) else { return nil }
            let value = text[range].dropFirst(key.count + 2)
            // Drop module and type prefixes, e.g. "EmbraceCommonInternal.SessionState.unknown" → "unknown".
            let short = value.split(separator: ".").last.map(String.init) ?? String(value)
            return "\(key)=\(short.replacingOccurrences(of: "Optional(", with: ""))"
        }
        return fields.isEmpty ? text : fields.joined(separator: " ")
    }

    private func startMemoryPressureSource() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        source.setEventHandler { [weak source] in
            guard let event = source?.data else { return }
            let level: String
            if event.contains(.critical) {
                level = "critical"
            } else if event.contains(.warning) {
                level = "warning"
            } else {
                level = "normal"
            }
            LifecycleLog.shared.record(.notification, "memory pressure", level)
        }
        source.resume()
        memoryPressureSource = source
    }

    /// Logs any other notification whose name looks lifecycle-related, to find events nobody
    /// knew about. Names already observed explicitly are skipped.
    private func startDiscoveryObserver() {
        let keywords = ["Application", "Extension", "Background", "Foreground", "Active", "Memory", "Terminat", "Suspend", "Snapshot", "Dock", "Luminance", "Wrist"]
        // Private UIKit notifications posted many times per transition, which only add noise.
        let ignored = ["DeactivationReason", "StatusBar", "BecomeApplicationKey", "SceneOcclusion"]
        let token = NotificationCenter.default.addObserver(forName: nil, object: nil, queue: nil) { [weak self] note in
            let name = note.name.rawValue
            guard let self, !self.explicitNames.contains(name), keywords.contains(where: { name.contains($0) }),
                !ignored.contains(where: { name.contains($0) })
            else {
                return
            }
            LifecycleLog.shared.record(.notification, "discovered: \(name)", note.object.map { "object=\(type(of: $0))" })
        }
        tokens.append(token)
    }
}

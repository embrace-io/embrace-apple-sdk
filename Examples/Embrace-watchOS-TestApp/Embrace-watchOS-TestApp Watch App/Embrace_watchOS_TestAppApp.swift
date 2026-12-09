//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import SwiftUI

@main
struct Embrace_watchOS_TestApp_Watch_AppApp: App {
    @WKApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Observers first, so nothing the SDK or the system does at launch is missed.
        SystemObservers.shared.start()
        HeartbeatMonitor.shared.start()
        LifecycleLog.shared.record(.process, "App.init")
        SDKStarter.startIfNeeded(at: .appInit)
    }

    var body: some Scene {
        WindowGroup {
            WatchOSTestAppWelcomeScreen()
        }
        .onChange(of: scenePhase) { phase in
            let name: String
            switch phase {
            case .active: name = "active"
            case .inactive: name = "inactive"
            case .background: name = "background"
            @unknown default: name = "unknown"
            }
            LifecycleLog.shared.scenePhase = name
            LifecycleLog.shared.record(.swiftUI, "scenePhase → \(name)")
        }
    }
}

//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceIO
import Foundation

/// Starts the Embrace SDK at the moment chosen on the Settings screen.
///
/// The moment matters because the SDK reads the initial app state when it starts: starting in
/// `App.init` (the common integration) happens before `applicationDidFinishLaunching`, and a
/// delayed start shows what happens when the app becomes active before the SDK starts.
/// The setting applies from the next launch.
enum SDKStarter {

    enum Moment: String, CaseIterable, Identifiable {
        case appInit = "App.init"
        case didFinishLaunching = "didFinishLaunching"
        case delayed5s = "5s after launch"

        var id: String { rawValue }
    }

    static let appId = "wby8w"

    static var configuredMoment: Moment {
        get { UserDefaults.standard.string(forKey: "sdk.startMoment").flatMap(Moment.init(rawValue:)) ?? .appInit }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "sdk.startMoment") }
    }

    /// The moment used by this process, fixed at launch.
    static let moment = configuredMoment

    static func startIfNeeded(at current: Moment) {
        switch (moment, current) {
        case (.appInit, .appInit), (.didFinishLaunching, .didFinishLaunching):
            start()
        case (.delayed5s, .didFinishLaunching):
            LifecycleLog.shared.record(.sdk, "SDK start delayed by 5s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { start() }
        default:
            break
        }
    }

    private static func start() {
        do {
            try EmbraceIO.start(options: .withAppId(appId, logLevel: .debug))
            LifecycleLog.shared.record(.sdk, "SDK started", "moment=\(moment.rawValue) sdk=\(EmbraceIO.sdkVersion)")
        } catch {
            LifecycleLog.shared.record(.sdk, "SDK start failed", "\(error)")
        }
    }
}

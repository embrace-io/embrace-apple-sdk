//
//  Copyright © 2025 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceCommonInternal

extension Embrace: EmbraceMetricKitStateProvider {
    var isMetricKitInternalMetricsCaptureEnabled: Bool {
        config.isMetricKitInternalMetricsCaptureEnabled
    }

    public var isMetricKitEnabled: Bool {
        config.isMetrickKitEnabled
    }

    public var isMetricKitCrashCaptureEnabled: Bool {
        config.isMetricKitCrashCaptureEnabled
    }

    public var metricKitCrashSignals: [Int] {
        config.metricKitCrashSignals.map { $0.rawValue }
    }

    public var isMetricKitHangCaptureEnabled: Bool {
        config.isMetricKitHangCaptureEnabled
    }
}

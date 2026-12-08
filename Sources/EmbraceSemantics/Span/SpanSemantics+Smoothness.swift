//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

extension EmbraceType {
    public static let smoothness = EmbraceType(performance: "smoothness")
}

extension SpanSemantics {
    /// Attribute keys for smoothness spans.
    public struct Smoothness {
        public static let name = "emb-smoothness"

        /// Display link ticks (vsyncs) while the span was open, not frames the app rendered. An idle
        /// screen still counts at the display's refresh rate.
        public static let keyFrameCount = "smoothness.frame_count"

        /// Total late time while the span was open, in 60fps reference frames. This is main-thread
        /// lateness only: frames missed in the commit, render server, or GPU while the main thread was
        /// free are not counted.
        public static let keyNormalizedDroppedFrames = "smoothness.normalized_dropped_frames"

        /// Main-thread hangs while the span was open: frames later than the hang threshold, each of which
        /// had its contribution to `keyNormalizedDroppedFrames` capped. Counts every stall, including ones
        /// past `HangLimits.hangPerSession` that emit no hang span. iOS-only.
        public static let keyHangCount = "smoothness.hang_count"

        /// Most severe device thermal state observed while the span was open. iOS-only; one of the
        /// `ThermalState` values.
        public static let keyPeakThermalState = "smoothness.peak_thermal_state"

        /// Values for `keyPeakThermalState`, mirroring `ProcessInfo.ThermalState`.
        public struct ThermalState {
            public static let nominal = "nominal"
            public static let fair = "fair"
            public static let serious = "serious"
            public static let critical = "critical"
            public static let unknown = "unknown"
        }
    }
}

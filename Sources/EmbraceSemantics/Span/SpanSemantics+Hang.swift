//
//  Copyright © 2025 Embrace Mobile, Inc. All rights reserved.
//

extension EmbraceType {
    /// Used for hang spans only. The stack sample attached to a hang span uses `hangSample`, and hang
    /// logs provided by MetricKit use `metricKitHang`.
    public static let hang = EmbraceType(performance: "thread_blockage")
}

extension SpanSemantics {
    /// Attribute keys and values for hang spans.
    public struct Hang {
        public static let name = "emb-thread-blockage"

        public static let keyLastKnownTimeUnixNano = "last_known_time_unix_nano"
        public static let keyIntervalCode = "interval_code"
        public static let keyThreadPriority = "thread_priority"
    }
}

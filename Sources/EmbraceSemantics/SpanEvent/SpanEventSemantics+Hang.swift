//
//  Copyright © 2025 Embrace Mobile, Inc. All rights reserved.
//

extension EmbraceType {
    /// Used for the event that carries the main thread's stack in a hang span.
    public static let hangSample = EmbraceType(performance: "thread_blockage_sample")
}

extension SpanEventSemantics {
    /// Attribute keys and values for hang span events.
    public struct Hang {
        public static let name = "thread_blockage_sample"

        public static let keySampleOverhead = "sample_overhead"
        public static let keyFrameCount = "frame_count"
    }
}

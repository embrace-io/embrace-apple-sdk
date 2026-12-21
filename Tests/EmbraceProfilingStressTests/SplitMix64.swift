//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    /// SplitMix64: the stress suites' own generator, so a seed means the same draws on every platform and
    /// build. Shared by S1 (macOS only) and S2 (every platform but watchOS).
    struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state = state &+ 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }

        /// A value in `0..<bound`. The modulo bias is irrelevant at these bounds.
        mutating func next(below bound: UInt64) -> UInt64 {
            next() % bound
        }
    }

#endif

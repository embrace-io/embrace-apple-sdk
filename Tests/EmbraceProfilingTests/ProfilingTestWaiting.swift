//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Foundation

    /// Polls `condition` every millisecond until it holds or `timeout` seconds pass, and returns whether
    /// it held. For conditions only the sampler's worker thread can make true, which has no queue a test
    /// could drain. A positive wait returns as soon as the condition holds, so the timeout is generous.
    ///
    /// TestSupport's `wait(until:)` is not used here: TestSupport pulls in EmbraceCore.
    func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return condition() }
            // timed-wait: the poll interval; the loop ends as soon as the condition holds.
            usleep(1_000)
        }
        return true
    }

#endif

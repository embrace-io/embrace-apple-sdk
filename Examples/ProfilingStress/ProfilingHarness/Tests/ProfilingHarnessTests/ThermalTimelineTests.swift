//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import XCTest

    @testable import ProfilingHarness

    final class ThermalTimelineTests: XCTestCase {
        /// An injected clock, thermal state and suspension histogram.
        private final class Device {
            var now: UInt64 = 1_000_000_000
            var state = ThermalStateName.nominal
            var histogram = [UInt64](repeating: 0, count: 16)
            let center = NotificationCenter()

            func timeline(capacity: Int = ThermalTimeline.capacity) -> ThermalTimeline {
                ThermalTimeline(
                    runStartNs: now, capacity: capacity, sources: ThermalTimeline.Sources(now: { self.now }, state: { self.state }),
                    notificationCenter: center)
            }

            func advance(seconds: Double) { now += UInt64(seconds * 1e9) }
        }

        func test_timeInState_countsFromTheRunsStart() {
            let device = Device()
            let timeline = device.timeline()
            device.advance(seconds: 2)
            timeline.poll()  // no change
            device.state = .serious
            timeline.poll()
            device.advance(seconds: 3)
            device.state = .nominal
            timeline.poll()
            device.advance(seconds: 1)

            let report = timeline.snapshot().report
            XCTAssertEqual(
                report.changes,
                [
                    ThermalChangeReport(atSeconds: 0, state: .nominal), ThermalChangeReport(atSeconds: 2, state: .serious),
                    ThermalChangeReport(atSeconds: 5, state: .nominal)
                ])
            XCTAssertEqual(report.changesDropped, 0)
            XCTAssertEqual(report.secondsInState, ["nominal": 3, "serious": 3])
            XCTAssertNil(report.suspensionsByState, "no session")
        }

        func test_stop_freezesTheTimeline() {
            let device = Device()
            let timeline = device.timeline()
            device.advance(seconds: 2)
            timeline.stop()
            device.advance(seconds: 5)
            device.state = .critical
            timeline.poll()

            let report = timeline.snapshot().report
            XCTAssertEqual(report.changes.map(\.state), [.nominal])
            XCTAssertEqual(report.secondsInState, ["nominal": 2])
        }

        func test_changesPastTheCapacity_areCounted_andTheirStatesStillAccumulate() {
            let device = Device()
            let timeline = device.timeline(capacity: 2)
            for state in [ThermalStateName.fair, .serious, .critical] {
                device.advance(seconds: 1)
                device.state = state
                timeline.poll()
            }
            device.advance(seconds: 1)

            let snapshot = timeline.snapshot()
            XCTAssertEqual(snapshot.report.changes.map(\.state), [.nominal, .fair])
            XCTAssertEqual(snapshot.report.changesDropped, 2)
            XCTAssertEqual(snapshot.report.secondsInState, ["nominal": 1, "fair": 1, "serious": 1, "critical": 1])
            XCTAssertEqual(snapshot.state(atSeconds: 1.5), .fair)
            XCTAssertNil(snapshot.state(atSeconds: 2), "from the first dropped change on")
        }

        func test_stateAtATime_isTheLastChangeAtOrBeforeIt() {
            let device = Device()
            let timeline = device.timeline()
            device.advance(seconds: 2)
            device.state = .fair
            timeline.poll()

            let snapshot = timeline.snapshot()
            XCTAssertEqual(snapshot.state(atSeconds: 0), .nominal)
            XCTAssertEqual(snapshot.state(atSeconds: 1.999), .nominal)
            XCTAssertEqual(snapshot.state(atSeconds: 2), .fair)
            XCTAssertEqual(snapshot.state(atSeconds: 100), .fair)
        }

        func test_suspensions_areCreditedToTheStateThatHeld() {
            let device = Device()
            let timeline = device.timeline()
            timeline.startSuspensions { device.histogram }

            device.histogram[4] = 10
            device.state = .serious
            timeline.poll()
            device.histogram[4] = 13
            device.histogram[15] = 1
            var byState = timeline.snapshot().report.suspensionsByState
            XCTAssertEqual(byState?["serious"]?.count, 4, "a session still running counts up to now")
            XCTAssertEqual(byState?["serious"]?.maxBucketLowerMicroseconds, 16_384)

            device.state = .nominal
            timeline.poll()
            device.histogram[5] = 2
            timeline.stop()
            device.histogram[5] = 100  // another session's, after the stop

            byState = timeline.snapshot().report.suspensionsByState
            XCTAssertEqual(byState?.keys.sorted(), ["nominal", "serious"])
            XCTAssertEqual(byState?["nominal"]?.count, 12)
            XCTAssertEqual(byState?["nominal"]?.histogram[4], 10)
            XCTAssertEqual(byState?["nominal"]?.histogram[5], 2)
            XCTAssertEqual(byState?["nominal"]?.maxBucketLowerMicroseconds, 16)
            XCTAssertEqual(byState?["serious"]?.histogram[4], 3)
            XCTAssertEqual(byState?["serious"]?.histogram[15], 1)
        }

        func test_suspensionReport_withNoSuspensions_hasNoBucket() {
            let report = ThermalSuspensionReport(histogram: [UInt64](repeating: 0, count: 16))
            XCTAssertEqual(report.count, 0)
            XCTAssertNil(report.maxBucketLowerMicroseconds)
        }

        func test_notification_recordsTheChange_untilStopped() {
            let device = Device()
            let timeline = device.timeline()
            device.state = .fair
            device.center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            timeline.queue.waitUntilAllOperationsAreFinished()
            XCTAssertEqual(timeline.snapshot().report.changes.map(\.state), [.nominal, .fair])

            timeline.stop()
            device.state = .critical
            device.center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            timeline.queue.waitUntilAllOperationsAreFinished()
            XCTAssertEqual(timeline.snapshot().report.changes.map(\.state), [.nominal, .fair])
        }
    }
#endif

//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import XCTest

/// Drives A2 through the app contract: launches it with `-ProfScenario`, `-ProfDuration` and `-ProfIntervalMs`, waits for
/// the `profharness.done` element, and reads the run's result from it (label `passed` or `failed`, value the report's
/// key numbers as JSON). viewGraph and realistic also get real swipes and taps while they run. The full report is in the
/// app's `Documents/profiling-reports/` and on its console as `PROFHARNESS_REPORT`; crash scenarios use run.sh, since
/// XCUITest ties the app's lifetime to the test. The background trips send an idle run to the Home Screen and back, for
/// whether the kernel demotes the engine's realtime worker, or iOS suspends the app, while it is away.
final class A2UITests: XCTestCase {
    /// Seconds per scenario, and the sampling interval.
    static let seconds = 20
    static let intervalMs = 10

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func test_asyncMarker() { run("asyncMarker") }
    @MainActor func test_asyncLongSync() { run("asyncLongSync") }
    @MainActor func test_asyncBody() { run("asyncBody") }
    @MainActor func test_taskGroup() { run("taskGroup") }
    @MainActor func test_asyncStream() { run("asyncStream") }
    @MainActor func test_actorHop() { run("actorHop") }
    @MainActor func test_observation() { run("observation") }
    @MainActor func test_observationFallback() { run("observationFallback") }
    /// The built-in runtimeMarker, which A2 drives with its own Swift loop (A2Scenarios.builtInOverrides).
    @MainActor func test_runtimeMarker() { run("runtimeMarker") }

    @MainActor
    func test_viewGraph() {
        run("viewGraph", stage: "viewGraph.rows") { app in
            Self.swipe(app, fromY: 0.4, toY: 0.1, velocity: .fast)  // the rows, flung up
            Self.swipe(app, fromY: 0.6, toY: 0.9, velocity: .slow)  // the grid, dragged down
        }
    }

    @MainActor
    func test_realistic() {
        run("realistic", seconds: 30, stage: "realistic.list") { app in
            Self.swipe(app, fromY: 0.8, toY: 0.3, velocity: .fast)
            let like = app.buttons.matching(identifier: "realistic.like").firstMatch
            if like.exists && like.isHittable { like.tap() }
            Self.swipe(app, fromY: 0.3, toY: 0.8, velocity: .slow)
        }
    }

    // MARK: Background trips

    /// The built-in idle scenario, with the app on the Home Screen for a while in the middle of the run: 5 s or 60 s,
    /// under each worker policy. Demotion and a gap in the samples are the measurement, so they fail nothing; a trip
    /// fails only when the run didn't complete around it. Each prints an `A2UITEST_BACKGROUND_TRIP` line.
    @MainActor func test_backgroundTrip_short_realtime() { backgroundTrip(seconds: 5, policy: "realtime") }
    @MainActor func test_backgroundTrip_long_realtime() { backgroundTrip(seconds: 60, policy: "realtime") }
    @MainActor func test_backgroundTrip_short_interactive() { backgroundTrip(seconds: 5, policy: "interactive") }
    @MainActor func test_backgroundTrip_long_interactive() { backgroundTrip(seconds: 60, policy: "interactive") }

    /// Seconds of the run in the foreground before the trip, and again after it.
    static let tripForegroundSeconds = 30

    /// How a background trip's run ended, for the `completion` field.
    enum TripCompletion: String {
        /// The done element appeared after the trip: the run completed around it.
        case done
        /// The done element was already there when the trip was due: the run ended before it.
        case endedBeforeTrip
        /// The app was no longer running when the trip was over (iOS ended it), so the test didn't bring it back.
        case appGone
        /// The done element is from a run that started after the trip did: the app was relaunched.
        case relaunched
        /// The done element's `startedAt` is missing or unreadable, so the test can't tell this run from a relaunched
        /// app's.
        case unknownStart
        /// No done element within the run's duration plus the margin after the app came back.
        case noDoneElement
    }

    /// Launches idle for the foreground time, the trip and the foreground time again, presses Home once the first
    /// foreground part is over, and brings the app back with `activate()` after `seconds`. Then waits for the done
    /// marker and prints what the run measured, with the app's state just before `activate()`:
    /// `runningBackgroundSuspended` means iOS suspended it. A partial line goes out before `activate()`, so what the
    /// trip saw is kept if the rest fails.
    @MainActor
    private func backgroundTrip(seconds tripSeconds: Int, policy: String) {
        let name = "backgroundTrip \(tripSeconds) s \(policy)"
        let foreground = Self.tripForegroundSeconds
        let duration = 2 * foreground + tripSeconds
        let app = XCUIApplication()
        app.launchArguments = [
            "-ProfScenario", "idle", "-ProfDuration", "\(duration)", "-ProfIntervalMs", "\(Self.intervalMs)", "-ProfWorkerPolicy", policy
        ]
        app.launch()
        let launchedAt = Date()
        let done = app.staticTexts["profharness.done"]
        var record: [String: Any] = [
            "test": name, "policy": policy, "tripSeconds": tripSeconds, "foregroundSeconds": foreground, "durationSeconds": duration,
            "intervalMs": Self.intervalMs
        ]

        // Slept, not waited on the done element, here and after the trip: each query of the element is work on the idle
        // app's main thread.
        Thread.sleep(forTimeInterval: Double(foreground))
        record["stateBeforeTrip"] = Self.name(app.state)
        var completion: TripCompletion
        var trip: (start: Date, end: Date)?
        if done.exists {
            completion = .endedBeforeTrip
        } else {
            let homeAt = Date()
            record["tripStartSeconds"] = homeAt.timeIntervalSince(launchedAt)
            XCUIDevice.shared.press(.home)
            // When iOS suspended the app, if it did within the trip. Reads the app's state only, nothing of its UI.
            if app.wait(for: .runningBackgroundSuspended, timeout: Double(tripSeconds)) {
                record["suspendedAfterSeconds"] = Date().timeIntervalSince(homeAt)
            }
            let remaining = Double(tripSeconds) - Date().timeIntervalSince(homeAt)
            if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
            let stateBeforeActivate = app.state
            record["stateBeforeActivate"] = Self.name(stateBeforeActivate)
            if stateBeforeActivate == .notRunning {
                // activate() would launch it again, into a new run.
                completion = .appGone
            } else {
                var partial = record
                partial["partial"] = true
                emitTripLine(partial, name: "\(name) before activate")
                app.activate()
                let returnedAt = Date()
                trip = (homeAt, returnedAt)
                record["actualTripSeconds"] = returnedAt.timeIntervalSince(homeAt)
                record["stateAfterActivate"] = Self.name(app.state)
                let runEnd = launchedAt.addingTimeInterval(Double(duration) + 2)
                if runEnd.timeIntervalSinceNow > 0 { Thread.sleep(forTimeInterval: runEnd.timeIntervalSinceNow) }
                let deadline = launchedAt.addingTimeInterval(Double(duration) + 90)
                completion = done.waitForExistence(timeout: max(5, deadline.timeIntervalSinceNow)) ? .done : .noDoneElement
            }
        }

        var summary: [String: Any]?
        if completion == .done || completion == .endedBeforeTrip {
            let value = done.value as? String ?? ""
            record["doneLabel"] = done.label
            summary = (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String: Any]
            if let summary { record["summary"] = summary } else { record["summary"] = value }
            // The report's startedAt and the test's dates are both the device's clock: the test runner runs on it too.
            let started = (summary?["startedAt"] as? String).flatMap(Self.parseDate)
            record["startedAtParsed"] = started != nil
            if completion == .done, let trip {
                if let started {
                    record["tripStartFromRunStartSeconds"] = trip.start.timeIntervalSince(started)
                    record["tripEndFromRunStartSeconds"] = trip.end.timeIntervalSince(started)
                    // A run that started after the Home press is a relaunched app's, not this one's.
                    if started > trip.start { completion = .relaunched }
                } else {
                    completion = .unknownStart
                }
            }
        }
        record["completion"] = completion.rawValue
        if let summary { record.merge(Self.tripNumbers(summary)) { current, _ in current } }
        emitTripLine(record, name: "\(name) result")
        XCTAssertEqual(completion, .done, "\(name) did not complete around the trip: \(completion.rawValue)")
    }

    /// Prints `record` as an `A2UITEST_BACKGROUND_TRIP` line and attaches it to the result bundle.
    @MainActor
    private func emitTripLine(_ record: [String: Any], name: String) {
        let line = Self.json(record)
        print("A2UITEST_BACKGROUND_TRIP \(line)")
        let attachment = XCTAttachment(string: line)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The numbers to read first, lifted out of the done marker's summary: the sample count against
    /// `samplingDuration / interval` and the seconds of sampling the shortfall comes to, the largest gap, the worker's
    /// realtime state, and the runner's retrieves and the watchdog's pings against what the run's length would give.
    /// The retrieves (one a second) and the pings (one per ping interval while the main thread answers) stop only when
    /// the whole process is suspended; a starved worker loses samples but neither of them.
    static func tripNumbers(_ summary: [String: Any]) -> [String: Any] {
        func number(_ key: String) -> Double? { (summary[key] as? NSNumber)?.doubleValue }
        var numbers: [String: Any] = [:]
        let samples = number("samples")
        let expected = number("expectedSamples")
        numbers["samples"] = samples ?? -1
        numbers["expectedSamples"] = expected ?? -1
        if let samples, let expected, let interval = number("samplingIntervalMs"), expected >= 0 {
            numbers["missingSamples"] = expected - samples
            numbers["missingSamplingSeconds"] = (expected - samples) * interval / 1000
        }
        numbers["largestSampleGapSeconds"] = number("largestSampleGapNs").map { $0 < 0 ? -1 : $0 / 1e9 } ?? -1
        numbers["largestSampleGapStartSeconds"] = summary["largestSampleGapStartSeconds"] ?? -1
        numbers["suspensionMaxMs"] = number("suspensionMaxNs").map { $0 < 0 ? -1 : $0 / 1e6 } ?? -1
        let policy = summary["workerPolicy"] as? [String: Any] ?? [:]
        for key in ["applied", "realtimeKernReturn", "realtimeAtExit", "realtimeDemotedSamples"] {
            numbers[key] = policy[key] ?? NSNull()
        }

        let retrieves = number("retrieves")
        numbers["retrieves"] = retrieves ?? -1
        if let retrieves, retrieves >= 0, let sampling = number("samplingDurationSeconds"), sampling >= 0 {
            let attempts = retrieves + max(0, number("retrievesSkipped") ?? 0)
            numbers["expectedRetrieves"] = sampling.rounded(.down)
            numbers["missingRetrieveSeconds"] = sampling.rounded(.down) - attempts
        }
        let pings = number("pingsSent")
        numbers["pingsSent"] = pings ?? -1
        if let pings, let runSeconds = number("durationSeconds"), let pingMs = number("pingIntervalMs"), pingMs > 0 {
            let expectedPings = runSeconds * 1000 / pingMs
            numbers["expectedPings"] = expectedPings.rounded(.down)
            numbers["missingPingSeconds"] = (expectedPings - pings) * pingMs / 1000
        }
        numbers["maxReplyLatencyMs"] = summary["maxReplyLatencyMs"] ?? -1
        return numbers
    }

    static func name(_ state: XCUIApplication.State) -> String {
        switch state {
        case .unknown: return "unknown"
        case .notRunning: return "notRunning"
        case .runningBackgroundSuspended: return "runningBackgroundSuspended"
        case .runningBackground: return "runningBackground"
        case .runningForeground: return "runningForeground"
        @unknown default: return "state\(state.rawValue)"
        }
    }

    /// The report's `startedAt` (ISO 8601 with milliseconds, UTC).
    static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Running

    /// Launches `scenario` and waits for its done marker. With `drive`, the test runs it over and over while the
    /// element `stage` names (one of the scenario's own views) is there: the scenario takes its views down when the run
    /// ends, and a gesture after that would land on the menu. While it is missing (realistic's list, while a detail
    /// view is pushed), the test waits instead.
    @MainActor
    private func run(_ scenario: String, seconds: Int = A2UITests.seconds, stage: String? = nil, drive: ((XCUIApplication) -> Void)? = nil) {
        let app = XCUIApplication()
        app.launchArguments = ["-ProfScenario", scenario, "-ProfDuration", "\(seconds)", "-ProfIntervalMs", "\(Self.intervalMs)"]
        app.launch()
        let done = app.staticTexts["profharness.done"]
        let deadline = Date().addingTimeInterval(Double(seconds) + 90)
        var drives = 0
        if let drive, let stage {
            let stageElement = app.descendants(matching: .any).matching(identifier: stage).firstMatch
            while !done.exists && Date() < deadline {
                if stageElement.exists {
                    drive(app)
                    drives += 1
                } else {
                    _ = done.waitForExistence(timeout: 1)
                }
            }
            // The scripted part of the scenario runs either way; this says whether the real gestures did.
            print("A2UITEST_DRIVES \(scenario) \(drives)")
        }
        XCTAssertTrue(done.waitForExistence(timeout: max(5, deadline.timeIntervalSinceNow)), "\(scenario) did not finish within \(seconds + 90) s")
        let summary = done.value as? String ?? ""
        print("A2UITEST_RESULT \(summary)")
        let attachment = XCTAttachment(string: drive == nil ? summary : "\(summary)\ngesture rounds while the scenario's views were up: \(drives)")
        attachment.name = "\(scenario) report summary"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(done.label, "passed", "\(scenario) failed: \(summary)")
    }

    /// A vertical swipe at the screen's horizontal middle, by coordinate: no element is resolved, so XCUITest doesn't
    /// look the scenario's views up for it.
    @MainActor
    private static func swipe(_ app: XCUIApplication, fromY: CGFloat, toY: CGFloat, velocity: XCUIGestureVelocity) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: fromY))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: toY))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
    }
}

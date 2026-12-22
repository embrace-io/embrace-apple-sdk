//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import XCTest

/// Drives A2 through the app contract: launches it with `-ProfScenario`, `-ProfDuration` and `-ProfIntervalMs`, waits for
/// the `profharness.done` element, and reads the run's result from it (label `passed` or `failed`, value the report's
/// key numbers as JSON). viewGraph and realistic also get real swipes and taps while they run. The full report is in the
/// app's `Documents/profiling-reports/` and on its console as `PROFHARNESS_REPORT`; crash scenarios use run.sh, since
/// XCUITest ties the app's lifetime to the test.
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

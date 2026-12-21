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

    @MainActor
    func test_viewGraph() {
        run("viewGraph") { app in
            app.swipeUp(velocity: .fast)
            app.swipeDown(velocity: .slow)
        }
    }

    @MainActor
    func test_realistic() {
        run("realistic", seconds: 30) { app in
            app.swipeUp(velocity: .fast)
            let like = app.buttons.matching(identifier: "realistic.like").firstMatch
            if like.exists && like.isHittable { like.tap() }
            app.swipeDown(velocity: .slow)
        }
    }

    // MARK: Running

    @MainActor
    private func run(_ scenario: String, seconds: Int = A2UITests.seconds, drive: ((XCUIApplication) -> Void)? = nil) {
        let app = XCUIApplication()
        app.launchArguments = ["-ProfScenario", scenario, "-ProfDuration", "\(seconds)", "-ProfIntervalMs", "\(Self.intervalMs)"]
        app.launch()
        let done = app.staticTexts["profharness.done"]
        let deadline = Date().addingTimeInterval(Double(seconds) + 90)
        while !done.exists && Date() < deadline {
            if let drive {
                drive(app)
            } else {
                _ = done.waitForExistence(timeout: 5)
            }
        }
        XCTAssertTrue(done.waitForExistence(timeout: 5), "\(scenario) did not finish within \(seconds + 90) s")
        let summary = done.value as? String ?? ""
        print("A2UITEST_RESULT \(summary)")
        let attachment = XCTAttachment(string: summary)
        attachment.name = "\(scenario) report summary"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(done.label, "passed", "\(scenario) failed: \(summary)")
    }
}

//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import XCTest

/// Drives A3 through the app contract: launches it with `-ProfScenario`, `-ProfDuration` and `-ProfIntervalMs`, waits for
/// the `profharness.done` element, and reads the run's result from it (label `passed` or `failed`, value the report's
/// key numbers as JSON). The full report is in the app's `Documents/profiling-reports/` and on its console as
/// `PROFHARNESS_REPORT`. The game needs no gestures; load, rate and the engine-off runs go through run.sh.
final class A3UITests: XCTestCase {
    /// Seconds per scenario, and the sampling interval.
    static let seconds = 20
    static let intervalMs = 10

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func test_frameLoad() { run("frameLoad") }
    @MainActor func test_frameLoadFile() { run("frameLoadFile") }
    /// The alignment itself is judged on a device: on a simulator's 60 Hz display the sampler can phase-lock (see the README).
    @MainActor func test_sampleAlignment() { run("sampleAlignment") }
    /// Passes with Low Power Mode off too: its check is then notApplicable.
    @MainActor func test_lowPower() { run("lowPower") }
    @MainActor func test_burstLoad() { run("burstLoad") }

    // MARK: Running

    @MainActor
    private func run(_ scenario: String, seconds: Int = A3UITests.seconds) {
        let app = XCUIApplication()
        app.launchArguments = ["-ProfScenario", scenario, "-ProfDuration", "\(seconds)", "-ProfIntervalMs", "\(Self.intervalMs)"]
        app.launch()
        let done = app.staticTexts["profharness.done"]
        XCTAssertTrue(done.waitForExistence(timeout: Double(seconds) + 90), "\(scenario) did not finish within \(seconds + 90) s")
        let summary = done.value as? String ?? ""
        print("A3UITEST_RESULT \(summary)")
        let attachment = XCTAttachment(string: summary)
        attachment.name = "\(scenario) report summary"
        attachment.lifetime = .keepAlways
        add(attachment)
        // On a simulator only the mechanics are required, as in A3ScenariosTests: the run completed, frames were counted,
        // and nothing failed but the judgments a simulator can't make fairly (sampleAlignment's phase check, and criterion
        // 5's marker hit rate, which the simulator's scheduling skews). On a device the run must pass.
        #if targetEnvironment(simulator)
            let fields = (try? JSONSerialization.jsonObject(with: Data(summary.utf8))) as? [String: Any] ?? [:]
            let reasons = fields["failureReasons"] as? [String] ?? ["the done marker's value is not the summary JSON"]
            let judgments = ["scenario check notPhaseLocked", "criterion 5"]
            let mechanical = reasons.filter { reason in !judgments.contains { reason.hasPrefix($0) } }
            XCTAssertEqual(mechanical, [], "\(scenario) failed: \(summary)")
            let frames = Int((fields["details"] as? [String: String])?["frames"] ?? "") ?? 0
            XCTAssertGreaterThan(frames, 0, "\(scenario) counted no frames: \(summary)")
        #else
            XCTAssertEqual(done.label, "passed", "\(scenario) failed: \(summary)")
        #endif
    }
}

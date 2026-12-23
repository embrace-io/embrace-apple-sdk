//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import ProfilingHarness
import XCTest

@testable import A3Scenarios

/// Runs every A3 scenario for real through the harness's runner, with the game loop on this test runner's main thread
/// while XCTest's wait spins its run loop: the simulator smoke test the spec asks for, without Tuist.
///
/// A simulator's display link doesn't follow a real panel, so these judge only the mechanics: the run completes without
/// errors, the loop delivered frames, the rate asked for is recorded, and each scenario's checks were computed. Never the
/// hitch numbers, and not whether the report passed. Each test prints `PROFHARNESS_REPORT` and an `A3_RESULT` line, and
/// writes the report to `.build/a3-reports/<os>/` beside this package when it can.
final class A3ScenarioRunTests: XCTestCase {
    /// Seconds per scenario: the spec's 10 s smoke test.
    static let seconds: Double = 10

    @MainActor
    func test_frameLoad() throws {
        let report = try runAndCheck("frameLoad")
        XCTAssertEqual(report.scenarioDetails["load"], "60%")
    }

    @MainActor
    func test_frameLoad_options_85PercentAt60Hz() throws {
        let report = try runAndCheck(
            "frameLoad", options: ["loadPercent": "85", "rateHz": "60", "sprites": "64", "warmupSeconds": "2"], label: "frameLoad-85-60Hz", rateHz: 60)
        XCTAssertEqual(report.scenarioDetails["load"], "85%")
        XCTAssertEqual(report.scenarioDetails["sprites"], "64")
        XCTAssertEqual(report.scenarioDetails["preferredFrameRateRange"], "60-60, preferred 60")
        XCTAssertEqual(report.run.scenarioOptions?["loadPercent"], "85")
        XCTAssertLessThan(Double(report.scenarioDetails["measuredSeconds"] ?? "") ?? 99, Self.seconds - 1.5, "the 2 s warm-up is not measured")
        // The 2 s warm-up corrected the load's rate; the measured window's load came out at the share asked for.
        XCTAssertNotNil(Int(report.scenarioDetails["loadWorkAdjustments"] ?? ""))
        XCTAssertEqual(Double(report.scenarioDetails["loadAchievedPermille"] ?? "") ?? 0, 850, accuracy: 85)
    }

    /// The engine-off baseline the spec's matrix compares against: the loop runs, nothing is sampled, and the checks that
    /// need samples say so.
    @MainActor
    func test_frameLoad_engineOff() throws {
        let report = try runAndCheck("frameLoad", engine: .off, label: "frameLoad-engineOff")
        XCTAssertEqual(report.run.engine, .off)
        XCTAssertNil(report.statistics)
        XCTAssertEqual(check("droppedFrameAttribution", report)?.status, .notApplicable)
        XCTAssertNil(report.scenarioDetails["notRunningShare"])
        XCTAssertEqual(report.criteria.first { $0.number == 5 }?.status, .notApplicable)
    }

    @MainActor
    func test_frameLoadFile() throws {
        let report = try runAndCheck("frameLoadFile")
        XCTAssertEqual(report.run.storage, .file)
        XCTAssertNil(report.run.crashKind)
        XCTAssertNotNil(check("fileStorageHitches", report))
    }

    @MainActor
    func test_sampleAlignment_10ms() throws {
        let report = try runAndCheck("sampleAlignment", label: "sampleAlignment-10ms")
        let alignment = try XCTUnwrap(check("notPhaseLocked", report))
        XCTAssertNotEqual(alignment.status, .notApplicable)
        XCTAssertTrue(alignment.detail.hasPrefix("at 10 ms"), alignment.detail)
        XCTAssertNotNil(report.scenarioDetails["alignmentWindows"])
    }

    @MainActor
    func test_sampleAlignment_100ms() throws {
        let report = try runAndCheck("sampleAlignment", intervalMs: 100, label: "sampleAlignment-100ms")
        let alignment = try XCTUnwrap(check("notPhaseLocked", report))
        XCTAssertTrue(alignment.detail.hasPrefix("at 100 ms"), alignment.detail)
    }

    @MainActor
    func test_lowPower() throws {
        let report = try runAndCheck("lowPower")
        let cap = try XCTUnwrap(check("expectedTracksCap", report))
        if !report.device.lowPowerModeAtStart && !report.device.lowPowerModeAtEnd {
            XCTAssertEqual(cap.status, .notApplicable, "Low Power Mode off: nothing to judge")
        }
    }

    @MainActor
    func test_burstLoad() throws {
        // A 4 s warm-up: one 2 s phase of each load, in which each phase's controller corrects its own rate.
        let report = try runAndCheck("burstLoad", options: ["warmupSeconds": "4"])
        XCTAssertEqual(report.scenarioDetails["load"], "30% and 110%, alternating every 2 s")
        let phases = try XCTUnwrap(check("burstPhases", report))
        XCTAssertEqual(phases.status, .informational)
        XCTAssertNotNil(report.scenarioDetails["load30Frames"])
        XCTAssertNotNil(report.scenarioDetails["load110Frames"])
        XCTAssertNotNil(report.scenarioDetails["load30WorkIterationsPerUs"])
        XCTAssertNotNil(report.scenarioDetails["load110WorkIterationsPerUs"])
        // The 110% phase's drops are its own: its callbacks run past the frame.
        let highDropped = Int(report.scenarioDetails["load110DroppedFrames"] ?? "") ?? 0
        XCTAssertEqual(Int(report.scenarioDetails["load110DroppedSlowUpdate"] ?? ""), highDropped, "\(report.scenarioDetails)")
        // Reported, not gated: on the simulator the host's core runs the light phase slower as the run goes on (the 30%
        // phase came out 4% to 15% long across runs after its own 2 s of correction, the 110% phase on target).
        XCTAssertGreaterThan(Double(report.scenarioDetails["load30AchievedPermille"] ?? "") ?? 0, 0)
        XCTAssertGreaterThan(Double(report.scenarioDetails["load110AchievedPermille"] ?? "") ?? 0, 0)
    }

    /// An option the scenario doesn't take fails the run before it starts.
    @MainActor
    func test_burstLoad_rejectsALoad() throws {
        let report = try run("burstLoad", intervalMs: 10, engine: .on, options: ["loadPercent": "50"], seconds: 2)
        XCTAssertEqual(report.outcome, .harnessError)
        XCTAssertTrue(report.errors.contains { $0.contains("burstLoad has no scenario option 'loadPercent'") }, "\(report.errors)")
    }

    func test_scenarioNames_matchRunShList() throws {
        let runSh = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../run.sh").standardized
        let text = try String(contentsOf: runSh, encoding: .utf8)
        let line = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("A3_SCENARIOS=(") })
        let names = line.dropFirst("A3_SCENARIOS=(".count).dropLast().split(separator: " ").map(String.init)
        XCTAssertEqual(names, A3Scenarios.names, "run.sh's A3_SCENARIOS must list A3Scenarios.all in order")
    }

    // MARK: Running

    private func check(_ name: String, _ report: HarnessReport) -> ScenarioCheck? {
        report.scenarioChecks.first { $0.name == name }
    }

    @MainActor @discardableResult
    private func runAndCheck(
        _ scenario: String, intervalMs: UInt32 = 10, engine: EngineMode = .on, options: [String: String] = [:], label: String? = nil, rateHz: Int = 120
    ) throws -> HarnessReport {
        let report = try run(scenario, intervalMs: intervalMs, engine: engine, options: options, seconds: Self.seconds)
        let label = label ?? scenario
        print("A3_RESULT \(Self.result(label: label, report))")
        Self.save(report, label: label)
        XCTAssertEqual(report.outcome, .completed)
        XCTAssertEqual(report.errors, [])
        XCTAssertEqual(report.run.engine, engine)
        if engine == .on { XCTAssertGreaterThan(report.statistics?.samplesWritten ?? 0, 0) }
        XCTAssertEqual(report.scenarioDetails["requestedRateHz"], String(rateHz))
        XCTAssertEqual(report.scenarioDetails["frameLoop"], "CADisplayLink")
        XCTAssertGreaterThan(Int(report.scenarioDetails["frames"] ?? "") ?? 0, 0, "the display link delivered no frames")
        XCTAssertGreaterThan(Double(report.scenarioDetails["achievedHz"] ?? "") ?? 0, 0)
        XCTAssertNotNil(report.scenarioDetails["hitchRatioMsPerS"])
        XCTAssertNotNil(report.scenarioDetails["callbackP99Ms"])
        XCTAssertEqual(check("frameTiming", report)?.status, .informational)
        XCTAssertNotNil(check("droppedFrameAttribution", report))
        if engine == .on {
            let sampledFrames = (Int(report.scenarioDetails["droppedWithSample"] ?? "") ?? 0) + (Int(report.scenarioDetails["onTimeWithSample"] ?? "") ?? 0)
            XCTAssertGreaterThan(sampledFrames, 0, "no frame held a sample in its first expected frame length")
        } else {
            XCTAssertEqual(check("droppedFrameAttribution", report)?.status, .notApplicable)
            XCTAssertNil(report.statistics)
        }
        XCTAssertEqual(report.scenarioDetails["callbacksNotKept"], "0")
        // Every dropped frame has one cause, and each listed window has its cause and timings.
        let causes = FrameCause.allCases.map { Int(report.scenarioDetails[FrameLoopChecks.causeKey("dropped", $0)] ?? "") ?? -1 }
        XCTAssertTrue(causes.allSatisfy { $0 >= 0 }, "\(causes)")
        XCTAssertEqual(causes.reduce(0, +), Int(report.scenarioDetails["droppedFrames"] ?? ""), "per-cause counts sum to droppedFrames")
        let windows = (report.scenarioDetails["droppedFrameWindows"] ?? "").split(separator: ",").count
        let parallel = [
            "droppedFrameWindowCauses", "droppedFrameWindowStartLatenessMs", "droppedFrameWindowStartExcessLatenessMs", "droppedFrameWindowUpdateMs",
            "droppedFrameWindowDrawableWaitMs", "droppedFrameWindowEndLatenessMs", "droppedFrameWindowEndExcessLatenessMs"
        ]
        for key in parallel {
            XCTAssertEqual((report.scenarioDetails[key] ?? "").split(separator: ",").count, windows, key)
        }
        // The link's timestamps and the callback's ticks are on one clock: the median callback starts after its vsync and
        // within a frame of it (about 5 ms after, at 60 Hz, on the simulator).
        let lateness = try XCTUnwrap(Double(report.scenarioDetails["startLatenessP50Ms"] ?? ""))
        let frameMs = try XCTUnwrap(Double(report.scenarioDetails["expectedMedianMs"] ?? ""))
        XCTAssertGreaterThan(lateness, -0.5)
        XCTAssertLessThan(lateness, frameMs)
        XCTAssertEqual(report.scenarioDetails["excludedLongIntervals"], "0", "the display link never paused")
        XCTAssertGreaterThan(Double(report.scenarioDetails["loadWorkIterationsPerUs"] ?? "") ?? 0, 0)
        let warmup = Double(options["warmupSeconds"] ?? "0") ?? 0
        XCTAssertEqual(report.scenarioDetails["loadCalibration"]?.hasPrefix(warmup > 0 ? "closed loop" : "launch only"), true)
        if scenario == "burstLoad" {
            XCTAssertNotNil(report.scenarioDetails["load30AchievedPermille"])
            XCTAssertNotNil(report.scenarioDetails["load110AchievedPermille"])
        } else {
            XCTAssertGreaterThan(Double(report.scenarioDetails["loadAchievedPermille"] ?? "") ?? 0, 0)
        }
        XCTAssertNil(report.criteria.first { $0.number == 1 && $0.status == .fail }, "no crash, fault or deadlock")
        return report
    }

    @MainActor
    private func run(_ scenario: String, intervalMs: UInt32, engine: EngineMode, options: [String: String], seconds: Double) throws -> HarnessReport {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("a3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let harnessOptions = HarnessOptions(
            scenario: scenario, durationSeconds: seconds, samplingIntervalMs: intervalMs, reportDirectory: root.path, seed: 1, engine: engine,
            scenarioOptions: options)
        let app = AppInfo(name: "A3ScenariosTests", architecture: A3Scenarios.architecture + "-xctest", runtimeVersions: A3Scenarios.runtimeVersions)
        let runner = ScenarioRunner(options: harnessOptions, app: app, scenarios: A3Scenarios.runnerScenarios)
        let finished = expectation(description: "\(scenario) report")
        var outcome: RunOutcome?
        try runner.start { result in
            outcome = result
            finished.fulfill()
        }
        wait(for: [finished], timeout: seconds + 60)
        return try XCTUnwrap(outcome).report
    }

    // MARK: Output

    /// The run's frame numbers as one line of JSON.
    static func result(label: String, _ report: HarnessReport) -> String {
        let details = report.scenarioDetails
        let keys = [
            "frames", "droppedFrames", "hitchRatioMsPerS", "achievedHz", "expectedMedianMs", "actualMedianMs", "callbackP50Ms", "callbackP99Ms",
            "callbackMaxMs", "mainBusyShare", "notRunningShare", "expectedNotRunningShare", "droppedWithSample", "droppedWithoutSample",
            "onTimeWithSample", "onTimeWithoutSample", "screenMaximumHz", "viewOnScreen"
        ]
        let fields: [String: Any] = [
            "scenario": label,
            "os": report.device.osVersion,
            "passed": report.passed,
            "engine": report.run.engine?.rawValue ?? "-",
            "samples": report.statistics?.samplesWritten ?? 0,
            "details": details.filter { keys.contains($0.key) },
            "checks": report.scenarioChecks.map { "\($0.name)=\($0.status.rawValue): \($0.detail)" },
            "criteria": report.criteria.map { "\($0.number)=\($0.status.rawValue)" },
            "failureReasons": report.failureReasons
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Writes the report beside the package, for a Mac to collect; quietly skipped where the runner can't write there.
    static func save(_ report: HarnessReport, label: String) {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../.build/a3-reports/ios-\(report.device.osVersion)", isDirectory: true).standardized
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: directory.appendingPathComponent("\(label).json"))
        } catch {
            print("A3ScenarioRunTests: could not write the report to \(directory.path): \(error)")
        }
    }
}

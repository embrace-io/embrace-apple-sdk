//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import A2Scenarios
import Foundation
import ProfilingHarness
import UIKit
import XCTest

/// Runs every A2 scenario for real through the harness's runner, with the engine sampling this test runner's main
/// thread while XCTest's wait spins its run loop: a stand-in for the app's main thread, without Tuist.
///
/// Each test prints the harness's `PROFHARNESS_REPORT` line and an `A2_RESULT` line of the numbers Q2 is decided on,
/// and writes the report to `.build/a2-reports/<os>/` beside this package when it can (a simulator's test runner can
/// write to the host's file system), so a Mac without the app can collect them.
final class A2ScenarioRunTests: XCTestCase {
    /// Seconds per scenario. A build with `-DA2_LONG_RUN` runs 30 s each.
    #if A2_LONG_RUN
        static let seconds: Double = 30
    #else
        static let seconds: Double = 8
    #endif

    @MainActor
    func test_asyncMarker() throws { try runAndCheck("asyncMarker") }

    @MainActor
    func test_asyncLongSync() throws { try runAndCheck("asyncLongSync") }

    @MainActor
    func test_asyncBody() throws { try runAndCheck("asyncBody") }

    @MainActor
    func test_taskGroup() throws { try runAndCheck("taskGroup") }

    @MainActor
    func test_asyncStream() throws { try runAndCheck("asyncStream") }

    /// actorHop, then the spec's "within 10% of engine-off": two runs at 10 ms and two with the engine nearly off (one
    /// sample a second), alternating, and the best hop rate of each within `A2Scenarios.actorHopEngineOffRatioFloor`.
    /// The 1000 ms runs' eight samples rarely land in async code, so their tag check is left out.
    @MainActor
    func test_actorHop() throws {
        var rates: [UInt32: [Double]] = [:]
        for (round, intervalMs) in [10, 1000, 10, 1000].enumerated() {
            let label = (intervalMs == 10 ? "actorHop" : "actorHop-1000ms") + (round >= 2 ? "-2" : "")
            let tolerated = intervalMs == 10 ? [] : ["scenario check asyncTagPresent"]
            let report = try runAndCheck("actorHop", intervalMs: UInt32(intervalMs), label: label, tolerating: tolerated)
            rates[UInt32(intervalMs), default: []].append(Double(report.scenarioDetails["hopsPerSecond"] ?? "") ?? 0)
        }
        let on = try XCTUnwrap(rates[10]?.max())
        let off = try XCTUnwrap(rates[1000]?.max())
        let ratio = on / max(1, off)
        print(String(format: "A2_HOP_RATIO {\"on\":%.0f,\"off\":%.0f,\"ratio\":%.3f,\"runs\":\"%@\"}", on, off, ratio, "\(rates.sorted { $0.key < $1.key })"))
        XCTAssertGreaterThanOrEqual(
            ratio, A2Scenarios.actorHopEngineOffRatioFloor,
            String(format: "best hop rate %.0f/s at 10 ms is under %.0f%% of %.0f/s at 1000 ms", on, A2Scenarios.actorHopEngineOffRatioFloor * 100, off))
    }

    /// The built-in runtimeMarker, driven by A2's own Swift loop (A2Scenarios.builtInOverrides).
    @MainActor
    func test_runtimeMarker() throws { try runAndCheck("runtimeMarker") }

    @MainActor
    func test_viewGraph() throws { try runAndCheck("viewGraph") }

    @MainActor
    func test_observation() throws { try runAndCheck("observation") }

    @MainActor
    func test_observationFallback() throws { try runAndCheck("observationFallback") }

    @MainActor
    func test_realistic() throws { try runAndCheck("realistic") }

    /// The built-in marker, as the synchronous baseline for reaching main in the same process.
    @MainActor
    func test_marker_syncBaseline() throws { try runAndCheck("marker") }

    func test_scenarioNames_matchRunShList() throws {
        let runSh = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../run.sh").standardized
        let text = try String(contentsOf: runSh, encoding: .utf8)
        let line = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("A2_SCENARIOS=(") })
        let names = line.dropFirst("A2_SCENARIOS=(".count).dropLast().split(separator: " ").map(String.init)
        XCTAssertEqual(names, A2Scenarios.names, "run.sh's A2_SCENARIOS must list A2Scenarios.all in order")
    }

    // MARK: Running

    @MainActor @discardableResult
    private func runAndCheck(_ scenario: String, intervalMs: UInt32 = 10, label: String? = nil, tolerating tolerated: [String] = []) throws -> HarnessReport {
        let report = try run(scenario, intervalMs: intervalMs)
        let label = label ?? scenario
        print("A2_RESULT \(Self.result(label: label, report))")
        Self.save(report, label: label)
        XCTAssertEqual(report.outcome, .completed)
        XCTAssertEqual(report.errors, [])
        XCTAssertGreaterThan(report.statistics?.samplesWritten ?? 0, 0)
        let failures = report.failureReasons.filter { reason in !tolerated.contains { reason.hasPrefix($0) } }
        XCTAssertEqual(failures, [], "\(scenario) failed")
        return report
    }

    @MainActor
    private func run(_ scenario: String, intervalMs: UInt32) throws -> HarnessReport {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("a2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let options = HarnessOptions(scenario: scenario, durationSeconds: Self.seconds, samplingIntervalMs: intervalMs, reportDirectory: root.path, seed: 1)
        let app = AppInfo(name: "A2ScenariosTests", architecture: A2Scenarios.architecture + "-xctest", runtimeVersions: A2Scenarios.runtimeVersions)
        let runner = ScenarioRunner(options: options, app: app, scenarios: A2Scenarios.runnerScenarios)
        let finished = expectation(description: "\(scenario) report")
        var outcome: RunOutcome?
        try runner.start { result in
            outcome = result
            finished.fulfill()
        }
        wait(for: [finished], timeout: Self.seconds + 60)
        return try XCTUnwrap(outcome).report
    }

    // MARK: Output

    /// The Q2 numbers of one run as one line of JSON.
    static func result(label: String, _ report: HarnessReport) -> String {
        let quality = report.stackQuality
        let async = quality.asyncFrames
        var fields: [String: Any] = [
            "scenario": label,
            "os": report.device.osVersion,
            "passed": report.passed,
            "samples": report.statistics?.samplesWritten ?? 0,
            "asyncFramesWalked": report.statistics?.asyncFramesWalked ?? 0,
            "reachesMainShare": quality.reachesMainShare ?? -1,
            "markerHitRate": quality.markerHitRate ?? -1,
            "markerDutyCycle": quality.markerDutyCycle ?? -1,
            "walkEndReasons": quality.walkEndReasons,
            "terminalImages": quality.terminalImages,
            "stalls": report.watchdog.stallCount,
            "suspendedStalls": report.watchdog.suspendedStallCount,
            "suspensionP99Us": Double(report.statistics?.suspension.p99Nanoseconds ?? 0) / 1000,
            "suspensionMaxUs": Double(report.statistics?.suspension.maxNanoseconds ?? 0) / 1000,
            "failureReasons": report.failureReasons,
            "details": report.scenarioDetails,
            "checks": report.scenarioChecks.map { "\($0.name)=\($0.status.rawValue): \($0.detail)" },
            "criteria": report.criteria.map { "\($0.number)=\($0.status.rawValue)" }
        ]
        if let async {
            fields["asyncFramesPerSample"] = async.asyncFramesPerSample ?? -1
            fields["asyncFramesBySymbol"] = async.asyncFramesBySymbol
            fields["asyncSamples"] = async.asyncSamples
            fields["asyncSampleShare"] = async.asyncSampleShare ?? -1
            fields["asyncReachesMainShare"] = async.asyncReachesMainShare ?? -1
            fields["syncSamples"] = async.syncSamples
            fields["syncReachesMainShare"] = async.syncReachesMainShare ?? -1
            fields["asyncTerminalImages"] = async.asyncTerminalImages
            fields["topAsyncSymbols"] = async.topAsyncSymbols
        }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Writes the report beside the package, for a Mac to collect; quietly skipped where the runner can't write there.
    static func save(_ report: HarnessReport, label: String) {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../.build/a2-reports/ios-\(report.device.osVersion)", isDirectory: true).standardized
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: directory.appendingPathComponent("\(label).json"))
        } catch {
            print("A2ScenarioRunTests: could not write the report to \(directory.path): \(error)")
        }
    }
}

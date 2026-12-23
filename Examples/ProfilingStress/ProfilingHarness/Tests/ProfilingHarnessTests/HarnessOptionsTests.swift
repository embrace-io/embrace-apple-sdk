//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import EmbraceProfiling
    import XCTest

    @testable import ProfilingHarness

    final class HarnessOptionsTests: XCTestCase {

        func test_keys_nameTheContractInEachPlace() {
            XCTAssertEqual(HarnessOptionKey.intervalMs.argument, "-ProfIntervalMs")
            XCTAssertEqual(HarnessOptionKey.intervalMs.environmentVariable, "PROF_INTERVAL_MS")
            XCTAssertEqual(HarnessOptionKey.exitWhenDone.environmentVariable, "PROF_EXIT_WHEN_DONE")
            XCTAssertEqual(HarnessOptionKey.scenario.environmentVariable, "PROF_SCENARIO")
            XCTAssertEqual(HarnessOptionKey.intervalMs.defaultsKey, "ProfIntervalMs")
            XCTAssertEqual(HarnessOptionKey.exitWhenDone.jsonKey, "exitWhenDone")
            XCTAssertEqual(HarnessOptionKey.reportDirectory.argument, "-ProfReportDir")
        }

        func test_parse_launchArguments() throws {
            let options = try HarnessOptions.parse(
                arguments: [
                    "/path/App", "-ProfScenario", "marker", "-ProfDuration", "12.5", "-ProfIntervalMs", "20", "-ProfStorage", "file",
                    "-ProfConfig", #"{"maxFramesPerSample": 128, "bufferCapacityBytes": 2097152}"#, "-ProfExitWhenDone", "YES",
                    "-ProfCrashKind", "abort", "-ProfSeed", "7", "-NSDoubleLocalizedStrings", "YES"
                ],
                environment: [:])
            XCTAssertEqual(options.scenario, "marker")
            XCTAssertEqual(options.durationSeconds, 12.5)
            XCTAssertEqual(options.samplingIntervalMs, 20)
            XCTAssertEqual(options.storage, .file)
            XCTAssertEqual(options.configOverrides, ConfigurationOverrides(maxFramesPerSample: 128, bufferCapacityBytes: 2_097_152))
            XCTAssertTrue(options.exitWhenDone)
            XCTAssertEqual(options.crashKind, .abort)
            XCTAssertEqual(options.seed, 7)
            XCTAssertEqual(options.source, "arguments")

            let configuration = try options.configuration()
            XCTAssertEqual(configuration.samplingIntervalMs, 20)
            XCTAssertEqual(configuration.minSamplingIntervalMs, 2)
            XCTAssertEqual(configuration.maxFramesPerSample, 128)
            XCTAssertEqual(configuration.bufferCapacityBytes, 2_097_152)
        }

        func test_workerPolicy_fromEachSource_argumentWinsOverConfig() throws {
            XCTAssertEqual(HarnessOptionKey.workerPolicy.argument, "-ProfWorkerPolicy")
            XCTAssertEqual(HarnessOptionKey.workerPolicy.environmentVariable, "PROF_WORKER_POLICY")
            XCTAssertEqual(HarnessOptionKey.workerPolicy.jsonKey, "workerPolicy")
            let none = try HarnessOptions.parse(arguments: [], environment: [:])
            XCTAssertNil(none.resolvedWorkerPolicy, "none: the engine's default")
            XCTAssertNil(try none.configuration().workerPolicy, "none: the engine's default, realtime")
            XCTAssertEqual(try none.configuration(), ProfilingConfiguration.default)
            let realtime = try HarnessOptions.parse(arguments: ["-ProfWorkerPolicy", "realtime"], environment: [:])
            XCTAssertEqual(realtime.resolvedWorkerPolicy, .realtime)
            XCTAssertEqual(try realtime.configuration().workerPolicy, .realtime)
            XCTAssertEqual(try HarnessOptions.parse(arguments: [], environment: ["PROF_WORKER_POLICY": "Interactive"]).resolvedWorkerPolicy, .interactive)
            let config = try HarnessOptions.parse(arguments: ["-ProfConfig", #"{"workerPolicy": "realtime"}"#], environment: [:])
            XCTAssertEqual(config.configOverrides.workerPolicy, .realtime)
            XCTAssertNil(config.workerPolicy)
            XCTAssertEqual(config.resolvedWorkerPolicy, .realtime)
            XCTAssertEqual(try config.configuration().workerPolicy, .realtime)
            let both = try HarnessOptions.parse(
                arguments: ["-ProfConfig", #"{"workerPolicy": "realtime"}"#, "-ProfWorkerPolicy", "interactive"], environment: [:])
            XCTAssertEqual(both.resolvedWorkerPolicy, .interactive)
            XCTAssertEqual(try both.configuration().workerPolicy, .interactive)
            XCTAssertEqual(try HarnessOptions.parse(json: #"{"scenario": "idle", "workerPolicy": "realtime"}"#).options.resolvedWorkerPolicy, .realtime)
            XCTAssertEqual(
                try HarnessOptions.parse(json: #"{"scenario": "idle", "config": {"workerPolicy": "interactive"}}"#).options.resolvedWorkerPolicy, .interactive)
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfWorkerPolicy", "fifo"], environment: [:])) { error in
                XCTAssertEqual(
                    error as? HarnessOptionsError, .invalidValue(key: "-ProfWorkerPolicy", value: "fifo", expected: "realtime or interactive"))
            }
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfConfig", #"{"workerPolicy": "fifo"}"#], environment: [:]))
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfWorkerPolicy", "initiated"], environment: [:]), "no longer a policy")
        }

        /// Every harness policy is an engine policy and every policy the engine reports applying has a report value, so a
        /// policy the engine adds fails here until the harness maps it.
        func test_workerPolicy_mapsOntoTheEngine() {
            XCTAssertEqual(WorkerPolicy.allCases.map(\.engineValue), ProfilingConfiguration.WorkerPolicy.allCases)
            XCTAssertEqual(ProfilingEngine.AppliedWorkerPolicy.allCases.map(AppliedWorkerPolicy.init), AppliedWorkerPolicy.allCases)
        }

        func test_engine_fromEachSource_defaultsOn() throws {
            XCTAssertEqual(HarnessOptionKey.engine.argument, "-ProfEngine")
            XCTAssertEqual(HarnessOptionKey.engine.environmentVariable, "PROF_ENGINE")
            XCTAssertEqual(HarnessOptionKey.engine.jsonKey, "engine")
            XCTAssertEqual(try HarnessOptions.parse(arguments: [], environment: [:]).engine, .on)
            XCTAssertEqual(try HarnessOptions.parse(arguments: ["-ProfEngine", "off"], environment: [:]).engine, .off)
            XCTAssertEqual(try HarnessOptions.parse(arguments: [], environment: ["PROF_ENGINE": "OFF"]).engine, .off)
            XCTAssertEqual(try HarnessOptions.parse(arguments: ["-ProfEngine", "on"], environment: ["PROF_ENGINE": "off"]).engine, .on)
            XCTAssertEqual(try HarnessOptions.parse(json: #"{"scenario": "idle", "engine": "off"}"#).options.engine, .off)
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfEngine", "paused"], environment: [:])) { error in
                XCTAssertEqual(error as? HarnessOptionsError, .invalidValue(key: "-ProfEngine", value: "paused", expected: "on or off"))
            }
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfEngine"], environment: [:])) { error in
                XCTAssertEqual(error as? HarnessOptionsError, .missingValue(key: "-ProfEngine"))
            }
        }

        func test_scenarioOptions_fromEachSource_keptAsText() throws {
            XCTAssertEqual(HarnessOptionKey.scenarioOptions.argument, "-ProfScenarioOptions")
            XCTAssertEqual(HarnessOptionKey.scenarioOptions.environmentVariable, "PROF_SCENARIO_OPTIONS")
            XCTAssertEqual(HarnessOptionKey.scenarioOptions.jsonKey, "scenarioOptions")
            XCTAssertEqual(try HarnessOptions.parse(arguments: [], environment: [:]).scenarioOptions, [:])
            let arguments = try HarnessOptions.parse(
                arguments: ["-ProfScenarioOptions", #"{"loadPercent": 85, "rateHz": 60, "mode": "displayLink", "warm": true, "ratio": 0.5}"#],
                environment: [:])
            XCTAssertEqual(arguments.scenarioOptions, ["loadPercent": "85", "rateHz": "60", "mode": "displayLink", "warm": "YES", "ratio": "0.5"])
            let environment = try HarnessOptions.parse(arguments: [], environment: ["PROF_SCENARIO_OPTIONS": #"{"rateHz": "120"}"#])
            XCTAssertEqual(environment.scenarioOptions, ["rateHz": "120"])
            XCTAssertEqual(
                try HarnessOptions.parse(json: #"{"scenario": "frameLoad", "scenarioOptions": {"loadPercent": 30}}"#).options.scenarioOptions,
                ["loadPercent": "30"])
            XCTAssertEqual(
                try HarnessOptions.parse(json: #"{"scenario": "frameLoad", "scenarioOptions": "{\"loadPercent\": 30}"}"#).options.scenarioOptions,
                ["loadPercent": "30"], "a string holding the object, as on the command line")
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfScenarioOptions", "loadPercent=30"], environment: [:])) { error in
                XCTAssertEqual(
                    error as? HarnessOptionsError, .invalidValue(key: "-ProfScenarioOptions", value: "loadPercent=30", expected: "a JSON object"))
            }
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfScenarioOptions", #"{"loads": [30, 60]}"#], environment: [:])) { error in
                guard case let .invalidValue(key, _, _)? = error as? HarnessOptionsError else { return XCTFail("\(error)") }
                XCTAssertEqual(key, "-ProfScenarioOptions field 'loads'")
            }
            XCTAssertThrowsError(try HarnessOptions.parse(json: #"{"scenario": "frameLoad", "scenarioOptions": 3}"#))
        }

        func test_parse_noScenario_isTheManualMenu() throws {
            let options = try HarnessOptions.parse(arguments: ["/path/App"], environment: [:])
            XCTAssertNil(options.scenario)
            XCTAssertEqual(options.durationSeconds, HarnessOptions.defaultDurationSeconds)
            XCTAssertEqual(options.storage, .memory)
            XCTAssertFalse(options.exitWhenDone)
            XCTAssertEqual(try options.configuration(), ProfilingConfiguration.default)
        }

        func test_parse_environment_withPROFPrefix() throws {
            let options = try HarnessOptions.parse(
                arguments: [], environment: ["PROF_SCENARIO": "idle", "PROF_INTERVAL_MS": "10", "PROF_EXIT_WHEN_DONE": "true", "PROF_DURATION": "3"])
            XCTAssertEqual(options.scenario, "idle")
            XCTAssertEqual(options.samplingIntervalMs, 10)
            XCTAssertTrue(options.exitWhenDone)
            XCTAssertEqual(options.durationSeconds, 3)
            XCTAssertEqual(options.source, "environment")
        }

        func test_parse_argumentsWinOverEnvironmentAndDefaults() throws {
            let suite = "io.embrace.profharness.tests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("lockStorm", forKey: "ProfScenario")
            defaults.set(15, forKey: "ProfDuration")
            defaults.set(true, forKey: "ProfExitWhenDone")
            defaults.set("file", forKey: "ProfStorage")

            let options = try HarnessOptions.parse(
                arguments: ["-ProfScenario", "marker"], environment: ["PROF_SCENARIO": "idle", "PROF_DURATION": "4"], defaults: defaults)
            XCTAssertEqual(options.scenario, "marker")
            XCTAssertEqual(options.source, "arguments")
            XCTAssertEqual(options.durationSeconds, 4)
            XCTAssertTrue(options.exitWhenDone)
            XCTAssertEqual(options.storage, .file)
        }

        func test_parse_appGroupDefaults_alone() throws {
            let suite = "io.embrace.profharness.tests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("memoryPressure", forKey: "ProfScenario")
            defaults.set(false, forKey: "ProfExitWhenDone")
            defaults.set(#"{"samplingIntervalMs": 50}"#, forKey: "ProfConfig")

            let options = try HarnessOptions.parse(arguments: [], environment: [:], defaults: defaults)
            XCTAssertEqual(options.scenario, "memoryPressure")
            XCTAssertEqual(options.source, "appGroup")
            XCTAssertFalse(options.exitWhenDone)
            XCTAssertEqual(try options.configuration().samplingIntervalMs, 50)
        }

        func test_parse_rejectsBadValues() {
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfDuration", "soon"], environment: [:])) { error in
                XCTAssertEqual(error as? HarnessOptionsError, .invalidValue(key: "-ProfDuration", value: "soon", expected: "a positive number of seconds"))
            }
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfDuration", "-1"], environment: [:]))
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfStorage", "disk"], environment: [:]))
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfExitWhenDone", "maybe"], environment: [:]))
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfConfig", "{not json"], environment: [:]))
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: [], environment: ["PROF_INTERVAL_MS": "-5"]))
        }

        func test_parse_flagWithoutAValue_isAnError() {
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["/path/App", "-ProfScenario", "idle", "-ProfDuration"], environment: [:])) { error in
                XCTAssertEqual(error as? HarnessOptionsError, .missingValue(key: "-ProfDuration"))
            }
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfScenario", "-ProfDuration", "3"], environment: [:])) { error in
                XCTAssertEqual(error as? HarnessOptionsError, .missingValue(key: "-ProfScenario"), "a flag is not a value")
            }
        }

        func test_parse_unknownProfArgument_isAnError() {
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfScenario", "idle", "-ProfDuraton", "3"], environment: [:])) { error in
                guard case .unknownKey(key: "-ProfDuraton", _)? = error as? HarnessOptionsError else { return XCTFail("\(error)") }
            }
            // Other launch arguments are the app's, and are left alone.
            XCTAssertNoThrow(try HarnessOptions.parse(arguments: ["-AppleLanguages", "(en)", "-NSShowAll"], environment: [:]))
        }

        func test_parse_unknownConfigField_isAnError() {
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: ["-ProfConfig", #"{"samplingIntervalMS": 20}"#], environment: [:])) { error in
                guard case let .unknownKey(key, _)? = error as? HarnessOptionsError else { return XCTFail("\(error)") }
                XCTAssertTrue(key.contains("samplingIntervalMS"), key)
            }
            XCTAssertThrowsError(try HarnessOptions.parse(json: #"{"scenario": "idle", "config": {"maxFrames": 10}}"#))
            XCTAssertThrowsError(try HarnessOptions.parse(arguments: [], environment: ["PROF_CONFIG": #"{"bogus": 1}"#]))
        }

        func test_exitWhenDoneRequested_fromAnySource_evenWhenParsingFails() throws {
            XCTAssertTrue(HarnessOptions.exitWhenDoneRequested(arguments: ["-ProfExitWhenDone", "YES"], environment: [:]))
            XCTAssertTrue(HarnessOptions.exitWhenDoneRequested(arguments: ["-ProfExitWhenDone"], environment: [:]), "trailing, with no value")
            XCTAssertTrue(HarnessOptions.exitWhenDoneRequested(arguments: ["-ProfExitWhenDone", "maybe"], environment: [:]), "unparsable")
            XCTAssertFalse(HarnessOptions.exitWhenDoneRequested(arguments: ["-ProfExitWhenDone", "NO"], environment: [:]))
            XCTAssertTrue(HarnessOptions.exitWhenDoneRequested(arguments: [], environment: ["PROF_EXIT_WHEN_DONE": "1"]))
            XCTAssertFalse(HarnessOptions.exitWhenDoneRequested(arguments: [], environment: [:]))

            let suite = "profharness.tests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: "ProfExitWhenDone")
            XCTAssertTrue(HarnessOptions.exitWhenDoneRequested(arguments: [], environment: [:], defaults: defaults), "an App Group's defaults")
            defaults.set(false, forKey: "ProfExitWhenDone")
            XCTAssertFalse(HarnessOptions.exitWhenDoneRequested(arguments: [], environment: [:], defaults: defaults))
        }

        func test_configuration_invalidIntervalThrowsTheEnginesError() throws {
            let options = try HarnessOptions.parse(arguments: ["-ProfIntervalMs", "5"], environment: [:])
            XCTAssertThrowsError(try options.configuration()) { error in
                XCTAssertEqual(error as? ProfilingConfiguration.ValidationError, .samplingIntervalTooShort(samplingIntervalMs: 5, minimum: 10))
            }
        }

        func test_parseJSON_runFieldsAndAppFields() throws {
            let (options, app) = try HarnessOptions.parse(
                json: """
                    {"scenario": "runtimeMarker", "duration": 20, "intervalMs": 10, "storage": "memory",
                     "config": {"maxFramesPerSample": 256}, "exitWhenDone": false, "seed": 99,
                     "architecture": "unity-il2cpp", "appName": "UnityStress", "runtimeVersions": {"unity": "6000.0.23f1"},
                     "sdkVersions": {"sentry-cocoa": "8.40.0"}, "engineCommit": "abc1234"}
                    """)
            XCTAssertEqual(options.scenario, "runtimeMarker")
            XCTAssertEqual(options.durationSeconds, 20)
            XCTAssertEqual(options.samplingIntervalMs, 10)
            XCTAssertEqual(options.configOverrides.maxFramesPerSample, 256)
            XCTAssertFalse(options.exitWhenDone)
            XCTAssertEqual(options.seed, 99)
            XCTAssertEqual(options.source, "json")
            XCTAssertEqual(app.architecture, "unity-il2cpp")
            XCTAssertEqual(app.appName, "UnityStress")
            XCTAssertEqual(app.runtimeVersions, ["unity": "6000.0.23f1"])
            XCTAssertEqual(app.sdkVersions, ["sentry-cocoa": "8.40.0"])
            XCTAssertEqual(app.engineCommit, "abc1234")
        }

        func test_parseJSON_configAsAString_andStringNumbers() throws {
            let (options, _) = try HarnessOptions.parse(json: #"{"scenario": "idle", "duration": "2", "exitWhenDone": "YES", "config": "{\"samplingIntervalMs\": 30}"}"#)
            XCTAssertEqual(options.durationSeconds, 2)
            XCTAssertTrue(options.exitWhenDone)
            XCTAssertEqual(options.configOverrides.samplingIntervalMs, 30)
        }

        func test_parseJSON_rejectsWhatIsNotAnObject() {
            XCTAssertThrowsError(try HarnessOptions.parse(json: "[1, 2]"))
            XCTAssertThrowsError(try HarnessOptions.parse(json: "not json"))
            XCTAssertThrowsError(try HarnessOptions.parse(json: #"{"runtimeVersions": {"unity": 6}}"#))
            XCTAssertThrowsError(try HarnessOptions.parse(json: #"{"duration": [1]}"#))
        }

        func test_writableRoot_overrideAndDefault() {
            XCTAssertEqual(HarnessEnvironment.writableRoot(override: "/tmp/reports").path, "/tmp/reports")
            let root = HarnessEnvironment.writableRoot()
            #if os(tvOS)
                XCTAssertEqual(root.lastPathComponent, "Caches")
            #else
                XCTAssertEqual(root.lastPathComponent, "Documents")
            #endif
            XCTAssertEqual(HarnessEnvironment.reportsDirectory(root: root).lastPathComponent, "profiling-reports")
            XCTAssertEqual(HarnessEnvironment.writableRoot(override: "profharness-runs/run-1").path, root.appendingPathComponent("profharness-runs/run-1").path)
        }

        func test_deviceModelHelpers() {
            XCTAssertEqual(HarnessEnvironment.identifierMajor("iPhone11,8", prefix: "iPhone"), 11)
            XCTAssertNil(HarnessEnvironment.identifierMajor("iPad8,1", prefix: "iPhone"))
            XCTAssertNil(HarnessEnvironment.identifierMajor("iPhone", prefix: "iPhone"))
            let device = HarnessEnvironment.deviceInfo(lowPowerAtStart: false, thermalAtStart: .nominal)
            XCTAssertFalse(device.model.isEmpty)
            XCTAssertGreaterThan(device.processorCount, 0)
            XCTAssertGreaterThan(device.physicalMemoryBytes, 0)
            if device.isSimulator { XCTAssertFalse(device.suspensionBudgetApplies) }
        }

        func test_suspensionBudget_neverAppliesOnASimulator() {
            XCTAssertFalse(HarnessEnvironment.suspensionBudgetApplies(model: "iPhone18,3", isSimulator: true))
            XCTAssertFalse(HarnessEnvironment.suspensionBudgetApplies(model: "iPad16,3", isSimulator: true))
            #if !os(macOS)
                XCTAssertTrue(HarnessEnvironment.suspensionBudgetApplies(model: "iPhone18,3", isSimulator: false))
                XCTAssertFalse(HarnessEnvironment.suspensionBudgetApplies(model: "iPhone10,3", isSimulator: false))
            #endif
        }
    }
#endif

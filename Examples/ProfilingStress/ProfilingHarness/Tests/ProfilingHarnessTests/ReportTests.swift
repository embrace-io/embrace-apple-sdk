//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import XCTest

    @testable import ProfilingHarness

    final class ReportTests: XCTestCase {

        /// report-schema.json is generated from Report.swift. When this fails, regenerate it:
        /// `swift run --package-path Examples/ProfilingStress/ProfilingHarness profharness-schema > Examples/ProfilingStress/report-schema.json`
        ///
        /// The text is compared only on macOS, where the file is generated. On the iOS 17.5 simulator `JSONEncoder`'s
        /// `.sortedKeys` orders keys case-insensitively and numerically (`p99Nanoseconds` before `p999Nanoseconds`,
        /// `pingsAnswered` before `pingSendFailures`), unlike macOS and iOS 18.6 and later, so the same schema comes out
        /// with some keys in another order. Everywhere the parsed schemas must match.
        func test_committedSchema_matchesReportSwift() throws {
            let generated = try ReportSchema.json()
            let committed = try SchemaValidator.committedSchemaText()
            let generatedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(generated.utf8)) as? NSDictionary)
            let committedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(committed.utf8)) as? NSDictionary)
            if generatedObject != committedObject {
                print("report-schema.json is out of date; the generated schema is:\n\(generated)")
            }
            XCTAssertEqual(generatedObject, committedObject, "report-schema.json drifted from Report.swift; regenerate it with `swift run profharness-schema`")
            #if os(macOS)
                XCTAssertEqual(generated, committed, "report-schema.json is not the generator's exact text; regenerate it with `swift run profharness-schema`")
            #endif
        }

        func test_example_roundTripsAndMatchesTheSchema() throws {
            let data = try ReportOutput.encode(HarnessReport.example, pretty: false)
            XCTAssertEqual(try JSONDecoder().decode(HarnessReport.self, from: data), HarnessReport.example)
            let object = try JSONSerialization.jsonObject(with: data)
            XCTAssertEqual(SchemaValidator.validate(object, against: try SchemaValidator.committedSchema()), [])
        }

        func test_suspensionP999_isOptional_soEarlierReportsStillDecode() throws {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: try ReportOutput.encode(HarnessReport.example, pretty: false)) as? [String: Any])
            var statistics = try XCTUnwrap(object["statistics"] as? [String: Any])
            var suspension = try XCTUnwrap(statistics["suspension"] as? [String: Any])
            XCTAssertEqual(suspension["p999Nanoseconds"] as? Int, 40000)
            suspension.removeValue(forKey: "p999Nanoseconds")
            statistics["suspension"] = suspension
            object["statistics"] = statistics
            let decoded = try JSONDecoder().decode(HarnessReport.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertNil(decoded.statistics?.suspension.p999Nanoseconds)
            XCTAssertEqual(decoded.statistics?.suspension.p99Nanoseconds, 32000)
            XCTAssertEqual(SchemaValidator.validate(object, against: try SchemaValidator.committedSchema()), [], "the schema doesn't require it")
        }

        func test_thermal_isOptional_soEarlierReportsStillDecode() throws {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: try ReportOutput.encode(HarnessReport.example, pretty: false)) as? [String: Any])
            object.removeValue(forKey: "thermal")
            var watchdog = try XCTUnwrap(object["watchdog"] as? [String: Any])
            var events = try XCTUnwrap(watchdog["events"] as? [[String: Any]])
            XCTAssertEqual(events[0].removeValue(forKey: "thermalState") as? String, "nominal")
            watchdog["events"] = events
            object["watchdog"] = watchdog
            let decoded = try JSONDecoder().decode(HarnessReport.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertNil(decoded.thermal)
            XCTAssertNil(decoded.watchdog.events.first?.thermalState)
            XCTAssertEqual(SchemaValidator.validate(object, against: try SchemaValidator.committedSchema()), [], "the schema doesn't require them")
        }

        func test_engineAndScenarioOptions_areOptional_soEarlierReportsStillDecode() throws {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: try ReportOutput.encode(HarnessReport.example, pretty: false)) as? [String: Any])
            var run = try XCTUnwrap(object["run"] as? [String: Any])
            XCTAssertEqual(run.removeValue(forKey: "engine") as? String, "on")
            XCTAssertEqual(run.removeValue(forKey: "scenarioOptions") as? [String: String], ["loadPercent": "60", "rateHz": "120"])
            object["run"] = run
            let decoded = try JSONDecoder().decode(HarnessReport.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertNil(decoded.run.engine)
            XCTAssertNil(decoded.run.scenarioOptions)
            XCTAssertEqual(SchemaValidator.validate(object, against: try SchemaValidator.committedSchema()), [], "the schema doesn't require them")
        }

        func test_schema_isStrict() throws {
            let schema = try SchemaValidator.committedSchema()
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: try ReportOutput.encode(HarnessReport.example, pretty: false)) as? [String: Any])
            object["surprise"] = 1
            object.removeValue(forKey: "passed")
            object["outcome"] = "exploded"
            object["schemaVersion"] = 99
            let problems = SchemaValidator.validate(object, against: schema)
            XCTAssertTrue(problems.contains { $0.contains("unexpected property 'surprise'") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("missing required 'passed'") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("'exploded' is not one of") }, "\(problems)")
            XCTAssertTrue(problems.contains { $0.contains("$.schemaVersion") }, "\(problems)")
        }

        func test_schema_optionalFieldsAreNotRequired() throws {
            let schema = try SchemaValidator.committedSchema()
            let required = try XCTUnwrap(schema["required"] as? [String])
            XCTAssertFalse(required.contains("statistics"))
            XCTAssertTrue(required.contains("watchdog"))
            let run = try XCTUnwrap((schema["properties"] as? [String: Any])?["run"] as? [String: Any])
            let runRequired = try XCTUnwrap(run["required"] as? [String])
            XCTAssertFalse(runRequired.contains("crashKind"))
            XCTAssertFalse(runRequired.contains("samplingDurationSeconds"))
            XCTAssertTrue(runRequired.contains("seed"))
        }

        /// The schema learns a field's type from `HarnessReport.example`; an optional left nil there becomes `{}`
        /// (anything) in the schema. Every property the schema names must be present in the example.
        func test_example_leavesNoOptionalNil() throws {
            let schema = try SchemaValidator.committedSchema()
            let object = try JSONSerialization.jsonObject(with: try ReportOutput.encode(HarnessReport.example, pretty: false))
            var missing: [String] = []
            func walk(_ value: Any, _ node: [String: Any], _ path: String) {
                if let properties = node["properties"] as? [String: Any], let instance = value as? [String: Any] {
                    for (key, child) in properties {
                        guard let childValue = instance[key] else {
                            missing.append("\(path).\(key)")
                            continue
                        }
                        if let childNode = child as? [String: Any] { walk(childValue, childNode, "\(path).\(key)") }
                    }
                }
                if let items = node["items"] as? [String: Any], let array = value as? [Any] {
                    if array.isEmpty { missing.append("\(path)[] (empty)") }
                    for element in array { walk(element, items, "\(path)[]") }
                }
                if let map = node["additionalProperties"] as? [String: Any], node["properties"] == nil, let instance = value as? [String: Any] {
                    if instance.isEmpty { missing.append("\(path){} (empty)") }
                    for (key, element) in instance { walk(element, map, "\(path).\(key)") }
                }
            }
            walk(object, schema, "$")
            XCTAssertEqual(missing, [], "fill these in HarnessReport.example")
        }

        func test_publish_unencodableReport_emitsAMinimalFailingReport() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("profharness-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            var report = HarnessReport.example
            report.run.durationSeconds = .nan  // JSONEncoder refuses non-finite numbers
            let outcome = ReportOutput.publish(report, root: root)
            XCTAssertFalse(outcome.report.passed)
            XCTAssertTrue(outcome.report.errors.contains { $0.hasPrefix("could not encode the report") }, "\(outcome.report.errors)")
            let line = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(outcome.json.utf8)) as? [String: Any])
            XCTAssertEqual(line["outcome"] as? String, "harnessError")
            XCTAssertEqual(line["passed"] as? Bool, false)
            XCTAssertEqual(line["encodingFailed"] as? Bool, true)
            XCTAssertEqual((line["run"] as? [String: Any])?["scenario"] as? String, "marker")
            XCTAssertNotEqual(outcome.json, "{}")
            let url = try XCTUnwrap(outcome.fileURL, "the minimal report is written too")
            XCTAssertEqual(try Data(contentsOf: url), Data(outcome.json.utf8))
        }

        func test_publish_writeFailure_failsTheRun() throws {
            // A file where the reports directory should be.
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("profharness-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: HarnessEnvironment.reportsDirectory(root: root))
            let outcome = ReportOutput.publish(HarnessReport.example, root: root)
            XCTAssertNil(outcome.fileURL)
            XCTAssertFalse(outcome.report.passed)
            XCTAssertTrue(outcome.report.failureReasons.contains { $0.hasPrefix("error: could not write the report") }, "\(outcome.report.failureReasons)")
            XCTAssertFalse(try JSONDecoder().decode(HarnessReport.self, from: Data(outcome.json.utf8)).passed, "the printed line says so too")
        }

        func test_publish_writesTheFileUnderProfilingReports() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("profharness-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let outcome = ReportOutput.publish(HarnessReport.example, root: root)
            let url = try XCTUnwrap(outcome.fileURL)
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "profiling-reports")
            XCTAssertTrue(url.lastPathComponent.hasSuffix("-marker.json"), url.lastPathComponent)
            let written = try JSONDecoder().decode(HarnessReport.self, from: Data(contentsOf: url))
            XCTAssertEqual(written, HarnessReport.example)
            XCTAssertFalse(outcome.json.contains("\n"), "the log line is one line")
            XCTAssertEqual(try JSONDecoder().decode(HarnessReport.self, from: Data(outcome.json.utf8)), HarnessReport.example)
        }
    }
#endif

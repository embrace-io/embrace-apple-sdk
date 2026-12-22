//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import Foundation
    import os.log

    /// Writes a report to `profiling-reports/` and prints it as `PROFHARNESS_REPORT <json>`.
    enum ReportOutput {
        static let linePrefix = "PROFHARNESS_REPORT "
        /// The unified log truncates long messages, so a long report goes to `os_log` in parts:
        /// `PROFHARNESS_REPORT_PART <run id> <index>/<count> <chunk>`, which a reader joins in index order.
        /// Standard output always gets the whole line.
        static let osLogChunkBytes = 800

        private static let log = OSLog(subsystem: "io.embrace.profharness", category: "report")

        static func encode(_ report: HarnessReport, pretty: Bool) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(report)
        }

        /// Writes and prints `report`. A failure to write it is an error, which fails the run. If the report
        /// cannot be encoded at all (a non-finite number, say), a minimal failing report goes out in its place
        /// (``minimalErrorReport(for:error:)``), so a reader never gets `{}` or nothing.
        static func publish(_ report: HarnessReport, root: URL) -> RunOutcome {
            var report = report
            let pretty: Data
            do {
                pretty = try encode(report, pretty: true)
            } catch {
                let data = minimalErrorReport(for: report, error: "could not encode the report: \(error)")
                let url = try? write(data, scenario: report.run.scenario, root: root)
                let line = String(decoding: data, as: UTF8.self)
                emitReport(line)
                report.passed = false
                report.errors.append("could not encode the report: \(error)")
                report.failureReasons.append("error: could not encode the report: \(error)")
                return RunOutcome(report: report, json: line, fileURL: url)
            }
            var fileURL: URL?
            do {
                fileURL = try write(pretty, scenario: report.run.scenario, root: root)
            } catch {
                let message = "could not write the report: \(error)"
                report.errors.append(message)
                report.passed = false
                report.failureReasons.append("error: \(message)")
            }
            let line: String
            do {
                line = String(decoding: try encode(report, pretty: false), as: UTF8.self)
            } catch {
                line = String(decoding: minimalErrorReport(for: report, error: "could not encode the report: \(error)"), as: UTF8.self)
            }
            emitReport(line)
            return RunOutcome(report: report, json: line, fileURL: fileURL)
        }

        /// A failing report with only what cannot fail to encode: the schema version, the outcome
        /// `harnessError`, the run's scenario and the errors. It does not satisfy report-schema.json, which is
        /// how a reader tells it apart; `encodingFailed` says why.
        static func minimalErrorReport(for report: HarnessReport, error: String) -> Data {
            let object: [String: Any] = [
                "schemaVersion": HarnessReport.currentSchemaVersion,
                "createdAt": report.createdAt,
                "outcome": RunOutcomeKind.harnessError.rawValue,
                "passed": false,
                "encodingFailed": true,
                "run": ["scenario": report.run.scenario, "seed": NSNumber(value: report.run.seed)],
                "failureReasons": ["error: \(error)"] + report.failureReasons,
                "errors": report.errors + [error]
            ]
            return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
                ?? Data(#"{"encodingFailed":true,"outcome":"harnessError","passed":false}"#.utf8)
        }

        /// `<root>/profiling-reports/<timestamp>-<scenario>.json`.
        static func write(_ report: HarnessReport, root: URL) throws -> URL {
            try write(encode(report, pretty: true), scenario: report.run.scenario, root: root)
        }

        static func write(_ data: Data, scenario: String, root: URL) throws -> URL {
            let directory = HarnessEnvironment.reportsDirectory(root: root)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("\(HarnessClock.fileStamp(Date()))-\(safeName(scenario)).json")
            try data.write(to: url, options: .atomic)
            return url
        }

        /// A scenario name made safe for a file name.
        static func safeName(_ scenario: String) -> String {
            let name = scenario.isEmpty ? "none" : scenario
            return String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        }

        static func emitReport(_ json: String) {
            let line = linePrefix + json
            print(line)
            fflush(stdout)
            let bytes = Array(json.utf8)
            if bytes.count <= osLogChunkBytes {
                os_log("%{public}s", log: log, type: .default, line)
                return
            }
            let id = UUID().uuidString.prefix(8)
            let count = (bytes.count + osLogChunkBytes - 1) / osLogChunkBytes
            for index in 0..<count {
                let chunk = bytes[(index * osLogChunkBytes)..<min(bytes.count, (index + 1) * osLogChunkBytes)]
                // Chunks split on bytes, which can split a UTF-8 sequence; reports are ASCII apart from names.
                let text = String(decoding: chunk, as: UTF8.self)
                os_log("PROFHARNESS_REPORT_PART %{public}s %d/%d %{public}s", log: log, type: .default, String(id), index + 1, count, text)
            }
        }

        static func emitLine(_ line: String) {
            print(line)
            fflush(stdout)
            os_log("%{public}s", log: log, type: .default, line)
        }
    }
#endif

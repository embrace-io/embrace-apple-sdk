//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// Turns a directory of reports into one table (`run.sh summarize` calls this):
//
//     swift run --package-path Examples/ProfilingStress/ProfilingHarness profharness-summarize <dir> [--json]
//         [--known-finding <scenario>]...
//
// Exits 0 when every run passed, 1 when one did not, and 2 when the directory holds nothing to summarize. A run of a
// scenario given with --known-finding whose report failed is shown as it is, marked `(known finding)`, and doesn't
// count against the exit status; a crash, deadlock, timeout or missing report in that scenario still does.
//
//     profharness-summarize --a3-exclusions <report.json>
//
// prints why A3's engine-cost analysis would leave that report's run out, one reason per line (nothing for a usable
// run); `run.sh A3 matrix` records them in matrix.json as each run ends. Exits 2 when the file is not a report.

#if os(macOS)
    import Foundation
    import ProfilingHarness
    import ProfilingHarnessSummary

    let usage = "usage: profharness-summarize <dir> [--json] [--known-finding <scenario>]...\n       profharness-summarize --a3-exclusions <report.json>"

    func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("profharness-summarize: \(message)\n".utf8))
        exit(2)
    }

    var directory: String?
    var asJSON = false
    var knownFindings = Set<String>()
    var arguments = CommandLine.arguments.dropFirst()
    while let argument = arguments.popFirst() {
        switch argument {
        case "--json": asJSON = true
        case "--known-finding":
            guard let scenario = arguments.popFirst(), !scenario.isEmpty, !scenario.hasPrefix("-") else { fail("--known-finding needs a scenario") }
            knownFindings.insert(scenario)
        case "--a3-exclusions":
            guard let path = arguments.popFirst(), arguments.isEmpty, directory == nil else { fail(usage) }
            do {
                let report = try JSONDecoder().decode(HarnessReport.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                for reason in A3Matrix.exclusionReasons(report) { print(reason) }
                exit(0)
            } catch {
                fail("\(path) is not a harness report (\(error))")
            }
        case "-h", "--help":
            print(usage)
            exit(0)
        default:
            if argument.hasPrefix("-") || directory != nil { fail(usage) }
            directory = argument
        }
    }
    guard let directory else { fail(usage) }

    do {
        let summary = try ReportSummary.load(directory: URL(fileURLWithPath: directory), knownFindings: knownFindings)
        let output = asJSON ? try summary.json() : summary.markdown()
        FileHandle.standardOutput.write(Data(output.utf8))
        exit(summary.passedExceptKnownFindings ? 0 : 1)
    } catch {
        fail("\(error)")
    }
#endif

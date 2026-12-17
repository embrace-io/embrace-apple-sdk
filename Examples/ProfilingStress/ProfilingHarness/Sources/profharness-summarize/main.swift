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

#if os(macOS)
    import Foundation
    import ProfilingHarnessSummary

    let usage = "usage: profharness-summarize <dir> [--json] [--known-finding <scenario>]..."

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

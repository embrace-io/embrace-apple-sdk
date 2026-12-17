//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// Prints report-schema.json, generated from Report.swift:
//
//     swift run --package-path Examples/ProfilingStress/ProfilingHarness profharness-schema > Examples/ProfilingStress/report-schema.json

#if os(macOS)
    import Foundation
    import ProfilingHarness

    do {
        FileHandle.standardOutput.write(Data(try ReportSchema.json().utf8))
    } catch {
        FileHandle.standardError.write(Data("profharness-schema: \(error)\n".utf8))
        exit(1)
    }
#endif

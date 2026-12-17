//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

// The process the S1 kill-and-recover fuzz suite (EmbraceProfilingStressTests) samples and kills. It runs
// only on macOS; on every other platform the target builds to an empty program, since the EmbraceIO-Package
// scheme, which CI builds for iOS, tvOS and watchOS too, includes it.
#if os(macOS)
    StressHelper.main()
#endif

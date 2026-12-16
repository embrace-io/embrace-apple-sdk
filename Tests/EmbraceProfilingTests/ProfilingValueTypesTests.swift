//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Foundation
    import XCTest

    @testable import EmbraceProfiling

    /// The public value types of the profiling API, checked on their own, without the engine.
    final class ProfilingValueTypesTests: XCTestCase {

        // MARK: - ProfilingSessionID

        func test_sessionID_hexString_isTheUUIDsDigitsInLowercaseWithoutHyphens() throws {
            let uuid = try XCTUnwrap(UUID(uuidString: "0123ABCD-4567-89EF-0123-456789ABCDEF"))
            let id = ProfilingSessionID(uuid)

            XCTAssertEqual(id.hexString, "0123abcd456789ef0123456789abcdef")
            XCTAssertEqual(id.description, id.hexString)
            XCTAssertEqual(id.hexString, uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        }

        func test_sessionID_hexString_roundTrips() {
            for _ in 0..<32 {
                let id = ProfilingSessionID.random()
                XCTAssertEqual(ProfilingSessionID(hexString: id.hexString), id)
            }
        }

        func test_sessionID_parsesUppercaseDigits() throws {
            let id = try XCTUnwrap(ProfilingSessionID(hexString: "0123ABCD456789EF0123456789ABCDEF"))
            XCTAssertEqual(id.hexString, "0123abcd456789ef0123456789abcdef")
        }

        func test_sessionID_rejectsAnythingButThirtyTwoHexDigits() {
            let rejected = [
                "",
                "aabb",
                "0123abcd456789ef0123456789abcde",  // 31 digits
                "0123abcd456789ef0123456789abcdef0",  // 33 digits
                "0123abcd-4567-89ef-0123-456789abcdef",  // hyphenated UUID string
                "0123abcd456789ef0123456789abcdeg",  // not hex
                " 123abcd456789ef0123456789abcdef"
            ]
            for string in rejected {
                XCTAssertNil(ProfilingSessionID(hexString: string), "should reject \"\(string)\"")
            }
        }

        func test_sessionID_bytes_areTheUUIDsBytesInOrder() throws {
            let id = try XCTUnwrap(ProfilingSessionID(hexString: "000102030405060708090a0b0c0d0e0f"))
            XCTAssertEqual(id.bytes, Array(UInt8(0)...UInt8(15)))
        }

        // MARK: - ProfilingConfiguration

        func test_configuration_default_isTheDefaultArguments() throws {
            let config = ProfilingConfiguration.default
            XCTAssertEqual(try ProfilingConfiguration(), config)
            XCTAssertEqual(config.samplingIntervalMs, 100)
            XCTAssertEqual(config.minSamplingIntervalMs, 10)
            XCTAssertEqual(config.maxFramesPerSample, 500)
            XCTAssertEqual(config.bufferCapacityBytes, 1024 * 1024)
            XCTAssertEqual(config.minFramesPerSample, 3)
        }

        /// Leaving `minSamplingIntervalMs` out derives it from the interval, so changing only the
        /// interval gives a valid configuration.
        func test_configuration_derivesMinIntervalFromInterval() throws {
            XCTAssertEqual(try ProfilingConfiguration(samplingIntervalMs: 10).minSamplingIntervalMs, 1)
            XCTAssertEqual(try ProfilingConfiguration(samplingIntervalMs: 19).minSamplingIntervalMs, 1)
            XCTAssertEqual(try ProfilingConfiguration(samplingIntervalMs: 250).minSamplingIntervalMs, 25)
            XCTAssertEqual(try ProfilingConfiguration(samplingIntervalMs: 250, minSamplingIntervalMs: 7).minSamplingIntervalMs, 7)
        }

        /// The fallback-walker threshold never exceeds maxFramesPerSample, so the C sampler's
        /// min_frames <= max_frames rule holds for every valid configuration.
        func test_configuration_minFramesNeverExceedsMaxFrames() throws {
            XCTAssertEqual(try ProfilingConfiguration(maxFramesPerSample: 1).minFramesPerSample, 1)
            XCTAssertEqual(try ProfilingConfiguration(maxFramesPerSample: 2).minFramesPerSample, 2)
            XCTAssertEqual(try ProfilingConfiguration(maxFramesPerSample: 3).minFramesPerSample, 3)
            XCTAssertEqual(try ProfilingConfiguration(maxFramesPerSample: 1024).minFramesPerSample, 3)
        }

        /// The interval is checked first: a zero interval with a zero floor reports the interval.
        func test_configuration_reportsTheFirstBrokenRule() {
            XCTAssertThrowsError(try ProfilingConfiguration(samplingIntervalMs: 0, minSamplingIntervalMs: 0, maxFramesPerSample: 0)) { error in
                XCTAssertEqual(error as? ProfilingConfiguration.ValidationError, .samplingIntervalTooShort(samplingIntervalMs: 0, minimum: 10))
            }
        }

        func test_configuration_validationError_descriptionNamesFieldAndRange() {
            let error = ProfilingConfiguration.ValidationError.maxFramesOutOfRange(maxFramesPerSample: 0, validRange: 1...1024)
            XCTAssertEqual(error.description, "maxFramesPerSample 0 is outside 1...1024")
        }
    }

#endif

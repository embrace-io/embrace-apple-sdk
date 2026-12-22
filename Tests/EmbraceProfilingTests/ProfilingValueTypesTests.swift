//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import EmbraceProfilingSampler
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
            XCTAssertNil(config.workerPolicy, "the engine's default, realtime")
        }

        /// The worker policy is part of the configuration's identity, so a session started with another policy is
        /// a different configuration.
        func test_configuration_workerPolicy_isStoredAndCompared() throws {
            let interactive = try ProfilingConfiguration(workerPolicy: .interactive)
            XCTAssertEqual(interactive.workerPolicy, .interactive)
            XCTAssertEqual(try ProfilingConfiguration(workerPolicy: .realtime).workerPolicy, .realtime)
            XCTAssertNotEqual(interactive, ProfilingConfiguration.default)
            XCTAssertNotEqual(try ProfilingConfiguration(workerPolicy: .realtime), ProfilingConfiguration.default,
                              "an explicit realtime is a different value from the default, though the engine runs both as one session")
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

        /// Each case breaks exactly one rule, at the boundary, with every other argument valid, and is
        /// reported as that rule. The valid side of each boundary is accepted.
        func test_configuration_eachRuleAtItsBoundary_oneRuleAtATime() {
            typealias E = ProfilingConfiguration.ValidationError
            let frames: ClosedRange<UInt32> = 1...1024
            let buffer: ClosedRange<UInt32> = 131_073...10_485_760
            let rejected: [(interval: UInt32, min: UInt32, maxFrames: UInt32, buffer: UInt32, error: E)] = [
                (9, 1, 500, 1 << 20, .samplingIntervalTooShort(samplingIntervalMs: 9, minimum: 10)),
                (100, 0, 500, 1 << 20, .minSamplingIntervalOutOfRange(minSamplingIntervalMs: 0, validRange: 1..<50)),
                (100, 50, 500, 1 << 20, .minSamplingIntervalOutOfRange(minSamplingIntervalMs: 50, validRange: 1..<50)),
                (10, 5, 500, 1 << 20, .minSamplingIntervalOutOfRange(minSamplingIntervalMs: 5, validRange: 1..<5)),
                (100, 10, 0, 1 << 20, .maxFramesOutOfRange(maxFramesPerSample: 0, validRange: frames)),
                (100, 10, 1025, 1 << 20, .maxFramesOutOfRange(maxFramesPerSample: 1025, validRange: frames)),
                (100, 10, 500, 131_072, .bufferCapacityOutOfRange(bufferCapacityBytes: 131_072, validRange: buffer)),
                (100, 10, 500, 10_485_761, .bufferCapacityOutOfRange(bufferCapacityBytes: 10_485_761, validRange: buffer))
            ]
            for c in rejected {
                XCTAssertThrowsError(try ProfilingConfiguration(samplingIntervalMs: c.interval, minSamplingIntervalMs: c.min,
                                                                maxFramesPerSample: c.maxFrames, bufferCapacityBytes: c.buffer),
                                     "\(c)") { error in
                    XCTAssertEqual(error as? E, c.error)
                }
            }

            let accepted: [(interval: UInt32, min: UInt32, maxFrames: UInt32, buffer: UInt32)] = [
                (10, 1, 500, 1 << 20),
                (10, 4, 500, 1 << 20),
                (100, 49, 500, 1 << 20),
                (100, 10, 1, 1 << 20),
                (100, 10, 1024, 1 << 20),
                (100, 10, 500, 131_073),
                (100, 10, 500, 10_485_760)
            ]
            for c in accepted {
                XCTAssertNoThrow(try ProfilingConfiguration(samplingIntervalMs: c.interval, minSamplingIntervalMs: c.min,
                                                            maxFramesPerSample: c.maxFrames, bufferCapacityBytes: c.buffer),
                                 "\(c)")
            }
        }

        /// Leaving the floor out derives one that is valid for every interval the minimum allows, up to
        /// UInt32.max.
        func test_configuration_derivedMinInterval_isValidForEveryAllowedInterval() {
            let intervals = Array(10...10_000) + [UInt32.max / 2, UInt32.max - 1, UInt32.max]
            let failing = intervals.filter { (try? ProfilingConfiguration(samplingIntervalMs: $0)) == nil }
            XCTAssertEqual(failing, [])
        }

        /// ProfilingConfiguration checks the C sampler's rules in the C order, so for any arguments the
        /// two agree: valid exactly when emb_sampler_config_validate says OK, and otherwise failing on the
        /// same rule. The buffer bound is Swift's own and stays valid here.
        func test_configuration_agreesWithSamplerConfigValidate() {
            let cases: [(interval: UInt32, min: UInt32, maxFrames: UInt32)] = [
                (0, 0, 0), (0, 1, 1), (9, 1, 128), (9, 0, 0), (10, 0, 128), (10, 1, 128), (10, 4, 128),
                (10, 5, 128), (11, 4, 3), (11, 5, 3), (100, 49, 1), (100, 50, 1), (100, 10, 0),
                (100, 10, 2), (100, 10, 3), (100, 10, 1024), (100, 10, 1025), (100, 0, 0),
                (UInt32.max, 1, 1024), (UInt32.max, UInt32.max / 2 - 1, 1024), (UInt32.max, UInt32.max / 2, 1024)
            ]
            for c in cases {
                let swiftRule: emb_sampler_config_status_t
                do {
                    let config = try ProfilingConfiguration(samplingIntervalMs: c.interval, minSamplingIntervalMs: c.min,
                                                            maxFramesPerSample: c.maxFrames)
                    XCTAssertEqual(config.minFramesPerSample, min(3, c.maxFrames))
                    swiftRule = EMB_SAMPLER_CONFIG_OK
                } catch ProfilingConfiguration.ValidationError.samplingIntervalTooShort {
                    swiftRule = EMB_SAMPLER_CONFIG_INTERVAL_TOO_SHORT
                } catch ProfilingConfiguration.ValidationError.minSamplingIntervalOutOfRange {
                    swiftRule = EMB_SAMPLER_CONFIG_MIN_INTERVAL_OUT_OF_RANGE
                } catch ProfilingConfiguration.ValidationError.maxFramesOutOfRange {
                    swiftRule = EMB_SAMPLER_CONFIG_MAX_FRAMES_OUT_OF_RANGE
                } catch {
                    XCTFail("\(c): unexpected error \(error)")
                    continue
                }

                // min_frames as the engine derives it, so the C min_frames rule holds as it does there.
                var cConfig = emb_sampler_config_t(
                    sampling_interval_ms: c.interval, min_sampling_interval_ms: c.min,
                    max_frames: c.maxFrames, min_frames: min(3, c.maxFrames), fallback_walker: nil, start_paused: false, worker_policy: EMB_SAMPLER_WORKER_POLICY_DEFAULT)
                XCTAssertEqual(emb_sampler_config_validate(&cConfig), swiftRule, "\(c)")
            }
        }

        func test_configuration_validationError_descriptionNamesFieldAndRange() {
            let error = ProfilingConfiguration.ValidationError.maxFramesOutOfRange(maxFramesPerSample: 0, validRange: 1...1024)
            XCTAssertEqual(error.description, "maxFramesPerSample 0 is outside 1...1024")
        }

        // MARK: - StackFrames

        /// Builds a result from (timestamp, frames) pairs through the builder the engine uses.
        private func makeResult(_ records: [(UInt64, [UInt])]) -> ProfilingResult {
            var builder = ProfilingResultBuilder()
            for (timestamp, frames) in records {
                frames.withUnsafeBufferPointer { builder.append(timestamp: timestamp, frames: $0, threadState: 1, flags: 0) }
            }
            return builder.build()
        }

        func test_stackFrames_areZeroBasedForEverySample() {
            let result = makeResult([(1, [0xA1, 0xA2]), (2, [0xB1, 0xB2, 0xB3]), (3, [])])

            let second = result.samples[1].frames
            XCTAssertEqual(second.startIndex, 0)
            XCTAssertEqual(second.endIndex, 3)
            XCTAssertEqual(second.count, 3)
            XCTAssertEqual(second[0], 0xB1)
            XCTAssertEqual(second[2], 0xB3)
            XCTAssertEqual(second.first, 0xB1)
            XCTAssertEqual(second.last, 0xB3)
            XCTAssertEqual(Array(second.reversed()), [0xB3, 0xB2, 0xB1])
            XCTAssertEqual(Array(second[1...]), [0xB2, 0xB3])
            XCTAssertTrue(result.samples[2].frames.isEmpty)
            XCTAssertEqual(result.frames, [0xA1, 0xA2, 0xB1, 0xB2, 0xB3])
        }

        func test_stackFrames_equalityAndHashingCompareAddressesNotPositions() {
            // The same addresses at different offsets of different shared arrays.
            let first = makeResult([(1, [0x10]), (2, [0xB1, 0xB2])]).samples[1]
            let second = makeResult([(2, [0xB1, 0xB2])]).samples[0]

            XCTAssertNotEqual(first.frameRange, second.frameRange)
            XCTAssertEqual(first.frames, second.frames)
            XCTAssertEqual(first.frames.hashValue, second.frames.hashValue)
            XCTAssertEqual(first, second, "samples compare their frames, not their ranges")
            XCTAssertNotEqual(first.frames, makeResult([(2, [0xB1])]).samples[0].frames)
        }

        func test_profilingResult_equalityComparesSamples() {
            XCTAssertEqual(makeResult([(1, [0x1, 0x2]), (2, [0x3])]), makeResult([(1, [0x1, 0x2]), (2, [0x3])]))
            XCTAssertNotEqual(makeResult([(1, [0x1, 0x2]), (2, [0x3])]), makeResult([(1, [0x1]), (2, [0x2, 0x3])]))
        }
    }

#endif

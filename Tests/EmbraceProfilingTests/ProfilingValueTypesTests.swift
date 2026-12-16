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
    }

#endif

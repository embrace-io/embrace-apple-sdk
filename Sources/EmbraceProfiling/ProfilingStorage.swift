//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation

/// Identifies one file-backed profiling session. The session file is named after it
/// (`<hexString>.embprof`), and ``RecoverableSession/sessionId`` returns it at the next launch.
///
/// It wraps a `UUID`, so an id the host already keeps for its session maps to it directly with
/// ``init(_:)``. ``hexString`` is that UUID's 32 hex digits in lowercase, without hyphens.
public struct ProfilingSessionID: Hashable, Sendable, CustomStringConvertible {
    /// The UUID this id wraps.
    public let uuid: UUID

    /// Wraps `uuid`.
    public init(_ uuid: UUID) {
        self.uuid = uuid
    }

    /// Parses exactly 32 hexadecimal digits, in either case and without hyphens, the form ``hexString``
    /// writes. Returns `nil` for anything else.
    public init?(hexString: String) {
        let digits = Array(hexString.utf8)
        guard digits.count == 32 else { return nil }
        var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let parsed = withUnsafeMutableBytes(of: &raw) { bytes -> Bool in
            for i in 0..<16 {
                guard let high = Self.nibble(digits[2 * i]), let low = Self.nibble(digits[2 * i + 1]) else {
                    return false
                }
                bytes[i] = high << 4 | low
            }
            return true
        }
        guard parsed else { return nil }
        self.uuid = UUID(uuid: raw)
    }

    /// A new id backed by a random UUID.
    public static func random() -> ProfilingSessionID {
        ProfilingSessionID(UUID())
    }

    /// The UUID's 16 bytes as 32 lowercase hex digits, without hyphens. The session file's name stem.
    public var hexString: String {
        var out: [UInt8] = []
        out.reserveCapacity(32)
        withUnsafeBytes(of: uuid.uuid) { bytes in
            for byte in bytes {
                out.append(Self.hexDigits[Int(byte >> 4)])
                out.append(Self.hexDigits[Int(byte & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Same as ``hexString``.
    public var description: String { hexString }

    /// The UUID's 16 bytes in order, as the session file's descriptor records them.
    var bytes: [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return digit - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// Where a profiling session keeps its samples.
public enum ProfilingStorage: Hashable, Sendable {
    /// An anonymous in-memory ring buffer. The samples are lost with the process. No filesystem I/O.
    case inMemory

    /// A memory-mapped file, `<sessionId.hexString>.embprof` in `directory`, so the samples survive a
    /// crash or a Jetsam kill and can be recovered at the next launch. `directory` is created, with
    /// intermediate directories, if needed. `sessionId` must be unique per session: the file is created
    /// with `O_TRUNC`, so reusing an id destroys the earlier session's file.
    case file(directory: URL, sessionId: ProfilingSessionID)
}

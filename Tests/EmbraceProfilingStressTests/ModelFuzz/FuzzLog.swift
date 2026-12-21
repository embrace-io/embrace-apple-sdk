//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)

    import Foundation

    /// One op as it ran: logged before and after with `CLOCK_MONOTONIC_RAW`, its thread, its arguments,
    /// its result and the C state read just before and just after it.
    struct LogEntry: Codable {
        /// Position in the sequence's global order (serial, token), or in its thread's list (free).
        var index: Int
        var thread: Int
        var op: FuzzOp
        var t0: UInt64
        var t1: UInt64
        /// The clock just after `before` was read. An op on another thread that began after this cannot
        /// have moved the state before that read.
        var tb: UInt64
        /// `emb_sampler_get_state()` just before and just after the call, as raw values.
        var before: Int
        var after: Int
        var observed: Observed
        /// The session file a start, recover or delete resolved its symbolic argument to.
        var fileName: String?
        /// A start that released the sequence's reader hold and resetting flag first, because it could
        /// tear down the buffer they are on.
        var autoReleased = false

        var line: String {
            let b = CState(rawValue: before).map(\.description) ?? "?\(before)"
            let a = CState(rawValue: after).map(\.description) ?? "?\(after)"
            let file = fileName.map { " file=\($0.prefix(8))…" } ?? ""
            return "#\(index) t\(thread) \(op.swiftLiteral)\(file) [\(b) -> \(a)] => \(observed)\(autoReleased ? " (holds released first)" : "")"
        }
    }

    /// What a failing sequence leaves behind: enough to replay it, or to re-check it offline.
    struct SequenceLog: Codable {
        var caseName: String
        var mode: FuzzMode
        var threads: Int
        var seqSeed: UInt64
        var replay: String
        var entries: [LogEntry]

        func write(to directory: URL) -> URL? {
            let url = directory.appendingPathComponent("s2-\(caseName)-\(S2Settings.hex(seqSeed)).json")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(self).write(to: url)
                return url
            } catch {
                print("S2 could not write the log to \(url.path): \(error)")
                return nil
            }
        }

        static func read(from path: String) throws -> SequenceLog {
            try JSONDecoder().decode(SequenceLog.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
    }

    /// A broken rule: an illegal result, a state the model did not allow, or broken data.
    struct Violation: CustomStringConvertible {
        /// The entry's index, or nil for the observer and the quiescence checks.
        var index: Int?
        var op: FuzzOp?
        /// Short and payload-free, so the same bug classifies the same way on every run.
        var kind: String
        var detail: String

        /// What shrinking keeps constant: the op and the kind of break.
        var failureClass: String { "\(op?.kind ?? "-"): \(kind)" }

        var description: String { "[\(failureClass)] at #\(index.map(String.init) ?? "-"): \(detail)" }
    }

    extension Observed {
        /// The case name without its payload, for failure classes.
        var caseName: String {
            let text = description
            if let paren = text.firstIndex(of: "(") { return String(text[..<paren]) }
            return text
        }
    }

#endif

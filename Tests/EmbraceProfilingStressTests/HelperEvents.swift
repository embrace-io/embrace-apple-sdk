//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if os(macOS)

    import Foundation

    /// A stage marker the helper writes just before the stage begins (see the helper's `StressHelper`).
    enum HelperStage: String, CaseIterable {
        case preStart = "pre-start"
        case postStart = "post-start"
        case preStop = "pre-stop"
        case preWait = "pre-wait"
        case preRetrieve = "pre-retrieve"
        case preFinalize = "pre-finalize"
        case postFinalize = "post-finalize"
    }

    struct StageEvent {
        let stage: HelperStage
        let sid: String
        let t: UInt64
    }

    struct WitnessSample {
        let timestamp: UInt64
        let hash: UInt64
    }

    struct WitnessEvent {
        let sid: String
        let t: UInt64
        let count: Int
        /// The oldest timestamp of the helper's first non-empty retrieve of this session; 0 if none yet.
        let first: UInt64
        let oldest: UInt64
        let wrapped: Bool
        let samples: [WitnessSample]
    }

    /// Everything the helper wrote on its event descriptor, parsed.
    struct HelperEvents {
        private(set) var lines: [String] = []
        /// The marker function's address range in the helper process.
        private(set) var markerRange: Range<UInt>?
        private(set) var stages: [StageEvent] = []
        private(set) var witnesses: [WitnessEvent] = []
        private(set) var faults: [String] = []
        /// The hook the helper armed (`--kill-at`), if any: its point and the hit it raises `SIGKILL` on.
        private(set) var armedHook: (point: String, hits: Int)?
        /// Lines that did not parse; any is a failure, since the helper and the test disagree on the format.
        private(set) var malformed: [String] = []

        init() {}

        init(text: String) {
            for line in text.split(separator: "\n") {
                append(line: String(line))
            }
        }

        mutating func append(line: String) {
            lines.append(line)
            let tokens = line.split(separator: " ").map(String.init)
            guard let head = tokens.first else { return }
            var fields: [String: String] = [:]
            for token in tokens {
                guard let equals = token.firstIndex(of: "=") else { continue }
                fields[String(token[..<equals])] = String(token[token.index(after: equals)...])
            }

            if head == "fault" {
                faults.append(line)
            } else if head == "hook-armed" {
                guard let point = fields["point"], let hits = fields["n"].flatMap({ Int($0) }) else {
                    malformed.append(line)
                    return
                }
                armedHook = (point, hits)
            } else if head == "marker" {
                guard let lo = fields["lo"].flatMap(Self.hex), let hi = fields["hi"].flatMap(Self.hex), lo < hi else {
                    malformed.append(line)
                    return
                }
                markerRange = lo..<hi
            } else if head.hasPrefix("stage=") {
                guard let stage = fields["stage"].flatMap(HelperStage.init(rawValue:)),
                    let t = fields["t"].flatMap({ UInt64($0) }),
                    let sid = fields["sid"]
                else {
                    malformed.append(line)
                    return
                }
                stages.append(StageEvent(stage: stage, sid: sid, t: t))
            } else if head == "witness" {
                guard let sid = fields["sid"],
                    let t = fields["t"].flatMap({ UInt64($0) }),
                    let count = fields["count"].flatMap({ Int($0) }),
                    let first = fields["first"].flatMap({ UInt64($0) }),
                    let oldest = fields["oldest"].flatMap({ UInt64($0) }),
                    let wrapped = fields["wrapped"],
                    let list = fields["samples"]
                else {
                    malformed.append(line)
                    return
                }
                var samples: [WitnessSample] = []
                for entry in list.split(separator: ",") {
                    let parts = entry.split(separator: ":")
                    guard parts.count == 2, let ts = UInt64(parts[0]), let hash = UInt64(parts[1], radix: 16) else {
                        malformed.append(line)
                        return
                    }
                    samples.append(WitnessSample(timestamp: ts, hash: hash))
                }
                witnesses.append(WitnessEvent(sid: sid, t: t, count: count, first: first, oldest: oldest, wrapped: wrapped == "1", samples: samples))
            } else {
                malformed.append(line)
            }
        }

        /// The last stage the helper announced for a session.
        func lastStage(for sid: String) -> HelperStage? {
            stages.last { $0.sid == sid }?.stage
        }

        /// When the helper was about to call `start` for a session: the lower bound of its samples' timestamps.
        func startTime(for sid: String) -> UInt64? {
            stages.first { $0.sid == sid && $0.stage == .preStart }?.t
        }

        func lastWitness(for sid: String) -> WitnessEvent? {
            witnesses.last { $0.sid == sid }
        }

        func count(of stage: HelperStage) -> Int {
            stages.reduce(0) { $0 + ($1.stage == stage ? 1 : 0) }
        }

        private static func hex(_ text: String) -> UInt? {
            guard text.hasPrefix("0x") else { return nil }
            return UInt(text.dropFirst(2), radix: 16)
        }
    }

#endif

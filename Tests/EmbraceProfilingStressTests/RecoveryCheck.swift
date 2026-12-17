//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if os(macOS)

    import Darwin
    import EmbraceProfiling
    import Foundation

    /// Where the helper was when the kill landed: the latest stage marker it wrote, across all its sessions.
    enum KillBucket: String, CaseIterable {
        /// No marker yet: the kill landed while the process was launching.
        case launch
        /// `pre-start`: inside `start`, or just after it returned and before `post-start` was written.
        case beforeStartReturned = "before-start-returned"
        /// `post-start`, and the ring had not overwritten anything.
        case steadyBeforeWrap = "steady-before-wrap"
        /// `post-start`, and the ring had overwritten samples.
        case steadyAfterWrap = "steady-after-wrap"
        /// `pre-stop`, `pre-wait` or `pre-retrieve`.
        case stopping
        /// `pre-finalize` or `post-finalize`.
        case finalizing
        /// `hooked`: killed in a ring write after the eviction was published, before the first wrap
        /// (nothing evicted yet) or after it.
        case hookedAfterEvictionBeforeWrap = "hooked-after-eviction-before-wrap"
        case hookedAfterEvictionAfterWrap = "hooked-after-eviction-after-wrap"
        /// `hooked`: killed in a ring write after the record was sealed, before `write_pos` advanced.
        case hookedBeforePublishBeforeWrap = "hooked-before-publish-before-wrap"
        case hookedBeforePublishAfterWrap = "hooked-before-publish-after-wrap"
        /// `hooked`: killed in a finalize after the metadata page was made writable, before the tombstone.
        case hookedVersionUnprotected = "hooked-version-unprotected"

        /// The buckets a full run must cover, each with at least ``S1Settings/minimumKillsPerBucket`` kills.
        /// `launch` is reported but not required: a kill there never reaches the engine.
        static let required: [KillBucket] = [
            .beforeStartReturned, .steadyBeforeWrap, .steadyAfterWrap, .stopping, .finalizing,
            .hookedAfterEvictionBeforeWrap, .hookedAfterEvictionAfterWrap, .hookedBeforePublishBeforeWrap, .hookedBeforePublishAfterWrap,
            .hookedVersionUnprotected
        ]
    }

    /// What one iteration, a shard or a whole run saw. Failures are counted here; their messages travel
    /// in ``IterationReport``.
    struct S1Stats {
        var iterations = 0
        var failedIterations = 0
        var killsPerBucket: [KillBucket: Int] = [:]
        /// Per bucket, what became of the newest session's file: recovered, finalized, interrupted-create
        /// or no-file.
        var newestFileOutcomePerBucket: [KillBucket: [String: Int]] = [:]
        var files = 0
        var recoveredFiles = 0
        var finalizedFiles = 0
        /// Listed `.finalized` files of sessions killed inside `start`, by form: size-0, zero-identity or
        /// magic-only (the magic written, the version not yet).
        var interruptedCreates: [String: Int] = [:]
        var samples = 0
        var samplesWithMarker = 0
        /// For files with a witness: the samples the last witness counted, and the samples recovered.
        var witnessReportedSamples = 0
        var recoveredSamplesWithWitness = 0

        var interruptedCreateCount: Int { interruptedCreates.values.reduce(0, +) }

        var markerShare: Double { samples == 0 ? 0 : Double(samplesWithMarker) / Double(samples) }

        mutating func merge(_ other: S1Stats) {
            iterations += other.iterations
            failedIterations += other.failedIterations
            killsPerBucket.merge(other.killsPerBucket, uniquingKeysWith: +)
            for (bucket, outcomes) in other.newestFileOutcomePerBucket {
                newestFileOutcomePerBucket[bucket, default: [:]].merge(outcomes, uniquingKeysWith: +)
            }
            files += other.files
            recoveredFiles += other.recoveredFiles
            finalizedFiles += other.finalizedFiles
            interruptedCreates.merge(other.interruptedCreates, uniquingKeysWith: +)
            samples += other.samples
            samplesWithMarker += other.samplesWithMarker
            witnessReportedSamples += other.witnessReportedSamples
            recoveredSamplesWithWitness += other.recoveredSamplesWithWitness
        }

        var summary: String {
            let buckets = KillBucket.allCases.map { bucket -> String in
                let outcomes = (newestFileOutcomePerBucket[bucket] ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                let detail = outcomes.isEmpty ? "" : " (\(outcomes.joined(separator: " ")))"
                return "  \(bucket.rawValue): \(killsPerBucket[bucket] ?? 0) kills\(detail)"
            }
            let forms = interruptedCreates.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            var lines = ["iterations=\(iterations) failed=\(failedIterations)", "kills per bucket (newest session's file):"]
            lines += buckets
            lines.append("files=\(files) recovered=\(recoveredFiles) finalized=\(finalizedFiles) interrupted-creates=\(interruptedCreateCount)\(forms.isEmpty ? "" : " (\(forms))")")
            lines.append("samples=\(samples) with-marker=\(samplesWithMarker) share=\(String(format: "%.4f", markerShare))")
            lines.append("witness: reported=\(witnessReportedSamples) recovered=\(recoveredSamplesWithWitness)")
            return lines.joined(separator: "\n")
        }
    }

    struct IterationReport {
        var failures: [String] = []
        var bucket: KillBucket = .launch
        var stats = S1Stats()
        /// The `result=` part of the iteration line.
        var result = ""
    }

    /// Recovers one iteration's directory in this process, whose engine never ran there, and checks
    /// invariants I1 to I9 of the S1 spec.
    enum RecoveryCheck {
        /// `EMB_PROFILE_FILE_MAGIC` (PROFILING-DISK-FORMAT.md section 3): "EMB-PROF".
        static let fileMagic: UInt64 = 0x454D_422D_5052_4F46
        /// At most this many messages per invariant and file, so one bad file does not flood the log.
        static let messagesPerInvariant = 3

        /// - Parameters:
        ///   - sessionsDirectory: the directory the helper's sessions were written to.
        ///   - events: what the helper wrote, or `nil` when a saved directory is checked without them.
        ///   - exitStatus: how the helper ended, or `nil` when it did not run (recover-only).
        ///   - upperBoundNs: the test's clock once the helper was reaped; no sample can be newer.
        ///   - priorFailures: what the run itself got wrong before the checks (a missed marker, a failed reap).
        ///   - hook: for a `hooked` iteration, the kill point and the hit the helper was told to die on.
        static func check(
            sessionsDirectory: URL, events: HelperEvents?, exitStatus: ExitStatus?, upperBoundNs: UInt64, priorFailures: [String] = [],
            hook: (point: HookPoint, hits: Int)? = nil
        ) -> IterationReport {
            var report = IterationReport()
            report.failures = priorFailures
            report.stats.iterations = 1
            func fail(_ message: String) { report.failures.append(message) }

            // I1: the helper died of SIGKILL (the test's, or its own hook's), and reported nothing it did not expect.
            if let exitStatus, !exitStatus.diedOfSIGKILL {
                fail("I1: the helper ended with \(exitStatus), not SIGKILL")
            }
            if let events {
                for line in events.faults { fail("I1: the helper reported a fault: \(line)") }
                for line in events.malformed { fail("the helper wrote a line the test cannot parse: \(line)") }
            }

            // I2: listing does not throw.
            let engine = ProfilingEngine.shared
            let listed: [RecoverableSession]
            do {
                listed = try engine.recoverableSessions(in: sessionsDirectory)
            } catch {
                fail("I2: recoverableSessions(in:) threw \(error)")
                return finish(report)
            }

            // I3: every session file in the directory is listed. Since PS-19 an interrupted create is
            // listed too (as finalized), so there are no hidden orphans to allow for.
            let onDisk = sessionFileNames(in: sessionsDirectory)
            let listedNames = Set(listed.map { $0.sessionId.hexString + ".embprof" })
            for name in onDisk.subtracting(listedNames).sorted() {
                fail("I3: \(name) is on disk but recoverableSessions(in:) did not list it")
            }
            // I3, the other way: no file may vanish. Once `start` returned (any stage past pre-start) the
            // session's file existed with a committed identity, and the module never deletes one, not even
            // after finalizing, so it must be listed. A session last seen at pre-start may have no file: the
            // kill can land before the open, and a failed create unlinks its file.
            if let events {
                var seen: Set<String> = []
                for event in events.stages where seen.insert(event.sid).inserted {
                    guard let lastStage = events.lastStage(for: event.sid), lastStage != .preStart else { continue }
                    // A file on disk but not listed was reported above.
                    if !onDisk.contains("\(event.sid).embprof") {
                        fail("I3: session \(event.sid) got past start (last stage \(lastStage.rawValue)) but its file is missing from the directory")
                    }
                }
            }

            let newest = events?.stages.last
            var newestFileOutcome = "no-file"
            var newestFileOldestSample: UInt64?
            var newestResult: ProfilingResult?

            for handle in listed {
                let sid = handle.sessionId.hexString
                let name = "\(sid).embprof"
                let url = sessionsDirectory.appendingPathComponent(name)
                let identity = readIdentity(url)
                report.stats.files += 1

                let first = engine.recover(handle)
                let second = engine.recover(handle)
                // I9 (first half): recovery is read-only and deterministic.
                if first != second {
                    fail("I9: \(name): recovering twice gave different results")
                }

                let lastStage = events?.lastStage(for: sid)
                if events != nil && lastStage == nil {
                    fail("\(name): the helper never announced this session")
                }

                switch first {
                case .unreadable(let failure):
                    fail("I4: \(name) (listed \(handle.status), last stage \(lastStage?.rawValue ?? "-")) recovered as unreadable: \(failure)")

                case .finalized:
                    report.stats.finalizedFiles += 1
                    if handle.status != .finalized {
                        fail("I4: \(name) was listed recoverable but recovered as finalized")
                    }
                    let form = interruptedCreateForm(identity)
                    if let lastStage {
                        switch classifyFinalized(lastStage: lastStage, form: form) {
                        case .interruptedCreate:
                            report.stats.interruptedCreates[form ?? "unknown", default: 0] += 1
                            if sid == newest?.sid { newestFileOutcome = "interrupted-create" }
                        case .tombstone:
                            if sid == newest?.sid { newestFileOutcome = "finalized" }
                        case .illegal(let why):
                            fail("classification: \(name) recovered as finalized after stage \(lastStage.rawValue): \(why)")
                        }
                    }

                case .recovered(let result, let isComplete):
                    report.stats.recoveredFiles += 1
                    if handle.status != .recoverable {
                        fail("I4: \(name) was listed finalized but recovered samples")
                    }
                    if lastStage == .postFinalize {
                        fail("classification: \(name) recovered \(result.samples.count) samples although the helper finalized it (post-finalize)")
                    }
                    // I5: a process kill leaves the page cache intact and the writer seals a record before it
                    // publishes it, so only power loss or a kernel panic may leave an incomplete file.
                    if !isComplete {
                        fail("I5: \(name) recovered with isComplete == false after a SIGKILL")
                    }
                    checkSamples(result, name: name, sid: sid, events: events, upperBoundNs: upperBoundNs, report: &report)
                    if sid == newest?.sid {
                        newestFileOutcome = "recovered"
                        newestFileOldestSample = result.samples.first?.timestamp
                        newestResult = result
                    }
                }
            }

            if let hook {
                report.bucket = checkHooked(
                    point: hook.point, hits: hook.hits, events: events, newest: newest, newestOutcome: newestFileOutcome, newestResult: newestResult,
                    report: &report)
            } else {
                report.bucket = bucket(newest: newest, events: events, newestFileOldestSample: newestFileOldestSample)
            }
            if events != nil {
                report.stats.killsPerBucket[report.bucket] = 1
                report.stats.newestFileOutcomePerBucket[report.bucket] = [newestFileOutcome: 1]
            }

            // I9 (second half): every listed file deletes, and nothing is listed afterwards.
            for handle in listed {
                let deleted = engine.delete(handle)
                if deleted != .deleted {
                    fail("I9: delete(\(handle.sessionId.hexString).embprof) returned \(deleted)")
                }
            }
            do {
                let again = try engine.recoverableSessions(in: sessionsDirectory)
                if !again.isEmpty {
                    fail("I9: \(again.count) sessions still listed after deleting every listed file")
                }
            } catch {
                fail("I9: the second recoverableSessions(in:) threw \(error)")
            }

            return finish(report)
        }

        private static func finish(_ report: IterationReport) -> IterationReport {
            var report = report
            report.stats.failedIterations = report.failures.isEmpty ? 0 : 1
            let s = report.stats
            let interrupted = s.interruptedCreateCount
            let verdict = report.failures.isEmpty ? "ok" : "FAIL(\(report.failures.count))"
            report.result = "\(verdict) bucket=\(report.bucket.rawValue) files=\(s.files) recovered=\(s.recoveredFiles) finalized=\(s.finalizedFiles) interrupted=\(interrupted) samples=\(s.samples)"
            return report
        }

        // MARK: - Hooked kills

        /// The exact state a `hooked` kill must leave (DECISIONS TS-8), and its bucket. The helper raises
        /// `SIGKILL` itself on the `hits`-th hit of `point`, and only there, so:
        ///
        /// - At a ring write's point (`steady`, one session, the sampler the only writer, each write
        ///   hitting each point once), `hits - 1` records were published before the write in flight,
        ///   which is not. With nothing evicted yet, the file recovers exactly those `hits - 1` samples;
        ///   after the first wrap it recovers fewer, and the eviction for the record in flight is already
        ///   published, so the committed bytes leave room for one more record. More than `hits - 1` would
        ///   mean the record in flight was recovered.
        /// - At the finalize's point (`churn`), the `hits`-th finalize had made the metadata page writable
        ///   but not stored the tombstone, so its session's file is unchanged: version 1, recovered as
        ///   `.recovered` with every sample the helper retrieved after stopping it.
        private static func checkHooked(
            point: HookPoint, hits: Int, events: HelperEvents?, newest: StageEvent?, newestOutcome: String, newestResult: ProfilingResult?,
            report: inout IterationReport
        ) -> KillBucket {
            func fail(_ message: String) { report.failures.append("hooked \(point.rawValue) n=\(hits): \(message)") }
            let armed = events?.armedHook
            if armed?.point != point.rawValue || armed?.hits != hits {
                fail("the helper did not report arming this hook (it reported \(armed.map { "\($0.point) n=\($0.hits)" } ?? "none"))")
            }

            guard point.isWritePoint else {
                let finalizes = events?.count(of: .preFinalize) ?? 0
                if finalizes != hits || newest?.stage != .preFinalize {
                    fail("the kill came after \(finalizes) finalizes, at stage \(newest?.stage.rawValue ?? "none"); it must come inside finalize \(hits)")
                }
                guard newestOutcome == "recovered", let result = newestResult else {
                    fail("the session killed inside its finalize recovered as \(newestOutcome), not .recovered: the tombstone is stored after this point")
                    return .hookedVersionUnprotected
                }
                if let sid = newest?.sid, let witness = events?.lastWitness(for: sid), witness.count != result.samples.count {
                    fail("recovered \(result.samples.count) samples, but the helper retrieved \(witness.count) after stopping the session")
                }
                return .hookedVersionUnprotected
            }

            if newest?.stage != .postStart && newest?.stage != .preStart {
                fail("the kill came at stage \(newest?.stage.rawValue ?? "none"), but a write point fires only while the session samples")
            }
            let beforeWrap: KillBucket = point == .afterEviction ? .hookedAfterEvictionBeforeWrap : .hookedBeforePublishBeforeWrap
            let afterWrap: KillBucket = point == .afterEviction ? .hookedAfterEvictionAfterWrap : .hookedBeforePublishAfterWrap
            guard newestOutcome == "recovered", let result = newestResult else {
                fail("the sampling session's file recovered as \(newestOutcome), not .recovered")
                return beforeWrap
            }
            let published = hits - 1
            let recovered = result.samples.count
            if recovered == published { return beforeWrap }
            if recovered > published {
                fail("recovered \(recovered) samples, but only \(published) writes were published before the hooked one: the record in flight was recovered")
                return afterWrap
            }
            // Fewer than published: the ring must have wrapped, and evicted no more than the record in flight
            // needed. Eviction stops as soon as that record fits, so the committed bytes leave room for it
            // (at most capacity minus one record) but not for it and one more evicted record (more than
            // capacity minus two). The helper's stack depth is fixed, so its records are all about one
            // size; the slack covers a few frames of difference.
            let recordSizes = result.samples.map { 16 + 8 * $0.frames.count }
            let committed = recordSizes.reduce(0, +)
            let smallest = recordSizes.min() ?? 0
            let largest = recordSizes.max() ?? 0
            let capacity = S1Settings.dataCapacityBytes
            let slack = 64
            // The in-flight record may be a little shorter than any recovered one, so both bounds get the slack.
            if committed + smallest > capacity + slack {
                fail("\(committed) committed bytes leave no room for another record in \(capacity): the hooked write's eviction was not published")
            }
            if committed + 2 * largest + slack <= capacity {
                fail("recovered \(recovered) of \(published) published samples, but \(committed) committed bytes of \(capacity) show the ring was not full: samples were lost")
            }
            return afterWrap
        }

        // MARK: - Classification

        enum FinalizedClass {
            case interruptedCreate
            case tombstone
            case illegal(String)
        }

        /// Decides whether a file that recovered as `.finalized` may do so, from the last stage the helper
        /// announced for its session. The stage is written before the call it names, and the helper is
        /// the only writer, so:
        ///
        /// - `pre-start`: `start` had not returned. `emb_profile_store_create` opens the file with
        ///   `O_CREAT | O_TRUNC`, sizes it, then writes the magic and, last, `format_version = 1`. A kill
        ///   before the version leaves an empty file, an all-zero identity, or the magic with version 0, and
        ///   each recovers as `.finalized` (PS-19). That is an interrupted create, a finding. A kill after
        ///   the version is committed (still inside `start`, or before `post-start` was written) leaves a
        ///   `.recovered` file, possibly with samples.
        /// - `post-start`, `pre-stop`, `pre-wait`, `pre-retrieve`: `start` returned `.started`, so the
        ///   version-1 identity was committed in this process's page cache, which a kill does not lose, and
        ///   nothing writes version 0 before `finalizeStorage`. Only `.recovered` is legal.
        /// - `pre-finalize`: the tombstone is one 8-byte store, so `.recovered` and a real tombstone (magic
        ///   present) are both legal.
        /// - `post-finalize`: `finalizeStorage` returned `.finalized`, so only a real tombstone is legal.
        static func classifyFinalized(lastStage: HelperStage, form: String?) -> FinalizedClass {
            switch lastStage {
            case .preStart:
                return form == nil ? .illegal("an interrupted create should be empty, zero or carry the magic with version 0") : .interruptedCreate
            case .preFinalize, .postFinalize:
                return form == "magic-only" ? .tombstone : .illegal("a finalized file must keep its magic, but its identity reads \(form ?? "unreadable")")
            case .postStart, .preStop, .preWait, .preRetrieve:
                return .illegal("start had returned, so the version-1 identity was committed")
            }
        }

        /// Which of the three shapes a version-0 file has: size-0, zero-identity, or magic-only (the
        /// magic with version 0, which a real tombstone also has). `nil` if it has none of them.
        static func interruptedCreateForm(_ identity: (size: UInt64, magic: UInt64, version: UInt64)?) -> String? {
            guard let identity else { return nil }
            if identity.size == 0 { return "size-0" }
            if identity.magic == 0 && identity.version == 0 { return "zero-identity" }
            if identity.magic == fileMagic && identity.version == 0 { return "magic-only" }
            return nil
        }

        /// The bucket a kill landed in. A `post-start` kill counts as after the wrap when the newest file's
        /// oldest recovered sample is newer than the first sample the helper ever retrieved (its witness's
        /// `first`), the helper's own definition of `wrapped`. With no witness yet the ring cannot have
        /// wrapped: the first witness comes at 250 ms and the ring holds about 0.9 s.
        static func bucket(newest: StageEvent?, events: HelperEvents?, newestFileOldestSample: UInt64?) -> KillBucket {
            guard let newest else { return .launch }
            switch newest.stage {
            case .preStart:
                return .beforeStartReturned
            case .postStart:
                guard let first = events?.lastWitness(for: newest.sid)?.first, first != 0, let oldest = newestFileOldestSample else {
                    return .steadyBeforeWrap
                }
                return oldest > first ? .steadyAfterWrap : .steadyBeforeWrap
            case .preStop, .preWait, .preRetrieve:
                return .stopping
            case .preFinalize, .postFinalize:
                return .finalizing
            }
        }

        // MARK: - Samples

        /// I6 (bounds and shape), I7 (the witness) and I8 (marker hits) for one recovered file.
        private static func checkSamples(_ result: ProfilingResult, name: String, sid: String, events: HelperEvents?, upperBoundNs: UInt64, report: inout IterationReport) {
            let samples = result.samples
            let maxFrames = Int(ProfilingConfiguration.default.maxFramesPerSample)
            let lowerBound = events?.startTime(for: sid) ?? 0
            let markerRange = events?.markerRange
            var messages: [String: Int] = [:]
            func fail(_ invariant: String, _ message: String) {
                messages[invariant, default: 0] += 1
                let count = messages[invariant]!
                if count <= messagesPerInvariant {
                    report.failures.append("\(invariant): \(name): \(message)")
                } else if count == messagesPerInvariant + 1 {
                    report.failures.append("\(invariant): \(name): more failures not shown")
                }
            }

            report.stats.samples += samples.count
            var previous: UInt64 = 0
            for (index, sample) in samples.enumerated() {
                if sample.timestamp < previous {
                    fail("I6", "sample \(index) t=\(sample.timestamp) is older than the one before it (\(previous))")
                }
                previous = sample.timestamp
                if sample.timestamp < lowerBound || sample.timestamp > upperBoundNs {
                    fail("I6", "sample \(index) t=\(sample.timestamp) is outside [pre-start \(lowerBound), kill \(upperBoundNs)]")
                }
                if sample.frames.isEmpty || sample.frames.count > maxFrames {
                    fail("I6", "sample \(index) has \(sample.frames.count) frames, outside 1...\(maxFrames)")
                }
                if sample.threadState == .unknown {
                    fail("I6", "sample \(index) has an unknown thread state")
                }
                if let markerRange, sample.frames.contains(where: { markerRange.contains($0) }) {
                    report.stats.samplesWithMarker += 1
                }
            }
            if events != nil && markerRange == nil && !samples.isEmpty {
                fail("I8", "\(samples.count) samples recovered but the helper never wrote its marker range")
            }

            // I7: each sample of the last witness is recovered unchanged, or was evicted since.
            guard let witness = events?.lastWitness(for: sid) else { return }
            report.stats.witnessReportedSamples += witness.count
            report.stats.recoveredSamplesWithWitness += samples.count
            var hashesByTimestamp: [UInt64: [UInt64]] = [:]
            for sample in samples {
                hashesByTimestamp[sample.timestamp, default: []].append(framesHash(sample.frames))
            }
            let oldest = samples.first?.timestamp
            for entry in witness.samples {
                if let hashes = hashesByTimestamp[entry.timestamp] {
                    if !hashes.contains(entry.hash) {
                        fail("I7", "witness sample t=\(entry.timestamp) was recovered with different frames")
                    }
                } else if let oldest, entry.timestamp < oldest {
                    continue  // evicted after the witness
                } else {
                    fail("I7", "witness sample t=\(entry.timestamp) is missing, and is not older than the oldest recovered sample (\(oldest.map(String.init) ?? "none"))")
                }
            }
        }

        // MARK: - Files

        static func sessionFileNames(in directory: URL) -> Set<String> {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return Set(names.filter { $0.hasSuffix(".embprof") })
        }

        /// The file's size and the frozen 16-byte identity at its end (PROFILING-DISK-FORMAT.md section 2).
        static func readIdentity(_ url: URL) -> (size: UInt64, magic: UInt64, version: UInt64)? {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { return nil }
            let size = UInt64(info.st_size)
            guard size >= 16 else { return (size, 0, 0) }
            var words: (UInt64, UInt64) = (0, 0)
            let read = withUnsafeMutableBytes(of: &words) { pread(fd, $0.baseAddress, 16, off_t(size - 16)) }
            guard read == 16 else { return nil }
            return (size, UInt64(littleEndian: words.0), UInt64(littleEndian: words.1))
        }
    }

#endif

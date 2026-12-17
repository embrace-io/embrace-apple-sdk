//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import WatchKit

/// Records how the process started, how the previous process ended, and when this process
/// was suspended.
///
/// - At start: process start time, how long ago it was, and whether it was prewarmed.
/// - Previous run: watchOS has no terminate callback, so the last heartbeat of the previous
///   process tells when it was last seen running and in which state. A process killed while
///   suspended shows up as a last heartbeat long before the next launch.
/// - Suspension: the heartbeat timer only fires while the process runs, so a gap much longer
///   than the interval means the process was suspended for that long.
final class HeartbeatMonitor {

    static let shared = HeartbeatMonitor()

    private struct Heartbeat: Codable {
        let launch: Int
        let pid: Int32
        let time: Date
        let appState: String
        let scenePhase: String
    }

    private let interval: TimeInterval = 5
    private let gapThreshold: TimeInterval = 15
    private let fileURL: URL
    private var timer: Timer?
    private var lastBeat = Date()
    private var scenePhase = "n/a"

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        fileURL = dir.appendingPathComponent("lifecycle-heartbeat.json")
    }

    /// Call once, as early as possible in the process.
    func start() {
        let log = LifecycleLog.shared
        recordProcessStart(log)
        recordPreviousRun(log)

        lastBeat = Date()
        writeHeartbeat()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.beat() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func update(scenePhase: String) {
        self.scenePhase = scenePhase
        writeHeartbeat()
    }

    private func beat() {
        let now = Date()
        let gap = now.timeIntervalSince(lastBeat)
        if gap > gapThreshold {
            LifecycleLog.shared.record(
                .process,
                "resumed after suspension",
                "no heartbeat for \(format(gap)) (\(lastBeat.formatted(date: .omitted, time: .standard)) → \(now.formatted(date: .omitted, time: .standard)))"
            )
        }
        lastBeat = now
        writeHeartbeat()
    }

    private func recordProcessStart(_ log: LifecycleLog) {
        var detail = "pid=\(log.pid) launch #\(log.launch)"
        if let start = processStartTime() {
            detail += ", process started \(format(Date().timeIntervalSince(start))) ago"
        }
        let prewarm = ProcessInfo.processInfo.environment["ActivePrewarm"] == "1"
        detail += ", prewarm=\(prewarm)"
        log.record(.process, "process start", detail)
    }

    private func recordPreviousRun(_ log: LifecycleLog) {
        guard let data = try? Data(contentsOf: fileURL),
            let previous = try? JSONDecoder().decode(Heartbeat.self, from: data)
        else {
            log.record(.process, "previous run", "no heartbeat found (first launch or data cleared)")
            return
        }
        let ago = Date().timeIntervalSince(previous.time)
        log.record(
            .process,
            "previous run",
            "launch #\(previous.launch) pid=\(previous.pid), last heartbeat \(format(ago)) ago, last state app=\(previous.appState) phase=\(previous.scenePhase)"
        )
    }

    private func writeHeartbeat() {
        let log = LifecycleLog.shared
        let appState: String
        if log.applicationReady {
            switch WKApplication.shared().applicationState {
            case .active: appState = "active"
            case .inactive: appState = "inactive"
            case .background: appState = "background"
            @unknown default: appState = "unknown"
            }
        } else {
            appState = "pre-launch"
        }
        let beat = Heartbeat(launch: log.launch, pid: log.pid, time: Date(), appState: appState, scenePhase: scenePhase)
        if let data = try? JSONEncoder().encode(beat) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func processStartTime() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}

func format(_ interval: TimeInterval) -> String {
    if interval < 60 { return String(format: "%.1fs", interval) }
    if interval < 3600 { return String(format: "%.1fm", interval / 60) }
    return String(format: "%.1fh", interval / 3600)
}

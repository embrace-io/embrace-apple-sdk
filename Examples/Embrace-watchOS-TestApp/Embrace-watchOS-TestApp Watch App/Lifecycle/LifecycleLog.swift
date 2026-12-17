//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Combine
import EmbraceIO
import Foundation
import WatchKit
import os

/// One event in the lifecycle timeline.
struct LifecycleEntry: Codable, Identifiable {
    enum Category: String, Codable, CaseIterable {
        case process  // process start, previous run, suspension gaps
        case delegate  // WKApplicationDelegate callbacks
        case notification  // NotificationCenter notifications
        case swiftUI  // scenePhase / isLuminanceReduced
        case background  // background tasks and their triggers
        case sdk  // Embrace session notifications and SDK actions
        case telemetry  // spans, logs, network requests generated from the app
    }

    let id: UUID
    let time: Date
    let launch: Int
    let pid: Int32
    let uptime: TimeInterval
    let category: Category
    let name: String
    let detail: String?

    // Snapshot taken when the event was recorded
    let appState: String
    let scenePhase: String
    let luminanceReduced: String
    let sdkUserSession: String
    let mainThread: Bool
}

/// Records lifecycle events into a timeline that survives across launches.
///
/// Most interesting watchOS events happen while the app isn't on screen (suspended, background
/// launches, killed while suspended), so every entry is appended to a JSON Lines file and loaded
/// back on the next launch. Every entry is also sent to `os.Logger` (subsystem
/// `io.embrace.watchos-testapp`, category `lifecycle`) so it can be followed live in Console.app.
final class LifecycleLog: ObservableObject {

    static let shared = LifecycleLog()

    /// Entries loaded from disk plus the ones recorded in this process, oldest first.
    @Published private(set) var entries: [LifecycleEntry] = []

    let launch: Int
    let pid = ProcessInfo.processInfo.processIdentifier

    /// Set from the root view, since these values are only available from SwiftUI.
    var scenePhase = "n/a" {
        didSet { HeartbeatMonitor.shared.update(scenePhase: scenePhase) }
    }
    var luminanceReduced = "n/a"

    /// `WKApplication.shared()` is only read after `applicationDidFinishLaunching`, so events
    /// recorded earlier (for example from `App.init`) report `pre-launch`.
    var applicationReady = false

    private let fileURL: URL
    private let queue = DispatchQueue(label: "io.embrace.watchos-testapp.lifecycle-log")
    private let logger = Logger(subsystem: "io.embrace.watchos-testapp", category: "lifecycle")
    private let maxLoadedEntries = 1500

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("lifecycle-timeline.jsonl")

        let defaults = UserDefaults.standard
        launch = defaults.integer(forKey: "lifecycle.launchCount") + 1
        defaults.set(launch, forKey: "lifecycle.launchCount")

        entries = Self.load(from: fileURL, limit: maxLoadedEntries)
    }

    // MARK: - Recording

    /// Records an event. Safe to call from any thread.
    func record(_ category: LifecycleEntry.Category, _ name: String, _ detail: String? = nil) {
        let mainThread = Thread.isMainThread
        let time = Date()
        let uptime = ProcessInfo.processInfo.systemUptime

        let build = { [self] in
            let entry = LifecycleEntry(
                id: UUID(),
                time: time,
                launch: launch,
                pid: pid,
                uptime: uptime,
                category: category,
                name: name,
                detail: detail,
                appState: currentApplicationState(),
                scenePhase: scenePhase,
                luminanceReduced: luminanceReduced,
                sdkUserSession: currentSDKSession(),
                mainThread: mainThread
            )
            append(entry)
        }

        // The snapshot reads main-thread-only state, so it's always built on the main thread.
        if mainThread {
            build()
        } else {
            DispatchQueue.main.async(execute: build)
        }
    }

    func clear() {
        entries.removeAll()
        queue.async { [fileURL] in
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    // MARK: - Snapshot

    private func currentApplicationState() -> String {
        guard applicationReady else { return "pre-launch" }
        switch WKApplication.shared().applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    private func currentSDKSession() -> String {
        guard EmbraceIO.shared.state == .started else { return "sdk-\(EmbraceIO.shared.state)" }
        return EmbraceIO.shared.currentUserSessionId.map { String($0.prefix(8)) } ?? "none"
    }

    // MARK: - Persistence

    private func append(_ entry: LifecycleEntry) {
        entries.append(entry)
        if entries.count > maxLoadedEntries {
            entries.removeFirst(entries.count - maxLoadedEntries)
        }

        logger.log(
            "[L\(entry.launch, privacy: .public)] \(entry.category.rawValue, privacy: .public) \(entry.name, privacy: .public) \(entry.detail ?? "", privacy: .public) | app=\(entry.appState, privacy: .public) phase=\(entry.scenePhase, privacy: .public) lum=\(entry.luminanceReduced, privacy: .public) sdk=\(entry.sdkUserSession, privacy: .public)"
        )

        queue.async { [fileURL] in
            guard var data = try? JSONEncoder().encode(entry) else { return }
            data.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    private static func load(from url: URL, limit: Int) -> [LifecycleEntry] {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        let entries = text.split(separator: "\n").compactMap {
            try? decoder.decode(LifecycleEntry.self, from: Data($0.utf8))
        }
        return Array(entries.suffix(limit))
    }

    /// The whole timeline as text, for exporting.
    func exportText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return entries.map {
            "\(formatter.string(from: $0.time)) L\($0.launch) pid=\($0.pid) [\($0.category.rawValue)] \($0.name)"
                + ($0.detail.map { " — \($0)" } ?? "")
                + " | app=\($0.appState) phase=\($0.scenePhase) lum=\($0.luminanceReduced) sdk=\($0.sdkUserSession)"
                + ($0.mainThread ? "" : " (bg thread)")
        }.joined(separator: "\n")
    }
}

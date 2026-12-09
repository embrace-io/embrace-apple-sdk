//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Combine
import EmbraceIO
import EmbraceSemantics
import Foundation

/// Generates spans, logs, network requests, crashes and memory pressure for testing.
/// Every action is also recorded in the lifecycle timeline.
final class TelemetryActions: ObservableObject {

    static let shared = TelemetryActions()

    @Published private(set) var longSpanRunning = false
    @Published private(set) var allocatedMB = 0

    private var longSpan: EmbraceSpan?
    private var openSpans: [EmbraceSpan] = []
    private var memoryBlocks: [Data] = []
    private let api = EmbraceIO.shared
    private let baseURL = "https://httpbin.org"

    // MARK: - Spans

    func shortSpan() {
        let span = api.createSpan(name: "watch-short-span", attributes: ["source": "button"])
        record("short span started", span)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            span?.end()
        }
    }

    /// Start it, lower the wrist (or leave the app), then come back and end it.
    func toggleLongSpan() {
        if let longSpan {
            longSpan.end()
            self.longSpan = nil
            longSpanRunning = false
            LifecycleLog.shared.record(.telemetry, "long span ended")
        } else {
            longSpan = api.createSpan(name: "watch-long-span")
            longSpanRunning = longSpan != nil
            record("long span started", longSpan)
        }
    }

    /// A span that's never ended, to see how open spans are carried across sessions.
    func openSpan() {
        let span = api.createSpan(name: "watch-open-span")
        if let span { openSpans.append(span) }
        record("open span started (never ended)", span)
    }

    /// A span the SDK ends itself when the session part ends.
    func autoTerminatedSpan() {
        let span = api.createSpan(name: "watch-auto-terminated-span", autoTerminationCode: .userAbandon)
        record("auto-terminated span started", span)
    }

    // MARK: - Logs and breadcrumbs

    func log(_ severity: EmbraceLogSeverity) {
        api.log("watch \(severity) log", severity: severity, attributes: ["source": "button"])
        LifecycleLog.shared.record(.telemetry, "log sent", "severity=\(severity)")
    }

    func breadcrumb() {
        api.addBreadcrumb("watch breadcrumb", attributes: ["source": "button"])
        LifecycleLog.shared.record(.telemetry, "breadcrumb added")
    }

    // MARK: - Network

    func get() {
        run("GET", URLRequest(url: URL(string: "\(baseURL)/get?source=watch")!)) { session, request, done in
            session.dataTask(with: request, completionHandler: done)
        }
    }

    func post() {
        var request = URLRequest(url: URL(string: "\(baseURL)/post")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"source":"watch"}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        run("POST", request) { session, request, done in
            session.dataTask(with: request, completionHandler: done)
        }
    }

    func upload() {
        var request = URLRequest(url: URL(string: "\(baseURL)/post")!)
        request.httpMethod = "POST"
        run("upload", request) { session, request, done in
            session.uploadTask(with: request, from: Data(repeating: 0x41, count: 4096), completionHandler: done)
        }
    }

    func download() {
        run("download", URLRequest(url: URL(string: "\(baseURL)/bytes/2048")!)) { session, request, done in
            session.downloadTask(with: request) { _, response, error in done(nil, response, error) }
        }
    }

    private func run(
        _ label: String,
        _ request: URLRequest,
        make: (URLSession, URLRequest, @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionTask
    ) {
        LifecycleLog.shared.record(.telemetry, "\(label) request started", request.url?.absoluteString)
        let task = make(URLSession.shared, request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            LifecycleLog.shared.record(
                .telemetry,
                "\(label) request finished",
                error.map { "error: \($0.localizedDescription)" } ?? "status=\(status.map(String.init) ?? "-")"
            )
        }
        task.resume()
    }

    // MARK: - Crashes

    func crash(_ example: EmbraceExampleCrash) {
        LifecycleLog.shared.record(.telemetry, "crashing", "\(example)")
        EmbraceCrashHelper.crash(example: example)
    }

    func crashWithNSException() {
        LifecycleLog.shared.record(.telemetry, "crashing", "NSException")
        NSException(name: .genericException, reason: "Embrace watchOS test exception", userInfo: nil).raise()
    }

    func crashWithBadAccess() {
        LifecycleLog.shared.record(.telemetry, "crashing", "bad memory access")
        let pointer = UnsafeMutablePointer<Int>(bitPattern: 0x10)!
        pointer.pointee = 42
    }

    // MARK: - Memory

    /// Allocates and touches 50 MB that is never released, to reach memory warnings and,
    /// eventually, an out-of-memory termination.
    func allocate50MB() {
        let size = 50 * 1024 * 1024
        var block = Data(count: size)
        block.withUnsafeMutableBytes { buffer in
            // Touch every page so the memory is actually resident.
            for offset in stride(from: 0, to: size, by: 4096) {
                buffer[offset] = 1
            }
        }
        memoryBlocks.append(block)
        allocatedMB = memoryBlocks.count * 50
        LifecycleLog.shared.record(.telemetry, "allocated 50 MB", "total=\(allocatedMB) MB")
    }

    private func record(_ name: String, _ span: EmbraceSpan?) {
        LifecycleLog.shared.record(.telemetry, name, span.map { "spanId=\($0.context.spanId)" } ?? "SDK refused the span (not started?)")
    }
}

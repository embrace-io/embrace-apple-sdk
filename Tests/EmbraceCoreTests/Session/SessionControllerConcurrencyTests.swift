//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceCommonInternal
import EmbraceStorageInternal
import TestSupport
import XCTest

@testable import EmbraceCore
@testable import EmbraceUploadInternal

final class SessionControllerConcurrencyTests: XCTestCase {
    private let iterations = 300
    private var storage: EmbraceStorage!
    private var upload: EmbraceUpload!
    private var controller: SessionController!
    private let uploader = CountingUploader()
    private let sdkStateProvider = MockEmbraceSDKStateProvider()
    private let otel = MockOTelSignalsHandler()

    override func setUpWithError() throws {
        storage = try EmbraceStorage.createInMemoryDb()
        let endpoint = try XCTUnwrap(URL(string: "https://example.invalid"))
        upload = try EmbraceUpload(
            options: EmbraceUpload.Options(
                endpoints: .init(spansURL: endpoint, logsURL: endpoint, attachmentsURL: endpoint),
                cache: .init(storageMechanism: .inMemory(name: testName), enableBackgroundTasks: false),
                metadata: .init(apiKey: "apiKey", userAgent: "userAgent", deviceId: "12345678"),
                redundancy: .init(automaticRetryCount: -1),
                transport: MockUploadTransport()
            ),
            logger: MockLogger(),
            queue: DispatchQueue(label: "io.embrace.tests.sessionControllerConcurrency.upload")
        )
        controller = SessionController(
            storage: storage, upload: upload, uploader: uploader, config: nil, heartbeatInterval: 3600)
        sdkStateProvider.isEnabled = true
        controller.sdkStateProvider = sdkStateProvider
        controller.otel = otel
    }

    override func tearDownWithError() throws {
        controller.endSession()
        controller.queue.sync {}
        controller = nil
        storage.coreData.destroy()
        upload.cache.coreData.destroy()
    }

    func testConcurrentEndsQueueOneUpload() throws {
        var failures = 0
        for _ in 0..<iterations {
            let session = try XCTUnwrap(controller.startSession(state: .foreground))
            DispatchQueue.concurrentPerform(iterations: 2) { _ in
                self.controller.endSession()
            }
            if drainUploads() != [session.traceId: 1] {
                failures += 1
            }
        }
        XCTAssertEqual(failures, 0, "Incorrect upload counts in \(failures)/\(iterations) iterations")
    }

    func testHeartbeatCannotRestoreEndedSession() throws {
        var failures = 0
        for _ in 0..<iterations {
            _ = try XCTUnwrap(controller.startSession(state: .foreground))
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                if index == 0 {
                    self.controller.endSession()
                } else {
                    self.controller.update(heartbeat: Date())
                }
            }
            if controller.currentSession != nil || controller.currentSessionSpan != nil {
                failures += 1
                controller.endSession()
            }
            _ = drainUploads()
        }
        XCTAssertEqual(failures, 0, "Session left active in \(failures)/\(iterations) iterations")
    }

    func testConcurrentStartsQueueOneUploadForEveryStartedPart() throws {
        var failures = 0
        var duplicates = 0
        for _ in 0..<iterations {
            let previous = try XCTUnwrap(controller.startSession(state: .foreground))
            let started = EmbraceMutex<[String]>([previous.traceId])
            DispatchQueue.concurrentPerform(iterations: 2) { _ in
                if let session = self.controller.startSession(state: .foreground) {
                    started.withLock { $0.append(session.traceId) }
                }
            }
            controller.endSession()
            let uploads = drainUploads()
            let ids = started.safeValue
            if ids.count != 3 || uploads.count != 3 || ids.contains(where: { uploads[$0] != 1 }) {
                failures += 1
            }
            if uploads.values.contains(where: { $0 > 1 }) {
                duplicates += 1
            }
        }
        XCTAssertEqual(failures, 0, "Incorrect upload counts in \(failures)/\(iterations) iterations (\(duplicates) with duplicates)")
    }

    func testSpanEndCallbackCanReadCurrentSessionFromAnotherQueue() throws {
        let session = try XCTUnwrap(controller.startSession(state: .foreground))
        let controller = try XCTUnwrap(controller)
        otel.onSpanEndedCallback = { _ in
            let readFinished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                XCTAssertEqual(controller.currentSession?.id, session.id)
                XCTAssertNotNil(controller.currentSessionSpan)
                readFinished.signal()
            }
            XCTAssertEqual(readFinished.wait(timeout: .now() + 2), .success)
        }
        defer { otel.onSpanEndedCallback = nil }

        controller.endSession()
        XCTAssertNil(controller.currentSession)
    }

    private func drainUploads() -> [String: Int] {
        var counts: [String: Int] = [:]
        controller.queue.sync {
            counts = uploader.counts
            uploader.counts.removeAll()
        }
        return counts
    }

    private final class CountingUploader: SessionUploader {
        // Accessed only on the controller's serial upload queue.
        var counts: [String: Int] = [:]

        func uploadSession(_ session: EmbraceSession, storage: EmbraceStorage, upload: EmbraceUpload) {
            counts[session.traceId, default: 0] += 1
        }
    }
}

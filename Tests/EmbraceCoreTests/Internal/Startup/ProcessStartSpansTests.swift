//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceSemantics
import TestSupport
import XCTest

@testable import EmbraceCore

/// `emb-process-launch` and `emb-sdk-start-process` measure the SDK's own startup, so they are private
/// and don't use the app's custom span limit.
final class ProcessStartSpansTests: XCTestCase {

    private var processStartTime: Date?

    override func setUpWithError() throws {
        processStartTime = ProcessMetadata.startTime
        Embrace.stopAndClearClient()
    }

    override func tearDownWithError() throws {
        Embrace.stopAndClearClient()
        ProcessMetadata.startTime = processStartTime
    }

    func test_processStartSpans_arePrivate() throws {
        // when the SDK is started
        let (processLaunch, sdkStartProcess) = try startAndFetchSpans()

        // then both spans are private and keep their type
        for span in [processLaunch, sdkStartProcess] {
            XCTAssertEqual(span.attributes[SpanSemantics.keyPrivate] as? String, "true", span.name)
            XCTAssertEqual(span.type, .performance, span.name)
        }
    }

    func test_processStartSpans_keepHierarchyTimesAndStatus() throws {
        // when the SDK is started
        let before = Date()
        let (processLaunch, sdkStartProcess) = try startAndFetchSpans()
        let after = Date()

        // then `emb-process-launch` is a root span that starts with the process
        XCTAssertNil(processLaunch.parentSpanId)
        XCTAssertEqual(processLaunch.status, .ok)
        XCTAssertEqual(
            processLaunch.startTime.timeIntervalSince1970,
            try XCTUnwrap(processStartTime).timeIntervalSince1970,
            accuracy: 0.001
        )

        // and `emb-sdk-start-process` is its child, and starts with the SDK
        XCTAssertEqual(sdkStartProcess.parentSpanId, processLaunch.context.spanId)
        XCTAssertEqual(sdkStartProcess.context.traceId, processLaunch.context.traceId)
        XCTAssertGreaterThanOrEqual(sdkStartProcess.startTime, before)

        // and both end when the SDK finishes starting
        for span in [processLaunch, sdkStartProcess] {
            let endTime = try XCTUnwrap(span.endTime, span.name)
            XCTAssertGreaterThanOrEqual(endTime, sdkStartProcess.startTime, span.name)
            XCTAssertLessThanOrEqual(endTime, after, span.name)
        }
    }

    func test_processLaunchSpan_hasErrorStatus_whenProcessStartTimeIsUnknown() throws {
        // given a process whose start time can't be read
        ProcessMetadata.startTime = nil

        // when the SDK is started
        let (processLaunch, _) = try startAndFetchSpans()

        // then the span is still private and has an error status
        XCTAssertEqual(processLaunch.status, .error)
        XCTAssertEqual(processLaunch.attributes[SpanSemantics.keyPrivate] as? String, "true")
    }

    func test_processStartSpans_dontUseCustomSpanLimit() throws {
        // when the SDK is started
        _ = try startAndFetchSpans()

        // then no custom spans are counted
        let client = try XCTUnwrap(Embrace.client)
        let limiter = try XCTUnwrap(client.otel.limiter as? DefaultOtelSignalsLimiter)
        XCTAssertEqual(limiter.state.safeValue.user.customSpanCounter, 0)
    }

    func test_processStartSpans_arePrivateInPayload() throws {
        // when the SDK is started
        let (processLaunch, sdkStartProcess) = try startAndFetchSpans()

        // then the encoded payloads carry the private attribute
        for span in [processLaunch, sdkStartProcess] {
            let data = try JSONEncoder().encode(SpanPayload(from: span))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let attributes = try XCTUnwrap(json["attributes"] as? [[String: Any]])
            let privateAttribute = try XCTUnwrap(attributes.first { $0["key"] as? String == "emb.private" }, span.name)

            XCTAssertEqual(json["name"] as? String, span.name)
            XCTAssertEqual(privateAttribute["value"] as? String, "true", span.name)
        }
    }

    func test_appStartupSpans_areNotPrivate() throws {
        // when the SDK is started
        Embrace.startWithoutNetwork()

        // then the spans that measure the app's startup are not private
        let startupSpans = try fetchSpans(ofType: .startup)
        XCTAssertTrue(startupSpans.contains { $0.name.hasPrefix(SpanSemantics.Startup.parentName) })
        for span in startupSpans {
            XCTAssertNil(span.attributes[SpanSemantics.keyPrivate], span.name)
        }
    }

    /// Starts the SDK and returns both process start spans from storage.
    private func startAndFetchSpans() throws -> (processLaunch: EmbraceSpan, sdkStartProcess: EmbraceSpan) {
        Embrace.startWithoutNetwork()

        let spans = try fetchSpans(ofType: .performance)
        return (
            try XCTUnwrap(spans.first { $0.name == "emb-process-launch" }),
            try XCTUnwrap(spans.first { $0.name == "emb-sdk-start-process" })
        )
    }

    /// Storage writes and reads share a serial context, so the spans saved during `start()` are visible here.
    /// Spans are matched by session id because `fetchSpans(for:)` leaves out the ones that started after the
    /// last heartbeat, like `emb-process-launch` when the process start time is unknown.
    private func fetchSpans(ofType type: EmbraceType) throws -> [EmbraceSpan] {
        let client = try XCTUnwrap(Embrace.client)
        let session = try XCTUnwrap(client.sessionController.currentSession)
        return client.storage.fetchSpans(ofType: type, sessionId: session.id)
    }
}

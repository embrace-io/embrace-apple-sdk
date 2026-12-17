//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceSemantics
import TestSupport
import XCTest

@testable import EmbraceCore

/// Covers the step between "the service is in the options" and "a timeline exists": that a real
/// `Embrace.setup(...).start()` registers the recorder, so paths reach the log stamp and one
/// `emb-state-network` span lands on the part's payload.
final class NetworkStateRegistrationTests: IntegrationTestCase {

    private final class MockPathMonitor: NetworkPathMonitoring {
        var onPathUpdate: ((NetworkPathSnapshot, Date) -> Void)?
        func start() {}
        func cancel() {}

        func send(satisfied: Bool = true, wifi: Bool = false, cellular: Bool = false) {
            onPathUpdate?(
                NetworkPathSnapshot(isSatisfied: satisfied, usesWiFi: wifi, usesCellular: cellular),
                Date()
            )
        }
    }

    private var monitors: [MockPathMonitor] = []

    /// Every service these tests start, so teardown can stop them: `IntegrationTestCase` clears
    /// `Embrace.client` but does not stop capture services.
    private var startedServices: [NetworkStateCaptureService] = []

    override func tearDownWithError() throws {
        startedServices.forEach { $0.stop() }
        startedServices = []
        monitors = []
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private var monitor: MockPathMonitor! { monitors.last }

    @discardableResult
    private func startSDK() throws -> NetworkStateCaptureService {
        let service = NetworkStateCaptureService(createMonitor: { [weak self] in
            let monitor = MockPathMonitor()
            self?.monitors.append(monitor)
            return monitor
        })
        try Embrace.setup(
            options: Embrace.Options(
                captureServices: [service],
                crashReporter: nil
            )
        ).start()
        startedServices.append(service)
        return service
    }

    /// Ends the part and builds the payload the uploader would send.
    private func endSessionAndBuildPayload() throws -> [SpanPayload] {
        let client = try XCTUnwrap(Embrace.client)
        let session = try XCTUnwrap(client.sessionController.currentSession)

        // `start()` queues the unsent-data sweep on `processingQueue`, and the sweep reads the
        // current session id when it runs. If the part ends first, the sweep treats it as unsent
        // and deletes it (no upload is configured here).
        client.processingQueue.sync {}
        client.sessionController.endSession()

        let stored = try XCTUnwrap(client.storage.fetchSession(id: session.id))
        return SpansPayloadBuilder.build(for: stored, storage: client.storage).spans
    }

    // MARK: - Registration actually happened

    func testTheRecorderIsRegisteredSoPathsReachTheLogStamp() throws {
        try startSDK()

        monitor.send(wifi: true)

        // Reads through the state controller, which only knows about the recorder if `register`
        // ran. Deleting that call leaves the monitor working and the timeline invisible.
        let stamps = try XCTUnwrap(Embrace.client?.stateController.logAttributes)
        XCTAssertEqual(stamps["emb.state.network"]?.description, "wifi")
    }

    func testThePartPayloadCarriesOneNetworkStateSpan() throws {
        try startSDK()
        monitor.send(wifi: true)
        monitor.send(cellular: true)

        let spans = try endSessionAndBuildPayload()

        let stateSpans = spans.filter { $0.name == SpanSemantics.State.spanName(for: "network") }
        XCTAssertEqual(stateSpans.count, 1)
        let span = try XCTUnwrap(stateSpans.first)
        XCTAssertEqual(
            span.attributes.first { $0.key == SpanSemantics.State.keyInitialValue }?.value, "wifi")
        XCTAssertEqual(
            span.attributes.first { $0.key == SpanSemantics.State.keyTransitionCount }?.value, "1")
    }

    // MARK: - Registering twice would duplicate the state span

    func testRestartingTheServiceStillYieldsOneSpanOnThePart() throws {
        let service = try startSDK()
        monitor.send(wifi: true)

        service.stop()
        service.start()

        let spans = try endSessionAndBuildPayload()

        XCTAssertEqual(spans.filter { $0.name == SpanSemantics.State.spanName(for: "network") }.count, 1)
    }
}

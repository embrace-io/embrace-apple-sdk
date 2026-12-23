//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceCommonInternal
import TestSupport
import XCTest

@testable import EmbraceCore

#if os(watchOS)
    import WatchKit

    /// Records whether the session controller had already been driven at the moment it was notified.
    private final class SpyAppStateObserver: AppStateObserver {

        private let controller: MockSessionController

        private(set) var backgroundCalls: [(sessionEnded: Bool, sessionStarted: Bool)] = []
        private(set) var foregroundCalls: [(sessionEnded: Bool, sessionStarted: Bool)] = []

        init(controller: MockSessionController) {
            self.controller = controller
        }

        func appWillBackground(at time: Date) {
            backgroundCalls.append((controller.didCallEndSession, controller.didCallStartSession))
        }

        func appDidForeground(at time: Date) {
            foregroundCalls.append((controller.didCallEndSession, controller.didCallStartSession))
        }
    }

    final class WatchOSSessionLifecycleTests: XCTestCase {

        var mockController = MockSessionController()
        var lifecycle: WatchOSSessionLifecycle!
        var appState: WKApplicationState = .active

        override func setUpWithError() throws {
            lifecycle = makeLifecycle()
            lifecycle.setup()
        }

        private func makeLifecycle(launchGracePeriod: TimeInterval = 5.0) -> WatchOSSessionLifecycle {
            WatchOSSessionLifecycle(
                controller: mockController,
                launchGracePeriod: launchGracePeriod,
                applicationState: { [unowned self] in self.appState }
            )
        }

        override func tearDownWithError() throws {
            lifecycle = nil
        }

        // MARK: - Factory

        func test_createSessionLifecycle_returnsWatchOSSessionLifecycle() {
            let lifecycle = Embrace.createSessionLifecycle(controller: mockController)

            XCTAssertTrue(lifecycle is WatchOSSessionLifecycle)
        }

        // MARK: - Notifications

        func test_didBecomeActiveNotification_startsForegroundSession() {
            NotificationCenter.default.post(name: WKExtension.applicationDidBecomeActiveNotification, object: nil)

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
            XCTAssertEqual(lifecycle.currentState, .foreground)
        }

        func test_didEnterBackgroundNotification_startsBackgroundSession() {
            NotificationCenter.default.post(name: WKExtension.applicationDidEnterBackgroundNotification, object: nil)

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertEqual(mockController.currentSession?.state, .background)
            XCTAssertEqual(lifecycle.currentState, .background)
        }

        func test_willResignActiveNotification_endsForegroundPart_andStartsBackgroundPart() {
            mockController.startSession(state: .foreground)
            let foregroundPart = mockController.currentSession
            mockController.didCallStartSession = false

            NotificationCenter.default.post(name: WKExtension.applicationWillResignActiveNotification, object: nil)

            XCTAssertTrue(mockController.didCallEndSession)
            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertNotEqual(foregroundPart!.id, mockController.currentSession!.id)
            XCTAssertEqual(mockController.currentSession?.state, .background)
            XCTAssertEqual(lifecycle.currentState, .background)
        }

        func test_willResignActiveNotification_doesNotMarkTheSessionAsTerminated() {
            mockController.startSession(state: .foreground)

            NotificationCenter.default.post(name: WKExtension.applicationWillResignActiveNotification, object: nil)

            // Wrist-down, a notification banner or Siri: the app isn't terminated.
            XCTAssertFalse(mockController.didCallUpdateSession)
        }

        func test_willResignActive_thenDidEnterBackground_startsASingleBackgroundPart() {
            mockController.startSession(state: .foreground)
            let spy = SpyAppStateObserver(controller: mockController)
            lifecycle.setAppStateObserver(spy)

            NotificationCenter.default.post(name: WKExtension.applicationWillResignActiveNotification, object: nil)
            let backgroundPart = mockController.currentSession
            NotificationCenter.default.post(name: WKExtension.applicationDidEnterBackgroundNotification, object: nil)

            XCTAssertEqual(backgroundPart!.id, mockController.currentSession!.id)
            XCTAssertEqual(mockController.currentSession?.state, .background)
            XCTAssertEqual(spy.backgroundCalls.count, 1)
        }

        func test_wristDownThenUp_startsBackgroundPart_thenNewForegroundPart() {
            mockController.startSession(state: .foreground)
            let firstForegroundPart = mockController.currentSession

            NotificationCenter.default.post(name: WKExtension.applicationWillResignActiveNotification, object: nil)
            let backgroundPart = mockController.currentSession
            NotificationCenter.default.post(name: WKExtension.applicationDidBecomeActiveNotification, object: nil)

            XCTAssertEqual(backgroundPart?.state, .background)
            XCTAssertNotEqual(firstForegroundPart!.id, backgroundPart!.id)
            XCTAssertNotEqual(backgroundPart!.id, mockController.currentSession!.id)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
            XCTAssertEqual(mockController.currentUserSession?.id, firstForegroundPart?.userSessionId)
        }

        func test_wristDownRightAfterLaunch_thenUp_startsNewForegroundPart() {
            // Inside the launch grace period: only the first part is a cold start, so becoming
            // active again must start a new foreground part instead of relabeling the background one.
            mockController.nextSessionColdStart = true
            mockController.startSession(state: .foreground)
            mockController.nextSessionColdStart = false

            lifecycle.appWillResignActive()
            let backgroundPart = mockController.currentSession
            lifecycle.appDidBecomeActive()

            XCTAssertEqual(backgroundPart?.state, .background)
            XCTAssertNotEqual(backgroundPart!.id, mockController.currentSession!.id)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
            XCTAssertFalse(mockController.didCallUpdateSession)
        }

        func test_willResignActive_whenStopped_doesNotTouchTheSession() {
            mockController.startSession(state: .foreground)
            let session = mockController.currentSession
            mockController.didCallStartSession = false
            lifecycle.stop()

            lifecycle.appWillResignActive()

            XCTAssertFalse(mockController.didCallStartSession)
            XCTAssertEqual(session!.id, mockController.currentSession!.id)
            XCTAssertEqual(lifecycle.currentState, .background)
        }

        // MARK: - AppStateObserver ordering

        func test_appWillBackground_isNotifiedBeforeTheSessionIsTouched() {
            let spy = SpyAppStateObserver(controller: mockController)
            lifecycle.setAppStateObserver(spy)

            lifecycle.appDidEnterBackground()

            XCTAssertEqual(spy.backgroundCalls.count, 1)
            XCTAssertFalse(spy.backgroundCalls[0].sessionStarted)
            XCTAssertFalse(spy.backgroundCalls[0].sessionEnded)
        }

        func test_appDidForeground_isNotifiedAfterTheSessionIsStarted() {
            mockController.currentSession = nil
            let spy = SpyAppStateObserver(controller: mockController)
            lifecycle.setAppStateObserver(spy)

            lifecycle.appDidBecomeActive()

            XCTAssertEqual(spy.foregroundCalls.count, 1)
            XCTAssertTrue(spy.foregroundCalls[0].sessionStarted)
        }

        func test_appDidForeground_isNotifiedEvenWhenNoSessionWorkHappens() {
            let controllerless = WatchOSSessionLifecycle(controller: MockSessionController())
            controllerless.stop()
            let spy = SpyAppStateObserver(controller: mockController)
            controllerless.setAppStateObserver(spy)

            controllerless.appDidBecomeActive()

            XCTAssertEqual(spy.foregroundCalls.count, 1)
        }

        func test_appStateObserver_isHeldWeakly() {
            var spy: SpyAppStateObserver? = SpyAppStateObserver(controller: mockController)
            weak var weakSpy = spy
            lifecycle.setAppStateObserver(spy)
            spy = nil

            XCTAssertNil(weakSpy)
            lifecycle.appDidEnterBackground()
        }

        // MARK: - setup

        func test_setup_offTheMainThread_doesNotActivate() {
            let lifecycle = WatchOSSessionLifecycle(controller: mockController)
            let done = XCTestExpectation(description: "setup called off the main thread")
            Thread.detachNewThread {
                lifecycle.setup()
                done.fulfill()
            }
            wait(for: [done], timeout: .longTimeout)

            XCTAssertFalse(lifecycle.active)
            XCTAssertEqual(lifecycle.currentState, .background)
        }

        // MARK: - startSession

        func test_startSession_whenControllerIsNil_doesNothing() {
            var controller: MockSessionController? = MockSessionController()
            lifecycle = WatchOSSessionLifecycle(controller: controller!)
            controller = nil

            lifecycle.startSession()

            XCTAssertNil(lifecycle.controller)
        }

        func test_startSession_whenStopped_doesNothing() {
            lifecycle.stop()

            lifecycle.startSession()

            XCTAssertFalse(mockController.didCallStartSession)
        }

        func test_startSession_inForegroundLaunch_startsForegroundSession() {
            lifecycle.startSession()

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
        }

        func test_startSession_inBackgroundLaunch_startsBackgroundSession() {
            appState = .background
            lifecycle.setup()

            lifecycle.startSession()

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertEqual(mockController.currentSession?.state, .background)
        }

        func test_startSession_afterBecomingActive_startsForegroundSession() {
            lifecycle.appDidBecomeActive()
            mockController.didCallStartSession = false

            lifecycle.startSession()

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
        }

        func test_startSession_whenControllerHasCurrentSession_callsEndSession_andThenStartSession() {
            mockController.startSession(state: .foreground)

            lifecycle.startSession()

            XCTAssertTrue(mockController.didCallEndSession)
            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
        }

        // MARK: - endSession

        func test_endSession_whenControllerIsNil_doesNothing() {
            var controller: MockSessionController? = MockSessionController()
            lifecycle = WatchOSSessionLifecycle(controller: controller!)
            controller = nil

            lifecycle.endSession()

            XCTAssertNil(lifecycle.controller)
        }

        func test_endSession_whenControllerHasNoCurrentSession_doesNotCallEndSession() {
            XCTAssertNil(mockController.currentSession)

            lifecycle.endSession()

            XCTAssertFalse(mockController.didCallEndSession)
        }

        func test_endSession_whenControllerHasCurrentSession_callsEndSession() {
            mockController.startSession(state: .foreground)

            lifecycle.endSession()

            XCTAssertTrue(mockController.didCallEndSession)
        }

        // MARK: - appDidBecomeActive

        func test_appDidBecomeActive_whenControllerIsNil_doesNothing() {
            var controller: MockSessionController? = MockSessionController()
            lifecycle = WatchOSSessionLifecycle(controller: controller!)
            controller = nil

            lifecycle.appDidBecomeActive()

            XCTAssertNil(lifecycle.controller)
        }

        func test_appDidBecomeActive_hasNoCurrentSession_startsForegroundSession() {
            XCTAssertNil(mockController.currentSession)

            lifecycle.appDidBecomeActive()

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
        }

        func test_appDidBecomeActive_hasCurrentSession_withStateForeground_doesNothing() {
            mockController.startSession(state: .foreground)
            let session = mockController.currentSession
            mockController.didCallStartSession = false

            lifecycle.appDidBecomeActive()

            XCTAssertFalse(mockController.didCallStartSession)
            XCTAssertEqual(session!.id, mockController.currentSession!.id)
        }

        func test_appDidBecomeActive_coldStartUnknownSession_insideGracePeriod_updatesItToForeground() {
            mockController.nextSessionColdStart = true
            mockController.startSession(state: .unknown)
            let session = mockController.currentSession
            mockController.didCallStartSession = false

            var receivedState: SessionState?
            mockController.onUpdateSession { _, state, _ in
                receivedState = state
            }

            lifecycle.appDidBecomeActive()

            XCTAssertEqual(session!.id, mockController.currentSession!.id)
            XCTAssertFalse(mockController.didCallStartSession)
            XCTAssertTrue(mockController.didCallUpdateSession)
            XCTAssertEqual(receivedState, .foreground)
        }

        func test_appDidBecomeActive_coldStartBackgroundSession_insideGracePeriod_updatesItToForeground() {
            mockController.nextSessionColdStart = true
            mockController.startSession(state: .background)
            let session = mockController.currentSession
            mockController.didCallStartSession = false

            lifecycle.appDidBecomeActive()

            XCTAssertEqual(session!.id, mockController.currentSession!.id)
            XCTAssertFalse(mockController.didCallStartSession)
            XCTAssertFalse(mockController.didCallEndSession)
            XCTAssertTrue(mockController.didCallUpdateSession)
        }

        func test_appDidBecomeActive_coldStartSession_afterGracePeriod_startsNewForegroundSession() {
            lifecycle = makeLifecycle(launchGracePeriod: 0)
            lifecycle.setup()

            mockController.nextSessionColdStart = true
            mockController.startSession(state: .unknown)
            let session = mockController.currentSession
            mockController.didCallStartSession = false

            lifecycle.appDidBecomeActive()

            XCTAssertNotEqual(session!.id, mockController.currentSession!.id)
            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertTrue(mockController.didCallEndSession)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
            XCTAssertFalse(mockController.didCallUpdateSession)
        }

        func test_appDidBecomeActive_hasCurrentSession_withColdStartFalse_startsNewForegroundSession() {
            mockController.nextSessionColdStart = false
            mockController.startSession(state: .background)
            let session = mockController.currentSession

            lifecycle.appDidBecomeActive()

            XCTAssertTrue(mockController.didCallEndSession)
            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertNotEqual(session!.id, mockController.currentSession!.id)
            XCTAssertEqual(mockController.currentSession?.state, .foreground)
        }

        // MARK: - appDidEnterBackground

        func test_appDidEnterBackground_whenControllerIsNil_doesNothing() {
            var controller: MockSessionController? = MockSessionController()
            lifecycle = WatchOSSessionLifecycle(controller: controller!)
            controller = nil

            lifecycle.appDidEnterBackground()

            XCTAssertNil(lifecycle.controller)
        }

        func test_appDidEnterBackground_hasNoCurrentSession_startsBackgroundSession() {
            XCTAssertNil(mockController.currentSession)

            lifecycle.appDidEnterBackground()

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertFalse(mockController.didCallEndSession)
            XCTAssertEqual(mockController.currentSession?.state, .background)
        }

        func test_appDidEnterBackground_hasCurrentSession_withStateBackground_doesNothing() {
            mockController.startSession(state: .background)
            let session = mockController.currentSession
            mockController.didCallStartSession = false

            lifecycle.appDidEnterBackground()

            XCTAssertFalse(mockController.didCallStartSession)
            XCTAssertFalse(mockController.didCallEndSession)
            XCTAssertEqual(session!.id, mockController.currentSession!.id)
        }

        func test_appDidEnterBackground_hasCurrentSession_withStateForeground_startsNewBackgroundSession() {
            mockController.startSession(state: .foreground)
            let session = mockController.currentSession

            lifecycle.appDidEnterBackground()

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertTrue(mockController.didCallEndSession)
            XCTAssertNotEqual(session!.id, mockController.currentSession!.id)
            XCTAssertEqual(mockController.currentSession?.state, .background)
        }

        func test_appDidEnterBackground_hasCurrentSession_withStateUnknown_startsNewBackgroundSession() {
            mockController.startSession(state: .unknown)
            let session = mockController.currentSession

            lifecycle.appDidEnterBackground()

            XCTAssertTrue(mockController.didCallStartSession)
            XCTAssertNotEqual(session!.id, mockController.currentSession!.id)
            XCTAssertEqual(mockController.currentSession?.state, .background)
        }

        // MARK: - currentState

        func test_currentState_defaultValue() {
            let lifecycle = WatchOSSessionLifecycle(controller: mockController)

            XCTAssertEqual(lifecycle.currentState, .background)
        }

        func test_currentState_afterSetup_whenActive_isForeground() {
            appState = .active
            lifecycle.setup()

            XCTAssertEqual(lifecycle.currentState, .foreground)
        }

        func test_currentState_afterSetup_whenInactive_isForeground() {
            appState = .inactive
            lifecycle.setup()

            XCTAssertEqual(lifecycle.currentState, .foreground)
        }

        func test_currentState_afterSetup_whenInBackground_isBackground() {
            appState = .background
            lifecycle.setup()

            XCTAssertEqual(lifecycle.currentState, .background)
        }

        func test_currentState_setupAgainAfterBecomingActive_isForeground() {
            // A background launch, and the SDK is started once the app is on screen.
            appState = .background
            lifecycle.setup()
            appState = .active

            lifecycle.setup()

            XCTAssertEqual(lifecycle.currentState, .foreground)
        }

        func test_currentState_withRealApplicationState_isKnown() {
            let lifecycle = WatchOSSessionLifecycle(controller: mockController)

            lifecycle.setup()

            XCTAssertNotEqual(lifecycle.currentState, .unknown)
        }
    }

#endif

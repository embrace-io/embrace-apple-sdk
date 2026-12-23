//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if os(watchOS)
    import EmbraceCommonInternal
    import Foundation
    import WatchKit

    /// Starts and ends session parts from the watchOS app lifecycle notifications.
    final class WatchOSSessionLifecycle: SessionLifecycle {

        var active: Bool = false
        weak var controller: SessionControllable?
        var currentState: SessionState = .background

        private weak var appStateObserver: AppStateObserver?

        func setAppStateObserver(_ observer: AppStateObserver?) {
            appStateObserver = observer
        }
        let launchGracePeriod: TimeInterval

        init(controller: SessionControllable, launchGracePeriod: TimeInterval = 5.0) {
            self.controller = controller
            self.launchGracePeriod = launchGracePeriod

            listenForAppLifecycle()
        }

        func setup() {
            // MUST BE DONE ON THE MAIN THREAD!!!
            guard Thread.isMainThread else {
                return
            }

            currentState = .unknown

            active = true
        }

        func stop() {
            active = false
        }

        func startSession() {
            guard active else {
                return
            }

            controller?.startSession(state: currentState)
        }

        func endSession() {
            guard active else {
                return
            }

            // there's always an active session!
            // starting a new session will end the current one (if any)
            controller?.startSession(state: currentState)
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }

    extension WatchOSSessionLifecycle {

        private func listenForAppLifecycle() {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(appDidBecomeActive),
                name: WKExtension.applicationDidBecomeActiveNotification,
                object: nil
            )

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(appDidEnterBackground),
                name: WKExtension.applicationDidEnterBackgroundNotification,
                object: nil
            )

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(appWillTerminate),
                name: WKExtension.applicationWillResignActiveNotification,
                object: nil
            )
        }

        /// Application state is now in foreground
        @objc func appDidBecomeActive() {
            let now = Date()
            currentState = .foreground

            // Deferred so it lands after the session work below, in the new part when one starts, and
            // still runs on every early return: each of those is a foreground too.
            defer {
                appStateObserver?.appDidForeground(at: now)
            }

            guard let controller = controller,
                active
            else {
                return
            }

            if let currentSession = controller.currentSession {

                if currentSession.state == .foreground {
                    // if current session is already foreground, do nothing
                    return
                }

                if currentSession.coldStart && Date().timeIntervalSince(currentSession.startTime) <= launchGracePeriod {
                    // if this is the first session and we're still
                    // inside the launch grace period
                    // swap the session state to foreground and keep it
                    controller.update(state: .foreground)

                } else {
                    // otherwise just start a new foreground session
                    // and end the current background session
                    // (if the config is disabled, the background session
                    // should be dropped and not be sent)
                    controller.startSession(state: .foreground)
                }

            } else {
                // create initial session marked as foreground
                controller.startSession(state: .foreground)
            }
        }

        /// Application state is now in the background
        @objc func appDidEnterBackground() {
            let now = Date()
            currentState = .background

            // Called *before* the session work below, so the outgoing part is still open and an
            // observer can still record into it. Anything downstream — the notifications
            // `SessionController` posts, `onSessionWillEnd` — runs after the part's spans have
            // already been closed.
            appStateObserver?.appWillBackground(at: now)

            guard let controller = controller,
                active
            else {
                return
            }

            // if current session is already background, do nothing
            if let currentSession = controller.currentSession,
                currentSession.state == .background
            {
                return
            }

            // start new background session
            controller.startSession(state: .background)
        }

        /// Marks the current session as terminated by the user. This will not end the current session.
        /// This session will not be marked as a "clean exit".
        @objc func appWillTerminate() {
            controller?.update(appTerminated: true)
        }
    }

#endif

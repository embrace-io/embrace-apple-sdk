//
//  Copyright © 2024 Embrace Mobile, Inc. All rights reserved.
//

import Foundation

extension URLSessionTask {
    private struct AssociatedKeys {
        static var embraceCaptured: UInt8 = 0
        static var embraceData: UInt8 = 1
        static var embraceStartTime: UInt8 = 2
    }

    var embraceCaptured: Bool {
        get {
            if let value = objc_getAssociatedObject(self, &AssociatedKeys.embraceCaptured) as? NSNumber {
                return value.boolValue
            }

            return false
        }

        set {
            let value: NSNumber = NSNumber(booleanLiteral: newValue)
            objc_setAssociatedObject(
                self,
                &AssociatedKeys.embraceCaptured,
                value,
                .OBJC_ASSOCIATION_RETAIN)
        }
    }

    /// Stores the accumulated response body data for a `URLSessionTask`.
    ///
    /// This is primarily used when network body capture is enabled.
    ///
    /// - Warning: Access to this property must be synchronized externally (e.g., using `DispatchQueue` or `UnfairLock`)
    /// to ensure thread safety, since `URLSessionTask` is shared across threads.
    var embraceData: Data? {
        get {
            return objc_getAssociatedObject(
                self,
                &AssociatedKeys.embraceData) as? Data
        }
        set {
            objc_setAssociatedObject(
                self,
                &AssociatedKeys.embraceData,
                newValue,
                .OBJC_ASSOCIATION_COPY)
        }
    }

    var embraceStartTime: Date? {
        get {
            return objc_getAssociatedObject(
                self,
                &AssociatedKeys.embraceStartTime) as? Date
        }
        set {
            objc_setAssociatedObject(
                self,
                &AssociatedKeys.embraceStartTime,
                newValue,
                .OBJC_ASSOCIATION_RETAIN)
        }
    }

    var isBackgroundTask: Bool {
        [
            "__NSCFBackgroundAVAggregateAssetDownloadTask",
            "__NSCFBackgroundAVAggregateAssetDownloadTaskNoChildTask",
            "__NSCFBackgroundAVAssetDownloadTask",
            "__NSCFBackgroundDataTask",
            "__NSCFBackgroundDownloadTask",
            "__NSCFBackgroundSessionTask",
            "__NSCFBackgroundUploadTask"
        ]
        .contains(String(describing: type(of: self)))
    }
}

#if os(watchOS)
    extension URLSessionTask {
        private struct WatchOSAssociatedKeys {
            static var embraceIgnored: UInt8 = 0
        }

        /// Whether the task was created by watchOS on behalf of another task, rather than by the app.
        /// Ignored tasks are never captured, neither when they're created nor when they're resumed.
        var embraceIgnored: Bool {
            get {
                if let value = objc_getAssociatedObject(self, &WatchOSAssociatedKeys.embraceIgnored) as? NSNumber {
                    return value.boolValue
                }

                return false
            }

            set {
                objc_setAssociatedObject(
                    self,
                    &WatchOSAssociatedKeys.embraceIgnored,
                    NSNumber(booleanLiteral: newValue),
                    .OBJC_ASSOCIATION_RETAIN)
            }
        }

        /// Whether this is the task watchOS creates to carry out a request through its background networking
        /// stack. watchOS creates one for every request the app sends.
        ///
        /// It's never created through a public `URLSession` method, so its session can't be checked and
        /// it's recognized by its class name instead. If that name changes, these tasks are captured again,
        /// but no request made by the app is ever skipped.
        var isWatchOSInternalBackgroundTask: Bool {
            String(describing: type(of: self)) == "__NSCFBackgroundDataTask"
        }
    }

    extension URLSession {
        /// Whether this is a session watchOS creates internally to perform the app's requests.
        ///
        /// The delegate of those sessions is always another `URLSession`. The delegate of an app's session is
        /// the SDK's delegate proxy, the app's own delegate, or `nil`.
        var isWatchOSInternalSession: Bool {
            delegate is URLSession
        }
    }
#endif

//
//  Copyright © 2024 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceCaptureService
import EmbraceCommonInternal
import EmbraceSemantics
import Foundation

/// Service that generates OpenTelemetry span events when the application receives a low memory warning.
public final class LowMemoryWarningCaptureService: CaptureService {

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override func onInstall() {
        // hardcoded string so we don't have to use UIApplication
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didReceiveMemoryWarning),
            name: NSNotification.Name("UIApplicationDidReceiveMemoryWarningNotification"),
            object: nil
        )
    }

    @objc func didReceiveMemoryWarning(notification: Notification) {
        guard isActive else {
            return
        }

        _ = try? otel?.addInternalSessionEvent(
            name: SpanEventSemantics.LowMemory.name,
            type: .lowMemory
        )
    }
}

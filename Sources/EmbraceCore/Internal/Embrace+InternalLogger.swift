//
//  Copyright © 2025 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceSemantics

extension Embrace {
    package static func setLogLevel(_ logLevel: EmbraceLogLevel) {
        Embrace.logger.level = logLevel
    }
}

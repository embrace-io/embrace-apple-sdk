//
//  Copyright © 2025 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceCommonInternal

extension Embrace: EmbraceSDKStateProvider {
    package var isEnabled: Bool {
        return isSDKEnabled
    }
}

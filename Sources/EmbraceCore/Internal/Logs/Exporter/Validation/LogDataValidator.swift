//
//  Copyright © 2024 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceOTelInternal
import Foundation
import OpenTelemetrySdk

protocol LogDataValidator {

    func validate(data: inout ReadableLogRecord) -> Bool

}

//
//  Copyright © 2025 Embrace Mobile, Inc. All rights reserved.
//

import EmbraceCommonInternal
import EmbraceStorageInternal
import Foundation

struct MetricKitCaptureServiceOptions {
    let payloadProvider: MetricKitPayloadProvider?
    let metadataFetcher: EmbraceStorageMetadataFetcher?
    let stateProvider: EmbraceMetricKitStateProvider?
}

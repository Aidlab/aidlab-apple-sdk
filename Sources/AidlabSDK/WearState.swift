//
//  Created by Jakub Domaszewicz on 23/12/2023.
//  Copyright © 2023-2024 Aidlab. All rights reserved.
//

import AidlabCore
import Foundation

public enum WearState: Sendable {
    init(wearState: AidlabCore.WearState) {
        switch wearState {
        case AidlabCore.wearStatePlacedProperly:
            self = .placedProperly
        case AidlabCore.wearStatePlacedUpsideDown:
            self = .placedUpsideDown
        case AidlabCore.wearStateLoose:
            self = .loose
        case AidlabCore.wearStateDetached:
            self = .detached
        case AidlabCore.wearStateUnknown:
            self = .unknown
        case AidlabCore.wearStateUnsettled:
            self = .unsettled
        default:
            self = .unknown
        }
    }

    case placedProperly
    case placedUpsideDown
    case loose
    case detached
    case unknown
    case unsettled
}

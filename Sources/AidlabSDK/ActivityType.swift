//
//  Created by Jakub Domaszewicz on 23/12/2023.
//  Copyright © 2023-2024 Aidlab. All rights reserved.
//

import AidlabCore
import Foundation

public enum ActivityType: Sendable {
    init(activityType: AidlabCore.ActivityType) {
        switch activityType {
        case AidlabCore.activityTypeUnknown:
            self = .unknown
        case AidlabCore.activityTypeAutomotive:
            self = .automotive
        case AidlabCore.activityTypeWalking:
            self = .walking
        case AidlabCore.activityTypeRunning:
            self = .running
        case AidlabCore.activityTypeCycling:
            self = .cycling
        case AidlabCore.activityTypeStill:
            self = .still
        default:
            self = .unknown
        }
    }

    case unknown
    case automotive
    case walking
    case running
    case cycling
    case still
}

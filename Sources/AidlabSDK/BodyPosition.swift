//
//  Created by Jakub Domaszewicz on 23/12/2023.
//  Copyright © 2023-2024 Aidlab. All rights reserved.
//

import AidlabCore
import Foundation

public enum BodyPosition: Sendable {
    init(bodyPosition: AidlabCore.BodyPosition) {
        switch bodyPosition {
        case AidlabCore.bodyPositionUnknown:
            self = .unknown
        case AidlabCore.bodyPositionProne:
            self = .prone
        case AidlabCore.bodyPositionSupine:
            self = .supine
        case AidlabCore.bodyPositionLeftSide:
            self = .leftSide
        case AidlabCore.bodyPositionRightSide:
            self = .rightSide
        default:
            self = .unknown
        }
    }

    case unknown
    case prone
    case supine
    case leftSide
    case rightSide
}

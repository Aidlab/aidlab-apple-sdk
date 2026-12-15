//
//  Created by Jakub Domaszewicz on 23/12/2023.
//  Copyright © 2023-2024 Aidlab. All rights reserved.
//

import AidlabCore
import Foundation

enum SyncState: Sendable {
    init?(syncState: AidlabCore.SyncState) {
        switch syncState {
        case AidlabCore.syncStateStart:
            self = .start
        case AidlabCore.syncStateEnd:
            self = .end
        case AidlabCore.syncStateStop:
            self = .stop
        case AidlabCore.syncStateEmpty:
            self = .empty
        case AidlabCore.syncStateUnavailable:
            self = .unavailable
        default:
            return nil
        }
    }

    case start
    case end
    case stop
    case empty
    case unavailable
}

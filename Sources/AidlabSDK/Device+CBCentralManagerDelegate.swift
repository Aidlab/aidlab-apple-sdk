//
//  Created by Jakub Domaszewicz on 21/12/2023.
//  Copyright © 2023-2024 Aidlab. All rights reserved.
//

import CoreBluetooth
import Foundation

extension Device {
    func notifyDidFailToConnect(error: Error?) {
        onMainQueue { [self] in
            if let forwarding = transport as? CoreBluetoothLifecycleForwarding {
                forwarding.notifyDidFailToConnect(error: error)
                return
            }
            let resolvedError = error.map(AidlabError.fromTransport) ?? AidlabError.transport("Fail to connect")
            connection?.didReceiveError(resolvedError)
        }
    }

    func notifyDidConnect() {
        onMainQueue { [self] in
            (transport as? CoreBluetoothLifecycleForwarding)?.notifyDidConnect()
        }
    }

    func notifyDidDisconnect(timestamp _: CFAbsoluteTime? = nil, isReconnecting: Bool? = nil, error: Error?) {
        onMainQueue { [self] in
            if let forwarding = transport as? CoreBluetoothLifecycleForwarding {
                forwarding.notifyDidDisconnect(isReconnecting: isReconnecting == true, error: error)
                return
            }
            handleDisconnected(reason: .deviceDisconnected)
        }
    }
}

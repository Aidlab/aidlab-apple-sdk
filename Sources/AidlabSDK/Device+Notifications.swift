import CoreBluetooth
import Foundation

package protocol ConfirmedNotifications: AidlabTransport {
    func startNotifications(_ uuid: CBUUID, service: CBUUID?, onReady: (() -> Void)?,
                            onData: @escaping (Data) -> Void, onError: @escaping (Error) -> Void)
}

extension Device {
    /// Stop delivery immediately, including callbacks already queued by the radio.
    @MainActor
    package func disconnectNotifications() {
        stopAllNotifications()
        disconnect()
    }

    /// A notification-only peripheral skips the Aidlab firmware handshake.
    @MainActor
    package func connectNotifications(service: String, characteristic: String, delegate: ConnectionDelegate,
                                      autoReconnect: Bool = false,
                                      onData: @escaping @MainActor (Data) -> Void) async throws {
        try await openConnection(delegate, autoReconnect: autoReconnect, notifications: { device in
            device.startNotify(uuid: CBUUID(string: characteristic), required: true,
                               confirmService: CBUUID(string: service)) { data in
                MainActor.assumeIsolated { onData(data) }
            }
        })
    }
}

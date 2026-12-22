@preconcurrency import CoreBluetooth
import Foundation

public protocol AidlabTransport: AnyObject {
    var address: UUID { get }
    var name: String? { get }
    var rssi: NSNumber { get set }

    /// Negotiated ATT MTU minus its 3-byte header, capped at 512 bytes.
    var mtuSize: Int { get }

    /// Called when the transport disconnects (including failures) after `connect`.
    /// - Note: The callback can be invoked on an arbitrary queue.
    var onDisconnect: ((DisconnectReason, Error?) -> Void)? { get set }

    func connect(completion: @escaping (Result<Void, Error>) -> Void)
    func disconnect()

    func readCharacteristic(_ uuid: CBUUID, completion: @escaping (Result<Data, Error>) -> Void)
    func writeCharacteristic(_ uuid: CBUUID, data: Data, withResponse: Bool, completion: @escaping (Result<Void, Error>) -> Void)

    func startNotifications(_ uuid: CBUUID, onData: @escaping (Data) -> Void, onError: @escaping (Error) -> Void)
    func stopNotifications(_ uuid: CBUUID)

    /// Whether the connected peripheral has the characteristic; read after `connect` completes.
    /// Defaults to `false`, which keeps the standard recording format.
    func hasCharacteristic(_ uuid: CBUUID, service: CBUUID) -> Bool
}

public extension AidlabTransport {
    func hasCharacteristic(_: CBUUID, service _: CBUUID) -> Bool { false }
}

protocol CoreBluetoothLifecycleForwarding: AnyObject {
    func notifyDidConnect()
    func notifyDidFailToConnect(error: Error?)
    func notifyDidDisconnect(isReconnecting: Bool, error: Error?)
}

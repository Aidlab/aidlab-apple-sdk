import Foundation

public struct OxygenSaturation: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    /// Percentage points, e.g. 98 for 98%.
    public let percent: Float
}

public struct Plethysmogram: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let amplitudeRaw: UInt8
}

public enum PulsoximeterMeasurement: CaseIterable, Sendable { case heartRate, spo2, plethysmogram }

public enum PulsoximeterContact: Sendable { case probeUnplugged, noFinger, worn }

public struct PulsoximeterStatus: Sendable {
    public let contact: PulsoximeterContact
    /// Battery percentage, when the firmware reports it.
    public let batteryLevel: Int?
}

/// The callbacks name the `Pulsoximeter` that `connect` was called on. Callbacks arrive on the main queue.
public protocol PulsoximeterDelegate: AnyObject {
    func didReceiveError(_ pulsoximeter: Pulsoximeter, error: AidlabError)
    func didConnect(_ pulsoximeter: Pulsoximeter)
    func didDisconnect(_ pulsoximeter: Pulsoximeter, reason: DisconnectReason)
    func deviceIsReconnecting(_ pulsoximeter: Pulsoximeter)
    func didReceiveHeartRate(_ sample: HeartRate)
    func didReceiveOxygenSaturation(_ sample: OxygenSaturation)
    func didReceivePlethysmogram(_ sample: Plethysmogram)
    /// Called for each complete notification, even when the probe is off.
    func didReceiveStatus(_ pulsoximeter: Pulsoximeter, status: PulsoximeterStatus)
}

public extension PulsoximeterDelegate {
    func didConnect(_: Pulsoximeter) {}
    func didDisconnect(_: Pulsoximeter, reason _: DisconnectReason) {}
    func deviceIsReconnecting(_: Pulsoximeter) {}
    func didReceiveHeartRate(_ sample: HeartRate) {}
    func didReceiveOxygenSaturation(_ sample: OxygenSaturation) {}
    func didReceivePlethysmogram(_ sample: Plethysmogram) {}
    func didReceiveStatus(_: Pulsoximeter, status _: PulsoximeterStatus) {}
}

/// Use the selected scan result.
@MainActor
public final class Pulsoximeter {
    private final class Connection: ConnectionDelegate {
        let pulsoximeter: Pulsoximeter
        let delegate: PulsoximeterDelegate

        init(_ pulsoximeter: Pulsoximeter, _ delegate: PulsoximeterDelegate) {
            self.pulsoximeter = pulsoximeter
            self.delegate = delegate
        }

        func didConnect() { delegate.didConnect(pulsoximeter) }
        func deviceIsReconnecting() { delegate.deviceIsReconnecting(pulsoximeter) }
        func didDisconnect(reason: DisconnectReason) { delegate.didDisconnect(pulsoximeter, reason: reason) }
        func didReceiveError(_ error: AidlabError) { delegate.didReceiveError(pulsoximeter, error: error) }
    }

    private var delegate: PulsoximeterDelegate? { (device.connection as? Connection)?.delegate }
    private let context: ReadingContext
    private let device: Device
    /// Readable inside delegate callbacks.
    public nonisolated var address: UUID { device.address }
    public var name: String? { device.name }
    public var rssi: Int { device.rssi.intValue }
    /// Whether connection setup has completed and the link remains open.
    public var isConnected: Bool { device.connectionPhase == .connected && device.resetReason == nil }

    init(device: Device) {
        self.device = device
        context = ReadingContext(deviceID: device.address, acquisition: .live, timeOrigin: .host)
    }

    /// For transports of this package: `connect` needs one that confirms notifications.
    package convenience init(transport: AidlabTransport) {
        self.init(device: Device(transport: transport))
    }

    fileprivate nonisolated static func matches(name: String?) -> Bool {
        guard let name else { return false }
        // Existing OEM units still advertise the factory name.
        return name.localizedCaseInsensitiveContains("BerryMed") || name.localizedCaseInsensitiveContains("Pulsoximeter")
    }

    public func connect(delegate: PulsoximeterDelegate) async throws {
        try await open(delegate, autoReconnect: false)
    }

#if !os(Linux)
    @available(iOS 17, macOS 14, macCatalyst 17, tvOS 17, watchOS 10, *)
    public func connect(delegate: PulsoximeterDelegate, autoReconnect: Bool) async throws {
        try await open(delegate, autoReconnect: autoReconnect)
    }
#endif

    private func open(_ delegate: PulsoximeterDelegate, autoReconnect: Bool) async throws {
        try await device.connectNotifications(service: "49535343-FE7D-4AE5-8FA9-9FAFD205E455",
                                              characteristic: "49535343-1E4D-4BD9-BA61-23C647249616",
                                              delegate: Connection(self, delegate), autoReconnect: autoReconnect) { [weak self] data in
            guard let self else { return }
            do throws(AidlabError) {
                try self.receive(Array(data), receivedAtMs: UInt64(Date().timeIntervalSince1970 * 1000))
            } catch {
                self.delegate?.didReceiveError(self, error: error)
            }
        }
    }

    public func disconnect() { device.disconnectNotifications() }

    public func supports(_ measurement: PulsoximeterMeasurement, mode: CollectionMode = .live) -> Bool {
        mode == .live
    }

    func receive(_ bytes: [UInt8], receivedAtMs time: UInt64) throws(AidlabError) {
        guard bytes.count >= 5 else { throw .invalidData("Incomplete Pulsoximeter notification") }
        let contact: PulsoximeterContact = bytes[0] & 0x20 != 0 ? .probeUnplugged : bytes[2] & 0x10 != 0 ? .noFinger : .worn
        delegate?.didReceiveStatus(self, status: PulsoximeterStatus(contact: contact,
                                                                    batteryLevel: bytes.count >= 7 ? Int(bytes[5]) : nil))
        guard contact == .worn else { return }
        delegate?.didReceivePlethysmogram(Plethysmogram(context: context, timestampMs: time, amplitudeRaw: bytes[1]))
        if bytes[4] != 127 {
            delegate?.didReceiveOxygenSaturation(OxygenSaturation(context: context, timestampMs: time, percent: Float(bytes[4])))
        }
        let bpm = Int(bytes[3]) | (Int(bytes[2] & 0x40) << 1)
        if bytes[2] & 0x20 == 0 && bpm != 255 {
            delegate?.didReceiveHeartRate(HeartRate(context: context, timestampMs: time, bpm: bpm))
        }
    }
}

#if !os(Linux)
public extension ScanTarget {
    /// A known peripheral ID also works when the unit omits its advertised name.
    static func pulsoximeter(address: UUID? = nil, _ found: @escaping @MainActor (Pulsoximeter) -> Void) -> Self {
        Self(services: [], matches: { id, name, _ in
            if let address { return id == address }
            return Pulsoximeter.matches(name: name)
        }, deliver: { found(Pulsoximeter(device: $0)) })
    }
}
#endif

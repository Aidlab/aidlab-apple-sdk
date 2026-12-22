import Foundation

public enum CollectionMode: Sendable { case live, store }

/// Measurements known to the Aidlab family. Use supports after connecting to check a particular unit.
public enum AidlabMeasurement: CaseIterable, Sendable {
    case heartRate, ecg, rr, respiration, respirationRate, skinTemperature, eda, steps, bodyPosition
    case accelerometer, gyroscope, magnetometer, quaternion, orientation, soundVolume, pressure, gps
}

public struct AidlabCapabilities: Sendable {
    public let live: Set<AidlabMeasurement>
    public let store: Set<AidlabMeasurement>
    public let events: Set<EventType>

    init(live: Set<AidlabMeasurement>, store: Set<AidlabMeasurement>, events: Set<EventType> = []) {
        self.live = live
        self.store = store
        self.events = events
    }

    static let disconnected = Self(live: [], store: [])

    fileprivate func validate(_ measurements: [AidlabMeasurement], mode: CollectionMode) throws(AidlabError) {
        let available = mode == .live ? live : store
        if let measurement = measurements.first(where: { !available.contains($0) }) {
            throw .unsupportedMeasurement(measurement, mode: mode)
        }
    }
}

/// One Aidlab session: the app's delegate and the sensor it connected, which the callbacks name as their sender.
final class AidlabConnection: ConnectionDelegate {
    let aidlab: Aidlab
    let delegate: AidlabDelegate

    init(_ aidlab: Aidlab, _ delegate: AidlabDelegate) {
        self.aidlab = aidlab
        self.delegate = delegate
    }

    func didConnect() { delegate.didConnect(aidlab) }
    func deviceIsReconnecting() { delegate.deviceIsReconnecting(aidlab) }
    func didDisconnect(reason: DisconnectReason) { delegate.didDisconnect(aidlab, reason: reason) }
    func didReceiveError(_ error: AidlabError) { delegate.didReceiveError(aidlab, error: error) }

    func synchronizationDidUpdate(_ update: AidlabSynchronization.Update) {
        delegate.synchronizationDidUpdate(aidlab, update: update)
    }
}

/// Use the selected scan result or a custom transport.
@MainActor
public final class Aidlab {
    nonisolated let device: Device
    public var name: String? { device.name }
    /// Readable inside delegate callbacks.
    public nonisolated var address: UUID { device.address }
    public var rssi: Int { device.rssi.intValue }
    public var hardwareRevision: String? { device.hardwareRevision }
    public var firmwareRevision: String? { device.firmwareRevision }
    /// `nil` until the first connection reads it.
    public var serialNumber: String? { device.serialNumber }
    public var processes: AidlabProcesses { AidlabProcesses(device: device) }
    public var synchronization: AidlabSynchronization { AidlabSynchronization(device: device) }

    init(device: Device) {
        self.device = device
    }

    public convenience init(transport: AidlabTransport) {
        self.init(device: Device(transport: transport))
    }

    /// Whether connection setup has completed and the link remains open.
    public var isConnected: Bool {
        device.connectionPhase == .connected && device.resetReason == nil && device.aidlabSDK != nil
    }

    public var capabilities: AidlabCapabilities {
        guard isConnected else {
            return .disconnected
        }
        return device.capabilities
    }

    public func supports(_ measurement: AidlabMeasurement, mode: CollectionMode = .live) -> Bool {
        (mode == .live ? capabilities.live : capabilities.store).contains(measurement)
    }

    public func supports(event: EventType) -> Bool { capabilities.events.contains(event) }

    /// The connection retains its delegate and this object until the final disconnect.
    public func connect(delegate: AidlabDelegate) async throws {
        try await device.openConnection(AidlabConnection(self, delegate))
    }

#if !os(Linux)
    /// Runs onReady on the first connection and after each system reconnect.
    @available(iOS 17, macOS 14, macCatalyst 17, tvOS 17, watchOS 10, *)
    public func connect(delegate: AidlabDelegate, autoReconnect: Bool,
                        onReady: @escaping @MainActor (Aidlab) async throws -> Void) async throws {
        try await device.openConnection(AidlabConnection(self, delegate), autoReconnect: autoReconnect, onReady: { [weak self] in
            guard let self else { throw AidlabError.disconnected }
            try await onReady(self)
        })
    }
#endif

    /// Stops live delivery and closes the link. Wait for didDisconnect before connecting again.
    public func disconnect() { device.disconnect() }

    /// Replaces all three selections. Unsupported choices fail before the device receives a command.
    /// Activity adds activity to live, and to store unless it is empty.
    /// On Aidlab 2, ECG and sleep events are recorded while live streaming is off, unless store is empty.
    @discardableResult
    public func collect(live: [AidlabMeasurement], store: [AidlabMeasurement], events: [EventType] = []) async throws -> UInt16? {
        guard isConnected else {
            throw AidlabError.notConnected
        }
        let current = device.capabilities
        try current.validate(live, mode: .live)
        try current.validate(store, mode: .store)
        if let event = events.first(where: { !current.events.contains($0) }) {
            throw AidlabError.unsupportedEvent(event)
        }
        return try await device.configure(live: live, store: store, events: events)
    }

    /// Stops live streaming and preserves the offline recording and event selections.
    @discardableResult
    public func stopLive() async throws -> UInt16? {
        try await device.stopCollect()
    }
}

// Devices with the current protocol do not report caps. Keep the compatibility rules in Swift.
extension Device {
    func legacyCapabilities() -> AidlabCapabilities {
        guard let firmwareVersion else { return .disconnected }

        var measurements = Set<AidlabMeasurement>()
        var events = Set<EventType>()
        if firmwareVersion >= SemVersion(1, 0, 0) {
            measurements.formUnion([.ecg, .respiration, .skinTemperature])
            events.insert(.wearState)
        }
        if firmwareVersion >= SemVersion(2, 1, 0) {
            measurements.formUnion([.accelerometer, .quaternion, .orientation, .rr, .steps, .respirationRate, .bodyPosition])
            events.insert(.activity)
        }
        if firmwareVersion >= SemVersion(2, 2, 0) { measurements.insert(.heartRate) }
        if firmwareVersion >= SemVersion(2, 2, 5) { measurements.insert(.soundVolume) }
        if firmwareVersion >= SemVersion(2, 2, 6) { events.insert(.exercise) }
        if firmwareVersion >= SemVersion(2, 2, 11) { measurements.formUnion([.gyroscope, .magnetometer]) }
        if firmwareVersion >= SemVersion(3, 4, 43) { events.insert(.user) }
        if firmwareVersion >= SemVersion(4, 0, 0) {
            measurements.formUnion([.gps, .eda])
            events.formUnion([.ecg, .sleep])
        } else if firmwareVersion >= SemVersion(3, 2, 23) {
            measurements.insert(.pressure)
            events.insert(.pressureWearState)
        }
        var store = canConfigureStorage ? measurements : []
        if isLegacyFirmware() { store.subtract([.soundVolume, .pressure]) }
        return AidlabCapabilities(live: measurements, store: store, events: events)
    }

    @MainActor
    func configure(live: [AidlabMeasurement], store: [AidlabMeasurement], events: [EventType]) async throws -> UInt16? {
        func flags(_ measurements: [AidlabMeasurement]) -> UInt64 {
            var result: UInt64 = 0
            for measurement in measurements {
                let type: DataType
                switch measurement {
                case .heartRate: type = .heartRate
                case .ecg: type = .ecg
                case .respiration: type = .respiration
                case .skinTemperature: type = .skinTemperature
                case .steps: type = .steps
                case .rr: type = .rr
                case .soundVolume: type = .soundVolume
                case .pressure: type = .pressure
                case .respirationRate: type = .respirationRate
                case .bodyPosition: type = .bodyPosition
                case .eda: type = .eda
                case .accelerometer, .magnetometer, .gyroscope: type = .motion
                case .orientation: type = .orientation
                case .quaternion:
                    // IMU v1 carries the quaternion alongside acceleration.
                    if let version = firmwareVersion, version < SemVersion(2, 2, 11) {
                        type = .motion
                    } else {
                        type = .orientation
                    }
                case .gps: type = .gps
                }
                result |= type.flag
            }
            return result
        }
        return try await collect(liveFlags: flags(live), storeFlags: flags(store), events: events)
    }

    func reading(_ past: Bool) -> ReadingContext {
        ReadingContext(deviceID: address, acquisition: past ? .sync : .live,
                       timeOrigin: hasLegacyClock && !past ? .host : .device)
    }
}

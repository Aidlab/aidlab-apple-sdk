//
//  Created by Jakub Domaszewicz on 15.11.2016.
//  Copyright © 2016-2024 Aidlab. All rights reserved.
//

@preconcurrency import CoreBluetooth
import Foundation

/// Why a session ended.
public enum DisconnectReason: Int, Sendable {
    /// The device did not confirm a frame in time, so the SDK ended the session.
    case timeout = 0
    /// The link dropped.
    case deviceDisconnected = 1
    /// The app called `disconnect()`.
    case appDisconnected = 2
    /// The SDK ended the session after a failed write, a protocol error or a failed connection.
    case unknownError = 4
}

#if !os(Linux)
@MainActor
public final class AidlabManager {
    public private(set) var bluetoothState: BluetoothState = .unknown

    private var pickerCentral: CBCentralManager?
    private let centralDelegate = CentralDelegate()
    private let onBluetoothStateChange: @MainActor (BluetoothState) -> Void
    private var targets: [ScanTarget] = []
    private var reported = Set<UUID>()

    public init(onBluetoothStateChange: @escaping @MainActor (BluetoothState) -> Void = { _ in }) {
        self.onBluetoothStateChange = onBluetoothStateChange
        centralDelegate.manager = self
    }

    /// Replaces the previous scan. Reports each matching peripheral once until stopScan().
    public func scan(_ first: ScanTarget, _ others: ScanTarget...) {
        targets = [first] + others
        reported.removeAll()
        shouldScan = true
        let central = scanCentral()
        updateBluetoothState(from: central)
        if shouldScan, Self.isPowerOn(central: central) { startRadioScan(central) }
    }

    /// Each manager owns its central, so a second picker cannot take over callbacks from an active session.
    private func scanCentral() -> CBCentralManager {
        if let pickerCentral { return pickerCentral }
        let central = CBCentralManager(delegate: centralDelegate, queue: nil)
        pickerCentral = central
        return central
    }

    private func startRadioScan(_ central: CBCentralManager) {
        // A name-only advertiser needs an unfiltered foreground scan.
        let services = targets.contains { $0.services.isEmpty } ? nil : targets.flatMap(\.services)
        central.stopScan()
        central.scanForPeripherals(withServices: services,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    public func stopScan() {
        shouldScan = false
        targets.removeAll()
        reported.removeAll()
        pickerCentral?.stopScan()
    }

    fileprivate func centralManagerDidUpdateState(_ central: CBCentralManager) {
        updateBluetoothState(from: central)
        if shouldScan, Self.isPowerOn(central: central) {
            startRadioScan(central)
        }
    }

    private func discoveredDevice(_ peripheral: CBPeripheral, rssi: NSNumber, central: CBCentralManager) -> Device {
        if let device = discoveredDevices[peripheral.identifier] {
            device.rssi = rssi
            if device.name == nil { device.name = peripheral.name }
            return device
        }

        let device = Device(
            peripheral: peripheral,
            rssi: rssi,
            centralManager: central,
            lifecycleRetainer: centralDelegate
        )
        centralDelegate.register(device)
        discoveredDevices[peripheral.identifier] = device
        return device
    }

    fileprivate func discoveredDevice(for identifier: UUID) -> Device? {
        discoveredDevices[identifier]
    }

    fileprivate func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard shouldScan else { return }
        let id = peripheral.identifier
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        guard !reported.contains(id),
              let target = targets.first(where: { $0.matches(id, name, services) }) else { return }
        reported.insert(id)
        let device = discoveredDevice(peripheral, rssi: RSSI, central: central)
        if let name { device.name = name }
        // CoreBluetooth calls this delegate on the main queue.
        target.deliver(device)
    }

    // -- Private --------------------------------------------------------------

    private var discoveredDevices: [UUID: Device] = [:]

    private func updateBluetoothState(from central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            setBluetoothState(.ready)
        case .poweredOff:
            setBluetoothState(.poweredOff)
        case .unsupported:
            setBluetoothState(.unsupported)
        case .unauthorized:
            setBluetoothState(.unauthorized)
        case .unknown, .resetting:
            setBluetoothState(.unknown)
        @unknown default:
            setBluetoothState(.unknown)
        }
    }

    private func setBluetoothState(_ state: BluetoothState) {
        guard bluetoothState != state else { return }
        bluetoothState = state
        let onBluetoothStateChange = onBluetoothStateChange
        onMainQueue { MainActor.assumeIsolated { onBluetoothStateChange(state) } }
    }

    fileprivate static func isPowerOn(central: CBCentralManager) -> Bool {
        if #available(iOS 10.0, *) {
            central.state == CBManagerState.poweredOn
        } else {
            central.state.rawValue == CBCentralManagerState.poweredOn.rawValue
        }
    }

    private var shouldScan = false
}

/// The delegate of CoreBluetooth, so its callbacks are not methods an app can call on ``AidlabManager``.
@MainActor
private final class CentralDelegate: NSObject, @preconcurrency CBCentralManagerDelegate {
    private struct WeakDevice {
        weak var value: Device?
    }

    weak var manager: AidlabManager?
    private var devices: [UUID: WeakDevice] = [:]

    func register(_ device: Device) {
        devices = devices.filter { $0.value.value != nil }
        devices[device.address] = WeakDevice(value: device)
    }

    private func device(for peripheral: CBPeripheral) -> Device? {
        devices[peripheral.identifier]?.value ?? manager?.discoveredDevice(for: peripheral.identifier)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        manager?.centralManagerDidUpdateState(central)
        if !AidlabManager.isPowerOn(central: central) {
            // Turning Bluetooth off drops every connection without a didDisconnectPeripheral callback.
            for entry in devices.values {
                entry.value?.notifyDidDisconnect(error: nil)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        device(for: peripheral)?.notifyDidConnect()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        device(for: peripheral)?.notifyDidFailToConnect(error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        device(for: peripheral)?.notifyDidDisconnect(error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        device(for: peripheral)?.notifyDidDisconnect(timestamp: timestamp, isReconnecting: isReconnecting, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        manager?.centralManager(central, didDiscover: peripheral, advertisementData: advertisementData, rssi: RSSI)
    }
}
#endif

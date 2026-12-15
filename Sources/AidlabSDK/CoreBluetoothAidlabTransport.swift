@preconcurrency import CoreBluetooth
import Foundation

final class CoreBluetoothAidlabTransport: NSObject, AidlabTransport, CoreBluetoothLifecycleForwarding, CBPeripheralDelegate, @unchecked Sendable {
    var rssi: NSNumber {
        get { withLock { _rssi } }
        set { withLock { _rssi = newValue } }
    }

    let peripheral: CBPeripheral
    var address: UUID { peripheral.identifier }
    var name: String? { peripheral.name }
    var mtuSize: Int { peripheral.maximumWriteValueLength(for: .withoutResponse) }

    var onDisconnect: ((DisconnectReason, Error?) -> Void)? {
        get { withLock { _onDisconnect } }
        set { withLock { _onDisconnect = newValue } }
    }

    private let centralManagerProvider: () -> CBCentralManager?
    private let lifecycleRetainer: AnyObject?
    private let lock = NSLock()
    private var _rssi: NSNumber
    private var _onDisconnect: ((DisconnectReason, Error?) -> Void)?

    private struct NotifyHandler {
        let onReady: (() -> Void)?
        let onData: (Data) -> Void
        let onError: (Error) -> Void
    }

    private struct PendingWithoutResponseWrite {
        let characteristic: CBCharacteristic
        let data: Data
        let completion: (Result<Void, Error>) -> Void
    }

    private var connectCompletion: ((Result<Void, Error>) -> Void)?
    private var onReconnecting: (() -> Void)?
    private var manualDisconnectRequested = false
    private var didEmitDisconnect = false

    private var characteristicsByUuid: [CBUUID: CBCharacteristic] = [:]
    private var pendingServicesCount = 0
    private var didReportConnected = false

    private var readCompletionsByUuid: [CBUUID: [(Result<Data, Error>) -> Void]] = [:]
    private var writeCompletionsByUuid: [CBUUID: [(Result<Void, Error>) -> Void]] = [:]
    private var pendingWithoutResponseWrites: [PendingWithoutResponseWrite] = []

    private var notifyByUuid: [CBUUID: NotifyHandler] = [:]

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    init(
        peripheral: CBPeripheral,
        rssi: NSNumber,
        lifecycleRetainer: AnyObject? = nil,
        centralManagerProvider: @escaping () -> CBCentralManager?
    ) {
        self.peripheral = peripheral
        self.lifecycleRetainer = lifecycleRetainer
        self.centralManagerProvider = centralManagerProvider
        self._rssi = rssi
        super.init()
    }

    convenience init(
        peripheral: CBPeripheral,
        rssi: NSNumber,
        centralManager: CBCentralManager,
        lifecycleRetainer: AnyObject? = nil
    ) {
        self.init(peripheral: peripheral, rssi: rssi, lifecycleRetainer: lifecycleRetainer, centralManagerProvider: { centralManager })
    }

    func connect(completion: @escaping (Result<Void, Error>) -> Void) {
        connect(onReconnecting: nil, completion: completion)
    }

    func connect(onReconnecting: (() -> Void)?, completion: @escaping (Result<Void, Error>) -> Void) {
        let centralManager = centralManagerProvider()
        let bluetoothReady = centralManager?.state == .poweredOn
        let alreadyConnecting: Bool = withLock {
            if connectCompletion != nil {
                return true
            }
            resetConnectionStateLocked()
            manualDisconnectRequested = false
            didEmitDisconnect = false
            didReportConnected = false
            if centralManager != nil, bluetoothReady {
                self.onReconnecting = onReconnecting
                connectCompletion = completion
            }
            return false
        }
        if alreadyConnecting {
            completion(.failure(AidlabError.alreadyConnected))
            return
        }

        peripheral.delegate = self

        guard let centralManager, bluetoothReady else {
            completion(.failure(AidlabError.bluetoothUnavailable))
            return
        }

        if onReconnecting != nil {
            if #available(iOS 17, macOS 14, macCatalyst 17, tvOS 17, watchOS 10, *) {
                centralManager.connect(peripheral, options: [CBConnectPeripheralOptionEnableAutoReconnect: true])
            } else {
                notifyDidFailToConnect(error: AidlabError.unsupported("System auto-reconnect is unavailable"))
            }
        } else {
            centralManager.connect(peripheral)
        }
    }

    /// CoreBluetooth already owns the next connection attempt.
    func waitForReconnect(completion: @escaping (Result<Void, Error>) -> Void) {
        withLock {
            didEmitDisconnect = false
            connectCompletion = completion
        }
    }

    func disconnect() {
        let hadPendingConnect: Bool = withLock {
            manualDisconnectRequested = true
            return connectCompletion != nil
        }
        guard let centralManager = centralManagerProvider() else {
            emitDisconnect(.unknownError, error: nil)
            return
        }
        centralManager.cancelPeripheralConnection(peripheral)
        if hadPendingConnect {
            emitDisconnect(.appDisconnected, error: nil)
        }
    }

    func readCharacteristic(_ uuid: CBUUID, completion: @escaping (Result<Data, Error>) -> Void) {
        let characteristic: CBCharacteristic? = withLock {
            guard let characteristic = characteristicsByUuid[uuid] else {
                return nil
            }
            readCompletionsByUuid[uuid, default: []].append(completion)
            return characteristic
        }
        guard let characteristic else {
            completion(.failure(AidlabError.transport("Characteristic \(uuid.uuidString) unavailable")))
            return
        }

        peripheral.readValue(for: characteristic)
    }

    func writeCharacteristic(
        _ uuid: CBUUID,
        data: Data,
        withResponse: Bool,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        enum WriteAction {
            case unavailable
            case unsupportedWithoutResponse
            case unsupportedWithResponse
            case queuedWithoutResponse
            case writeWithResponse(CBCharacteristic)
        }

        let action: WriteAction = withLock {
            guard let characteristic = characteristicsByUuid[uuid] else {
                return .unavailable
            }

            if !withResponse {
                guard characteristic.properties.contains(.writeWithoutResponse) else {
                    return .unsupportedWithoutResponse
                }
                pendingWithoutResponseWrites.append(
                    PendingWithoutResponseWrite(
                        characteristic: characteristic,
                        data: data,
                        completion: completion
                    )
                )
                return .queuedWithoutResponse
            }

            guard characteristic.properties.contains(.write) else {
                return .unsupportedWithResponse
            }
            writeCompletionsByUuid[uuid, default: []].append(completion)
            return .writeWithResponse(characteristic)
        }

        switch action {
        case .unavailable:
            completion(.failure(AidlabError.transport("Characteristic \(uuid.uuidString) unavailable")))
        case .unsupportedWithoutResponse:
            completion(.failure(AidlabError.transport("Characteristic \(uuid.uuidString) does not support writes without response")))
        case .unsupportedWithResponse:
            completion(.failure(AidlabError.transport("Characteristic \(uuid.uuidString) is not writable")))
        case .queuedWithoutResponse:
            drainWithoutResponseWrites()
        case let .writeWithResponse(characteristic):
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
        }
    }

    func startNotifications(_ uuid: CBUUID, onData: @escaping (Data) -> Void, onError: @escaping (Error) -> Void) {
        startNotifications(uuid, service: nil, onReady: nil, onData: onData, onError: onError)
    }

    func startNotifications(_ uuid: CBUUID, service: CBUUID?, onReady: (() -> Void)?,
                            onData: @escaping (Data) -> Void, onError: @escaping (Error) -> Void) {
        let characteristic: CBCharacteristic? = withLock {
            guard let characteristic = characteristicsByUuid[uuid] else { return nil }
            if let service, characteristic.service?.uuid != service { return nil }
            notifyByUuid[uuid] = NotifyHandler(onReady: onReady, onData: onData, onError: onError)
            return characteristic
        }
        guard let characteristic else {
            onError(AidlabError.transport("Characteristic \(uuid.uuidString) unavailable"))
            return
        }

        peripheral.setNotifyValue(true, for: characteristic)
    }

    func stopNotifications(_ uuid: CBUUID) {
        let characteristic: CBCharacteristic? = withLock {
            notifyByUuid.removeValue(forKey: uuid)
            return characteristicsByUuid[uuid]
        }
        if peripheral.state == .connected, let characteristic {
            peripheral.setNotifyValue(false, for: characteristic)
        }
    }

    // MARK: - CoreBluetoothLifecycleForwarding

    func notifyDidConnect() {
        guard withLock({ connectCompletion != nil && !manualDisconnectRequested }) else { return }
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func notifyDidFailToConnect(error: Error?) {
        if withLock({ manualDisconnectRequested }) {
            emitDisconnect(.appDisconnected, error: nil)
            return
        }
        let resolvedError = error ?? AidlabError.transport("Fail to connect")
        let completion: ((Result<Void, Error>) -> Void)? = withLock {
            let completion = connectCompletion
            connectCompletion = nil
            onReconnecting = nil
            return completion
        }
        completion?(.failure(resolvedError))
    }

    func notifyDidDisconnect(isReconnecting: Bool, error: Error?) {
        let reason: DisconnectReason = withLock {
            let resolved: DisconnectReason =
                manualDisconnectRequested ? .appDisconnected : mapDisconnectReason(error: error)
            manualDisconnectRequested = false
            return resolved
        }
        emitDisconnect(reason, error: error, isReconnecting: isReconnecting && reason != .appDisconnected)
    }

    private func emitDisconnect(_ reason: DisconnectReason, error: Error?, isReconnecting: Bool = false) {
        struct Snapshot {
            let onDisconnect: () -> Void
            let connectCompletion: ((Result<Void, Error>) -> Void)?
            let readCompletions: [[(Result<Data, Error>) -> Void]]
            let writeCompletions: [[(Result<Void, Error>) -> Void]]
            let pendingWrites: [PendingWithoutResponseWrite]
            let notifyHandlers: [NotifyHandler]
        }

        let snapshot: Snapshot? = withLock {
            guard !didEmitDisconnect else { return nil }
            didEmitDisconnect = true

            let notify: () -> Void
            if isReconnecting, let onReconnecting {
                notify = onReconnecting
            } else {
                onReconnecting = nil
                let callback = _onDisconnect
                notify = { callback?(reason, error) }
            }
            let taken = Snapshot(
                onDisconnect: notify,
                connectCompletion: connectCompletion,
                readCompletions: Array(readCompletionsByUuid.values),
                writeCompletions: Array(writeCompletionsByUuid.values),
                pendingWrites: pendingWithoutResponseWrites,
                notifyHandlers: Array(notifyByUuid.values)
            )
            connectCompletion = nil
            readCompletionsByUuid.removeAll(keepingCapacity: false)
            writeCompletionsByUuid.removeAll(keepingCapacity: false)
            pendingWithoutResponseWrites.removeAll(keepingCapacity: false)
            notifyByUuid.removeAll(keepingCapacity: false)
            resetConnectionStateLocked()
            return taken
        }
        guard let snapshot else { return }

        // Tell the SDK about the disconnect first. This makes `didDisconnect` the primary
        // signal for a connection teardown and avoids spamming `didReceiveError` with
        // secondary failures caused by the disconnect (in-flight reads/writes, etc.).
        snapshot.onDisconnect()

        let disconnectedError = error ?? AidlabError.disconnected
        snapshot.connectCompletion?(.failure(disconnectedError))
        for completions in snapshot.readCompletions {
            for completion in completions {
                completion(.failure(disconnectedError))
            }
        }
        for completions in snapshot.writeCompletions {
            for completion in completions {
                completion(.failure(disconnectedError))
            }
        }
        for pendingWrite in snapshot.pendingWrites {
            pendingWrite.completion(.failure(disconnectedError))
        }
        for handler in snapshot.notifyHandlers {
            handler.onError(disconnectedError)
        }
    }

    private func resetConnectionStateLocked() {
        characteristicsByUuid.removeAll(keepingCapacity: false)
        pendingServicesCount = 0
        didReportConnected = false
    }

    private func drainWithoutResponseWrites() {
        while true {
            guard peripheral.canSendWriteWithoutResponse else { return }
            let pendingWrite: PendingWithoutResponseWrite? = withLock {
                guard !pendingWithoutResponseWrites.isEmpty else { return nil }
                return pendingWithoutResponseWrites.removeFirst()
            }
            guard let pendingWrite else { return }
            peripheral.writeValue(
                pendingWrite.data,
                for: pendingWrite.characteristic,
                type: .withoutResponse
            )
            pendingWrite.completion(.success(()))
        }
    }

    private func mapDisconnectReason(error: Error?) -> DisconnectReason {
        guard let nsError = error as NSError? else {
            return .deviceDisconnected
        }

        // A connection timeout (6) is a dropped link; .timeout means the SDK gave up on the device.
        if nsError.code == 6 || nsError.code == 7 {
            return .deviceDisconnected
        }
        return .unknownError
    }

    private func failConnectDiscovery(_ error: Error) {
        centralManagerProvider()?.cancelPeripheralConnection(peripheral)
        notifyDidFailToConnect(error: error)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            failConnectDiscovery(error)
            return
        }

        guard let services = peripheral.services else {
            failConnectDiscovery(AidlabError.transport("No services are available."))
            return
        }

        let immediateCompletion: ((Result<Void, Error>) -> Void)? = withLock {
            pendingServicesCount = services.count
            if pendingServicesCount == 0, !didReportConnected {
                didReportConnected = true
                let completion = connectCompletion
                connectCompletion = nil
                return completion
            }
            return nil
        }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
        immediateCompletion?(.success(()))
    }

    func peripheral(_: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            failConnectDiscovery(error)
            return
        }

        let completion: ((Result<Void, Error>) -> Void)? = withLock {
            if let characteristics = service.characteristics {
                for characteristic in characteristics {
                    characteristicsByUuid[characteristic.uuid] = characteristic
                }
            }

            pendingServicesCount -= 1
            if pendingServicesCount == 0, !didReportConnected {
                didReportConnected = true
                let taken = connectCompletion
                connectCompletion = nil
                return taken
            }
            return nil
        }
        completion?(.success(()))
    }

    func peripheral(_: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            let handler = withLock { notifyByUuid.removeValue(forKey: characteristic.uuid) }
            handler?.onError(error)
        } else if characteristic.isNotifying {
            let ready = withLock { notifyByUuid[characteristic.uuid]?.onReady }
            ready?()
        } else {
            // stopNotifications removes its handler before asking the peripheral to stop.
            let handler = withLock { notifyByUuid[characteristic.uuid] }
            if handler?.onReady != nil {
                handler?.onError(AidlabError.transport("Notifications are disabled for \(characteristic.uuid)"))
            }
        }
    }

    func peripheral(_: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            enum ErrorTarget {
                case read((Result<Data, Error>) -> Void)
                case notify(NotifyHandler)
                case none
            }
            let target: ErrorTarget = withLock {
                if var completions = readCompletionsByUuid[characteristic.uuid], !completions.isEmpty {
                    let completion = completions.removeFirst()
                    readCompletionsByUuid[characteristic.uuid] = completions.isEmpty ? nil : completions
                    return .read(completion)
                }
                if let handler = notifyByUuid.removeValue(forKey: characteristic.uuid) {
                    return .notify(handler)
                }
                return .none
            }
            switch target {
            case let .read(completion):
                completion(.failure(error))
            case let .notify(handler):
                handler.onError(error)
            case .none:
                break
            }
            return
        }

        let value = characteristic.value
        enum ValueTarget {
            case read((Result<Data, Error>) -> Void, Data)
            case notify(NotifyHandler, Data)
            case none
        }
        let target: ValueTarget = withLock {
            if var completions = readCompletionsByUuid[characteristic.uuid], !completions.isEmpty {
                let completion = completions.removeFirst()
                readCompletionsByUuid[characteristic.uuid] = completions.isEmpty ? nil : completions
                return .read(completion, value ?? Data())
            }
            if let value, let handler = notifyByUuid[characteristic.uuid] {
                return .notify(handler, value)
            }
            return .none
        }
        switch target {
        case let .read(completion, data):
            completion(.success(data))
        case let .notify(handler, data):
            handler.onData(data)
        case .none:
            break
        }
    }

    func peripheral(_: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let completion: ((Result<Void, Error>) -> Void)? = withLock {
            guard var completions = writeCompletionsByUuid[characteristic.uuid], !completions.isEmpty else {
                return nil
            }
            let taken = completions.removeFirst()
            writeCompletionsByUuid[characteristic.uuid] = completions.isEmpty ? nil : completions
            return taken
        }
        guard let completion else { return }

        if let error {
            completion(.failure(error))
        } else {
            completion(.success(()))
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse _: CBPeripheral) {
        drainWithoutResponseWrites()
    }
}

extension CoreBluetoothAidlabTransport: ConfirmedNotifications, CharacteristicDiscovery {
    func hasCharacteristic(_ uuid: CBUUID, service: CBUUID) -> Bool {
        withLock { characteristicsByUuid[uuid]?.service?.uuid == service }
    }
}

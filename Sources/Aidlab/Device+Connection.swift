//
//  Created by Jakub Domaszewicz.
//  Copyright © 2026 Aidlab. All rights reserved.
//

import AidlabSDK
import CoreBluetooth
import Foundation

extension Device {
    // Two Device objects on one address would share the link and both acknowledge every device frame.
    private static let connectedDevicesLock = NSLock()
    nonisolated(unsafe) private static var connectedDevices: [UUID: ObjectIdentifier] = [:]

    /// Reserves the address for a connection attempt; returns why the attempt cannot start.
    func beginConnectAttempt() -> AidlabError? {
        if pendingConnect != nil {
            return AidlabError(message: "Device is already connecting")
        }
        Device.connectedDevicesLock.lock()
        defer { Device.connectedDevicesLock.unlock() }
        if let owner = Device.connectedDevices[address], owner != ObjectIdentifier(self) {
            return AidlabError(message: "Another Device is connected to \(address)")
        }
        Device.connectedDevices[address] = ObjectIdentifier(self)
        return nil
    }

    /// Releases the address, before didDisconnect, so that a reconnect from it can use the address.
    func releaseAddress() {
        Device.releaseAddress(address, ownerId: ObjectIdentifier(self))
    }

    static func releaseAddress(_ address: UUID, ownerId: ObjectIdentifier) {
        connectedDevicesLock.lock()
        if connectedDevices[address] == ownerId {
            connectedDevices[address] = nil
        }
        connectedDevicesLock.unlock()
    }

    /// Fails a pending `connect` before `didConnect`; afterwards the error reaches the delegate.
    func reportSetupError(_ error: AidlabError) {
        if let pendingConnect {
            self.pendingConnect = nil
            pendingConnect.resume(throwing: error)
        } else {
            deviceDelegate?.didReceiveError(self, error: error)
        }
    }

    func startNotify(
        uuid: CBUUID,
        required: Bool,
        onData: @escaping @Sendable (Data) -> Void
    ) {
        let generation = sessionGeneration
        activeNotificationUUIDs.insert(uuid)
        transport.startNotifications(
            uuid,
            onData: { [weak self] data in
                guard let self else { return }
                onMainQueue {
                    guard self.sessionGeneration == generation else { return }
                    onData(data)
                }
            },
            onError: { [weak self] error in
                guard let self, required else { return }
                onMainQueue {
                    guard self.sessionGeneration == generation else { return }
                    self.reportSetupError(AidlabError.wrapping(error))
                    self.resetSession(.unknownError)
                }
            }
        )
    }

    func stopAllNotifications() {
        for uuid in activeNotificationUUIDs {
            transport.stopNotifications(uuid)
        }
        activeNotificationUUIDs.removeAll(keepingCapacity: false)
        legacyCollectionNotificationUUIDs.removeAll(keepingCapacity: false)
    }

    func onTransportConnected(generation: UInt64) {
        readConnectionMetadata(generation: generation) { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            self.didConnect()
        }
    }

    func handleDisconnected(reason: DisconnectReason) {
        if didHandleDisconnect {
            return
        }
        didHandleDisconnect = true
        sessionGeneration &+= 1
        releaseAddress()
        let wasConnected = didNotifyConnected
        didNotifyConnected = false
        completePendingProcessCommand(.failure(AidlabError(message: "Device disconnected")))
        completePendingProcessTermination(.failure(AidlabError(message: "Device disconnected")))
        legacyCommandConfirmation?.finish(.failure(AidlabError(message: "Device disconnected")))
        activeProcessPids.removeAll()

        let resolvedReason = resetReason ?? reason
        resetReason = nil

        stopAllNotifications()
        resetBleQueue()

        if let aidlabSDK {
            Device.release(aidlabSDK)
        }
        aidlabSDK = nil

        // Clear the session first so that a reconnect from didDisconnect keeps its delegate.
        let delegate = deviceDelegate
        deviceDelegate = nil
        transport.onDisconnect = nil
        pendingConnect?.resume(throwing: AidlabError(message: "Device disconnected before the connection completed"))
        pendingConnect = nil
        // A connection that never reached didConnect fails through connect().
        guard wasConnected else { return }
        delegate?.didDisconnect(self, reason: resolvedReason)
    }

    /// Detaches the core from its device and destroys it once the core call on the stack, if any, returns.
    static func release(_ sdk: UnsafeMutableRawPointer) {
        AidlabSDK_set_error_callback(nil, nil, sdk)
        AidlabSDK_set_context(nil, sdk)
        nonisolated(unsafe) let core = sdk
        DispatchQueue.main.async { AidlabSDK_destroy(core) }
    }

    private func readConnectionMetadata(generation: UInt64, completion: @escaping @Sendable () -> Void) {
        @Sendable func readUtf8(_ uuid: CBUUID, completion: @escaping @Sendable (String?) -> Void) {
            transport.readCharacteristic(uuid) { result in
                let text = (try? result.get()).flatMap { String(bytes: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\0", with: "")
                let value = text?.isEmpty == false ? text : nil
                onMainQueue { completion(value) }
            }
        }

        readUtf8(DeviceInformationService.manufacturerNameStringCharacteristic) { [weak self] value in
            guard let self, self.sessionGeneration == generation else { return }
            manufacturerName = value
            readUtf8(DeviceInformationService.serialNumberStringCharacteristic) { [weak self] value in
                guard let self, self.sessionGeneration == generation else { return }
                serialNumber = value
                readUtf8(DeviceInformationService.firmwareRevisionStringCharacteristic) { [weak self] value in
                    guard let self, self.sessionGeneration == generation else { return }
                    firmwareRevision = value
                    readUtf8(DeviceInformationService.hardwareRevisionStringCharacteristic) { [weak self] value in
                        guard let self, self.sessionGeneration == generation else { return }
                        hardwareRevision = value

                        guard serialNumber != nil, firmwareRevision != nil, hardwareRevision != nil else {
                            reportSetupError(AidlabError(message: "Failed to read device metadata"))
                            resetSession(.unknownError)
                            return
                        }

                        completion()
                    }
                }
            }
        }
    }
}

//
//  Created by Jakub Domaszewicz.
//  Copyright © 2026 Aidlab. All rights reserved.
//

import AidlabCore
import CoreBluetooth
import Foundation

extension Device {
    // Two Device objects on one address would share the link and both acknowledge every device frame.
    private static let connectedDevicesLock = NSLock()
    nonisolated(unsafe) private static var connectedDevices: [UUID: ObjectIdentifier] = [:]

    func reserveAddress() throws(AidlabError) {
        guard connectionPhase == .disconnected else { throw .alreadyConnected }
        Device.connectedDevicesLock.lock()
        defer { Device.connectedDevicesLock.unlock() }
        if let owner = Device.connectedDevices[address], owner != ObjectIdentifier(self) {
            throw .alreadyConnected
        }
        Device.connectedDevices[address] = ObjectIdentifier(self)
    }

    /// Releases the address, before didDisconnect, so that a reconnect from it can use the address.
    func releaseAddress() {
        Device.connectedDevicesLock.lock()
        defer { Device.connectedDevicesLock.unlock() }
        if Device.connectedDevices[address] == ObjectIdentifier(self) {
            Device.connectedDevices[address] = nil
        }
    }

    /// Fails a pending `connect` before `didConnect`; afterwards the error reaches the delegate.
    func reportSetupError(_ error: AidlabError) {
        if let pendingConnect {
            self.pendingConnect = nil
            pendingConnect.resume(throwing: error)
        } else {
            connection?.didReceiveError(error)
        }
    }

    func startNotify(
        uuid: CBUUID,
        required: Bool,
        confirmService: CBUUID? = nil,
        onData: @escaping @Sendable (Data) -> Void
    ) {
        let generation = sessionGeneration
        activeNotificationUUIDs.insert(uuid)
        let receive: (Data) -> Void = { [weak self] data in
            guard let self else { return }
            onMainQueue {
                guard self.sessionGeneration == generation, !self.activeNotificationUUIDs.isEmpty else { return }
                onData(data)
            }
        }
        let fail: (Error) -> Void = { [weak self] error in
            guard let self, required else { return }
            onMainQueue {
                guard self.sessionGeneration == generation, !self.activeNotificationUUIDs.isEmpty else { return }
                self.reportSetupError(AidlabError.fromTransport(error))
                self.resetSession(.unknownError)
            }
        }
        if let confirmService {
            guard let transport = transport as? ConfirmedNotifications else {
                fail(AidlabError.unsupported("Transport cannot confirm notifications"))
                return
            }
            transport.startNotifications(uuid, service: confirmService, onReady: { [weak self] in
                guard let self else { return }
                onMainQueue {
                    guard self.sessionGeneration == generation, !self.activeNotificationUUIDs.isEmpty else { return }
                    self.finishConnecting()
                }
            }, onData: receive, onError: fail)
            return
        }
        transport.startNotifications(uuid, onData: receive, onError: fail)
    }

    func stopAllNotifications() {
        for uuid in activeNotificationUUIDs {
            transport.stopNotifications(uuid)
        }
        activeNotificationUUIDs.removeAll(keepingCapacity: false)
        legacyCollectionNotificationUUIDs.removeAll(keepingCapacity: false)
    }

    func handleDisconnected(reason: DisconnectReason, reconnect: (() -> Void)? = nil) {
        let previous = connectionPhase
        guard previous != .disconnected else { return }
        connectionPhase = reconnect == nil ? .disconnected : .reconnecting
        sessionGeneration &+= 1
        liveActive = false
        sessionV2 = nil
        readyTask?.cancel()
        readyTask = nil
        completePendingProcessCommand(.failure(AidlabError.disconnected))
        completePendingProcessTermination(.failure(AidlabError.disconnected))
        MainActor.assumeIsolated { commandGate.failWaiters(AidlabError.disconnected) }
        legacyCommandConfirmation?.finish(.failure(AidlabError.disconnected))
        activeProcessPids.removeAll()

        let resolvedReason = resetReason ?? reason
        resetReason = nil

        stopAllNotifications()
        resetBleQueue()

        if let aidlabSDK {
            Device.release(aidlabSDK)
        }
        aidlabSDK = nil

        if let reconnect {
            // Keep the address and delegate while the system owns the connection.
            reconnect()
            if MainActor.assumeIsolated({ resetSynchronization() }) {
                session?.synchronizationDidUpdate(.interrupted)
            }
            if previous != .reconnecting { connection?.deviceIsReconnecting() }
            return
        }
        releaseAddress()
        // Clear the session first so that a reconnect from didDisconnect keeps its delegate.
        let connection = self.connection, session = self.session
        self.connection = nil
        transport.onDisconnect = nil
        pendingConnect?.resume(throwing: AidlabError.disconnected)
        pendingConnect = nil
        onReady = nil
        if MainActor.assumeIsolated({ resetSynchronization() }) {
            session?.synchronizationDidUpdate(.interrupted)
        }
        guard previous == .connected || previous == .reconnecting else { return }
        connection?.didDisconnect(reason: resolvedReason)
    }

    /// Detaches the core from its device and destroys it once the core call on the stack, if any, returns.
    static func release(_ sdk: UnsafeMutableRawPointer) {
        AidlabSDK_set_error_callback(nil, nil, sdk)
        AidlabSDK_set_context(nil, sdk)
        nonisolated(unsafe) let core = sdk
        DispatchQueue.main.async { AidlabSDK_destroy(core) }
    }

    func readConnectionMetadata(generation: UInt64) {
        @Sendable func read(_ uuid: CBUUID, then: @escaping @Sendable (Device, Result<Data, Error>) throws -> Void) {
            transport.readCharacteristic(uuid) { [weak self] result in
                onMainQueue { [weak self] in
                    guard let self, self.sessionGeneration == generation else { return }
                    do {
                        try then(self, result)
                    } catch {
                        self.reportSetupError(.fromTransport(error))
                        self.resetSession(.unknownError)
                    }
                }
            }
        }

        @Sendable func readUtf8(_ uuid: CBUUID, required: Bool = true,
                                then: @escaping @Sendable (Device, String?) -> Void) {
            let field = uuid.uuidString
            read(uuid) { device, result in
                do {
                    let data = try result.get()
                    let prefix = data.prefix { $0 != 0 }
                    guard let text = String(data: prefix, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                        throw AidlabError.invalidData("Invalid device metadata for \(field)")
                    }
                    then(device, text)
                } catch {
                    if required { throw error }
                    then(device, nil)
                }
            }
        }

        readUtf8(DeviceInformationService.serialNumberStringCharacteristic) { _, serial in
            readUtf8(DeviceInformationService.firmwareRevisionStringCharacteristic) { _, firmware in
                readUtf8(DeviceInformationService.hardwareRevisionStringCharacteristic) { device, hardware in
                    device.serialNumber = serial
                    device.firmwareRevision = firmware
                    device.hardwareRevision = hardware
                    if device.usesV4Protocol(), let radio = device.transport as? CharacteristicDiscovery,
                       radio.hasCharacteristic(sessionFormatUUID, service: userServiceUUID) {
                        read(sessionFormatUUID) { device, result in
                            try device.decodeSessionFormat(result.get())
                            device.configureAidlab()
                        }
                        return
                    }
                    device.configureAidlab()
                }
            }
        }
    }
}

extension Device {
    private func decodeSessionFormat(_ data: Data) throws {
        guard let version = data.first else { throw AidlabError.invalidData("Empty session format") }
        guard version == 2 else { return }
        guard data.count == 9 else { throw AidlabError.invalidData("Invalid Session v2 masks") }
        sessionV2 = data.withUnsafeBytes { bytes in
            func mask(at offset: Int) -> UInt64 {
                UInt64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            return (mask(at: 1), mask(at: 5))
        }
    }
}

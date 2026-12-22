//
//  Created by J Domaszewicz on 10.11.2016.
//  Copyright © 2016-2024 Aidlab. All rights reserved.
//

import AidlabCore
@preconcurrency import CoreBluetooth
import Foundation

private struct QueuedBLEChunk {
    let data: Data
    let completesFrame: Bool
}

/// Device state and its C core live on the main queue.
func onMainQueue(_ work: @escaping @Sendable () -> Void) {
    if Thread.isMainThread {
        work()
    } else {
        DispatchQueue.main.async(execute: work)
    }
}

/// Connection callbacks of one session. The sensor forwards them to the app's delegate with itself as the sender.
package protocol ConnectionDelegate: AnyObject {
    func didConnect()
    func deviceIsReconnecting()
    func didDisconnect(reason: DisconnectReason)
    func didReceiveError(_ error: AidlabError)
}

/// The link behind ``Aidlab`` and `Pulsoximeter`.
///
/// Commands return the PID of the device process that handles them, or `nil` when no process does. They throw
/// ``AidlabError`` when the device refuses or rejects the command, the link fails or the device does not answer in
/// time; a rejection carries the command name and reason.
package class Device: NSObject, @unchecked Sendable {
    private static let systemAccepted: UInt8 = 0
    private static let systemRejected: UInt8 = 1
    private static let systemExited: UInt8 = 2
    private static let systemKillFailure: UInt8 = 3
    static let syncProcessId: UInt8 = 7
    private static let collectProcessId: UInt8 = 8
    private static let frameConfirmationTimeout: TimeInterval = 3
    var commandTimeout: TimeInterval = 6
    // MTU 23: eight queued 3000-byte records need 48.32 s at 40 ms/notification; allow queue drain.
    var syncExitTimeout: TimeInterval = 90
    private static let legacyCommandReceived = Data("RECEIVED".utf8)

    var onReady: (@MainActor () async throws -> Void)?
    @MainActor var syncState: SyncState?
    private(set) var capabilities = AidlabCapabilities.disconnected
    private(set) var hasLegacyClock = false

    package var name: String?
    var firmwareRevision: String?
    var hardwareRevision: String?
    var serialNumber: String?
    package var address: UUID
    package var rssi: NSNumber {
        get { transport.rssi }
        set { transport.rssi = newValue }
    }

    let transport: AidlabTransport
    var activeNotificationUUIDs: Set<CBUUID> = []
    var legacyCollectionNotificationUUIDs: Set<CBUUID> = []
    enum ConnectionPhase { case disconnected, connecting, connected, reconnecting }
    var connectionPhase: ConnectionPhase = .disconnected
    var sessionGeneration: UInt64 = 0
    private var connectAttemptId: UInt64 = 0
    var pendingConnect: CheckedContinuation<Void, Error>?
    /// Reason for a disconnect that the SDK started; the transport reports it as an app disconnect.
    var resetReason: DisconnectReason?
    var liveActive = false
    var sessionV2: (live: UInt64, store: UInt64)?
    let commandGate = CommandGate()
    private var pendingProcessCommand: PendingProcessCommand?
    private var pendingProcessTermination: PendingProcessTermination?
    var activeProcessPids: [UInt8: UInt16] = [:]
    var legacyCommandConfirmation: FrameConfirmation?
    package init(transport: AidlabTransport) {
        self.transport = transport
        address = transport.address
        name = transport.name
        super.init()
    }

#if !os(Linux)
    convenience init(
        peripheral: CBPeripheral,
        rssi: NSNumber,
        centralManager: CBCentralManager,
        lifecycleRetainer: AnyObject? = nil
    ) {
        let defaultTransport =
            CoreBluetoothAidlabTransport(
                peripheral: peripheral,
                rssi: rssi,
                centralManager: centralManager,
                lifecycleRetainer: lifecycleRetainer
            )
        self.init(transport: defaultTransport)
    }

#endif
    deinit {
        releaseAddress()
        if let aidlabSDK {
            Device.release(aidlabSDK)
        }
    }

    /// Connects to the device and returns after `didConnect`.
    ///
    /// Throws when the connection cannot be established; `didDisconnect` follows only a connection that reached
    /// `didConnect`.
    @MainActor
    func openConnection(_ connection: ConnectionDelegate, autoReconnect: Bool = false,
                        onReady: (@MainActor () async throws -> Void)? = nil,
                        notifications: (@Sendable (Device) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        try reserveAddress()
        connectAttemptId &+= 1
        let attemptId = connectAttemptId
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                startConnection(
                    continuation: continuation,
                    connection: connection,
                    autoReconnect: autoReconnect,
                    onReady: onReady,
                    notifications: notifications
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingConnect(attemptId: attemptId)
            }
        }
    }

    @MainActor
    private func startConnection(
        continuation: CheckedContinuation<Void, Error>,
        connection: ConnectionDelegate,
        autoReconnect: Bool,
        onReady: (@MainActor () async throws -> Void)?,
        notifications: (@Sendable (Device) -> Void)?
    ) {
        if Task.isCancelled {
            releaseAddress()
            continuation.resume(throwing: CancellationError())
            return
        }
        connectionPhase = .connecting
        pendingConnect = continuation
        self.connection = connection
        self.onReady = onReady
        resetBleQueue()
        stopAllNotifications()
        let completion = prepareConnection(notifications)
        guard autoReconnect else {
            transport.connect(completion: completion)
            return
        }
#if !os(Linux)
        if let radio = transport as? CoreBluetoothAidlabTransport {
            radio.connect(onReconnecting: { [weak self, weak radio] in
                guard let self, let radio else { return }
                if self.resetReason != nil {
                    radio.disconnect()
                    self.handleDisconnected(reason: .deviceDisconnected)
                    return
                }
                self.handleDisconnected(reason: .deviceDisconnected) {
                    radio.waitForReconnect(completion: self.prepareConnection(notifications))
                }
            }, completion: completion)
            return
        }
#endif
        completion(.failure(AidlabError.unsupported("Auto-reconnect requires CoreBluetooth")))
    }

    @MainActor
    private func cancelPendingConnect(attemptId: UInt64) {
        guard connectAttemptId == attemptId, let pending = pendingConnect else { return }
        pendingConnect = nil
        pending.resume(throwing: CancellationError())
        resetSession(.appDisconnected)
        if connectionPhase != .disconnected {
            handleDisconnected(reason: .appDisconnected)
        }
    }

    private func prepareConnection(_ notifications: (@Sendable (Device) -> Void)?) -> (Result<Void, Error>) -> Void {
        sessionGeneration &+= 1
        let generation = sessionGeneration
        resetReason = nil
        transport.onDisconnect = { [weak self] reason, error in
            guard let self else { return }
            onMainQueue {
                guard self.sessionGeneration == generation else { return }
                if let error { self.reportSessionFailure(AidlabError.fromTransport(error)) }
                self.handleDisconnected(reason: reason)
            }
        }
        return { [weak self] result in
            guard let self else { return }
            onMainQueue {
                guard self.sessionGeneration == generation else { return }
                switch result {
                case .success:
                    if let notifications {
                        notifications(self)
                    } else {
                        self.readConnectionMetadata(generation: generation)
                    }
                case let .failure(error):
                    self.reportSetupError(AidlabError.fromTransport(error))
                    self.handleDisconnected(reason: .unknownError)
                }
            }
        }
    }

    func disconnect() {
        onMainQueue { [self] in
            guard connectionPhase != .disconnected, resetReason == nil else { return }
            resetReason = .appDisconnected
            readyTask?.cancel()
            // Nothing not yet sent goes out; a live stream, or a collect in flight that may start one, is stopped first.
            MainActor.assumeIsolated { commandGate.failWaiters(AidlabError.disconnected) }
            let mayStream = liveActive || pendingProcessCommand?.startedProcessId == Device.collectProcessId
            if mayStream, connectionPhase == .connected, aidlabSDK != nil, !isLegacyFirmware() {
                let generation = sessionGeneration
                Task { @MainActor [self] in await finishDisconnect(generation: generation) }
                return
            }
            resetBleQueue()
            resetSession(.appDisconnected)
        }
    }

    @MainActor
    private func finishDisconnect(generation: UInt64) async {
        guard generation == sessionGeneration else { return }
        do {
            _ = try await withProcessCommand(closing: true) {
                // A pending collect has now either succeeded or failed.
                guard self.liveActive else { return nil }
                return try await self.stopCollectLocked()
            }
        } catch {
            guard generation == sessionGeneration else { return }
            connection?.didReceiveError(AidlabError.fromTransport(error))
        }
        guard generation == sessionGeneration else { return }
        resetBleQueue()
        resetSession(.appDisconnected)
    }

    /// Commands run one at a time, in call order. A command queued on one link must never run on its replacement, nor
    /// once the session is ending; only the stop that `disconnect()` sends (`closing`) runs then.
    @MainActor
    private func withProcessCommand(
        closing: Bool = false,
        _ action: @MainActor () async throws -> UInt16?
    ) async throws -> UInt16? {
        let generation = sessionGeneration
        try await commandGate.enter()
        defer { commandGate.leave() }
        try Task.checkCancellation()
        guard generation == sessionGeneration, closing || resetReason == nil else { throw AidlabError.disconnected }
        return try await action()
    }

    /// Configures live and autonomous collection and the `events` to report. Events are delivered live only when
    /// listed in `events`; events read through synchronization are always delivered. `activity` adds activity to the
    /// live data and to a non-empty store list, `pressureWearState` adds pressure and `exercise` adds motion and
    /// orientation to the live data, `ecg` and `sleep` run the detectors of Aidlab 2, and `wearState` and `user` need
    /// nothing. Exercises come only from live data. A collect that fails keeps the events of the previous one.
    /// Returns the collect PID, or `nil` on firmware before 3.6.0.
    /// Throws without sending anything when the firmware does not support a requested data type or event.
    @MainActor
    func collect(liveFlags: UInt64, storeFlags: UInt64, events: [EventType]) async throws -> UInt16? {
        try await withProcessCommand {
            guard resetReason == nil, let aidlabSDK, let firmwareSemantic = firmwareVersion else {
                throw AidlabError.notConnected
            }

            let requestedEvents = events.reduce(UInt64(0)) { $0 | 1 << $1.rawValue }
            let unsupportedFlags = AidlabSDK_unsupported_data_types(liveFlags | storeFlags, aidlabSDK)
            let unsupportedEvents = AidlabSDK_unsupported_events(requestedEvents, aidlabSDK)
            guard unsupportedFlags == 0, unsupportedEvents == 0 else {
                let dataTypes = Device.bits(unsupportedFlags).compactMap(DataType.init(rawValue:))
                let events = Device.bits(unsupportedEvents).compactMap(EventType.init(rawValue:))
                let names = (dataTypes.map { "\($0)" } + events.map { "\($0)" }).sorted().joined(separator: ", ")
                throw AidlabError.unsupported("Firmware \(firmwareRevision ?? "") does not support \(names)")
            }

            // The events add the data types they need; only the detectors of Aidlab 2 stay in the events mask.
            var live = liveFlags, store = storeFlags, eventFlags = requestedEvents
            AidlabSDK_collect_flags(&live, &store, &eventFlags, aidlabSDK)
            let previousEvents = AidlabSDK_set_events(requestedEvents, aidlabSDK)
            do {
                let pid = try await sendCollectLocked(liveFlags: live, syncFlags: store, eventFlags: eventFlags,
                                                      firmware: firmwareSemantic)
                if self.aidlabSDK == aidlabSDK { liveActive = live != 0 }
                return pid
            } catch {
                // A disconnect destroys the core, and with it the events of the connection.
                if self.aidlabSDK == aidlabSDK {
                    AidlabSDK_set_events(previousEvents, aidlabSDK)
                }
                throw error
            }
        }
    }

    /// Sends the collect masks in the format of the firmware; caller holds `commandGate`.
    @MainActor
    private func sendCollectLocked(liveFlags: UInt64, syncFlags: UInt64, eventFlags: UInt64,
                                   firmware firmwareSemantic: SemVersion) async throws -> UInt16? {
        if !isLegacyFirmware() {
            // Check firmware version to determine collect format
            if firmwareSemantic >= SemVersion(3, 7, 80) {
                // CollectSettingsString - newer firmware expects string format
                let liveHex = String(format: "%08llX", liveFlags)
                let syncHex = String(format: "%08llX", syncFlags)
                var collectCommand = "collect"
                if let sessionV2, liveFlags & sessionV2.live != 0 || syncFlags & sessionV2.store != 0 {
                    collectCommand += " --format=cbor"
                }
                collectCommand += " flags \(liveHex) \(syncHex)"
                if usesV4Protocol() {
                    // Aidlab 2 takes its detectors as the third mask; an empty one turns them off.
                    collectCommand += String(format: " %08llX", eventFlags)
                }
                let activeCollectPid = sendsToServicePids() ? activePid(for: Device.collectProcessId) : nil
                return try await sendProcessCommandLocked(
                    commandBytes(collectCommand),
                    timeoutSeconds: commandTimeout,
                    startedProcessId: Device.collectProcessId,
                    spawnedProcessId: hasCollectAutoSyncBug() ? Device.syncProcessId : nil,
                    destinationPid: activeCollectPid ?? 0,
                    raw: false
                )
            } else {
                // Build binary command for older firmware
                let prefix = "collect on "
                var buffer = Array(prefix.utf8)

                // Add live flags (4 bytes, big-endian)
                buffer.append(UInt8((liveFlags >> 24) & 0xFF))
                buffer.append(UInt8((liveFlags >> 16) & 0xFF))
                buffer.append(UInt8((liveFlags >> 8) & 0xFF))
                buffer.append(UInt8((liveFlags >> 0) & 0xFF))

                // Add sync flags (4 bytes, big-endian)
                buffer.append(UInt8((syncFlags >> 24) & 0xFF))
                buffer.append(UInt8((syncFlags >> 16) & 0xFF))
                buffer.append(UInt8((syncFlags >> 8) & 0xFF))
                buffer.append(UInt8((syncFlags >> 0) & 0xFF))

                let activeCollectPid = activePid(for: Device.collectProcessId)
                return try await sendProcessCommandLocked(
                    buffer,
                    timeoutSeconds: commandTimeout,
                    startedProcessId: Device.collectProcessId,
                    spawnedProcessId: nil,
                    destinationPid: activeCollectPid ?? 0,
                    raw: false
                )
            }

        } else { /// Legacy
            try await configureLegacyStorageLocked(syncFlags)
            try Task.checkCancellation()
            startLegacyCollection(liveFlags: liveFlags)
            return nil
        }
    }

    /// The values whose bits `flags` sets.
    static func bits(_ flags: UInt64) -> Set<Int> {
        Set((0 ..< flags.bitWidth).filter { flags >> $0 & 1 != 0 })
    }

    /// Starts sending stored data. Returns the sync PID, or `nil` on firmware before 2.2.18.
    @MainActor
    func startSynchronization() async throws -> UInt16? {
        try await sendProcessCommand(commandBytes(synchronizationStartCommand()), startedProcessId: Device.syncProcessId)
    }

    /// Stops sending stored data. Returns the PID of the stopped sync process, or `nil` when no synchronization runs
    /// or on firmware before 2.2.18. Returns only after the sync process exits, so a following `clearSynchronization()`
    /// cannot meet it. Allows 6 seconds for acceptance, then 90 seconds from acceptance for exit.
    /// Service-PID commands allow 90 seconds for exit from send. Throws on timeout or disconnect.
    @MainActor
    func stopSynchronization() async throws -> UInt16? {
        try await withProcessCommand {
            guard aidlabSDK != nil else {
                throw AidlabError.notConnected
            }
            let pid: UInt16?
            if !hasProcesses() {
                pid = try await sendProcessCommandLocked(
                    commandBytes("sync stop"),
                    timeoutSeconds: commandTimeout,
                    startedProcessId: nil,
                    spawnedProcessId: nil,
                    destinationPid: 0,
                    raw: false
                )
            } else if let activePid = activePid(for: Device.syncProcessId) {
                if sendsToServicePids() {
                    pid = try await sendActiveProcessCommandLocked(commandBytes("sync stop"), pid: activePid)
                } else {
                    // Without a running sync the shell accepts the stop with PID 0, and no `exited` follows. Otherwise
                    // the stop ends with the sync's `exited`: Aidlab 1 from 3.7.115 rejects `sync clear` until the sync
                    // has exited.
                    let stopped = try await sendProcessCommandLocked(
                        commandBytes("sync stop"),
                        timeoutSeconds: commandTimeout,
                        startedProcessId: Device.syncProcessId,
                        spawnedProcessId: nil,
                        destinationPid: 0,
                        raw: false,
                        waitsForExit: true
                    )
                    pid = stopped == 0 ? nil : stopped
                }
            } else {
                pid = nil
            }
            return pid
        }
    }

    /// Clears data stored for synchronization. Returns the PID, or `nil` on firmware before 2.2.18.
    @MainActor
    func clearSynchronization() async throws -> UInt16? {
        try await sendProcessCommand(commandBytes("sync clear"), startedProcessId: Device.syncProcessId)
    }

    /// Stops live streaming without changing autonomous storage. Returns the collect PID, or `nil` on firmware
    /// before 3.6.0.
    @MainActor
    func stopCollect() async throws -> UInt16? {
        try await withProcessCommand { try await self.stopCollectLocked() }
    }

    @MainActor
    private func stopCollectLocked() async throws -> UInt16? {
        guard aidlabSDK != nil else {
            throw AidlabError.notConnected
        }
        guard firmwareVersion != nil else {
            throw AidlabError.invalidData("Firmware revision is unavailable")
        }
        let pid: UInt16?
        if isLegacyFirmware() {
            stopLegacyCollection()
            pid = nil
        } else if sendsToServicePids(), let collectPid = activePid(for: Device.collectProcessId) {
            pid = try await sendProcessCommandLocked(
                commandBytes("collect off"),
                timeoutSeconds: commandTimeout,
                startedProcessId: Device.collectProcessId,
                spawnedProcessId: nil,
                destinationPid: collectPid,
                raw: false
            )
        } else {
            // A reconnect forgets the PIDs while the device keeps collecting; the shell finds the process.
            pid = try await sendProcessCommandLocked(
                commandBytes("collect off"),
                timeoutSeconds: commandTimeout,
                startedProcessId: Device.collectProcessId,
                spawnedProcessId: nil,
                destinationPid: 0,
                raw: false
            )
        }
        liveActive = false
        return pid
    }

    /// Sends a raw payload to a runtime destination PID and returns once the device has it. Use processId 0 for
    /// shell/system commands. Payloads go out in call order, each after the command in flight. Throws when the
    /// payload does not reach the device; the process lifecycle arrives through the delegate. An empty payload closes
    /// the process's stdin (end of file).
    @MainActor
    func send(_ bytes: [UInt8], processId: Int = 0) async throws {
        guard let pid = UInt16(exactly: processId) else {
            throw AidlabError.invalidArgument("Invalid process ID \(processId)")
        }
        _ = try await sendProcessCommand(bytes, destinationPid: pid, raw: true)
    }

    private func writeTime(_ timestamp: UInt32, completion: @escaping (Result<Void, Error>) -> Void) {
        let payload = withUnsafeBytes(of: timestamp.littleEndian) { Data($0) }
        transport.writeCharacteristic(
            CurrentTimeService.currentTimeCharacteristic,
            data: payload,
            withResponse: true,
            completion: completion
        )
    }

    // -- Internal -------------------------------------------------------------

    // Avoid implicitly unwrapped optional; use optional and guard when needed
    var aidlabSDK: UnsafeMutableRawPointer?
    /// Retained until the final disconnect.
    package internal(set) var connection: ConnectionDelegate? {
        didSet { session = connection as? AidlabConnection }
    }

    /// The Aidlab session, cast once for the per-sample callbacks; `nil` for a notification-only peripheral.
    private(set) var session: AidlabConnection?

    var maxCmdPackageLength: Int = 20

    // BLE transport state
    private var chunkQueue: [QueuedBLEChunk] = []
    var readyForNextChunk: Bool = true
    private var frameConfirmationGeneration: UInt64 = 0
    private var frameConfirmationDeadline: DispatchWorkItem?
    private var currentFrameConfirmation: FrameConfirmation?
    /// The core can reject a command synchronously before emitting a frame.
    private enum FrameEmission { case idle, waiting, rejected(AidlabError) }
    private var frameEmission = FrameEmission.idle

    /// Serial number, firmware, and hardware version are ready
    func configureAidlab() {
        let generation = sessionGeneration
        // The firmware needs the clock to timestamp and store sessions; before 2.2.2 it has no clock service.
        if hasClockService() {
            writeTime(UInt32(Date().timeIntervalSince1970)) { [weak self] result in
                guard let self, case let .failure(error) = result else { return }
                onMainQueue {
                    guard self.sessionGeneration == generation else { return }
                    self.connection?.didReceiveError(AidlabError.fromTransport(error))
                }
            }
        }

        guard createAidlabSDK() else {
            resetSession(.unknownError)
            return
        }

        if usesV4Protocol() {
            let negotiated = transport.mtuSize
            maxCmdPackageLength = min(512, max(20, negotiated > 0 ? negotiated : 20))
        } else {
            maxCmdPackageLength = 20
        }
#if !os(Linux)
        // collect needs the command reply channel before it can run.
        let commandService = transport is CoreBluetoothAidlabTransport ? userServiceUUID : nil
#else
        let commandService: CBUUID? = nil
#endif
        startNotify(
            uuid: cmdCharacteristicUUID,
            required: true,
            confirmService: commandService,
            onData: { [weak self] data in
                self?.processCommandChunk(data)
            }
        )
        drainChunkQueue()

        startNotify(
            // Firmware before 3.6.0 reports the battery on its own characteristic.
            uuid: isLegacyFirmware() ? batteryCharacteristicUUID : BatteryLevelService.batteryLevelCharacteristic,
            required: false,
            onData: { [weak self] data in
                self?.processBatteryPacket(data)
            }
        )

        if usesV4Protocol() {
            transport.readCharacteristic(BatteryLevelService.batteryLevelCharacteristic) { [weak self] result in
                guard let self else { return }
                onMainQueue {
                    guard self.sessionGeneration == generation else { return }
                    switch result {
                    case let .success(data):
                        self.processBatteryPacket(data)
                    case let .failure(error):
                        self.connection?.didReceiveError(AidlabError.fromTransport(error))
                    }
                }
            }
        }

        if commandService == nil { finishConnecting() }
    }

    var readyTask: Task<Void, Never>?

    func finishConnecting() {
        guard let connection, connectionPhase == .connecting || connectionPhase == .reconnecting,
              resetReason == nil else { return }
        connectionPhase = .connected
        let generation = sessionGeneration
        connection.didConnect()
        guard sessionGeneration == generation else { return }
        if let ready = onReady {
            // didConnect may request a disconnect before the radio reports it.
            guard resetReason == nil else { return }
            readyTask = Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation, !Task.isCancelled else { return }
                do {
                    try await ready()
                } catch {
                    guard self.sessionGeneration == generation, !Task.isCancelled else { return }
                    self.reportSetupError(error as? AidlabError ?? .configurationFailed(error))
                    self.resetSession(.unknownError)
                    return
                }
                guard self.sessionGeneration == generation, !Task.isCancelled else { return }
                self.readyTask = nil
                self.pendingConnect?.resume()
                self.pendingConnect = nil
            }
            return
        }
        pendingConnect?.resume()
        pendingConnect = nil
    }

    func createAidlabSDK() -> Bool {
        guard let firmwareRevision else {
            reportSetupError(.invalidData("Missing firmware revision"))
            return false
        }

        var fwVersion: [UInt8] = Array(firmwareRevision.utf8)
        aidlabSDK = AidlabSDK_create(&fwVersion, Int32(fwVersion.count))
        resetBleQueue()

        guard let aidlabSDK else {
            reportSetupError(.unsupportedFirmware(firmwareRevision))
            return false
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        AidlabSDK_set_context(context, aidlabSDK)
        AidlabSDK_set_error_callback(didReceiveError, context, aidlabSDK)

        AidlabSDK_set_ble_send_callback(bleSendCallback, aidlabSDK)
        AidlabSDK_set_ble_ready_callback(bleReadyCallback, aidlabSDK)
        AidlabSDK_set_ble_frame_result_callback(bleFrameResultCallback, aidlabSDK)

        capabilities = legacyCapabilities()
        hasLegacyClock = isLegacyFirmware()
        AidlabSDK_init_callbacks(didReceiveECG,
                                 didReceiveRespiration,
                                 didReceiveSkinTemperature,
                                 didReceiveAccelerometer,
                                 didReceiveGyroscope,
                                 didReceiveMagnetometer,
                                 didReceiveBatteryLevel,
                                 didReceiveSteps,
                                 didReceiveOrientation,
                                 didReceiveQuaternion,
                                 didReceiveRespirationRate,
                                 didReceiveHeartRate,
                                 didReceiveRr,
                                 didReceiveSoundVolume,
                                 didReceivePressure,
                                 didReceiveBodyPosition,
                                 didReceiveSignalQuality,
                                 didReceiveEDA,
                                 didReceiveGPS,
                                 didReceiveEvent,
                                 aidlabSDK)

        AidlabSDK_set_payload_callback(didReceivePayload, aidlabSDK)
        AidlabSDK_set_process_error_callback(didReceiveProcessError, aidlabSDK)

        AidlabSDK_init_synchronization_callbacks(syncStateDidChange, didReceiveUnsynchronizedSize, aidlabSDK)
        return true
    }

    // -- Private --------------------------------------------------------------

    private func sendRawBleData(_ data: [UInt8], completesFrame: Bool) {
        guard !data.isEmpty else { return }

        let chunkSize = resolvedChunkSize()
        var offset = 0

        while offset < data.count {
            let endIndex = min(offset + chunkSize, data.count)
            let chunk = Data(data[offset ..< endIndex])
            chunkQueue.append(
                QueuedBLEChunk(
                    data: chunk,
                    completesFrame: completesFrame && endIndex == data.count
                )
            )
            offset = endIndex
        }

        drainChunkQueue()
    }

    private func resolvedChunkSize() -> Int {
        guard usesV4Protocol() else {
            return 20
        }

        let negotiated = transport.mtuSize
        if negotiated > 0 {
            return min(512, min(maxCmdPackageLength, max(20, negotiated)))
        }
        return 20
    }

    func resetBleQueue() {
        chunkQueue.removeAll(keepingCapacity: false)
        readyForNextChunk = true
        completeFrameConfirmation(error: AidlabError.disconnected)
    }

    /// The caller holds `commandGate`, so no earlier frame is still waiting.
    private func beginFrameConfirmation() -> FrameConfirmation {
        let confirmation = FrameConfirmation()
        currentFrameConfirmation = confirmation
        frameConfirmationGeneration &+= 1
        frameConfirmationDeadline?.cancel()
        frameConfirmationDeadline = nil
        return confirmation
    }

    private func emitTrackedFrame(_ action: () -> Void) -> AidlabError? {
        frameEmission = .waiting
        defer { frameEmission = .idle }
        action()
        switch frameEmission {
        case .idle: return nil
        case .waiting: return .sdk("SDK rejected the BLE frame")
        case let .rejected(error): return error
        }
    }

    private func consumeTrackedFrameCallback() -> Bool {
        guard case .waiting = frameEmission else { return false }
        frameEmission = .idle
        return true
    }

    private func armFrameConfirmationDeadline() {
        if !usesV4Protocol() {
            completeFrameConfirmation()
            return
        }
        guard currentFrameConfirmation != nil else { return }

        frameConfirmationGeneration &+= 1
        let generation = frameConfirmationGeneration
        frameConfirmationDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            self?.frameConfirmationDidTimeout(generation: generation)
        }
        frameConfirmationDeadline = deadline
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Device.frameConfirmationTimeout,
            execute: deadline
        )
    }

    private func completeFrameConfirmation(error: Error? = nil) {
        frameConfirmationGeneration &+= 1
        frameConfirmationDeadline?.cancel()
        frameConfirmationDeadline = nil
        let confirmation = currentFrameConfirmation
        currentFrameConfirmation = nil
        frameEmission = .idle
        if let error {
            confirmation?.finish(.failure(error))
        } else {
            confirmation?.finish(.success(()))
        }
    }

    private func failFrameTransmission(_ error: AidlabError, reason: DisconnectReason = .unknownError) {
        chunkQueue.removeAll(keepingCapacity: false)
        readyForNextChunk = true
        reportSessionFailure(error)
        resetSession(reason)
    }

    /// Deliver the cause before teardown cancels onReady and releases command waiters.
    private func reportSessionFailure(_ error: AidlabError) {
        let hasCaller = currentFrameConfirmation != nil || pendingProcessCommand != nil ||
            pendingProcessTermination != nil || legacyCommandConfirmation != nil
        rejectFrame(error)
        legacyCommandConfirmation?.finish(.failure(error))
        if hasCaller, pendingConnect == nil, readyTask == nil { return }
        readyTask?.cancel()
        readyTask = nil
        reportSetupError(error)
    }

    /// Ends a session that the SDK cannot continue, so that didDisconnect reports why.
    func resetSession(_ reason: DisconnectReason) {
        resetReason = reason
        transport.disconnect()
    }

    /// Fails the frame in flight and the command that waits for it.
    private func rejectFrame(_ error: AidlabError) {
        completeFrameConfirmation(error: error)
        completePendingProcessCommand(.failure(error))
        completePendingProcessTermination(.failure(error))
    }

    private func frameConfirmationDidTimeout(generation: UInt64) {
        guard currentFrameConfirmation != nil, frameConfirmationGeneration == generation else { return }
        failFrameTransmission(.timeout(.frameConfirmation), reason: .timeout)
    }

    @MainActor
    func sendProcessCommand(
        _ payload: [UInt8],
        timeoutSeconds: TimeInterval? = nil,
        startedProcessId: UInt8? = nil,
        spawnedProcessId: UInt8? = nil,
        destinationPid: UInt16 = 0,
        raw: Bool = false,
        waitsForExit: Bool = false
    ) async throws -> UInt16? {
        try await withProcessCommand {
            try await sendProcessCommandLocked(
                payload,
                timeoutSeconds: timeoutSeconds ?? commandTimeout,
                startedProcessId: startedProcessId,
                spawnedProcessId: spawnedProcessId,
                destinationPid: destinationPid,
                raw: raw,
                waitsForExit: waitsForExit
            )
        }
    }

    @MainActor
    func sendProcessCommandLocked(
        _ payload: [UInt8],
        timeoutSeconds: TimeInterval,
        startedProcessId: UInt8?,
        spawnedProcessId: UInt8?,
        destinationPid: UInt16,
        raw: Bool,
        waitsForExit: Bool = false
    ) async throws -> UInt16? {
        guard let aidlabSDK else {
            throw AidlabError.notConnected
        }
        let frameConfirmation = beginFrameConfirmation()

        // Firmware before 2.2.18 answers commands without a process lifecycle. A raw payload leaves the lifecycle to
        // the delegate.
        let expectsShellResponse = destinationPid == 0 && !raw && hasProcesses()
        let waitsForLifecycle = expectsShellResponse || spawnedProcessId != nil
        let result: SystemProcessResult? = try await withCheckedThrowingContinuation { continuation in
            let waiter = PendingProcessCommand(
                continuation: continuation,
                startedProcessId: startedProcessId,
                spawnedProcessId: spawnedProcessId,
                waitsForExit: waitsForExit && expectsShellResponse,
                responseReceived: !expectsShellResponse
            )

            if waitsForLifecycle {
                // Stop, clear and legacy storage settings also use process 7.
                waiter.startsSynchronization = spawnedProcessId == Device.syncProcessId ||
                    (startedProcessId == Device.syncProcessId && payload == commandBytes(synchronizationStartCommand()))
                pendingProcessCommand = waiter
            }

            var bytes = payload
            if let error = emitTrackedFrame({
                if destinationPid == 0 || raw {
                    AidlabSDK_send(&bytes, Int32(bytes.count), Int32(destinationPid), aidlabSDK)
                } else {
                    AidlabSDK_send_process_command(
                        &bytes,
                        Int32(bytes.count),
                        Int32(destinationPid),
                        aidlabSDK
                    )
                }
            }) {
                completeFrameConfirmation(error: error)
                if waitsForLifecycle {
                    completePendingProcessCommand(.failure(error), waiter: waiter)
                } else {
                    continuation.resume(throwing: error)
                }
                return
            }

            if waitsForLifecycle {
                DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self, weak waiter] in
                    guard let self, let waiter, waiter.exitPid == nil else { return }
                    completePendingProcessCommand(
                        .failure(AidlabError.timeout(.command)),
                        waiter: waiter
                    )
                }
            } else {
                continuation.resume(returning: nil)
            }
        }

        try await frameConfirmation.wait()
        if destinationPid != 0 {
            return destinationPid
        }
        guard let result else { return nil }
        guard result.accepted else { throw rejection(payload, result) }
        return result.pid
    }

    /// A rejection that reads like its cause: the command name, e.g. "collect", and the reason.
    private func rejection(_ command: [UInt8], _ result: SystemProcessResult) -> AidlabError {
        let name = String(bytes: command.prefix { $0 != 0x20 && $0 != 0 }, encoding: .utf8) ?? ""
        return .commandRejected(command: name, reason: result.rejectionReason)
    }

    @MainActor
    private func sendActiveProcessCommandLocked(
        _ payload: [UInt8],
        pid: UInt16
    ) async throws -> UInt16? {
        guard let aidlabSDK else {
            throw AidlabError.notConnected
        }
        let frameConfirmation = beginFrameConfirmation()
        let result: SystemProcessResult = try await withCheckedThrowingContinuation { continuation in
            let waiter = PendingProcessTermination(pid: pid, continuation: continuation)
            pendingProcessTermination = waiter

            var bytes = payload
            if let error = emitTrackedFrame({
                AidlabSDK_send_process_command(&bytes, Int32(bytes.count), Int32(pid), aidlabSDK)
            }) {
                completeFrameConfirmation(error: error)
                completePendingProcessTermination(.failure(error), waiter: waiter)
                return
            }

            // Service-PID commands have no shell accepted response; start the exit budget at send.
            DispatchQueue.main.asyncAfter(deadline: .now() + syncExitTimeout) { [weak self, weak waiter] in
                guard let self, let waiter else { return }
                completePendingProcessTermination(
                    .failure(AidlabError.timeout(.processExit)),
                    waiter: waiter
                )
            }
        }
        try await frameConfirmation.wait()
        if result.status == Device.systemExited {
            return pid
        }
        throw rejection(payload, result)
    }

    func completePendingProcessCommand(
        _ result: Result<SystemProcessResult?, Error>,
        waiter expectedWaiter: PendingProcessCommand? = nil
    ) {
        guard let waiter = pendingProcessCommand else { return }
        if let expectedWaiter, waiter !== expectedWaiter { return }
        pendingProcessCommand = nil

        switch result {
        case let .success(value):
            waiter.continuation.resume(returning: value)
        case let .failure(error):
            // A failed command no longer waits for its frame, so the next command starts clean.
            completeFrameConfirmation(error: error)
            waiter.continuation.resume(throwing: error)
        }
    }

    func completePendingProcessTermination(
        _ result: Result<SystemProcessResult, Error>,
        waiter expectedWaiter: PendingProcessTermination? = nil
    ) {
        guard let waiter = pendingProcessTermination else { return }
        if let expectedWaiter, waiter !== expectedWaiter { return }
        pendingProcessTermination = nil

        switch result {
        case let .success(value): waiter.continuation.resume(returning: value)
        case let .failure(error):
            completeFrameConfirmation(error: error)
            waiter.continuation.resume(throwing: error)
        }
    }

    private func handleProcessCommandPayload(pid: UInt16, payload: Data) {
        guard let result = parseSystemProcessInformation(sourcePid: pid, payload: payload) else {
            return
        }
        var commandCompletion: (PendingProcessCommand, Result<SystemProcessResult?, Error>)?
        updateActiveProcessPids(result)
        let terminationWaiter = pendingProcessTermination
        if result.status == Device.systemAccepted || result.status == Device.systemRejected,
           let waiter = pendingProcessCommand {
            if !waiter.responseReceived {
                if waiter.answers(result) {
                    waiter.responseReceived = true
                    waiter.response = result
                    if result.accepted, result.pid != 0, waiter.waitsForExit {
                        // The command stays pending until this PID exits, which can follow in the same notification.
                        waiter.exitPid = result.pid
                        DispatchQueue.main.asyncAfter(deadline: .now() + syncExitTimeout) { [weak self, weak waiter] in
                            guard let self, let waiter else { return }
                            completePendingProcessCommand(
                                .failure(AidlabError.timeout(.processExit)),
                                waiter: waiter
                            )
                        }
                    } else if !result.accepted || waiter.spawnedProcessId == nil {
                        pendingProcessCommand = nil
                        commandCompletion = (waiter, .success(result))
                    }
                }
            } else if waiter.spawnedProcessId != nil,
                      result.status == Device.systemRejected || result.processId == waiter.spawnedProcessId {
                // Firmware 3.7.84-3.7.110 starts a sync with collect and refuses it while another sync runs; the
                // collect succeeded either way.
                pendingProcessCommand = nil
                commandCompletion = (waiter, .success(waiter.response))
            }
        }

        if commandCompletion == nil, result.status != Device.systemAccepted,
           let waiter = pendingProcessCommand, let exitPid = waiter.exitPid, exitPid == result.pid {
            // A sync stop ends with `exited`; `rejected` or kill_failure fails it, as the 2.8.0 model answers `kill`.
            pendingProcessCommand = nil
            commandCompletion = (waiter, .success(result.status == Device.systemExited ? waiter.response : result))
        }

        if let (waiter, completion) = commandCompletion {
            // The link can drop after acceptance but before SYNC_STARTED.
            if waiter.startsSynchronization, result.accepted, result.pid != 0, result.processId == Device.syncProcessId {
                MainActor.assumeIsolated { syncState = .start }
            }
            switch completion {
            case let .success(value): waiter.continuation.resume(returning: value)
            case let .failure(error): waiter.continuation.resume(throwing: error)
            }
        } else if result.status != Device.systemAccepted, terminationWaiter?.pid == result.pid {
            // A stop through the sync PID waits for `exited`; `accepted` keeps it waiting, and `rejected` or
            // kill_failure fails it, as the 2.8.0 model answers `kill`.
            completePendingProcessTermination(.success(result), waiter: terminationWaiter)
        }
        if result.status == Device.systemExited, let session {
            session.delegate.processDidExit(session.aidlab, pid: result.pid, exitStatus: result.detail.map { Int($0) })
        }
    }

    private func updateActiveProcessPids(_ result: SystemProcessResult) {
        // An `accepted` with PID 0 names no process, e.g. `sync stop` without a sync.
        if result.status == Device.systemAccepted, result.pid != 0, let processId = result.processId,
           processId == Device.collectProcessId || processId == Device.syncProcessId {
            activeProcessPids[processId] = result.pid
        } else if result.status == Device.systemExited {
            if activePid(for: Device.syncProcessId) == result.pid {
                // Keep a terminal status that arrived before the process exited.
                MainActor.assumeIsolated {
                    if syncState == .start, resetSynchronization() {
                        session?.synchronizationDidUpdate(.interrupted)
                    }
                }
            }
            // Firmware before 3.7.113 reports an ended collect process with a wrong process ID; the PID is unique.
            activeProcessPids = activeProcessPids.filter { $0.value != result.pid }
        }
    }

    private func activePid(for processId: UInt8) -> UInt16? {
        activeProcessPids[processId]
    }

    private func parseSystemProcessInformation(sourcePid: UInt16, payload: Data) -> SystemProcessResult? {
        guard sourcePid == 0, hasProcesses(),
              let status = payload.first,
              status <= Device.systemKillFailure
        else {
            return nil
        }

        let bytes = [UInt8](payload)
        let pid: UInt16 = if bytes.count >= 3 {
            UInt16(bytes[1]) | (UInt16(bytes[2]) << 8)
        } else {
            0
        }

        let processId = bytes.count >= 4 ? bytes[3] : nil
        // Aidlab 1 and released firmware don't send the reason of `rejected` or the exit status of `exited`.
        let detail = bytes.count >= 5 ? bytes[4] : nil
        return SystemProcessResult(status: status, pid: pid, processId: processId, detail: detail)
    }

    private func processCommandChunk(_ data: Data) {
        guard let aidlabSDK else { return }
        var scratchVal = [UInt8](data)
        AidlabSDK_process_ble_chunk(&scratchVal, Int32(scratchVal.count), aidlabSDK)
    }

    private func processBatteryPacket(_ data: Data) {
        guard aidlabSDK != nil else { return }
        var scratchVal = [UInt8](data)
        AidlabSDK_process_battery_package(&scratchVal, Int32(scratchVal.count), aidlabSDK)
    }

    func drainChunkQueue() {
        guard readyForNextChunk else { return }
        guard !chunkQueue.isEmpty else { return }

        let generation = sessionGeneration
        let chunk = chunkQueue.removeFirst()
        readyForNextChunk = false
        transport.writeCharacteristic(
            cmdCharacteristicUUID,
            data: chunk.data,
            withResponse: !usesV4Protocol()
        ) { [weak self] result in
            guard let self else { return }
            let completesFrame = chunk.completesFrame
            onMainQueue {
                guard self.sessionGeneration == generation else { return }
                switch result {
                case .success:
                    self.handleCommandWriteResult(error: nil, completesFrame: completesFrame)
                case let .failure(error):
                    self.handleCommandWriteResult(error: error, completesFrame: completesFrame)
                }
            }
        }
    }

    func handleCommandWriteResult(error: Error?, completesFrame: Bool) {
        if let error {
            failFrameTransmission(AidlabError.fromTransport(error))
            return
        }

        if completesFrame {
            armFrameConfirmationDeadline()
        }
        readyForNextChunk = true
        drainChunkQueue()
    }

    // -- AidlabSDK callback handlers ------------------------------------------

    // BLE Communication callbacks
    private let bleSendCallback: callbackBLESend = { context, data, size in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()

        let dataArray = Array(UnsafeBufferPointer(start: data, count: Int(size)))
        let completesFrame = self_.consumeTrackedFrameCallback()
        self_.sendRawBleData(dataArray, completesFrame: completesFrame)
    }

    private let bleReadyCallback: callbackBLEReady = { context in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.completeFrameConfirmation()
    }

    private let bleFrameResultCallback: callbackBLEFrameResult = { context, result in
        guard let context, result != 0 else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.rejectFrame(.frameRejected(code: result))
    }

    // Data callbacks carry live data with `past` false and synchronized data with `past` true.
    private let didReceiveECG: callbackSampleTime = { context, past, timestamp, value in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveECG(ECGSample(
            context: self_.reading(past), timestampMs: timestamp, volts: value))
    }

    private let didReceiveRespiration: callbackSampleTime = { context, past, timestamp, value in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveRespiration(Respiration(
            context: self_.reading(past), timestampMs: timestamp, ohms: value))
    }

    private let didReceiveSkinTemperature: callbackSampleTime = { context, past, timestamp, value in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveSkinTemperature(SkinTemperature(
            context: self_.reading(past), timestampMs: timestamp, celsius: value))
    }

    private let didReceiveAccelerometer: callbackAccelerometer = { context, past, timestamp, ax, ay, az in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveAcceleration(Acceleration(context: self_.reading(past), timestampMs: timestamp, xG: ax, yG: ay, zG: az))
    }

    private let didReceiveGyroscope: callbackGyroscope = { context, past, timestamp, gx, gy, gz in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveGyroscope(Gyroscope(
            context: self_.reading(past), timestampMs: timestamp, xDps: gx, yDps: gy, zDps: gz))
    }

    private let didReceiveMagnetometer: callbackMagnetometer = { context, past, timestamp, mx, my, mz in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveMagnetometer(Magnetometer(
            context: self_.reading(past), timestampMs: timestamp, xMicrotesla: mx, yMicrotesla: my, zMicrotesla: mz))
    }

    private let didReceiveQuaternion: callbackQuaternion = { context, past, timestamp, qw, qx, qy, qz in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveQuaternion(Quaternion(context: self_.reading(past), timestampMs: timestamp, w: qw, x: qx, y: qy, z: qz))
    }

    private let didReceiveOrientation: callbackOrientation = { context, past, timestamp, roll, pitch, yaw in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveOrientation(Orientation(
            context: self_.reading(past), timestampMs: timestamp, rollDegrees: roll, pitchDegrees: pitch, yawDegrees: yaw))
    }

    private let didReceiveEDA: callbackEda = { context, past, timestamp, conductance in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveEDA(EDA(
            context: self_.reading(past), timestampMs: timestamp, microsiemens: conductance))
    }

    private let didReceiveGPS: callbackGps = { context, past, timestamp, latitude, longitude, altitude, speed, heading, hdop in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveGPS(GPSFix(
            context: self_.reading(past), timestampMs: timestamp,
            latitudeDegrees: Double(latitude), longitudeDegrees: Double(longitude), altitudeMeters: altitude,
            speedMetersPerSecond: speed, headingDegrees: heading, hdop: hdop))
    }

    private let didReceiveBodyPosition: callbackBodyPosition = { context, past, timestamp, bodyPosition in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        let position = BodyPosition(bodyPosition: bodyPosition)
        self_.session?.delegate.didReceiveBodyPosition(BodyPositionSample(
            context: self_.reading(past), timestampMs: timestamp, position: position))
    }

    private let didReceiveHeartRate: callbackHeartRate = { context, past, timestamp, heartRate in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveHeartRate(HeartRate(context: self_.reading(past), timestampMs: timestamp, bpm: Int(heartRate)))
    }

    private let didReceiveRr: callbackRr = { context, past, timestamp, rr in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveRRInterval(RRInterval(
            context: self_.reading(past), timestampMs: timestamp, milliseconds: rr))
    }

    private let didReceiveRespirationRate: callbackRespirationRate = { context, past, timestamp, respirationRate in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveRespirationRate(RespirationRate(
            context: self_.reading(past), timestampMs: timestamp, breathsPerMinute: respirationRate))
    }

    private let didReceiveSoundVolume: callbackSoundVolume = { context, past, timestamp, soundVolume in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveSoundVolume(SoundVolume(
            context: self_.reading(past), timestampMs: timestamp, raw: soundVolume))
    }

    private let didReceivePressure: callbackPressure = { context, past, timestamp, value in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceivePressure(NasalPressure(
            context: self_.reading(past), timestampMs: timestamp, raw: value))
    }

    private let didReceivePayload: callbackPayload = { context, pid, payload, payloadLength, options in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()

        let rawPayload = if let payload, payloadLength > 0 {
            Data(bytes: payload, count: Int(payloadLength))
        } else {
            Data()
        }

        self_.handleProcessCommandPayload(pid: pid, payload: rawPayload)
        if rawPayload == Device.legacyCommandReceived {
            self_.legacyCommandConfirmation?.finish(.success(()))
        }
        if let session = self_.session {
            session.delegate.didReceiveProcessOutput(session.aidlab, pid: pid, payload: rawPayload, options: options)
        }
    }

    private let didReceiveProcessError: callbackProcessError = { context, pid, payload, payloadLength, options in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        let rawPayload = if let payload, payloadLength > 0 {
            Data(bytes: payload, count: Int(payloadLength))
        } else {
            Data()
        }
        if let session = self_.session {
            session.delegate.didReceiveProcessError(session.aidlab, pid: pid, payload: rawPayload, options: options)
        }
    }

    /// The core event is valid only during the call, so it is converted before the delegate sees it.
    private let didReceiveEvent: callbackEvent = { context, past, event in
        guard let context, let event, let deviceEvent = makeDeviceEvent(event.pointee) else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        let endMs = event.pointee.endTimestamp == 0 ? nil : event.pointee.endTimestamp
        self_.session?.delegate.receive(deviceEvent, context: self_.reading(past),
                                        type: event.pointee.type, code: event.pointee.code,
                                        startMs: event.pointee.timestamp, endMs: endMs)
    }

    private let didReceiveError: callbackError = { context, code, text in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()

        guard let cStringPointer = text,
              let string = String(validatingCString: cStringPointer)
        else { return }

        switch code {
        case AIDLAB_ERROR_PROTOCOL:
            self_.reportSessionFailure(.protocolViolation(string))
            // The session is unreliable; reset it once the core call that reported the error returns.
            let generation = self_.sessionGeneration
            DispatchQueue.main.async {
                guard self_.sessionGeneration == generation else { return }
                self_.resetSession(.unknownError)
            }
        case AIDLAB_ERROR_TRANSPORT:
            self_.connection?.didReceiveError(.transport(string))
        default:
            if case .waiting = self_.frameEmission {
                self_.frameEmission = .rejected(.sdk(string))
                return
            }
            self_.connection?.didReceiveError(.sdk(string))
        }
    }

    private let didReceiveSignalQuality: callbackSignalQuality = { context, past, timestamp, value in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveSignalQuality(SignalQuality(
            context: self_.reading(past), timestampMs: timestamp, raw: value))
    }

    private let didReceiveBatteryLevel: callbackBatteryLevel = { context, stateOfCharge in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        if let session = self_.session {
            session.delegate.didReceiveBatteryLevel(session.aidlab, stateOfCharge: stateOfCharge)
        }
    }

    private let didReceiveSteps: callbackSteps = { context, past, timestamp, value in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        self_.session?.delegate.didReceiveSteps(Steps(
            context: self_.reading(past), timestampMs: timestamp, count: value))
    }

    private let syncStateDidChange: callbackSyncState = { context, state in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        guard let update = SyncState(syncState: state) else { return }
        MainActor.assumeIsolated { self_.receiveSyncState(update) }
    }

    private let didReceiveUnsynchronizedSize: callbackUnsynchronizedSize = { context, unsynchronizedSize, syncBytesPerSecond in
        guard let context else { return }
        let self_ = Unmanaged<Device>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated { self_.receiveSyncSize(unsynchronizedSize, bytesPerSecond: syncBytesPerSecond) }
    }
}

extension Device {
    struct SystemProcessResult {
        let status: UInt8
        let pid: UInt16
        let processId: UInt8?
        /// The reason of `rejected` or the exit status of `exited`.
        let detail: UInt8?

        var accepted: Bool {
            status == Device.systemAccepted
        }

        var rejectionReason: RejectionReason {
            // Aidlab 1 keeps kill_failure (status 3) for released SDKs; it is `rejected` with ESRCH.
            if status == Device.systemKillFailure {
                return .noSuchProcess
            }
            return detail.flatMap { RejectionReason(rawValue: Int($0)) } ?? .unknown
        }
    }

    final class PendingProcessCommand: @unchecked Sendable {
        let continuation: CheckedContinuation<SystemProcessResult?, Error>
        let startedProcessId: UInt8?
        let spawnedProcessId: UInt8?
        var startsSynchronization = false
        /// Whether the command ends only once the process it names exits, as `sync stop` does.
        let waitsForExit: Bool
        var responseReceived: Bool
        var response: SystemProcessResult?
        /// The accepted PID whose `exited` ends the command.
        var exitPid: UInt16?

        init(
            continuation: CheckedContinuation<SystemProcessResult?, Error>,
            startedProcessId: UInt8?,
            spawnedProcessId: UInt8?,
            waitsForExit: Bool,
            responseReceived: Bool
        ) {
            self.continuation = continuation
            self.startedProcessId = startedProcessId
            self.spawnedProcessId = spawnedProcessId
            self.waitsForExit = waitsForExit
            self.responseReceived = responseReceived
        }

        /// Whether an `accepted` or `rejected` result answers this command rather than a raw payload sent before it.
        /// An SDK command names the process type it starts, so the rejection of an unknown raw command, one-byte or
        /// naming no process (0xFF), never answers it.
        func answers(_ result: SystemProcessResult) -> Bool {
            // Older A1 firmware rejects a full process table without naming the requested process.
            if result.status == Device.systemRejected, result.pid == 0, result.processId == 0 {
                return true
            }
            guard let startedProcessId else { return true }
            return result.processId == startedProcessId
        }
    }

    final class PendingProcessTermination: @unchecked Sendable {
        let pid: UInt16
        let continuation: CheckedContinuation<SystemProcessResult, Error>

        init(pid: UInt16, continuation: CheckedContinuation<SystemProcessResult, Error>) {
            self.pid = pid
            self.continuation = continuation
        }
    }
}

//
//  Copyright © 2026 Aidlab. All rights reserved.
//

// Synchronization transcripts from Aidlab 1 (3.7.115) and Aidlab 2 (4.x).

@testable import AidlabSDK
import CoreBluetooth
import XCTest

private let commandCharacteristic = CBUUID(string: "51366E80-CF3A-11E1-9AB4-0002A5D5C51B")

private let accepted: UInt8 = 0
private let rejected: UInt8 = 1
private let exited: UInt8 = 2
private let syncProcess: UInt8 = 7
private let syncStart: UInt64 = 0
private let syncStop: UInt64 = 1
private let syncEnd: UInt64 = 2
private let syncCount: UInt64 = 4

private func syncOptions(_ status: UInt64, _ value: UInt64 = 0) -> UInt64 {
    (status << 32) | value
}

/// A SystemProcessInformation payload for `pid` running process `processId`, with the reason of `rejected` or the
/// exit status of `exited` as `detail`.
private func lifecycle(_ status: UInt8, _ pid: UInt16, _ processId: UInt8, _ detail: UInt8? = nil) -> [UInt8] {
    [status, UInt8(pid & 0xFF), UInt8(pid >> 8), processId] + (detail.map { [$0] } ?? [])
}

private func littleEndian(_ value: UInt64) -> [UInt8] {
    (0 ..< 8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// One frame as Aidlab 1 from 3.7.11x sends it (V3.1): a 20-byte header notification, then the payload in 20-byte
/// notifications whose padding the firmware does not clear.
private func v31(_ payload: [UInt8], pid: UInt16 = 0, options: UInt64 = 0) -> [[UInt8]] {
    var header = [1, UInt8(payload.count & 0xFF), UInt8(payload.count >> 8), 0, UInt8(pid & 0xFF), UInt8(pid >> 8)]
    header += littleEndian(options)
    header += [UInt8](repeating: 0, count: 20 - header.count)
    let chunks = stride(from: 0, to: payload.count, by: 20).map { offset in
        (offset ..< offset + 20).map { $0 < payload.count ? payload[$0] : 0xEE }
    }
    return [header] + chunks
}

/// A device frame of the V4 protocol (firmware 4.x).
private func v4(_ payload: [UInt8], pid: UInt16, processType: UInt8, options: UInt64) -> [UInt8] {
    var header = [4, 0x0A, processType, UInt8(payload.count & 0xFF), UInt8(payload.count >> 8),
                  UInt8(pid & 0xFF), UInt8(pid >> 8)]
    header += littleEndian(options)
    header += [UInt8](repeating: 0, count: 20 - header.count)
    return header + payload
}

/// Transport that records the command writes and replays device notifications; Aidlab 2 frames get their ACK.
private final class TranscriptTransport: AidlabTransport, @unchecked Sendable {
    let address = UUID()
    let name: String? = "Aidlab"
    var rssi: NSNumber = -50
    var mtuSize = 244
    var onDisconnect: ((DisconnectReason, Error?) -> Void)?

    let firmware: String
    private(set) var writes: [[UInt8]] = []
    var onWrite: (() -> Void)?
    private var notifications: [CBUUID: (Data) -> Void] = [:]

    init(firmware: String) {
        self.firmware = firmware
    }

    /// Text of the bytes written to the command characteristic, in order.
    var commandText: String {
        String(bytes: writes.joined(), encoding: .isoLatin1) ?? ""
    }

    func connect(completion: @escaping (Result<Void, Error>) -> Void) {
        DispatchQueue.main.async { completion(.success(())) }
    }

    func disconnect() {
        DispatchQueue.main.async { self.onDisconnect?(.appDisconnected, nil) }
    }

    func readCharacteristic(_ uuid: CBUUID, completion: @escaping (Result<Data, Error>) -> Void) {
        let data = uuid.uuidString.uppercased() == "2A19"
            ? Data([80])
            : Data((uuid.uuidString.uppercased() == "2A26" ? firmware : "Aidlab").utf8)
        DispatchQueue.main.async { completion(.success(data)) }
    }

    func writeCharacteristic(_ uuid: CBUUID, data: Data, withResponse: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
        if uuid == commandCharacteristic {
            let bytes = [UInt8](data)
            writes.append(bytes)
            if bytes.count >= 20, bytes[0] == 4, bytes[16] & 0x04 != 0 {
                notify([0x06])
            }
            onWrite?()
        }
        if withResponse {
            DispatchQueue.main.async { completion(.success(())) }
        } else {
            completion(.success(()))
        }
    }

    func startNotifications(_ uuid: CBUUID, onData: @escaping (Data) -> Void, onError _: @escaping (Error) -> Void) {
        notifications[uuid] = onData
    }

    func stopNotifications(_ uuid: CBUUID) {
        notifications.removeValue(forKey: uuid)
    }

    /// Sends a notification on the command characteristic, as CoreBluetooth does, on the main queue.
    func notify(_ bytes: [UInt8]) {
        DispatchQueue.main.async {
            self.notifications[commandCharacteristic]?(Data(bytes))
        }
    }

    /// Sends one device frame: V3.1 notifications on Aidlab 1, a V4 frame on Aidlab 2.
    func send(_ payload: [UInt8], pid: UInt16 = 0, options: UInt64 = 0) {
        if firmware.hasPrefix("4.") {
            notify(v4(payload, pid: pid, processType: pid == 0 ? 0 : syncProcess, options: options))
        } else {
            v31(payload, pid: pid, options: options).forEach(notify)
        }
    }

    func respond(_ response: String) {
        if response == "drop" {
            DispatchQueue.main.async { self.onDisconnect?(.deviceDisconnected, nil) }
            return
        }
        let fields = response.split(separator: ":")
        guard fields.count == 2, let pid = UInt16(fields[1]) else { return XCTFail(response) }
        switch fields[0] {
        case "accept": send(lifecycle(accepted, pid, syncProcess))
        case "collect": send(lifecycle(accepted, pid, 8))
        case "exit": send(lifecycle(exited, pid, syncProcess))
        case "reject": send(lifecycle(rejected, pid, syncProcess, 6))
        case "started": send([0], pid: pid, options: syncOptions(syncStart))
        case "stopped": send([0], pid: pid, options: syncOptions(syncStop))
        case "completed": send([0], pid: pid, options: syncOptions(syncEnd))
        case "empty": send([0], pid: pid, options: syncOptions(5))
        default: XCTFail(response)
        }
    }
}

private final class TranscriptDelegate: AidlabDelegate, @unchecked Sendable {
    var exits: [(pid: UInt16, status: Int?)] = []
    var syncStates: [AidlabSynchronization.Update] = []

    func didReceiveError(_: Aidlab, error _: AidlabError) {}

    func processDidExit(_: Aidlab, pid: UInt16, exitStatus: Int?) {
        exits.append((pid, exitStatus))
    }

    func synchronizationDidUpdate(_: Aidlab, update: AidlabSynchronization.Update) {
        if case .progress = update { return }
        syncStates.append(update)
    }
}

private struct Session {
    let transport: TranscriptTransport
    let delegate: TranscriptDelegate
    let device: Device
}

@MainActor
final class DeviceSyncTranscriptTests: XCTestCase {
    func testSharedSyncContract() async throws {
        let path = ProcessInfo.processInfo.environment["AIDLAB_SYNC_CONTRACT"]
        let local = URL(fileURLWithPath: "../../../../tests/fixtures/sync-contract.txt",
                        relativeTo: URL(fileURLWithPath: #filePath)).standardizedFileURL
        let url = path.map { URL(fileURLWithPath: $0) } ?? local
        if path == nil, !FileManager.default.fileExists(atPath: url.path) {
            throw XCTSkip("Set AIDLAB_SYNC_CONTRACT to replay the cross-platform synchronization contract.")
        }
        let rows = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            .filter { !$0.isEmpty && !$0[0].hasPrefix("#") }
        XCTAssertFalse(rows.isEmpty)
        if let invalid = rows.first(where: { $0.count != 8 }) { return XCTFail(invalid.description) }
        for (_, steps) in Dictionary(grouping: rows, by: { $0[0] }) {
            let first = try XCTUnwrap(steps.first)
            let transport = TranscriptTransport(firmware: first[1])
            let sensor = Aidlab(transport: transport)
            let delegate = TranscriptDelegate()
            try await sensor.connect(delegate: delegate)
            defer { sensor.disconnect() }
            for row in steps {
                XCTAssertEqual(row[1], transport.firmware)
                try await replay(row, sensor: sensor, transport: transport, delegate: delegate)
            }
        }
    }

    private func replay(_ row: [String], sensor: Aidlab, transport: TranscriptTransport, delegate: TranscriptDelegate) async throws {
        func list(_ field: String) -> [String] {
            field == "-" ? [] : field.split(separator: ",").map(String.init)
        }
        let action = row[2], responses = list(row[4]), context = row.joined(separator: " ")
        delegate.syncStates.removeAll()
        delegate.exits.removeAll()
        let before = transport.writes.count
        let commands = ["start": "sync fast", "stop": "sync stop", "clear": "sync clear", "collect": "collect flags 00000000 00000000"]
        let command = try XCTUnwrap(commands[action], context)
        if row[3] != "-" {
            let target = try XCTUnwrap(UInt16(row[3]), context)
            transport.onWrite = { [unowned transport] in
                let bytes = Array(transport.writes.dropFirst(before).joined())
                let header = transport.firmware.hasPrefix("4.") ? 20 : 7
                guard bytes.count >= header + command.utf8.count + 1 else { return }
                transport.onWrite = nil
                XCTAssertEqual(UInt16(bytes[5]) | (UInt16(bytes[6]) << 8), target, context)
                XCTAssertEqual(Array(bytes.dropFirst(header).prefix(while: { $0 != 0 })), Array(command.utf8), context)
                responses.forEach(transport.respond)
            }
        }
        do {
            switch action {
            case "start": try await sensor.synchronization.start()
            case "stop": try await sensor.synchronization.stop()
            case "clear": try await sensor.synchronization.clear()
            case "collect": try await sensor.collect(live: [], store: [])
            default: return XCTFail(context)
            }
            XCTAssertFalse(responses.contains("drop") || responses.contains("reject:0"), context)
        } catch AidlabError.commandRejected("sync", .busy) {
            XCTAssertTrue(responses.contains("reject:0"), context)
        } catch AidlabError.disconnected {
            XCTAssertTrue(responses.contains("drop"), context)
        }
        // The last notifications may follow command acceptance on the main queue.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertNil(transport.onWrite, context)
        if row[3] == "-" { XCTAssertEqual(transport.writes.count, before, context) }
        XCTAssertEqual(delegate.syncStates.map { String(describing: $0) }, list(row[5]), context)
        XCTAssertEqual(delegate.exits.map { String($0.pid) }, list(row[6]), context)
        XCTAssertEqual(String(sensor.synchronization.isRunning), row[7], context)
    }

    // -- Aidlab 1 3.7.115 -----------------------------------------------------

    func testAidlab1StopEndsWithTheExitOfTheRunningSyncThenClearRuns() async throws {
        let session = try await startSync(firmware: "3.7.115", pid: 4)
        let (transport, delegate, device) = (session.transport, session.delegate, session.device)
        var stopped = false
        let stop = Task {
            defer { stopped = true }
            return try await device.stopSynchronization()
        }
        await waitUntil { transport.commandText.contains("sync stop") }
        let clear = Task { try await device.clearSynchronization() }

        // The slot's sync takes the stop: create_success, its SYNC_STOP, then kill_success once it ends.
        transport.send(lifecycle(accepted, 4, syncProcess))
        transport.send(Array("sync stop".utf8), pid: 4, options: syncOptions(syncStop))
        await waitUntil { delegate.syncStates.count == 2 }
        XCTAssertFalse(stopped)
        XCTAssertFalse(transport.commandText.contains("sync clear"))

        transport.send(lifecycle(exited, 4, syncProcess))
        let stoppedPid = try await stop.value
        XCTAssertEqual(stoppedPid, 4)
        await waitUntil { transport.commandText.contains("sync clear") }

        // The freed slot runs the clear, which ends without output.
        transport.send(lifecycle(accepted, 4, syncProcess))
        transport.send(lifecycle(exited, 4, syncProcess))
        let cleared = try await clear.value
        XCTAssertEqual(cleared, 4)
        await waitUntil { delegate.exits.count == 2 }
        XCTAssertEqual(delegate.syncStates, [.started, .stopped])
        XCTAssertEqual(delegate.exits.map(\.pid), [4, 4])
        XCTAssertEqual(delegate.exits.map(\.status), [nil, nil])
    }

    func testAidlab1ClearDuringTheSyncGetsCreateFailure() async throws {
        let session = try await startSync(firmware: "3.7.115", pid: 4)
        let (transport, device) = (session.transport, session.device)
        let clear = Task { try await device.clearSynchronization() }
        await waitUntil { transport.commandText.contains("sync clear") }

        transport.send(lifecycle(rejected, 0, syncProcess))

        do {
            _ = try await clear.value
            XCTFail("create_failure must reject the clear")
        } catch AidlabError.commandRejected("sync", .unknown) {}
    }

    func testAidlab1SyncThatEndsBeforeItsStopLeavesTheStopToANewOne() async throws {
        let session = try await startSync(firmware: "3.7.115", pid: 4)
        let (transport, delegate, device) = (session.transport, session.delegate, session.device)
        let stop = Task { try await device.stopSynchronization() }
        await waitUntil { transport.commandText.contains("sync stop") }

        // The sync ran out of data while the stop was on its way; the stop then starts a sync in the freed slot, which
        // stops and exits at once.
        transport.send(Array("sync end".utf8), pid: 4, options: syncOptions(syncEnd))
        transport.send(lifecycle(exited, 4, syncProcess))
        transport.send(lifecycle(accepted, 4, syncProcess))
        transport.send(Array("sync stop".utf8), pid: 4, options: syncOptions(syncStop))
        transport.send(lifecycle(exited, 4, syncProcess))

        let stoppedPid = try await stop.value
        XCTAssertEqual(stoppedPid, 4)
        await waitUntil { delegate.exits.count == 2 && delegate.syncStates.count == 3 }
        XCTAssertEqual(delegate.syncStates, [.started, .completed, .stopped])
        XCTAssertEqual(delegate.exits.map(\.pid), [4, 4])
        XCTAssertEqual(delegate.exits.map(\.status), [nil, nil])
    }

    // -- Aidlab 2 4.1.0 -------------------------------------------------------

    func testAidlab2StopAnswersAfterTheSyncEndedThenClearRuns() async throws {
        let session = try await startSync(firmware: "4.1.0", pid: 21)
        let (transport, delegate, device) = (session.transport, session.delegate, session.device)
        let stop = Task { try await device.stopSynchronization() }
        await waitUntil { transport.commandText.contains("sync stop") }
        let clear = Task { try await device.clearSynchronization() }

        // SIGTERM: the sync reports SYNC_STOP and ends; the shell answers `accepted` and then sends the `exited` it
        // held back (128 + 15).
        transport.send(Array("sync stop".utf8), pid: 21, options: syncOptions(syncStop, 4096))
        transport.send(lifecycle(accepted, 21, syncProcess))
        transport.send(lifecycle(exited, 21, syncProcess, 143))
        let stoppedPid = try await stop.value
        XCTAssertEqual(stoppedPid, 21)

        // The clear reports the emptied storage before it exits.
        await waitUntil { transport.commandText.contains("sync clear") }
        transport.send(lifecycle(accepted, 22, syncProcess))
        transport.send(Array("sync count".utf8), pid: 22, options: syncOptions(syncCount))
        transport.send(lifecycle(exited, 22, syncProcess, 0))
        let cleared = try await clear.value
        XCTAssertEqual(cleared, 22)
        await waitUntil { delegate.exits.count == 2 }
        XCTAssertEqual(delegate.exits.map(\.pid), [21, 22])
        XCTAssertEqual(delegate.exits.map(\.status), [143, 0])
    }

    func testAidlab2ClearDuringTheSyncIsRejectedAsBusy() async throws {
        let session = try await startSync(firmware: "4.1.0", pid: 21)
        let (transport, device) = (session.transport, session.device)
        let clear = Task { try await device.clearSynchronization() }
        await waitUntil { transport.commandText.contains("sync clear") }

        transport.send(lifecycle(rejected, 0, syncProcess, 6))

        do {
            _ = try await clear.value
            XCTFail("a busy rejection must fail the clear")
        } catch AidlabError.commandRejected("sync", .busy) {}
    }

    func testAidlab2SyncThatEndsBeforeItsStopMakesTheStopReturnNil() async throws {
        let session = try await startSync(firmware: "4.1.0", pid: 21)
        let (transport, delegate, device) = (session.transport, session.delegate, session.device)
        let stop = Task { try await device.stopSynchronization() }
        await waitUntil { transport.commandText.contains("sync stop") }

        // No sync is left to stop: `accepted` with PID 0 and no `exited`.
        transport.send(Array("sync end".utf8), pid: 21, options: syncOptions(syncEnd))
        transport.send(lifecycle(exited, 21, syncProcess, 0))
        transport.send(lifecycle(accepted, 0, syncProcess))

        let stoppedPid = try await stop.value
        XCTAssertNil(stoppedPid)
        await waitUntil { delegate.syncStates.count == 2 }
        XCTAssertEqual(delegate.syncStates, [.started, .completed])
    }

    func testStopWaitsForExitPastTheCommandTimeoutAfterAcceptance() async throws {
        let session = try await startSync(firmware: "3.7.115", pid: 4)
        session.device.commandTimeout = 0.2
        session.device.syncExitTimeout = 0.6
        let stop = Task { try await session.device.stopSynchronization() }
        await waitUntil { session.transport.commandText.contains("sync stop") }
        session.transport.send(lifecycle(accepted, 4, syncProcess))

        try await Task.sleep(nanoseconds: 350_000_000)
        session.transport.send(lifecycle(exited, 4, syncProcess))

        let stoppedPid = try await stop.value
        XCTAssertEqual(stoppedPid, 4)
    }

    func testServicePidStopWaitsForExitPastTheCommandTimeoutAfterSend() async throws {
        let session = try await startSync(firmware: "3.7.110", pid: 4)
        session.device.commandTimeout = 0.2
        session.device.syncExitTimeout = 0.6
        let stop = Task { try await session.device.stopSynchronization() }
        await waitUntil { session.transport.commandText.contains("sync stop") }
        // This firmware routes the stop directly to the sync PID, without a shell accepted response.
        try await Task.sleep(nanoseconds: 350_000_000)
        session.transport.send(lifecycle(exited, 4, syncProcess))

        let stoppedPid = try await stop.value
        XCTAssertEqual(stoppedPid, 4)
    }

    func testMissingExitTimesOutFromAcceptanceAndReleasesCommandGate() async throws {
        let session = try await startSync(firmware: "4.1.0", pid: 21)
        session.device.commandTimeout = 1
        session.device.syncExitTimeout = 1.5
        let stop = Task { try await session.device.stopSynchronization() }
        await waitUntil { session.transport.commandText.contains("sync stop") }
        try await Task.sleep(nanoseconds: 250_000_000)
        let acceptedAt = Date()
        session.transport.send(lifecycle(accepted, 21, syncProcess))

        do {
            _ = try await stop.value
            XCTFail("A missing exited must time out")
        } catch AidlabError.timeout(.processExit) {
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(acceptedAt), 1.4)
        }

        let clear = Task { try await session.device.clearSynchronization() }
        await waitUntil { session.transport.commandText.contains("sync clear") }
        session.transport.send(lifecycle(accepted, 22, syncProcess))
        let clearedPid = try await clear.value
        XCTAssertEqual(clearedPid, 22)
    }

    func testCommandAndSyncExitTimeoutsDefaultToTheContractValues() {
        let device = Device(transport: TranscriptTransport(firmware: "4.1.0"))
        XCTAssertEqual(device.commandTimeout, 6)
        XCTAssertEqual(device.syncExitTimeout, 90)
    }

    // -- Helpers --------------------------------------------------------------

    /// Connects a device running `firmware` and starts a sync that the device runs as `pid`.
    private func startSync(firmware: String, pid: UInt16) async throws -> Session {
        let transport = TranscriptTransport(firmware: firmware)
        let delegate = TranscriptDelegate()
        let aidlab = Aidlab(transport: transport)
        try await aidlab.connect(delegate: delegate)
        // The link's commands return their PIDs.
        let device = aidlab.device
        let started = Task { try await device.startSynchronization() }
        await waitUntil { transport.commandText.contains("sync fast") }
        transport.send(lifecycle(accepted, pid, syncProcess))
        transport.send(Array("sync start".utf8), pid: pid, options: syncOptions(syncStart))
        let startedPid = try await started.value
        XCTAssertEqual(startedPid, pid)
        await waitUntil { delegate.syncStates == [.started] }
        return Session(transport: transport, delegate: delegate, device: device)
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }
}

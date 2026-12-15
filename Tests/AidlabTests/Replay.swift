//
//  Created by Jakub Domaszewicz.
//

@testable import AidlabSDK
import CoreBluetooth
import Foundation

private func little<T: FixedWidthInteger>(_ number: T) -> [UInt8] {
    withUnsafeBytes(of: number.littleEndian) { Array($0) }
}

/// Replaces the radio only. Device sends real collect/sync commands to this transport.
final class Replay: AidlabTransport, @unchecked Sendable {
    let address = UUID()
    let name: String? = "Replay"
    var rssi: NSNumber = -50
    let mtuSize = 244
    var onDisconnect: ((DisconnectReason, Error?) -> Void)?
    private(set) var commands: [String] = []
    private(set) var notify: ((Data) -> Void)?
    private let firmware: String
    private var v3Command = Data()
    private let sessionFormatUUID = CBUUID(string: "A3F05CB2-9A8C-4D26-85C1-E5D38C16DAB5")
    var sessionFormat: Result<Data, Error>?
    private(set) var sessionFormatReads = 0
    private let pulse = CBUUID(string: "49535343-1E4D-4BD9-BA61-23C647249616")
    private let command = CBUUID(string: "51366E80-CF3A-11E1-9AB4-0002A5D5C51B")

    init(firmware: String = "4.0.18") { self.firmware = firmware }

    func connect(completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
    func disconnect() {
        v3Command.removeAll()
        onDisconnect?(.appDisconnected, nil)
    }
    func readCharacteristic(_ uuid: CBUUID, completion: @escaping (Result<Data, Error>) -> Void) {
        if uuid == sessionFormatUUID {
            sessionFormatReads += 1
            completion(sessionFormat ?? .failure(AidlabError.transport("Missing session format")))
            return
        }
        switch uuid.uuidString {
        case "2A19": completion(.success(Data([90])))
        case "2A26": completion(.success(Data(firmware.utf8)))
        default: completion(.success(Data("Replay".utf8)))
        }
    }

    func writeCharacteristic(_ uuid: CBUUID, data: Data, withResponse: Bool,
                             completion: @escaping (Result<Void, Error>) -> Void) {
        // Aidlab 1 sends commands in 20-byte chunks. A completed write can trigger the next chunk.
        if uuid == command, data.first == 3 || !v3Command.isEmpty {
            v3Command.append(data)
            if v3Command.count >= 7, v3Command.count >= Int(v3Command[3]) + (Int(v3Command[4]) << 8) {
                let text = String(bytes: v3Command.dropFirst(7).prefix { $0 != 0 }, encoding: .utf8) ?? ""
                v3Command.removeAll()
                commands.append(text)
                replayV3Collect(text)
            }
            completion(.success(()))
            return
        }
        completion(.success(()))
        guard uuid == command, data.count >= 20, data[0] == 4 else { return }
        notify?(Data([6]))
        guard data[5] == 0, data[6] == 0 else { return } // Process stdin
        let text = String(bytes: data.dropFirst(20).prefix { $0 != 0 }, encoding: .utf8) ?? ""
        commands.append(text)
        if text == "ping" {
            let pid: UInt8 = 42
            notify?(Self.frame([0, pid, 0, 2], pid: 0))
            notify?(Self.frame(Array("pong".utf8), pid: UInt16(pid)))
            notify?(Self.frame([2, pid, 0, 2, 0], pid: 0))
            return
        }
        guard text.hasPrefix("collect") || text.hasPrefix("sync") else {
            notify?(Self.frame([1, 0, 0, 255, 1], pid: 0))
            return
        }
        let process: UInt8 = text.hasPrefix("collect") ? 8 : 7
        notify?(Self.frame([0, process, 0, process], pid: 0))
        switch text {
        case "sync fast", "sync fast --accept=cbor", "sync start":
            notify?(Self.frame([0], pid: 7))
        case "sync stop":
            notify?(Self.frame([0], pid: 7, options: 1 << 32))
            notify?(Self.frame([2, 7, 0, 7, 143], pid: 0))
        default: break
        }
    }

    /// Replay the two acceptances and an empty history on affected Aidlab 1 firmware.
    func allowSyncWithoutCollect() {
        notify?(Self.frame([0, 8, 0, 8], pid: 0))
        notify?(Self.frame([0, 7, 0, 7], pid: 0))
        notify?(Self.frame([0], pid: 7, options: 2 << 32))
        notify?(Self.frame([2, 7, 0, 7, 0], pid: 0))
    }

    private func replayV3Collect(_ text: String) {
        guard text.hasPrefix("collect flags ") || text == "collect off" else { return }
        func reply(_ payload: [UInt8], pid: UInt8 = 0, status: UInt8 = 0) {
            var header = Data(repeating: 0, count: 20)
            header[0] = 1
            header[1] = UInt8(payload.count)
            header[4] = pid
            header[10] = status
            notify?(header)
            notify?(Data(payload))
        }
        reply([0, 8, 0, 8])
        guard text != "collect off", firmware.compare("3.7.84", options: .numeric) != .orderedAscending,
              firmware.compare("3.7.110", options: .numeric) != .orderedDescending else { return }
        reply([0, 7, 0, 7])
        reply([0], pid: 7, status: 5)
        reply([2, 7, 0, 7])
    }

    func startNotifications(_ uuid: CBUUID, onData: @escaping (Data) -> Void, onError: @escaping (Error) -> Void) {
        if uuid == command { notify = onData }
    }

    func stopNotifications(_ uuid: CBUUID) { if uuid == command || uuid == pulse { notify = nil } }

    static func frame(_ bytes: [UInt8], pid: UInt16 = 8, options: UInt64 = 0) -> Data {
        var header: [UInt8] = [4, 10, 0]
        header += little(UInt16(bytes.count))
        header += little(pid)
        header += little(options)
        header += [0, 0, 0, 0, 0]
        return Data(header + bytes)
    }

    static func session(_ slots: [Int: [UInt8]], start: UInt64 = 1_700_000_000_000,
                        span: UInt64 = 250, sync: Bool = false) -> Data {
        var payload = little(start) + little(start + span) + [4]
        for slot in 0...max(17, slots.keys.max() ?? 0) {
            let bytes = slots[slot] ?? []
            payload += little(UInt16(bytes.count))
            payload += bytes
        }
        return frame(payload, pid: sync ? 7 : 8, options: sync ? 3 << 32 : 0)
    }

    @MainActor
    func finishSynchronization() async {
        await send(Self.frame([0], pid: 7, options: 2 << 32))
        await send(Self.frame([2, 7, 0, 7, 0], pid: 0))
    }

    /// The queue barrier includes notifications dispatched to main by Device on Linux.
    @MainActor
    func send(_ frame: Data, repeatCount: Int = 1) async {
        let chunks = stride(from: 0, to: frame.count, by: mtuSize).map { offset in
            frame.subdata(in: offset..<min(frame.count, offset + mtuSize))
        }
        for _ in 0..<repeatCount {
            for chunk in chunks { notify?(chunk) }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

extension Replay: ConfirmedNotifications, CharacteristicDiscovery {
    func hasCharacteristic(_ uuid: CBUUID, service: CBUUID) -> Bool {
        sessionFormat != nil && uuid == sessionFormatUUID && service.uuidString == "44366E80-CF3A-11E1-9AB4-0002A5D5C51B"
    }

    func startNotifications(_ uuid: CBUUID, service: CBUUID?, onReady: (() -> Void)?,
                            onData: @escaping (Data) -> Void, onError: @escaping (Error) -> Void) {
        guard uuid == pulse, service?.uuidString == "49535343-FE7D-4AE5-8FA9-9FAFD205E455" else {
            onError(AidlabError.transport("Unexpected GATT subscription"))
            return
        }
        notify = onData
        onReady?()
    }
}

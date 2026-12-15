//
//  Created by Jakub Domaszewicz.
//

@testable import AidlabSDK
import CoreBluetooth
import Foundation
import Testing

final class Receiver: AidlabDelegate, PulsoximeterDelegate {
    var ecg = [ECGSample]()
    var heartRates = [HeartRate]()
    var oxygen = [OxygenSaturation]()
    var plethysmogram = [Plethysmogram]()
    var activity = [Period<ActivityEvent>]()
    var sleep: Period<SleepEvent>?
    var acceleration: Acceleration?
    var quaternion: Quaternion?
    var location: GPSFix?
    var disconnects = [DisconnectReason]()
    var onDisconnect: (() -> Void)?
    var errors = [AidlabError]()
    var statuses = [(Pulsoximeter, PulsoximeterStatus)]()
    var stderr: [(pid: UInt16, data: Data, options: UInt64)] = []

    func didReceiveProcessError(_ aidlab: Aidlab, pid: UInt16, payload: Data, options: UInt64) {
        stderr.append((pid, payload, options))
    }
    func didReceiveECG(_ sample: ECGSample) { ecg.append(sample) }
    func didReceiveHeartRate(_ sample: HeartRate) { heartRates.append(sample) }
    func didReceiveOxygenSaturation(_ sample: OxygenSaturation) { oxygen.append(sample) }
    func didReceivePlethysmogram(_ sample: Plethysmogram) { plethysmogram.append(sample) }
    func didReceiveStatus(_ pulsoximeter: Pulsoximeter, status: PulsoximeterStatus) {
        statuses.append((pulsoximeter, status))
    }
    func didReceiveActivity(_ event: Period<ActivityEvent>) { activity.append(event) }
    func didReceiveSleep(_ event: Period<SleepEvent>) { sleep = event }
    func didReceiveAcceleration(_ sample: Acceleration) { acceleration = sample }
    func didReceiveQuaternion(_ sample: Quaternion) { quaternion = sample }
    func didReceiveGPS(_ sample: GPSFix) { location = sample }
    func didDisconnect(_ aidlab: Aidlab, reason: DisconnectReason) { didDisconnect(reason) }
    func didDisconnect(_ pulsoximeter: Pulsoximeter, reason: DisconnectReason) { didDisconnect(reason) }
    func didReceiveError(_ aidlab: Aidlab, error: AidlabError) { errors.append(error) }
    func didReceiveError(_ pulsoximeter: Pulsoximeter, error: AidlabError) { errors.append(error) }

    private func didDisconnect(_ reason: DisconnectReason) {
        disconnects.append(reason)
        onDisconnect?()
    }
}

/// The link reports connection events here when no sensor wraps it.
private final class Link: ConnectionDelegate {
    var events = 0
    func didConnect() { events += 1 }
    func deviceIsReconnecting() { events += 1 }
    func didDisconnect(reason: DisconnectReason) { events += 1 }
    func didReceiveError(_ error: AidlabError) { events += 1 }
}

private final class PendingConnectTransport: AidlabTransport, @unchecked Sendable {
    let address = UUID()
    let name: String? = "Pending"
    var rssi: NSNumber = -50
    let mtuSize = 244
    var onDisconnect: ((DisconnectReason, Error?) -> Void)?
    var disconnectCalls = 0
    var failImmediately = false

    func connect(completion: @escaping (Result<Void, Error>) -> Void) {
        if failImmediately {
            completion(.failure(AidlabError.transport("Rejected")))
        }
    }
    func disconnect() { disconnectCalls += 1 }
    func readCharacteristic(_ uuid: CBUUID, completion: @escaping (Result<Data, Error>) -> Void) {
        completion(.failure(AidlabError.transport("Unused")))
    }
    func writeCharacteristic(_ uuid: CBUUID, data: Data, withResponse: Bool,
                             completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.failure(AidlabError.transport("Unused")))
    }
    func startNotifications(_ uuid: CBUUID, onData: @escaping (Data) -> Void, onError: @escaping (Error) -> Void) {}
    func stopNotifications(_ uuid: CBUUID) {}
}

@MainActor
struct DelegateTests {
    @Test(.timeLimit(.minutes(1)))
    func disconnectStopsLiveAndPreservesRecording() async throws {
        for live: [AidlabMeasurement] in [[.ecg], []] {
            let radio = Replay()
            let aidlab = Aidlab(transport: radio)
            let receiver = Receiver()
            try await aidlab.connect(delegate: receiver)
            try await aidlab.collect(live: live, store: [.ecg])
            await withCheckedContinuation { done in
                receiver.onDisconnect = { done.resume() }
                aidlab.disconnect()
            }
            #expect(receiver.disconnects == [.appDisconnected])
            #expect(receiver.errors.isEmpty)
            #expect(Array(radio.commands.dropFirst()) == (live.isEmpty ? [] : ["collect off"]))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func reconnectRequiresExplicitCollectAndIgnoresOldNotifications() async throws {
        let radio = Replay()
        let aidlab = Aidlab(transport: radio)
        let receiver = Receiver()
        let start: UInt64 = 1_700_000_000_000
        let sample: [Int: [UInt8]] = [0: [0, 0, 0x40]]

        try await aidlab.connect(delegate: receiver)
        try await aidlab.collect(live: [.ecg], store: [])
        let previous = try #require(radio.notify)
        await radio.send(Replay.session(sample, start: start, span: 4))
        await withCheckedContinuation { done in
            receiver.onDisconnect = { done.resume() }
            radio.onDisconnect?(.deviceDisconnected, nil)
        }
        receiver.onDisconnect = nil
        #expect(receiver.disconnects == [.deviceDisconnected])
        #expect(!aidlab.supports(.ecg))

        try await aidlab.connect(delegate: receiver)
        defer { aidlab.disconnect() }
        #expect(radio.commands.count == 1)
        try await aidlab.collect(live: [.ecg], store: [])
        previous(Replay.session(sample, start: start + 4, span: 4))
        await radio.send(Replay.session(sample, start: start + 8, span: 4))
        #expect(receiver.errors.isEmpty)
        #expect(receiver.ecg.map(\.timestampMs) == [start, start + 8])
    }

    @Test func processStderrBypassesSdkErrors() async throws {
        let radio = Replay()
        let aidlab = Aidlab(transport: radio)
        let receiver = Receiver()
        try await aidlab.connect(delegate: receiver)
        defer { aidlab.disconnect() }

        let bytes: [UInt8] = [0, 255, 10]
        var frame = Replay.frame(bytes, pid: 50_000, options: 42)
        frame[15] = 1 // stderr
        await radio.send(frame)
        #expect(receiver.errors.isEmpty)
        try #require(receiver.stderr.count == 1)
        let message = receiver.stderr[0]
        #expect(message.pid == 50_000 && message.options == 42 && message.data == Data(bytes))
    }

    @Test func collectAndReceive() async throws {
        let radio = Replay()
        let aidlab = Aidlab(transport: radio)
        let receiver = Receiver()
        try await aidlab.connect(delegate: receiver)
        defer { aidlab.disconnect() }
        #expect(radio.sessionFormatReads == 0)
        #expect(aidlab.supports(.ecg, mode: .store))
        #expect(aidlab.supports(event: .sleep))
        #expect(!aidlab.supports(.pressure))

        #expect(radio.commands.isEmpty)
        try await aidlab.collect(live: [.heartRate, .ecg], store: [.ecg], events: [.activity])
        try await aidlab.synchronization.start()
        #expect(radio.commands == ["collect flags 00000121 00000021 00000000", "sync fast"])
        let start: UInt64 = 1_700_000_000_000
        let highBytes: [UInt8] = [0x20, 0x40, 0x80, 0, 0xF0, 0x10, 0xE0]
        let samples: [UInt8] = highBytes.flatMap { [0, 0, $0] }
        await radio.send(Replay.session([0: samples], start: start, span: 23))
        await radio.send(Replay.session([0: [0, 0, 0x40]], start: start - 100, span: 4, sync: true))
        await radio.send(Replay.session([3: [71]]))
        await radio.send(Replay.session([3: [51]], sync: true))
        await radio.send(Replay.session([10: [2, 0]], span: 812))
        #expect(receiver.errors.isEmpty)
        #expect(receiver.heartRates.map(\.bpm) == [71, 51])
        #expect(receiver.heartRates.map(\.acquisition) == [.live, .sync])
        let readings = receiver.ecg
        #expect(readings.allSatisfy { $0.deviceID == aidlab.address })
        #expect(readings.map(\.acquisition) == Array(repeating: Acquisition.live, count: 7) + [.sync])
        #expect(readings.map(\.volts) == [0.125, 0.25, -0.5, 0, -0.0625, 0.0625, -0.125, 0.25])
        let times = [start, start + 3, start + 6, start + 9, start + 13, start + 16, start + 19, start - 100]
        #expect(readings.map(\.timestampMs) == times)
        let events = receiver.activity
        try #require(events.count == 2)
        #expect(events[0].id == events[1].id)
        #expect(events[0].endMs == nil && events[1].endMs == events[0].startMs + 406)
        #expect(radio.commands.count == 2)
    }

    @Test func pulsoximeterContactAndQuality() async throws {
        let finger = Pulsoximeter(transport: Replay())
        let receiver = Receiver()
        try await finger.connect(delegate: receiver)
        defer { finger.disconnect() }
        #expect(!finger.supports(.spo2, mode: .store))
        #expect(finger.supports(.spo2))
        #expect(throws: AidlabError.self) { try finger.receive([1, 2], receivedAtMs: 1) }
        try finger.receive([32, 0, 0, 90, 99], receivedAtMs: 2)
        try finger.receive([0, 0, 16, 90, 99], receivedAtMs: 3)
        try finger.receive([0, 40, 64, 127, 127], receivedAtMs: 4)
        try finger.receive([0, 45, 64, 2, 98], receivedAtMs: 5)
        #expect(receiver.errors.isEmpty)
        #expect(receiver.statuses.count == 4)
        #expect(receiver.statuses.allSatisfy { $0.0 === finger })
        #expect(receiver.statuses.map(\.1.contact) == [.probeUnplugged, .noFinger, .worn, .worn])
        #expect(receiver.plethysmogram.map(\.amplitudeRaw) == [40, 45])
        #expect(receiver.heartRates.map(\.bpm) == [130])
        #expect(receiver.oxygen.map(\.percent) == [98])
        #expect(receiver.oxygen.first?.timeOrigin == .host && receiver.oxygen.first?.timestampMs == 5)
    }

    @Test func firstGenerationQuaternion() async throws {
        let device = Aidlab(transport: Replay(firmware: "2.1.0"))
        let link = device.device
        let receiver = Receiver()
        defer { #expect(receiver.errors.isEmpty) }
        try await device.connect(delegate: receiver)
        defer { device.disconnect() }
        #expect(!device.supports(.quaternion, mode: .store))
        await #expect(throws: AidlabError.self) {
            try await device.collect(live: [.quaternion], store: [.quaternion])
        }
        #expect(link.legacyCollectionNotificationUUIDs.isEmpty)
        try await device.collect(live: [.quaternion], store: [])
        #expect(link.legacyCollectionNotificationUUIDs == [motionCharacteristicUUID])
        try await device.collect(live: [.orientation], store: [])
        #expect(link.legacyCollectionNotificationUUIDs == [MotionService.orientationUUID])
    }

    @Test func oldFirmware() async throws {
        let radio = Replay(firmware: "3.7.115")
        radio.sessionFormat = .failure(AidlabError.transport("Unexpected format read on v3"))
        let device = Aidlab(transport: radio)
        let receiver = Receiver()
        defer { #expect(receiver.errors.isEmpty) }
        try await device.connect(delegate: receiver)
        defer { device.disconnect() }
        #expect(device.supports(.accelerometer))
        #expect(!device.supports(.gps))
        #expect(!device.supports(event: .sleep))
        await #expect(throws: AidlabError.self) { try await device.collect(live: [.ecg], store: [.gps]) }
        await #expect(throws: AidlabError.self) { try await device.collect(live: [.gps], store: []) }
        #expect(radio.commands.isEmpty)
    }

    @Test func independentMeasurementsAndHistory() async throws {
        let radio = Replay(firmware: "4.0.15")
        let device = Aidlab(transport: radio)
        let receiver = Receiver()
        defer { #expect(receiver.errors.isEmpty) }
        try await device.connect(delegate: receiver)
        defer { device.disconnect() }
        let live: [AidlabMeasurement] = [.accelerometer, .quaternion, .gps]
        try await device.collect(live: live, store: [])
        #expect(radio.commands == ["collect flags 00020048 00000000 00000000"])
        await radio.send(Replay.session([8: [16, 0, 0, 0, 240, 0] + [UInt8](repeating: 0, count: 12)]))
        await radio.send(Replay.session([9: [0, 0, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0, 0, 0]]))
        let fields: [Float] = [54.5, 18.5, 25, 1.5, 180, 0.5]
        let fix = fields.flatMap { withUnsafeBytes(of: $0.bitPattern.bigEndian) { Array($0) } }
        await radio.send(Replay.session([17: [0, 0, 1, 139, 207, 229, 104, 0] + fix]))
        let acceleration = receiver.acceleration
        let rotation = receiver.quaternion
        let location = receiver.location
        #expect(acceleration?.xG == 1 && acceleration?.zG == -1)
        #expect(rotation?.w == 1 && rotation?.x == 0)
        #expect(location?.timestampMs == 1_700_000_000_000 && location?.speedMetersPerSecond == 1.5)
        // The current live selection excludes sleep. A synced record must still reach the app.
        try await device.synchronization.start()
        let rem: [UInt8] = [30, 6, 0, 5, 0, 0, 0,
                            0, 104, 229, 207, 139, 1, 0, 0, 250, 104, 229, 207, 139, 1, 0, 0,
                            0, 0, 128, 63, 0, 0, 0, 2]
        await radio.send(Replay.session([18: rem]))
        #expect(receiver.sleep == nil)
        await radio.send(Replay.session([18: rem], sync: true))
        let sleep = receiver.sleep
        #expect(sleep?.stage == .rem && sleep?.modelVersion == "2.0.0" && sleep?.acquisition == .sync)
    }

    @Test func pulsoximeterReconnectAndConcurrentAidlab() async throws {
        let radio = Replay()
        let finger = Pulsoximeter(transport: radio)
        let beltRadio = Replay()
        let aidlab = Aidlab(transport: beltRadio)
        let receiver = Receiver()
        try await aidlab.connect(delegate: receiver)
        defer { aidlab.disconnect() }
        try await aidlab.collect(live: [.heartRate], store: [])
        try await finger.connect(delegate: receiver)
        await #expect(throws: AidlabError.self) { try await finger.connect(delegate: Receiver()) }
        let staleCallback = try #require(radio.notify)
        await radio.send(Data([1]))
        await radio.send(Data([0, 40, 0, 71, 98]))
        finger.disconnect()
        await radio.send(Data([0, 40, 0, 72, 98]))
        #expect(receiver.disconnects == [.appDisconnected] && receiver.errors.count == 1)
        guard case .invalidData? = receiver.errors.first else {
            Issue.record("Expected an invalid Pulsoximeter packet")
            return
        }
        #expect(radio.notify == nil)
        await beltRadio.send(Replay.session([3: [74]]))
        let replacement = Receiver()
        try await finger.connect(delegate: replacement)
        defer { finger.disconnect() }
        staleCallback(Data([0, 40, 0, 73, 98]))
        await radio.send(Data([0, 40, 0, 75, 98]))
        #expect(radio.commands.isEmpty)
        #expect(receiver.errors.count == 1)
        let samples = receiver.heartRates
        #expect(samples.map(\.bpm) == [71, 74])
        #expect(samples.map(\.deviceID) == [radio.address, beltRadio.address])
        #expect(samples.map(\.timeOrigin) == [.host, .device])
        #expect(replacement.errors.isEmpty)
        #expect(replacement.heartRates.map(\.bpm) == [75])
        #expect(replacement.heartRates.first?.deviceID == radio.address)
    }

    @Test func failedNotificationSetupThrowsDuringConnect() async {
        let device = Device(transport: Replay())
        let link = Link()
        await #expect(throws: AidlabError.self) {
            try await device.connectNotifications(service: "180D", characteristic: "2A37",
                                                  delegate: link, onData: { _ in Issue.record("Unexpected reading") })
        }
        #expect(link.events == 0)
    }

    @Test func interleavedECGAndPulseNotifications() async throws {
        let beltRadio = Replay()
        let fingerRadio = Replay()
        let aidlab = Aidlab(transport: beltRadio)
        let finger = Pulsoximeter(transport: fingerRadio)
        let receiver = Receiver()
        try await aidlab.connect(delegate: receiver)
        defer { aidlab.disconnect() }
        try await aidlab.collect(live: [.ecg], store: [])
        try await finger.connect(delegate: receiver)
        defer { finger.disconnect() }

        // Two independent ATT links. Insert a pulse notification between ECG fragments.
        let starts = (0..<240).map { UInt64(1_700_000_000_000) + UInt64($0) * 250 }
        let bytes = Array(repeating: UInt8(1), count: 750)
        for start in starts {
            let frame = Replay.session([0: bytes], start: start)
            await beltRadio.send(frame.prefix(beltRadio.mtuSize))
            await fingerRadio.send(Data([0, 40, 0, 75, 98]))
            await beltRadio.send(Data(frame.dropFirst(beltRadio.mtuSize)))
        }
        #expect(receiver.errors.isEmpty)
        #expect(receiver.ecg.allSatisfy { $0.deviceID == beltRadio.address })
        #expect(receiver.heartRates.allSatisfy { $0.deviceID == fingerRadio.address })
        let timestamps = receiver.ecg.map(\.timestampMs)
        #expect(timestamps == (0..<(starts.count * 250)).map { 1_700_000_000_000 + UInt64($0) })
        #expect(receiver.heartRates.count == starts.count)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingPendingConnectThrowsCancellationAndReleasesAddress() async {
        let transport = PendingConnectTransport()
        let aidlab = Aidlab(transport: transport)
        let receiver = Receiver()
        let task = Task { @MainActor in
            try await aidlab.connect(delegate: receiver)
        }
        await Task.yield()
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(transport.disconnectCalls == 1)
        #expect(receiver.disconnects.isEmpty)

        transport.failImmediately = true
        await #expect(throws: AidlabError.self) {
            try await aidlab.connect(delegate: receiver)
        }
        #expect(receiver.errors.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func multiDeviceSessionDropPulsoximeterAndReconnect() async throws {
        let radio1 = Replay(firmware: "4.0.18")
        let radio2 = Replay(firmware: "4.0.18")
        let pulseRadio = Replay()
        let aidlab1 = Aidlab(transport: radio1)
        let aidlab2 = Aidlab(transport: radio2)
        let finger = Pulsoximeter(transport: pulseRadio)
        let r1 = Receiver()
        let r2 = Receiver()
        let rPulse = Receiver()
        defer {
            aidlab1.disconnect()
            aidlab2.disconnect()
            finger.disconnect()
        }

        try await aidlab1.connect(delegate: r1)
        try await aidlab2.connect(delegate: r2)
        try await aidlab1.collect(live: [.heartRate], store: [.heartRate])
        try await aidlab2.collect(live: [.heartRate], store: [.heartRate])
        try await aidlab1.synchronization.start()

        await radio1.send(Replay.session([3: [71]]))
        await radio1.send(Replay.session([3: [62]], sync: true))
        await radio2.send(Replay.session([3: [84]]))
        #expect(r1.heartRates.map(\.bpm) == [71, 62])
        #expect(r1.heartRates.map(\.acquisition) == [.live, .sync])
        #expect(r1.heartRates.allSatisfy { $0.deviceID == radio1.address })
        #expect(r2.heartRates.map(\.bpm) == [84])
        #expect(r2.heartRates.allSatisfy { $0.deviceID == radio2.address })

        let staleNotify = try #require(radio2.notify)
        radio2.onDisconnect?(.deviceDisconnected, nil)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(r2.disconnects == [.deviceDisconnected])
        #expect(r1.disconnects.isEmpty)
        #expect(r1.errors.isEmpty)

        await radio1.send(Replay.session([3: [73]]))
        await radio1.finishSynchronization()

        try await finger.connect(delegate: rPulse)
        await pulseRadio.send(Data([0, 40, 0, 76, 98]))
        await radio1.send(Replay.session([3: [75]]))
        #expect(rPulse.heartRates.map(\.bpm) == [76])
        #expect(rPulse.oxygen.map(\.percent) == [98])
        #expect(rPulse.heartRates.first?.deviceID == pulseRadio.address)
        #expect(rPulse.heartRates.first?.timeOrigin == .host)

        try await aidlab2.connect(delegate: r2)
        staleNotify(Replay.session([3: [99]]))
        try await aidlab2.collect(live: [.heartRate], store: [])
        await radio2.send(Replay.session([3: [88]]))

        #expect(r1.heartRates.map(\.bpm) == [71, 62, 73, 75])
        #expect(r1.heartRates.map(\.acquisition) == [.live, .sync, .live, .live])
        #expect(r1.heartRates.allSatisfy { $0.deviceID == radio1.address })
        #expect(r2.heartRates.map(\.bpm) == [84, 88])
        #expect(r2.heartRates.allSatisfy { $0.deviceID == radio2.address })
        #expect(r1.errors.isEmpty && r2.errors.isEmpty && rPulse.errors.isEmpty)
    }
}

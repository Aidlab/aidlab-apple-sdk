//
//  Created by Jakub Domaszewicz.
//

@testable import AidlabSDK
import Foundation
import Testing

@MainActor
@Test func bluetoothNameDoesNotGrantFeatures() async throws {
    let radio = Replay()
    let device = Aidlab(transport: radio)
    device.device.name = "Aidlab 2 Pro"
    #expect(device.capabilities.live.isEmpty && !device.isConnected)
    let receiver = Receiver()
    defer { #expect(receiver.errors.isEmpty) }
    try await device.connect(delegate: receiver)
    defer { device.disconnect() }
    #expect(device.name == "Aidlab 2 Pro" && device.isConnected)
    #expect(device.supports(.gps))
    #expect(!device.supports(.pressure))
    do {
        try await device.collect(live: [.heartRate, .pressure], store: [])
        Issue.record("Expected unsupported live pressure")
    } catch AidlabError.unsupportedMeasurement(.pressure, .live) {}
    do {
        try await device.collect(live: [.heartRate], store: [.pressure])
        Issue.record("Expected unsupported pressure recording")
    } catch AidlabError.unsupportedMeasurement(.pressure, .store) {}
    #expect(radio.commands.isEmpty)
}

@MainActor
@Test func sessionFormatFollowsWireMasksAndConnection() async throws {
    let radio = Replay()
    let aidlab = Aidlab(transport: radio)
    let receiver = Receiver()
    // Synthetic firmware requires CBOR for live ECG and stored activity.
    radio.sessionFormat = .success(Data([2, 1, 0, 0, 0, 0x20, 0, 0, 0]))
    try await aidlab.connect(delegate: receiver)
    #expect(!aidlab.supports(.pressure))
    try await aidlab.synchronization.start()
    await radio.finishSynchronization()
    try await aidlab.collect(live: [.heartRate], store: [.ecg])
    try await aidlab.collect(live: [.ecg], store: [])
    try await aidlab.collect(live: [], store: [.heartRate], events: [.activity])
    #expect(radio.commands == [
        "sync fast --accept=cbor",
        "collect flags 00000100 00000001 00000000",
        "collect --format=cbor flags 00000001 00000000 00000000",
        "collect --format=cbor flags 00000020 00000120 00000000"
    ])
    await withCheckedContinuation { done in
        receiver.onDisconnect = { done.resume() }
        aidlab.disconnect()
        #expect(!aidlab.isConnected)
    }
    receiver.onDisconnect = nil
    radio.sessionFormat = .success(Data([3]))
    try await aidlab.connect(delegate: receiver)
    defer { aidlab.disconnect() }
    try await aidlab.collect(live: [.ecg], store: [])
    try await aidlab.synchronization.start()
    #expect(radio.commands.suffix(2) == ["collect flags 00000001 00000000 00000000", "sync fast"])
    #expect(radio.sessionFormatReads == 2)
    #expect(receiver.errors.isEmpty)
}

@MainActor
@Test func invalidSessionFormatFailsConnection() async {
    let failures: [Result<Data, Error>] = [
        .success(Data()), .success(Data([2, 1])), .success(Data(repeating: 2, count: 10)),
        .failure(AidlabError.transport("Read failed"))
    ]
    for failure in failures {
        let radio = Replay()
        radio.sessionFormat = failure
        let aidlab = Aidlab(transport: radio)
        await #expect {
            try await aidlab.connect(delegate: Receiver())
        } throws: { error in
            switch (failure, error as? AidlabError) {
            case (.success, .invalidData?), (.failure, .transport?): true
            default: false
            }
        }
        #expect(radio.sessionFormatReads == 1)
    }
}

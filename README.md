# Aidlab Apple SDK

Stream and record measurements from Aidlab and Aidmed One, and stream live SpO₂, heart rate, and plethysmogram readings from a Pulsoximeter.

## Installation

Add `https://github.com/Aidlab/aidlab-apple-sdk` as a Swift Package in Xcode and select **AidlabSDK**. Add `NSBluetoothAlwaysUsageDescription` to your app's `Info.plist`.

Requires Swift 6.1 and iOS 15, macOS 12, tvOS 15, or watchOS 9 (auto-reconnect requires iOS 17 / macOS 14 / tvOS 17 / watchOS 10+).

## Quick start

```swift
import AidlabSDK

final class Monitor: AidlabDelegate {
    func didReceiveECG(_ sample: ECGSample) {
        print(sample.deviceID, sample.timestampMs, sample.volts, sample.acquisition)
    }

    func didReceiveError(_ aidlab: Aidlab, error: AidlabError) {
        print(aidlab.address, error.message)
    }
}

@MainActor
final class Recorder {
    private let manager = AidlabManager()
    private(set) var devices: [Aidlab] = []

    func scan() {
        devices.removeAll()
        manager.scan(.aidlab { [weak self] in self?.devices.append($0) })
    }

    func start(_ device: Aidlab) async throws {
        manager.stopScan()
        try await device.connect(delegate: Monitor())
        let store: [AidlabMeasurement] = device.supports(.ecg, mode: .store) ? [.ecg] : []
        try await device.collect(live: [.ecg], store: store)
    }
}
```

## Documentation & tests

- [Aidlab Developer Documentation](https://www.aidlab.com/developer/docs/)
- [Apple installation & setup](https://www.aidlab.com/developer/docs/installation/ios)
- [Migrating to SDK 3.0](https://www.aidlab.com/developer/docs/migration-3)
- [Report an issue](https://github.com/Aidlab/aidlab-apple-sdk/issues)

Run the package tests locally with `swift test`.

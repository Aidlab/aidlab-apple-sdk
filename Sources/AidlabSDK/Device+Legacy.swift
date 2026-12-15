//
//  Copyright © 2026 Aidlab. All rights reserved.
//

import AidlabCore
@preconcurrency import CoreBluetooth
import Foundation

/// Firmware before 3.6.0 streams every signal through its own characteristic.
extension Device {
    /// Data type 5, activity, which collect adds for ``EventType/activity``.
    static let activityData = 5

    var canConfigureStorage: Bool {
        guard let current = firmwareVersion else { return false }
        return current >= SemVersion(2, 2, 6)
    }

    /// Firmware 2.2.6-3.5.x stores the signals whose flags `sync enable` sets. Earlier firmware stores every
    /// signal (2.2.2-2.2.4) or asks for each flag interactively (2.2.5).
    @MainActor
    func configureLegacyStorageLocked(_ syncFlags: UInt64) async throws {
        guard canConfigureStorage else { return }
        let signals: [(token: String, dataTypes: Set<Int>)] = [
            ("ecg", [DataType.ecg.rawValue]),
            ("respir", [DataType.respiration.rawValue, DataType.respirationRate.rawValue]),
            ("temper", [DataType.skinTemperature.rawValue]),
            ("heartR", [DataType.heartRate.rawValue, DataType.rr.rawValue]),
            ("orient", [DataType.orientation.rawValue, DataType.bodyPosition.rawValue]),
            ("accel", [DataType.motion.rawValue]),
            ("activi", [Device.activityData]),
            ("steps", [DataType.steps.rawValue]),
        ]
        let requested = Device.bits(syncFlags)
        let unsupported = requested.subtracting(signals.flatMap(\.dataTypes))
        guard unsupported.isEmpty else {
            let names = unsupported.compactMap(DataType.init(rawValue:)).map { "\($0)" }.sorted().joined(separator: ", ")
            throw AidlabError.unsupported("Firmware \(firmwareRevision ?? "") cannot store \(names)")
        }
        for signal in signals {
            let action = requested.isDisjoint(with: signal.dataTypes) ? "disable" : "enable"
            try await sendConfirmedLegacyCommandLocked("sync \(action) \(signal.token)", timeoutSeconds: commandTimeout)
        }
    }

    @MainActor
    private func sendConfirmedLegacyCommandLocked(_ command: String, timeoutSeconds: TimeInterval) async throws {
        let confirmation = FrameConfirmation()
        legacyCommandConfirmation = confirmation
        defer {
            if legacyCommandConfirmation === confirmation {
                legacyCommandConfirmation = nil
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) { [weak confirmation] in
            confirmation?.finish(.failure(AidlabError.timeout(.command)))
        }
        _ = try await sendProcessCommandLocked(
            commandBytes(command),
            timeoutSeconds: timeoutSeconds,
            startedProcessId: Device.syncProcessId,
            spawnedProcessId: nil,
            destinationPid: 0,
            raw: false
        )
        try await confirmation.wait()
    }

    func startLegacyCollection(liveFlags: UInt64) {
        stopLegacyCollection()
        var uuids: Set<CBUUID> = []
        for dataType in Device.bits(liveFlags) {
            if let uuid = dataTypesUUID[dataType] {
                uuids.insert(uuid)
            }
        }

        for uuid in uuids {
            legacyCollectionNotificationUUIDs.insert(uuid)
            startNotify(
                uuid: uuid,
                required: false,
                onData: { [weak self] data in
                    self?.processLegacyData(uuid: uuid, data: data)
                }
            )
        }
    }

    func stopLegacyCollection() {
        for uuid in legacyCollectionNotificationUUIDs {
            transport.stopNotifications(uuid)
            activeNotificationUUIDs.remove(uuid)
        }
        legacyCollectionNotificationUUIDs.removeAll(keepingCapacity: false)
    }

    private func processLegacyData(
        uuid: CBUUID,
        data: Data
    ) {
        guard aidlabSDK != nil else { return }
        var scratchVal = [UInt8](data)
        let count = Int32(scratchVal.count)

        switch uuid {
        case temperatureCharacteristicUUID:
            processTemperaturePackage(&scratchVal, count, aidlabSDK)
        case ecgCharacteristicUUID:
            processECGPackage(&scratchVal, count, aidlabSDK)
        case respirationCharacteristicUUID:
            processRespirationPackage(&scratchVal, count, aidlabSDK)
        case motionCharacteristicUUID:
            processMotionPackage(&scratchVal, count, aidlabSDK)
        case soundVolumeCharacteristicUUID:
            processSoundVolumePackage(&scratchVal, count, aidlabSDK)
        case nasalCannulaCharacteristicUUID:
            processNasalCannulaPackage(&scratchVal, count, aidlabSDK)
        case MotionService.stepsUUID:
            processStepsPackage(&scratchVal, count, aidlabSDK)
        case MotionService.activityUUID:
            processActivityPackage(&scratchVal, count, aidlabSDK)
        case MotionService.orientationUUID:
            processOrientationPackage(&scratchVal, count, aidlabSDK)
        case HeartRateService.heartRateMeasurementCharacteristic:
            processHeartRatePackage(&scratchVal, count, aidlabSDK)
        case BatteryLevelService.batteryLevelCharacteristic, batteryCharacteristicUUID:
            AidlabSDK_process_battery_package(&scratchVal, count, aidlabSDK)
        default:
            break
        }
    }
}

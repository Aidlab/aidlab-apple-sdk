//
//  Created by Szymon Gęsicki on 29/05/2020.
//  Copyright © 2020-2023 Aidlab. All rights reserved.
//

import AidlabCore
import Foundation

/// The callbacks name the `Aidlab` that `connect` was called on. Callbacks arrive on the main queue.
public protocol AidlabDelegate: AnyObject {
    func didReceiveError(_ aidlab: Aidlab, error: AidlabError)
    func didConnect(_ aidlab: Aidlab)
    func didDisconnect(_ aidlab: Aidlab, reason: DisconnectReason)
    func deviceIsReconnecting(_ aidlab: Aidlab)
    func didReceiveHeartRate(_ sample: HeartRate)
    func didReceiveRespiration(_ sample: Respiration)
    func didReceiveSkinTemperature(_ sample: SkinTemperature)
    func didReceiveSteps(_ sample: Steps)
    func didReceiveRRInterval(_ sample: RRInterval)
    func didReceiveSoundVolume(_ sample: SoundVolume)
    func didReceivePressure(_ sample: NasalPressure)
    func didReceiveRespirationRate(_ sample: RespirationRate)
    func didReceiveBodyPosition(_ sample: BodyPositionSample)
    func didReceiveEDA(_ sample: EDA)
    func didReceiveGyroscope(_ sample: Gyroscope)
    func didReceiveMagnetometer(_ sample: Magnetometer)
    func didReceiveOrientation(_ sample: Orientation)
    func didReceiveSignalQuality(_ sample: SignalQuality)
    func didReceiveECG(_ sample: ECGSample)
    func didReceiveAcceleration(_ sample: Acceleration)
    func didReceiveQuaternion(_ sample: Quaternion)
    func didReceiveGPS(_ sample: GPSFix)
    func didReceiveWearState(_ event: Period<WearStateEvent>)
    func didReceivePressureWearState(_ event: Period<PressureWearStateEvent>)
    func didReceiveUser(_ event: Period<UserEvent>)
    func didReceiveExercise(_ event: Period<ExerciseEvent>)
    func didReceiveActivity(_ event: Period<ActivityEvent>)
    func didReceiveSleep(_ event: Period<SleepEvent>)
    func didReceiveECGEvent(_ event: Period<ECGEvent>)
    func synchronizationDidUpdate(_ aidlab: Aidlab, update: AidlabSynchronization.Update)
    func didReceiveBatteryLevel(_ aidlab: Aidlab, stateOfCharge: UInt8)

    /// Called with each stdout chunk of a process (raw bytes).
    /// - Parameters:
    ///   - pid: Runtime process ID; 0 for system output or protocols without process IDs
    ///   - payload: Raw payload data as Data
    ///   - options: Process-specific metadata received from the device
    func didReceiveProcessOutput(_ aidlab: Aidlab, pid: UInt16, payload: Data, options: UInt64)

    /// Called with stderr emitted by a device process. Aidlab 1 does not emit this callback.
    func didReceiveProcessError(_ aidlab: Aidlab, pid: UInt16, payload: Data, options: UInt64)

    /// Called after the device reports that a runtime process has exited. All output and error callbacks of the PID
    /// come before it.
    ///
    /// - Parameter exitStatus: The exit status of the process (0 on success), or `nil` when the firmware does not
    ///   report it.
    func processDidExit(_ aidlab: Aidlab, pid: UInt16, exitStatus: Int?)
}

public extension AidlabDelegate {
    func didConnect(_: Aidlab) {}
    func didDisconnect(_: Aidlab, reason _: DisconnectReason) {}
    func deviceIsReconnecting(_: Aidlab) {}
    func didReceiveHeartRate(_ sample: HeartRate) {}
    func didReceiveRespiration(_ sample: Respiration) {}
    func didReceiveSkinTemperature(_ sample: SkinTemperature) {}
    func didReceiveSteps(_ sample: Steps) {}
    func didReceiveRRInterval(_ sample: RRInterval) {}
    func didReceiveSoundVolume(_ sample: SoundVolume) {}
    func didReceivePressure(_ sample: NasalPressure) {}
    func didReceiveRespirationRate(_ sample: RespirationRate) {}
    func didReceiveBodyPosition(_ sample: BodyPositionSample) {}
    func didReceiveEDA(_ sample: EDA) {}
    func didReceiveGyroscope(_ sample: Gyroscope) {}
    func didReceiveMagnetometer(_ sample: Magnetometer) {}
    func didReceiveOrientation(_ sample: Orientation) {}
    func didReceiveSignalQuality(_ sample: SignalQuality) {}
    func didReceiveECG(_ sample: ECGSample) {}
    func didReceiveAcceleration(_ sample: Acceleration) {}
    func didReceiveQuaternion(_ sample: Quaternion) {}
    func didReceiveGPS(_ sample: GPSFix) {}
    func didReceiveWearState(_ event: Period<WearStateEvent>) {}
    func didReceivePressureWearState(_ event: Period<PressureWearStateEvent>) {}
    func didReceiveUser(_ event: Period<UserEvent>) {}
    func didReceiveExercise(_ event: Period<ExerciseEvent>) {}
    func didReceiveActivity(_ event: Period<ActivityEvent>) {}
    func didReceiveSleep(_ event: Period<SleepEvent>) {}
    func didReceiveECGEvent(_ event: Period<ECGEvent>) {}
    func synchronizationDidUpdate(_: Aidlab, update _: AidlabSynchronization.Update) {}
    func didReceiveBatteryLevel(_: Aidlab, stateOfCharge _: UInt8) {}
    func didReceiveProcessOutput(_: Aidlab, pid _: UInt16, payload _: Data, options _: UInt64) {}
    func didReceiveProcessError(_: Aidlab, pid _: UInt16, payload _: Data, options _: UInt64) {}
    func processDidExit(_: Aidlab, pid _: UInt16, exitStatus _: Int?) {}
}

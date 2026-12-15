//
//  Created by Jakub Domaszewicz.
//  Copyright © 2026 Aidlab. All rights reserved.
//

import AidlabCore

/// Details of an event delivered to the device delegate, at a moment or over a period. Its ``Period/id`` identifies
/// the moment or period; a later update with the same identity updates the earlier one. A period still going on has
/// no ``Period/endMs`` and is reported again with its end once it ends, though it may stay open, for example after a
/// power loss. A synchronized copy (``Acquisition/sync``) updates the live one. Later SDK versions may add event types,
/// so handle the types you need and ignore the rest.
public protocol DeviceEvent: Sendable {
    /// From 0 to 1, or `nil` when the detector reports none.
    var confidence: Float? { get }
}

/// The wear state of the chest electrodes changed. Wait for ``WearState/placedProperly`` before relying on
/// measurements.
public struct WearStateEvent: DeviceEvent {
    public let confidence: Float?
    public let wearState: WearState

    public init(confidence: Float?, wearState: WearState) {
        self.confidence = confidence
        self.wearState = wearState
    }
}

/// The wear state of the nasal cannula (Aidmed One) changed.
public struct PressureWearStateEvent: DeviceEvent {
    public let confidence: Float?
    public let wearState: WearState

    public init(confidence: Float?, wearState: WearState) {
        self.confidence = confidence
        self.wearState = wearState
    }
}

/// The wearer marked a moment, for example with the device button.
public struct UserEvent: DeviceEvent {
    public let confidence: Float?

    public init(confidence: Float?) {
        self.confidence = confidence
    }
}

/// The SDK detected an exercise.
public struct ExerciseEvent: DeviceEvent {
    public let confidence: Float?
    public let exercise: Exercise

    public init(confidence: Float?, exercise: Exercise) {
        self.confidence = confidence
        self.exercise = exercise
    }
}

/// The wearer was doing an activity over a period.
public struct ActivityEvent: DeviceEvent {
    public let confidence: Float?
    public let activity: ActivityType

    public init(confidence: Float?, activity: ActivityType) {
        self.confidence = confidence
        self.activity = activity
    }
}

/// One WFDB annotation of the device's ECG analysis. A beat is a moment at its R peak, with the probability of its
/// class as ``confidence``. A rhythm or noise change is a period, reported once it ends.
public struct ECGEvent: DeviceEvent {
    public let confidence: Float?
    /// WFDB `anntyp`: beats 1 normal (N), 5 premature ventricular contraction (V), 9 supraventricular premature beat (S),
    /// 13 unclassifiable (Q), 16 isolated artifact (`|`); 28 rhythm or 14 noise.
    public let anntyp: Int
    /// WFDB `subtyp`, 0 when none; for noise, the high four bits mark unreadable signals and the low four bits noisy
    /// ones.
    public let subtyp: Int
    /// WFDB `aux`, for example "(AFIB", or `nil` when none.
    public let aux: String?
    /// The rhythm of a rhythm or noise period, or `nil` for a beat or another annotation.
    public let rhythm: ECGRhythm?
    /// Model of the analysis as "major.minor.revision", or `nil` when unknown.
    public let modelVersion: String?

    public init(confidence: Float?, anntyp: Int, subtyp: Int, aux: String?, rhythm: ECGRhythm?,
                modelVersion: String?) {
        self.confidence = confidence
        self.anntyp = anntyp
        self.subtyp = subtyp
        self.aux = aux
        self.rhythm = rhythm
        self.modelVersion = modelVersion
    }
}

public enum ECGRhythm: Sendable {
    case atrialFibrillation
    case sinusBradycardia
    case normalSinus
    /// Unreadable or noisy signals; ``ECGEvent/subtyp`` tells which.
    case noise
    /// A rhythm that this SDK version does not know; read ``ECGEvent/anntyp`` and ``ECGEvent/aux``.
    case unknown
}

/// A period of a night analyzed by the device. Periods are reported during the night once the night is sure:
/// a stage period about 12 minutes after its end, and an awake period once sleep returns. A night is its periods:
/// sleep onset is the start of its first period and the final wake is the end of its last.
public struct SleepEvent: DeviceEvent {
    public let confidence: Float?
    public let period: SleepPeriod
    /// Model of the analysis as "major.minor.revision", or `nil` when unknown.
    public let modelVersion: String?

    public init(confidence: Float?, period: SleepPeriod, modelVersion: String?) {
        self.confidence = confidence
        self.period = period
        self.modelVersion = modelVersion
    }
}

/// A period of a night; the raw value is the stage code the device reports.
public enum SleepPeriod: Int, Sendable {
    /// Awake, including waking during the night.
    case wake = 2
    case light = 3
    case deep = 4
    case rem = 5
    /// A period that this SDK version does not know.
    case unknown = -1
}

/// Converts a core event, or returns `nil` for an event type or exercise that this binding does not know.
func makeDeviceEvent(_ event: AidlabEvent) -> (any DeviceEvent)? {
    // The core marks a missing confidence with a negative value.
    let confidence = event.confidence < 0 ? nil : event.confidence
    let aux = event.aux.map { String(cString: $0) }
    let model = modelVersion(event.modelVersion)
    return switch AidlabCore.EventType(rawValue: event.type) {
    case AidlabCore.eventTypeWearState:
        WearStateEvent(confidence: confidence, wearState: WearState(code: event.code))
    case AidlabCore.eventTypePressureWearState:
        PressureWearStateEvent(confidence: confidence, wearState: WearState(code: event.code))
    case AidlabCore.eventTypeUser:
        UserEvent(confidence: confidence)
    case AidlabCore.eventTypeExercise:
        Exercise(rawValue: Int(event.code)).map {
            ExerciseEvent(confidence: confidence, exercise: $0)
        }
    case AidlabCore.eventTypeActivity:
        ActivityEvent(confidence: confidence,
                      activity: ActivityType(activityType: AidlabCore.ActivityType(rawValue: UInt32(bitPattern: event.code))))
    case AidlabCore.eventTypeEcg:
        ECGEvent(confidence: confidence, anntyp: Int(event.code), subtyp: Int(event.subtyp), aux: aux,
                 rhythm: ECGRhythm(anntyp: event.code, subtyp: event.subtyp, aux: aux), modelVersion: model)
    case AidlabCore.eventTypeSleep:
        SleepEvent(confidence: confidence, period: SleepPeriod(rawValue: Int(event.code)) ?? .unknown,
                   modelVersion: model)
    default:
        nil
    }
}

/// "major.minor.revision" of a core model version (`major << 24 | minor << 16 | revision`), or `nil` for 0.
private func modelVersion(_ version: UInt32) -> String? {
    version == 0 ? nil : "\(version >> 24).\((version >> 16) & 0xFF).\(version & 0xFFFF)"
}

private extension WearState {
    init(code: Int32) {
        self.init(wearState: AidlabCore.WearState(rawValue: UInt32(bitPattern: code)))
    }
}

private extension ECGRhythm {
    /// The rhythm of a rhythm (28) or noise (14) annotation, or `nil` for any other annotation.
    init?(anntyp: Int32, subtyp: Int8, aux: String?) {
        switch (anntyp, aux) {
        case (28, "(AFIB"): self = .atrialFibrillation
        case (28, "(SBR"): self = .sinusBradycardia
        case (28, "(N"): self = .normalSinus
        case (14, _) where subtyp != 0: self = .noise
        case (14, _), (28, _): self = .unknown
        default: return nil
        }
    }
}

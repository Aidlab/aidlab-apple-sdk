import Foundation

/// The identity survives an open period closing or being received again in sync.
public struct EventID: Hashable, Sendable {
    private let deviceID: UUID
    private let type: UInt32
    private let startMs: UInt64
    private let code: Int32
    private let aux: String?

    init(deviceID: UUID, type: UInt32, startMs: UInt64, code: Int32, aux: String?) {
        self.deviceID = deviceID
        self.type = type
        self.startMs = startMs
        self.code = code
        self.aux = aux
    }
}

public struct Period<Value: Sendable>: Reading, Identifiable {
    public let context: ReadingContext
    public let id: EventID
    public let startMs: UInt64
    public let endMs: UInt64?
    public let details: Value
}

public extension Period where Value == ActivityEvent {
    var activity: ActivityType { details.activity }
}

public extension Period where Value == SleepEvent {
    var stage: SleepPeriod { details.period }
    var modelVersion: String? { details.modelVersion }
}

extension AidlabDelegate {
    func receive(_ event: any DeviceEvent, context: ReadingContext, type: UInt32, code: Int32,
                 startMs: UInt64, endMs: UInt64?) {
        let id = EventID(deviceID: context.deviceID, type: type, startMs: startMs,
                         code: code, aux: (event as? ECGEvent)?.aux)
        func period<T: DeviceEvent>(_ details: T) -> Period<T> {
            Period(context: context, id: id, startMs: startMs, endMs: endMs, details: details)
        }
        switch event {
        case let value as WearStateEvent: didReceiveWearState(period(value))
        case let value as PressureWearStateEvent: didReceivePressureWearState(period(value))
        case let value as UserEvent: didReceiveUser(period(value))
        case let value as ExerciseEvent: didReceiveExercise(period(value))
        case let value as ActivityEvent: didReceiveActivity(period(value))
        case let value as SleepEvent: didReceiveSleep(period(value))
        case let value as ECGEvent: didReceiveECGEvent(period(value))
        default: break
        }
    }
}

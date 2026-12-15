import Foundation

public enum Acquisition: Sendable { case live, sync }
public enum TimeOrigin: Sendable { case device, host }

public struct ReadingContext: Sendable {
    public let deviceID: UUID
    public let acquisition: Acquisition
    public let timeOrigin: TimeOrigin

    package init(deviceID: UUID, acquisition: Acquisition, timeOrigin: TimeOrigin) {
        self.deviceID = deviceID
        self.acquisition = acquisition
        self.timeOrigin = timeOrigin
    }
}

public protocol Reading: Sendable {
    var context: ReadingContext { get }
}

public extension Reading {
    var deviceID: UUID { context.deviceID }
    var acquisition: Acquisition { context.acquisition }
    var timeOrigin: TimeOrigin { context.timeOrigin }
}

public struct HeartRate: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let bpm: Int

    package init(context: ReadingContext, timestampMs: UInt64, bpm: Int) {
        self.context = context
        self.timestampMs = timestampMs
        self.bpm = bpm
    }
}

public struct ECGSample: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let volts: Float
}

public struct Respiration: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let ohms: Float
}

public struct SkinTemperature: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let celsius: Float
}

public struct Steps: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let count: UInt64
}

public struct RRInterval: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let milliseconds: Int32
}

public struct SoundVolume: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let raw: UInt16
}

public struct NasalPressure: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let raw: Int32
}

public struct RespirationRate: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let breathsPerMinute: UInt32
}

public struct BodyPositionSample: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let position: BodyPosition
}

public struct EDA: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let microsiemens: Float
}

public struct Gyroscope: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let xDps, yDps, zDps: Float
}

public struct Magnetometer: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let xMicrotesla, yMicrotesla, zMicrotesla: Float
}

public struct Orientation: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let rollDegrees, pitchDegrees, yawDegrees: Float
}

public struct SignalQuality: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let raw: UInt8
}

public struct Acceleration: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let xG, yG, zG: Float
}

public struct Quaternion: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let w, x, y, z: Float
}

public struct GPSFix: Reading {
    public let context: ReadingContext
    public let timestampMs: UInt64
    public let latitudeDegrees, longitudeDegrees: Double
    public let altitudeMeters, speedMetersPerSecond, headingDegrees, hdop: Float
}

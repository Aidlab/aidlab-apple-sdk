//
//  Created by Szymon Gęsicki on 11/02/2021.
//  Copyright © 2021-2023 Aidlab. All rights reserved.
//

import Foundation

/// Match the case to decide how to respond. Use the message for diagnostics.
public enum AidlabError: LocalizedError {
    case bluetoothUnavailable
    case alreadyConnected
    case notConnected
    case disconnected
    case configurationFailed(any Error)

    case unsupportedMeasurement(AidlabMeasurement, mode: CollectionMode)
    case unsupportedEvent(EventType)
    case collectRequired
    case unsupportedFirmware(String)
    case unsupported(String)
    case invalidArgument(String)
    case payloadTooLarge(maxBytes: Int)
    case invalidData(String)
    case commandRejected(command: String, reason: RejectionReason)
    case frameRejected(code: UInt8)
    case timeout(Timeout)
    case transport(String, underlying: (any Error)? = nil)
    case protocolViolation(String)
    /// The core reported a local error without a more specific reason.
    case sdk(String)

    public enum Timeout: Sendable {
        /// The transport did not acknowledge a frame. The SDK ends the session.
        case frameConfirmation
        /// The device may still execute the command.
        case command
        case processExit
    }

    static func fromTransport(_ error: any Error) -> AidlabError {
        error as? AidlabError ?? .transport(error.localizedDescription, underlying: error)
    }

    public var message: String {
        switch self {
        case .bluetoothUnavailable: "Bluetooth is unavailable"
        case .alreadyConnected: "Device is already connecting or connected"
        case .notConnected: "Device is not connected"
        case .disconnected: "Device disconnected"
        case let .configurationFailed(error): error.localizedDescription
        case let .unsupportedMeasurement(measurement, mode):
            "Cannot collect \(measurement) for \(mode) on this device"
        case let .unsupportedEvent(event): "Cannot collect event \(event) on this device"
        case .collectRequired: "Call collect before starting synchronization on this device"
        case let .unsupportedFirmware(revision): "Unsupported firmware revision \(revision)"
        case let .payloadTooLarge(maxBytes): "Payload exceeds \(maxBytes) bytes"
        case let .commandRejected(command, reason): "\(command): \(reason.text)"
        case let .frameRejected(code): "Device rejected the frame with NAK code \(code)"
        case .timeout(.frameConfirmation): "BLE frame confirmation timed out"
        case .timeout(.command): "Timed out waiting for command confirmation"
        case .timeout(.processExit): "Timed out waiting for process exit"
        case let .unsupported(text), let .invalidArgument(text), let .invalidData(text),
             let .transport(text, _), let .protocolViolation(text), let .sdk(text): text
        }
    }

    public var errorDescription: String? { message }
}

/// Why the device rejected a command.
public enum RejectionReason: Int, Sendable {
    /// `ENOENT`: the device does not know the command.
    case unknownCommand = 1
    /// `EAGAIN`: no free process slot.
    case noFreeSlot = 2
    /// `ENOMEM`: the device is out of memory.
    case outOfMemory = 3
    /// `E2BIG`: the command is too long.
    case commandTooLong = 4
    /// `EINVAL`: a running service rejected the arguments.
    case invalidArgument = 5
    /// `EBUSY`: the command conflicts with the device state, e.g. `sync clear` during a sync.
    case busy = 6
    /// `ESRCH`: `kill` found no such process.
    case noSuchProcess = 7
    /// `EPERM`: `kill` is not permitted.
    case notPermitted = 8
    /// `ENOTCONN`: no client or a stale session.
    case notConnected = 9
    /// `ESHUTDOWN`: the process manager is stopping.
    case shuttingDown = 10
    /// The firmware does not report the reason, or this SDK version does not know it.
    case unknown = -1

    /// The cause as a rejection message reads it, e.g. "invalid arguments".
    var text: String {
        switch self {
        case .unknownCommand: "unknown command"
        case .noFreeSlot: "no free process slot"
        case .outOfMemory: "out of memory"
        case .commandTooLong: "command too long"
        case .invalidArgument: "invalid arguments"
        case .busy: "busy"
        case .noSuchProcess: "no such process"
        case .notPermitted: "not permitted"
        case .notConnected: "not connected"
        case .shuttingDown: "shutting down"
        case .unknown: "unknown reason"
        }
    }
}

//
//  Created by Jakub Domaszewicz.
//  Copyright © 2026 Aidlab. All rights reserved.
//

import Foundation

extension Device {
    /// Firmware revision parsed as `major.minor.patch` (the C core requires semantic `X.Y.Z`).
    var firmwareVersion: SemVersion? {
        guard let firmwareRevision else { return nil }
        let sanitized = firmwareRevision.split(separator: "-").first.map(String.init) ?? firmwareRevision
        return SemVersion(sanitized)
    }

    /// Firmware before 3.6.0 streams through legacy characteristics instead of the collect process.
    func isLegacyFirmware() -> Bool {
        guard let current = firmwareVersion else { return false }
        return current < SemVersion(3, 6, 0)
    }

    /// Firmware before 2.2.2 has no Current Time service.
    func hasClockService() -> Bool {
        guard let current = firmwareVersion else { return true }
        return current >= SemVersion(2, 2, 2)
    }

    /// Firmware since 2.2.18 runs commands as processes and reports their lifecycle.
    func hasProcesses() -> Bool {
        guard let current = firmwareVersion else { return true }
        return current >= SemVersion(2, 2, 18)
    }

    func usesV4Protocol() -> Bool {
        guard let current = firmwareVersion else { return false }
        return current >= SemVersion(4, 0, 0)
    }

    /// V4 limits the payload. V1–V3 count the header in the 16-bit frame length.
    var maximumPayloadBytes: Int {
        if usesV4Protocol() { return 4096 }
        if hasProcesses() { return Int(UInt16.max) - 7 }
        if let version = firmwareVersion, version >= SemVersion(2, 2, 5) {
            return Int(UInt16.max) - 5
        }
        return Int(Int32.max) // Raw writes use the C bridge's length field.
    }

    /// Aidlab 1 up to 3.7.113 takes a new process slot for every `collect` sent to PID 0, and four exhaust its process
    /// table, so commands for its running collect or sync go to their PIDs.
    func sendsToServicePids() -> Bool {
        guard let current = firmwareVersion else { return false }
        return current <= SemVersion(3, 7, 113)
    }

    func hasCollectAutoSyncBug() -> Bool {
        guard let current = firmwareVersion else { return false }
        return current >= SemVersion(3, 7, 84) && current <= SemVersion(3, 7, 110)
    }

    func synchronizationStartCommand() -> String {
        if sessionV2 != nil { return "sync fast --accept=cbor" }
        guard let current = firmwareVersion else { return "sync start" }
        return current >= SemVersion(3, 7, 83) ? "sync fast" : "sync start"
    }

    func commandBytes(_ command: String) -> [UInt8] {
        var bytes = Array(command.utf8)
        if bytes.isEmpty || bytes.last != 0 {
            bytes.append(0)
        }
        return bytes
    }
}

struct SemVersion: Comparable {
    let major: Int
    let minor: Int
    let patch: Int

    init(_ major: Int, _ minor: Int, _ patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(_ version: String) {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        self.init(parts[0], parts[1], parts[2])
    }

    static func < (lhs: SemVersion, rhs: SemVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

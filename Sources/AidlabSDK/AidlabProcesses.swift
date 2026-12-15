import Foundation

/// Raw I/O for the device shell and its processes. PIDs belong to one connection.
@MainActor
public struct AidlabProcesses {
    let device: Device

    /// Sends one UTF-8 command to the shell. Returns on delivery, before the result is guaranteed.
    public func send(_ command: String) async throws {
        guard !command.isEmpty, !command.utf8.contains(0) else {
            throw AidlabError.invalidArgument("Expected a nonempty shell command without NUL bytes")
        }
        try validate(byteCount: command.utf8.count + 1, pid: 0)
        try await device.send(device.commandBytes(command))
    }

    /// Writes bytes unchanged to a running process. Empty data closes its stdin.
    public func send(_ data: Data, to pid: UInt16) async throws {
        guard pid != 0 else { throw AidlabError.invalidArgument("Use send(_:) for shell commands") }
        try validate(byteCount: data.count, pid: pid)
        try await device.send(Array(data), processId: Int(pid))
    }

    private func validate(byteCount: Int, pid: UInt16) throws(AidlabError) {
        guard device.connectionPhase == .connected, device.aidlabSDK != nil else {
            throw .notConnected
        }
        guard pid == 0 || device.hasProcesses() else {
            throw .unsupported("This firmware cannot address process stdin")
        }
        let limit = device.maximumPayloadBytes
        guard byteCount <= limit else { throw .payloadTooLarge(maxBytes: limit) }
    }
}

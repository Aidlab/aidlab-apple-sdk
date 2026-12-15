/// Stored samples and events have acquisition set to .sync.
@MainActor
public struct AidlabSynchronization {
    public enum Update: Sendable, Equatable {
        case started
        /// The device reports the remaining bytes. Speed is nil until measured.
        case progress(remainingBytes: UInt32, bytesPerSecond: Float?)
        case completed
        case empty
        case stopped
        case unavailable
        /// A transfer lost its connection or process before reporting a final state.
        case interrupted
    }

    let device: Device

    /// True from acceptance (or the first start notification on legacy devices) until the transfer ends.
    public var isRunning: Bool { device.syncState == .start }

    public func start() async throws {
        try requireConnection()
        if device.hasCollectAutoSyncBug() {
            switch device.syncState {
            case .start, .end, .empty:
                return
            case nil, .stop, .unavailable:
                throw AidlabError.collectRequired
            }
        }
        _ = try await device.startSynchronization()
    }

    /// Stops the transfer while keeping live collection and stored data intact.
    public func stop() async throws {
        try requireConnection()
        _ = try await device.stopSynchronization()
    }

    /// Permanently deletes recordings waiting for synchronization. Stop any active transfer first.
    public func clear() async throws {
        try requireConnection()
        _ = try await device.clearSynchronization()
    }

    private func requireConnection() throws {
        guard device.connectionPhase == .connected, device.aidlabSDK != nil else {
            throw AidlabError.notConnected
        }
    }
}

@MainActor
extension Device {
    func receiveSyncState(_ state: SyncState) {
        syncState = state
        switch state {
        case .start: session?.synchronizationDidUpdate(.started)
        case .end: session?.synchronizationDidUpdate(.completed)
        case .empty: session?.synchronizationDidUpdate(.empty)
        case .stop: session?.synchronizationDidUpdate(.stopped)
        case .unavailable: session?.synchronizationDidUpdate(.unavailable)
        }
    }

    func receiveSyncSize(_ size: UInt32, bytesPerSecond: Float) {
        // A standalone sync count or clear also reports size.
        guard syncState == .start else { return }
        session?.synchronizationDidUpdate(.progress(remainingBytes: size, bytesPerSecond: bytesPerSecond >= 0 ? bytesPerSecond : nil))
    }

    func resetSynchronization() -> Bool {
        let wasRunning = syncState == .start
        syncState = nil
        return wasRunning
    }
}

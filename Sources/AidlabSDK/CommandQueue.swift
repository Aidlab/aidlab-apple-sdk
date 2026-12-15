import Foundation

final class FrameConfirmation: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }
}

/// Lets one command at a time through, in call order. A waiter is resumed only as it leaves the queue, so each
/// continuation resumes once.
@MainActor
final class CommandGate {
    private var isHeld = false
    private var lastID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []

    nonisolated init() {}

    /// Returns holding the gate. Throws without it when the task is cancelled or the link drops while waiting.
    func enter() async throws {
        guard isHeld else {
            isHeld = true
            return
        }
        lastID += 1
        let id = lastID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    /// Hands the gate to the next waiter.
    func leave() {
        if waiters.isEmpty {
            isHeld = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    /// The link dropped: nobody waiting may send.
    func failWaiters(_ error: Error) {
        let failed = waiters
        waiters.removeAll()
        for waiter in failed {
            waiter.continuation.resume(throwing: error)
        }
    }

    private func cancel(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

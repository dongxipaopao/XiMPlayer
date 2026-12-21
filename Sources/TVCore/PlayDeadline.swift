import Foundation

/// An upper bound on one step of starting playback (the source's play request, or turning its answer into a stream).
/// A source that never answers used to leave the episode's spinner turning with no end and the player never opening.
/// The work runs on its own task: when the time is up the step fails with `PlayDeadline.error`, the work is cancelled,
/// and an answer that arrives late is dropped here, so it can never start playback over what the viewer chose since.
///
/// Cancellation is prompt even when the work itself ignores it (a plugin call that only stops at its next wait, a
/// share expansion, a sniffer): the caller is released with `CancellationError` at once instead of waiting for the
/// work or the deadline. Without that, picking another line or source while one resolved queued the new pick behind
/// the old one for up to the whole deadline, which read as the switch freezing.
public enum PlayDeadline {
    /// Seconds one step may take. Generous for a slow drive link, short enough that a dead source is not a long wait.
    public static let seconds: Double = 30

    public static var error: TVError {
        TVError.unsupported(L10n.text("This source took too long to answer. Try Again, or choose another line."))
    }

    /// The first finish wins; a finish before the continuation is installed is kept for it, so a cancellation that
    /// lands before the wait begins still releases the caller.
    private final class Gate<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Box<T>, Error>?
        private var result: Result<Box<T>, Error>?
        func install(_ continuation: CheckedContinuation<Box<T>, Error>) {
            lock.lock()
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }
        /// True for the first caller only.
        func finish(_ result: Result<Box<T>, Error>) -> Bool {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return false }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
            return true
        }
    }
    private struct Box<T>: @unchecked Sendable { let value: T }

    public static func run<T>(seconds limit: Double = PlayDeadline.seconds, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let gate = Gate<T>()
        let task = Task<Box<T>, Error> { Box(value: try await work()) }
        Task { _ = gate.finish(await task.result) }
        let timer = Task {
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled else { return }
            if gate.finish(.failure(PlayDeadline.error)) { task.cancel() }
        }
        defer { timer.cancel() }
        let boxed: Box<T> = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Box<T>, Error>) in
                gate.install(continuation)
            }
        } onCancel: {
            task.cancel()
            gate.finish(.failure(CancellationError()))
        }
        return boxed.value
    }
}

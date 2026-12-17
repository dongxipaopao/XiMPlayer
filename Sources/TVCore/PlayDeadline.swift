import Foundation

/// An upper bound on one step of starting playback (the source's play request, or turning its answer into a stream).
/// A source that never answers used to leave the episode's spinner turning with no end and the player never opening.
/// The work runs on its own task: when the time is up the step fails with `PlayDeadline.error`, the work is cancelled,
/// and an answer that arrives late is dropped here, so it can never start playback over what the viewer chose since.
public enum PlayDeadline {
    /// Seconds one step may take. Generous for a slow drive link, short enough that a dead source is not a long wait.
    public static let seconds: Double = 30

    public static var error: TVError {
        TVError.unsupported(L10n.text("This source took too long to answer. Try Again, or choose another line."))
    }

    private final class Gate<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Box<T>, Error>?
        init(_ continuation: CheckedContinuation<Box<T>, Error>) { self.continuation = continuation }
        /// True for the first caller only.
        func finish(_ result: Result<Box<T>, Error>) -> Bool {
            lock.lock()
            guard let continuation else { lock.unlock(); return false }
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
            return true
        }
    }
    private struct Box<T>: @unchecked Sendable { let value: T }

    public static func run<T>(seconds limit: Double = PlayDeadline.seconds, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task<Box<T>, Error> { Box(value: try await work()) }
        let boxed: Box<T> = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Box<T>, Error>) in
                let gate = Gate<T>(continuation)
                Task { _ = gate.finish(await task.result) }
                Task {
                    try? await Task.sleep(for: .seconds(limit))
                    if gate.finish(.failure(PlayDeadline.error)) { task.cancel() }
                }
            }
        } onCancel: { task.cancel() }
        return boxed.value
    }
}

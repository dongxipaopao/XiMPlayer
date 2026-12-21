import Foundation
import Testing
@testable import TVCore

/// Work that ignores cancellation for `seconds`, as a plugin call that only stops at its next wait does: the
/// deadline and cancellation must still release the caller promptly, or switching line/source queues behind it.
private func block(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

private func stubborn(_ seconds: Double) async -> Int {
    await Task.detached { block(seconds) }.value
    return 1
}

@Test func playDeadlineReturnsTheWork() async throws {
    #expect(try await PlayDeadline.run(seconds: 5) { 42 } == 42)
}

@Test func playDeadlineExpiresPromptly() async {
    let began = ContinuousClock.now
    await #expect(throws: TVError.self) {
        try await PlayDeadline.run(seconds: 0.2) { await stubborn(5) }
    }
    #expect(began.duration(to: .now) < .seconds(2))
}

@Test func playDeadlineCancellationIsPrompt() async {
    let began = ContinuousClock.now
    let task = Task { try await PlayDeadline.run(seconds: 30) { await stubborn(5) } }
    try? await Task.sleep(for: .milliseconds(100))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(began.duration(to: .now) < .seconds(2))
}

@Test func playDeadlineWorkErrorPassesThrough() async {
    await #expect(throws: TVError.self) {
        try await PlayDeadline.run(seconds: 5) { throw TVError.unsupported("no") }
    }
}

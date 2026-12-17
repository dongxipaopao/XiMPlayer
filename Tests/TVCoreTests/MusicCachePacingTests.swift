import Foundation
import Testing
@testable import TVCore

// Controlled 429 fixtures for batch caching: a limited channel's songs move to the others, and each
// service is asked at most once per jittered few seconds, channels independent of one another.

private func candidate(_ provider: String, _ song: String) -> MusicCandidate {
    MusicCandidate(platform: .netease, songID: song, provider: MusicProviderID(rawValue: provider))
}

@Test func pacingGapStaysBetweenTwoAndSixSeconds() {
    #expect(MusicHealth.pacingGap(0) == 2)
    #expect(MusicHealth.pacingGap(1) == 6)
    #expect(MusicHealth.pacingGap(0.5) == 4)
    #expect(MusicHealth.pacingGap(-1) == 2)
    #expect(MusicHealth.pacingGap(2) == 6)
}

@Test func oneServiceWaitsAJitteredGapBetweenRequests() async throws {
    let health = MusicHealth(file: nil)
    try await health.admit("gdstudio")
    let start = Date()
    try await health.admit("gdstudio")
    let waited = Date().timeIntervalSince(start)
    #expect(waited >= 1.8)
    #expect(waited < 12)
}

@Test func differentServicesAdmitInParallel() async throws {
    let health = MusicHealth(file: nil)
    try await health.admit("gdstudio")
    let start = Date()
    try await health.admit("lx")
    #expect(Date().timeIntervalSince(start) < 1)
}

@Test func aServiceOverBudgetAnswers429() async throws {
    let health = MusicHealth(file: nil)
    // Slots stamped in the past: no sleeping, and the 50-request window budget still fills up.
    let past = Date().addingTimeInterval(-400)
    for _ in 0..<50 { try await health.admit("gdstudio", now: past) }
    do {
        try await health.admit("gdstudio", now: past)
        Issue.record("the 51st request in one window should be limited")
    } catch {
        guard case .ownThrottle(let until) = error else {
            Issue.record("expected the app's own throttle, got \(error)"); return
        }
        #expect(until != nil)
        #expect((until ?? .distantPast) > past)
    }
    // The other service is unaffected by this one's limit.
    try await health.admit("lx", now: past)
}

@Test func aRateLimitedChannelHandsItsSongsToTheOthers() {
    let now = Date()
    let a = candidate("a", "1"), b = candidate("b", "1")
    // Nothing running, nothing cooling: the first candidate takes it.
    #expect(MusicDownloadLibrary.pickChannel(candidates: [a, b], loads: [:], cooled: [:], now: now) == a)
    // A channel already running a download keeps its lane; the song goes to a free one.
    #expect(MusicDownloadLibrary.pickChannel(candidates: [a, b], loads: ["a": 1], cooled: [:], now: now) == b)
    // A channel pausing for a 429 is skipped until the pause ends.
    #expect(MusicDownloadLibrary.pickChannel(candidates: [a, b], loads: [:], cooled: ["a": now.addingTimeInterval(60)], now: now) == b)
    // A pause already over no longer counts.
    #expect(MusicDownloadLibrary.pickChannel(candidates: [a, b], loads: [:], cooled: ["a": now.addingTimeInterval(-1)], now: now) == a)
    // Every channel pausing: the song waits rather than failing.
    #expect(MusicDownloadLibrary.pickChannel(candidates: [a, b], loads: [:], cooled: ["a": now.addingTimeInterval(60), "b": now.addingTimeInterval(30)], now: now) == nil)
}

@Test func aRateLimitWaitsOutThePauseOnlySoManyTimes() {
    let now = Date()
    let limited = MusicProviderError.rateLimited(until: now.addingTimeInterval(90))
    #expect(MusicDownloadLibrary.rateLimitWait(limited, retries: 0, now: now) == now.addingTimeInterval(90))
    // A pause in the past still means at least now.
    #expect(MusicDownloadLibrary.rateLimitWait(MusicProviderError.rateLimited(until: now.addingTimeInterval(-5)), retries: 0, now: now) == now)
    // No pause named: a minute.
    #expect(MusicDownloadLibrary.rateLimitWait(MusicProviderError.rateLimited(until: nil), retries: 0, now: now) == now.addingTimeInterval(60))
    // Only so many waits per song, and only rate limits wait at all.
    #expect(MusicDownloadLibrary.rateLimitWait(limited, retries: MusicDownloadLibrary.limitRetriesAllowed, now: now) == nil)
    #expect(MusicDownloadLibrary.rateLimitWait(MusicProviderError.timeout, retries: 0, now: now) == nil)
}

@Test func aRequestTheListenerWaitsOnSkipsTheGap() async throws {
    let health = MusicHealth(file: nil)
    try await health.admit("gdstudio")
    let start = Date()
    try await MusicPacing.$foreground.withValue(true) { try await health.admit("gdstudio") }
    #expect(Date().timeIntervalSince(start) < 1)
    #expect(await health.remaining("gdstudio") == 48)
}

@Test func aSongTheListenerWaitsOnIsNeverRefusedByTheBudget() async throws {
    let health = MusicHealth(file: nil)
    let now = Date()
    for second in 0..<50 { try await health.admit("gdstudio", now: now.addingTimeInterval(Double(second))) }
    try await MusicPacing.$foreground.withValue(true) { try await health.admit("gdstudio", now: now.addingTimeInterval(60)) }
    await #expect(throws: MusicProviderError.ownThrottle(until: now.addingTimeInterval(300))) { try await health.admit("gdstudio", now: now.addingTimeInterval(61)) }
}

@Test func oneChannelsLimitDoesNotHideWhatTheOthersSaid() {
    let until = Date(timeIntervalSince1970: 1000)
    // A channel's own word comes before the app's.
    #expect(MusicResolver.soonestLimit([.rateLimited(until: until), .ownThrottle(until: nil)]) == .rateLimited(until: until))
    #expect(MusicResolver.soonestLimit([.ownThrottle(until: until)]) == .ownThrottle(until: until))
    #expect(MusicResolver.soonestLimit([.rateLimited(until: until), .timeout]) == .rateLimited(until: until))
    // A limit beside a preview is not the answer: the summary names the preview.
    #expect(MusicResolver.soonestLimit([.rateLimited(until: until), .preview(30)]) == nil)
    #expect(MusicResolver.summary([.rateLimited(until: until), .preview(30)], budgetSpent: false) == .preview(30))
    #expect(MusicProviderError.ownThrottle(until: nil).countsAgainstChannel == false)
    #expect(MusicProviderError.ownThrottle(until: nil).errorDescription != MusicProviderError.rateLimited(until: nil).errorDescription)
}

import Foundation
import Testing
@testable import TVCore

private let chunk = Data(repeating: 7, count: 2 * 1024 * 1024)

/// A fast source and a stalled disk: the source keeps handing over 2 MB chunks while the writer is blocked.
/// Memory held by waiting chunks must stay at the bound, and the surplus is dropped, not queued.
@Test func stalledDiskNeverHoldsMoreThanSixQueuedChunks() throws {
    let cache = try #require(StreamDiskCache(limit: 1_000_000_000))
    defer { cache.close() }
    let gate = DispatchSemaphore(value: 0)
    cache.beforeWrite = { gate.wait() }
    var worst = 0
    for index in 0..<200 {
        cache.writeLater(index, chunk)
        worst = max(worst, cache.pending)
    }
    #expect(worst <= 6)
    #expect(cache.pending == 6)
    // Release the disk: the six that were accepted land, the other 194 were dropped.
    cache.beforeWrite = nil
    for _ in 0..<6 { gate.signal() }
    let deadline = Date().addingTimeInterval(20)
    while cache.pending > 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    #expect(cache.pending == 0)
    #expect(cache.bytes == 6 * chunk.count)
    #expect((0..<200).filter { cache.has($0) }.count == 6)
}

/// A disk that recovers takes new chunks again after a stall.
@Test func diskTakesChunksAgainAfterAStall() throws {
    let cache = try #require(StreamDiskCache(limit: 1_000_000_000))
    defer { cache.close() }
    let gate = DispatchSemaphore(value: 0)
    cache.beforeWrite = { gate.wait() }
    for index in 0..<20 { cache.writeLater(index, chunk) }
    cache.beforeWrite = nil
    for _ in 0..<6 { gate.signal() }
    var deadline = Date().addingTimeInterval(20)
    while cache.pending > 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    cache.writeLater(1000, chunk)
    deadline = Date().addingTimeInterval(20)
    while cache.pending > 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    #expect(cache.has(1000))
    #expect(cache.pending == 0)
}

/// The disk side is bounded too: the files on disk never pass the limit, however many chunks stream through.
@Test func diskUseStaysUnderTheLimitWhileStreaming() throws {
    let limit = 10 * chunk.count
    let cache = try #require(StreamDiskCache(limit: limit))
    defer { cache.close() }
    var peak = 0
    for index in 0..<300 {
        cache.write(index, chunk)
        peak = max(peak, cache.bytes)
    }
    #expect(peak <= limit)
    #expect(cache.bytes <= limit)
    // The newest chunks are the ones kept.
    #expect(cache.has(299))
    #expect(!cache.has(0))
}

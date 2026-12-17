import SwiftUI
import TVCore

/// Asks each shown source for its home page, a few at a time, so the sources page can show which answer and how fast.
/// Every answer or failure is recorded by `CatalogClient` in `SourceHealth`, which the status dots and the duplicate
/// check read. A source that has not answered after `timeout` seconds counts as a failure.
@MainActor @Observable final class SourceSpeedCheck {
    private(set) var total = 0
    private(set) var done = 0
    private(set) var running = false
    private var task: Task<Void, Never>?
    /// Seconds a source has to answer before it counts as failing.
    static let timeout: Double = 12
    static let parallel = 4

    func start(_ sites: [Site], config: Subscription) {
        guard !running else { return }
        let sites = sites.filter { $0.native }
        guard !sites.isEmpty else { return }
        total = sites.count; done = 0; running = true
        task = Task { [weak self] in
            var iterator = sites.makeIterator()
            await withTaskGroup(of: Void.self) { group in
                func next() {
                    guard let site = iterator.next() else { return }
                    group.addTask { await Self.ask(site, config: config) }
                }
                for _ in 0..<Self.parallel { next() }
                for await _ in group {
                    await MainActor.run { self?.done += 1 }
                    if Task.isCancelled { group.cancelAll(); continue }
                    next()
                }
            }
            await MainActor.run { self?.running = false }
        }
    }

    func cancel() { task?.cancel(); running = false }

    private static func ask(_ site: Site, config: Subscription) async {
        let client = CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = try? await client.home() }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                if !Task.isCancelled { await SourceHealth.shared.recordFailure(key: SourceHealth.key(origin: site.origin(or: config.origin), sourceKey: site.sourceKey)) }
            }
            _ = await group.next()
            group.cancelAll()
        }
    }
}

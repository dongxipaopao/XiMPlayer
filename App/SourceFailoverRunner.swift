import Foundation
import TVCore

/// The hooks the title page offers for switching source: set by the page that plays an episode, used by it when the
/// episode can't be resolved and by the player (`Store.failoverFromPlayer`) when the stream never plays.
struct AlternateHooks {
    let videoID: String
    var alternatives: (() -> [AlternateSource])?
    var markFailed: ((String) -> Void)?
    var adopt: ((String) -> Void)?
    /// The viewer asked to try everything again: clear every failed mark.
    var resetFailed: (() -> Void)?
    /// The same hooks after a switch: the playing video is now the stand-in's, so its failures fail over again.
    func with(videoID: String) -> AlternateHooks {
        AlternateHooks(videoID: videoID, alternatives: alternatives, markFailed: markFailed, adopt: adopt, resetFailed: resetFailed)
    }
}

/// What a stand-in source resolved for an episode.
struct AlternateResolution: Sendable {
    let sourceID: String
    let channel: Channel
    let detail: Video
    let episode: Episode
    let client: CatalogClient
}

enum SourceFailoverRunner {
    /// Seconds each other source gets, and how many are tried at most: a switch that takes a minute is no switch.
    static let attemptSeconds = 20
    static let maxSources = 8

    /// Tries the title's other sources for the same episode, in `SourceFailover.order`. Stops when `token` is no longer
    /// the store's (the viewer started something else), so an old attempt never takes over the player. Every source
    /// tried is marked failed, so it is not tried again; `currentID` marks the source that just failed.
    @MainActor
    static func run(hooks: AlternateHooks, current: Episode, currentID: String, currentCount: Int, token: UUID, store: Store) async -> AlternateResolution? {
        hooks.markFailed?(currentID)
        guard let alternatives = hooks.alternatives?() else { return nil }
        for alternate in alternatives.prefix(maxSources) {
            guard store.failoverToken == token, !Task.isCancelled else { return nil }
            let applied = store.subscription.map { alternate.client.applying($0) } ?? alternate.client
            let found = await resolve(alternate, applied: applied, currentName: current.name, currentCount: currentCount)
            guard store.failoverToken == token, !Task.isCancelled else { return nil }
            if let found {
                Diagnostics.shared.record(.info, "catalog", "source failover to \(alternate.client.site.key) episode \(found.episode.name)")
                return found
            }
            hooks.markFailed?(alternate.id)
            Diagnostics.shared.record(.warning, "catalog", "source failover: \(alternate.client.site.key) had no playable matching episode")
        }
        return nil
    }

    private static func resolve(_ alternate: AlternateSource, applied: CatalogClient, currentName: String,
                                currentCount: Int) async -> AlternateResolution? {
        // `PlayDeadline`, not a task-group race: a group waits for every child even after `cancelAll`, so a source
        // whose detail or play call ignores cancellation held the whole switch past `attemptSeconds` (and a viewer
        // picking something else waited with it). The deadline releases the switch on time and drops the late answer.
        do {
            return try await PlayDeadline.run(seconds: Double(attemptSeconds)) {
                // The applied client for the detail too, reusing the cached detail a plugin/HTTP source already
                // gave the page instead of asking it again on every switch.
                let detail = try await applied.detail(alternate.video.id, cached: applied.site.type == 3 || applied.site.type == 4)
                // The first line first, as before; a source whose first line lacks the episode may still have it
                // on another line, which is better than skipping the source outright.
                var flags: [String] = []
                for episode in detail.episodes where !flags.contains(episode.flag) { flags.append(episode.flag) }
                for flag in flags {
                    let list = detail.episodes.filter { $0.flag == flag }
                    guard let place = SourceFailover.place(current: currentName, currentCount: currentCount, other: list.map(\.name)) else { continue }
                    let episode = list[place]
                    let plan = try await applied.preparePlayback(episode)
                    guard let choice = plan.choices.first else { continue }
                    let channel = try await applied.resolvePlayback(plan, choice: choice)
                    return AlternateResolution(sourceID: alternate.id, channel: channel, detail: detail, episode: episode, client: applied)
                }
                return nil
            }
        } catch { return nil }
    }
}

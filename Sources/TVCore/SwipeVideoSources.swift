import Foundation
import Observation

/// The source pages the viewer switched to 刷视频 (swipe videos): tapping a cover plays it full
/// screen instead of opening its detail page, and the list is the play queue. Like
/// `LandscapePosterSources`, the choice is per source (subscription-qualified keys), so turning
/// it on for one source never turns it on for another, and switching source uses that source's
/// own saved state.
@MainActor @Observable public final class SwipeVideoSources {
    private var keys: [String]
    /// Bumps when the list changes, so an open source page redraws its covers' tap behaviour.
    public private(set) var revision = 0
    private let defaults: UserDefaults
    /// Called after the list changes here (not after `adopt`), for iCloud sync.
    @ObservationIgnored public var onChange: (@MainActor () -> Void)?
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        keys = defaults.stringArray(forKey: "swipeVideoSources.v1") ?? []
    }
    private func key(_ site: Site, origin: URL) -> String { EpisodeSkipSettings.scope(origin: site.origin(or: origin), source: site.sourceKey, video: "") }
    public func contains(_ site: Site, origin: URL) -> Bool { keys.contains(key(site, origin: origin)) }
    public func toggle(_ site: Site, origin: URL) {
        let key = key(site, origin: origin)
        if keys.contains(key) { keys.removeAll { $0 == key } } else { keys.append(key) }
        defaults.set(keys, forKey: "swipeVideoSources.v1")
        revision += 1
        onChange?()
    }

    /// Keys saved under a subscription's old address, moved to its new one (#982).
    public func moveOrigin(from old: URL, to new: URL) {
        let next = EpisodeSkipSettings.rescope(keys, from: old, to: new)
        guard next != keys else { return }
        keys = next
        defaults.set(keys, forKey: "swipeVideoSources.v1")
        revision += 1
        onChange?()
    }

    /// The saved keys, in order, as iCloud sync compares them.
    public var savedKeys: [String] { keys }
    /// The list merged with other devices'.
    public func adopt(_ keys: [String]) {
        guard keys != self.keys else { return }
        self.keys = keys
        defaults.set(keys, forKey: "swipeVideoSources.v1")
        revision += 1
    }
}

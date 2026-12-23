import Foundation

/// The pure stepping rules of 刷视频 (swipe videos), kept apart from the player so they can be
/// tested: the queue is the list as shown, in display order; a swipe (iOS) or Up/Down (tvOS)
/// first moves within the current title's episodes, and only at its first/last episode moves to
/// the neighbouring list item — landing on that item's *first* episode in both directions, so
/// repeated up-swipes keep walking the list instead of walking back through episodes. Both ends
/// of the list stop; nothing wraps.
///
/// 多源 vs 多集： episodes are grouped by playback source (flag/线路）. A title starts on its
/// first source; a source the viewer picks by hand in the player becomes that title's source
/// for its remaining episodes; moving to another list item resets to that item's first source.
public enum SwipeQueue {
    public enum Step: Equatable, Sendable {
        /// Play episode `index` of the current title, on the current source.
        case episode(Int)
        /// Play list item `index`, from its first episode on its first source.
        case item(Int)
        /// The list's end (or its start): stay where we are.
        case stop
    }

    /// One swipe/key press. `delta` is +1 (down/next) or -1 (up/previous); its sign is what
    /// counts. `episodeIndex`/`episodeCount` describe the current title on its current source.
    public static func step(delta: Int, episodeIndex: Int, episodeCount: Int,
                            itemIndex: Int, itemCount: Int) -> Step {
        guard delta != 0, itemCount > 0, itemIndex >= 0, itemIndex < itemCount else { return .stop }
        let direction = delta > 0 ? 1 : -1
        let episode = episodeIndex + direction
        if episodeCount > 0, episode >= 0, episode < episodeCount { return .episode(episode) }
        let item = itemIndex + direction
        guard item >= 0, item < itemCount else { return .stop }
        return .item(item)
    }

    /// A title's playback sources (flags) in the order the source listed them, Xunlei hidden
    /// as everywhere else in the app.
    public static func flags(of episodes: [Episode]) -> [String] {
        var seen = Set<String>()
        return episodes.map(\.flag)
            .filter { !$0.contains("迅雷") && !$0.lowercased().contains("xunlei") }
            .filter { seen.insert($0).inserted }
    }

    /// The episodes of one source, with drive-share placeholders dropped once the share has
    /// expanded into files — the same list the detail page shows for that source.
    public static func episodes(_ episodes: [Episode], flag: String) -> [Episode] {
        DriveShareProbe.droppingPlaceholders(episodes.filter { $0.flag == flag })
    }

    /// The source a title starts on in the queue: the one the viewer picked by hand for this
    /// title, while it still exists; otherwise the title's first source. A new list item is
    /// always entered with `manualFlag == nil`, so it resets to its first source.
    public static func startingFlag(of episodes: [Episode], manualFlag: String? = nil) -> String? {
        let flags = flags(of: episodes)
        if let manualFlag, flags.contains(manualFlag) { return manualFlag }
        return flags.first
    }

    /// The episode a list item starts from: its first episode on its starting source.
    public static func firstEpisode(of episodes: [Episode], manualFlag: String? = nil) -> Episode? {
        guard let flag = startingFlag(of: episodes, manualFlag: manualFlag) else { return nil }
        return self.episodes(episodes, flag: flag).first
    }
}

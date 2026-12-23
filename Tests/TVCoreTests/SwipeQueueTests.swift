import Foundation
import Testing
@testable import TVCore

// MARK: - Queue stepping （多集先换集，单集切列表，两头停）

@Test func swipeStepsEpisodesBeforeListItems() {
    // Middle episode of a multi-episode title: both directions stay inside the title.
    #expect(SwipeQueue.step(delta: 1, episodeIndex: 1, episodeCount: 3, itemIndex: 0, itemCount: 5) == .episode(2))
    #expect(SwipeQueue.step(delta: -1, episodeIndex: 1, episodeCount: 3, itemIndex: 0, itemCount: 5) == .episode(0))
    // Last episode + down: the next list item (entered at its first episode).
    #expect(SwipeQueue.step(delta: 1, episodeIndex: 2, episodeCount: 3, itemIndex: 0, itemCount: 5) == .item(1))
    // First episode + up: the previous list item — also entered at its first episode, never
    // its last, so repeated up-swipes keep walking the list.
    #expect(SwipeQueue.step(delta: -1, episodeIndex: 0, episodeCount: 3, itemIndex: 2, itemCount: 5) == .item(1))
}

@Test func swipeSingleEpisodeTitlesStepTheList() {
    #expect(SwipeQueue.step(delta: 1, episodeIndex: 0, episodeCount: 1, itemIndex: 0, itemCount: 3) == .item(1))
    #expect(SwipeQueue.step(delta: -1, episodeIndex: 0, episodeCount: 1, itemIndex: 2, itemCount: 3) == .item(1))
}

@Test func swipeStopsAtBothListEnds() {
    // First item, first episode, up: stop. Last item, last episode, down: stop. No wrapping.
    #expect(SwipeQueue.step(delta: -1, episodeIndex: 0, episodeCount: 3, itemIndex: 0, itemCount: 5) == .stop)
    #expect(SwipeQueue.step(delta: 1, episodeIndex: 2, episodeCount: 3, itemIndex: 4, itemCount: 5) == .stop)
    #expect(SwipeQueue.step(delta: -1, episodeIndex: 0, episodeCount: 1, itemIndex: 0, itemCount: 1) == .stop)
    #expect(SwipeQueue.step(delta: 1, episodeIndex: 0, episodeCount: 1, itemIndex: 0, itemCount: 1) == .stop)
    // Degenerate inputs stop rather than step somewhere undefined.
    #expect(SwipeQueue.step(delta: 0, episodeIndex: 0, episodeCount: 1, itemIndex: 0, itemCount: 3) == .stop)
    #expect(SwipeQueue.step(delta: 1, episodeIndex: 0, episodeCount: 0, itemIndex: 0, itemCount: 0) == .stop)
}

// MARK: - Playback source choice （默认第一源，手动换源只对当前剧，切视频重置）

private func episode(_ name: String, flag: String) -> Episode {
    Episode(id: "\(flag)-\(name)", name: name, address: "https://example.com/\(flag)/\(name)", flag: flag)
}

@Test func swipeStartsOnFirstSourceFirstEpisode() {
    let episodes = [episode("1", flag: "夸克原画"), episode("2", flag: "夸克原画"),
                    episode("1", flag: "百度原画"), episode("2", flag: "百度原画")]
    #expect(SwipeQueue.flags(of: episodes) == ["夸克原画", "百度原画"])
    #expect(SwipeQueue.startingFlag(of: episodes) == "夸克原画")
    #expect(SwipeQueue.firstEpisode(of: episodes)?.name == "1")
    #expect(SwipeQueue.firstEpisode(of: episodes)?.flag == "夸克原画")
}

@Test func swipeManualSourceSticksForTheTitleAndResetsForTheNext() {
    let episodes = [episode("1", flag: "夸克原画"), episode("2", flag: "夸克原画"),
                    episode("1", flag: "百度原画"), episode("2", flag: "百度原画")]
    // The viewer switched this title to 百度 in the controls: its episodes keep that source.
    #expect(SwipeQueue.startingFlag(of: episodes, manualFlag: "百度原画") == "百度原画")
    #expect(SwipeQueue.firstEpisode(of: episodes, manualFlag: "百度原画")?.flag == "百度原画")
    #expect(SwipeQueue.episodes(episodes, flag: "百度原画").map(\.name) == ["1", "2"])
    // The next list item is entered with no manual source: back to its first source, even
    // when its sources are listed in the opposite order.
    let next = [episode("1", flag: "UC原画"), episode("1", flag: "夸克原画")]
    #expect(SwipeQueue.firstEpisode(of: next)?.flag == "UC原画")
    // A manual source the title no longer has falls back to the first source.
    #expect(SwipeQueue.startingFlag(of: episodes, manualFlag: "不存在") == "夸克原画")
}

@Test func swipeHidesXunleiSources() {
    let episodes = [episode("1", flag: "迅雷原画"), episode("1", flag: "xunlei"), episode("1", flag: "夸克原画")]
    #expect(SwipeQueue.flags(of: episodes) == ["夸克原画"])
    #expect(SwipeQueue.firstEpisode(of: episodes)?.flag == "夸克原画")
    #expect(SwipeQueue.firstEpisode(of: []) == nil)
}

// MARK: - Per-source toggle persistence （按源分别持久化，跟横竖屏一样）

@Test @MainActor func swipeVideoSourcesPersistPerSource() throws {
    let suite = "swipeVideos." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let origin = URL(string: "https://one.example/a.json")!
    func source(_ key: String) -> Site {
        Site(key: key, name: key, type: 1, api: "https://api.example/" + key, raw: ["key": .string(key)])
    }
    let a = source("a"), b = source("b")
    let swipe = SwipeVideoSources(defaults: defaults)
    #expect(!swipe.contains(a, origin: origin))
    swipe.toggle(a, origin: origin)
    #expect(swipe.contains(a, origin: origin))
    // Only the current source: the other source keeps its own (off) state, and the same key
    // under another subscription is a different source.
    #expect(!swipe.contains(b, origin: origin))
    #expect(!swipe.contains(a, origin: URL(string: "https://other.example/a.json")!))
    // Persisted across launches.
    #expect(SwipeVideoSources(defaults: defaults).contains(a, origin: origin))
    // Switching the other source on does not disturb the first; switching the first off
    // leaves the second on.
    swipe.toggle(b, origin: origin)
    swipe.toggle(a, origin: origin)
    #expect(!swipe.contains(a, origin: origin))
    #expect(swipe.contains(b, origin: origin))
    #expect(SwipeVideoSources(defaults: defaults).contains(b, origin: origin))
    // A subscription moving address carries the choice with it, like landscape covers.
    let moved = URL(string: "https://two.example/a.json")!
    swipe.moveOrigin(from: origin, to: moved)
    #expect(swipe.contains(b, origin: moved))
    #expect(!swipe.contains(b, origin: origin))
}

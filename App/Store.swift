import SwiftUI
import TVCore

@MainActor @Observable final class Store {
    let searchModel = SearchModel()
    /// Song search and the music player; both outlive the Music page, so a song keeps playing elsewhere in the app.
    /// The Mac and Apple TV list every kind at once, in rows; a phone or iPad starts on songs.
    /// Music extensions the listener imported search alongside the catalogs; with none, they answer nothing at once.
    #if os(macOS) || os(tvOS)
    let musicSearch = MusicSearchModel(catalogs: MusicSearchModel.defaultCatalogs() + [MusicExtensionCatalog()], kind: .top)
    #else
    let musicSearch = MusicSearchModel(catalogs: MusicSearchModel.defaultCatalogs() + [MusicExtensionCatalog()])
    #endif
    let music = MusicPlaybackSession()
    /// The Music page's charts, playlists and new albums; fetched when that page first shows.
    /// The music extensions' library groups come after the catalogs' shelves; `defaultSources()` already ends with them,
    /// and listing them again here asked every extension twice and showed each card twice.
    let musicBrowse = MusicBrowseModel(sources: MusicBrowseModel.defaultSources())
    let recommendationModel = RecommendationModel()
    /// The profile whose library is open (#1456). Everything below that is a `private(set) var` is that profile's, and
    /// `openProfile(_:)` replaces it with another's.
    private(set) var profile: Profile
    private(set) var playbackHistory: PlaybackHistory
    private(set) var playbackDefaults: UserDefaults
    private(set) var pinnedSources: PinnedSources
    private(set) var hiddenSources: HiddenSources
    /// The sources whose pages show wide 16:9 covers (#T264).
    private(set) var landscapePosterSources: LandscapePosterSources
    /// The sources whose pages are in 刷视频 mode: a cover tap plays full screen, queue = the list.
    private(set) var swipeVideoSources: SwipeVideoSources
    /// The system status bar is hidden (iOS full-screen playback). Held here as a set of
    /// owners — one token per player instance that fills the screen — and reported by the
    /// window-root container (`App/StatusBarContainer.swift`), with `PlaybackView`'s own
    /// SwiftUI modifier answering for a presented cover. SwiftUI's preference alone never
    /// hid the time and silent-mode bell in Full Screen wherever it sat: on the player
    /// (R32), on the watch page root (R32), or at the scene root (R33) — the
    /// TabView/NavigationStack containers answer from their selected/top view controller.
    /// R34's app-level `UIApplication.setStatusBarHidden` was a no-op on current iOS and
    /// turning view-controller-based appearance off also killed the compact-landscape
    /// auto-hide the original XiPlayer relied on. A set, not a Bool: going Full Screen
    /// rebuilds the watch page's player, and the old instance's `onDisappear` resetting a
    /// shared Bool after the new instance set it left the bar shown.
    private var statusBarHiddenOwners: Set<UUID> = []
    /// R36 latch: a watch page in Full Screen, mirrored from the page's own state
    /// (not the player's appear/disappear, which a sheet over the player also
    /// fires). Cleared when the page leaves Full Screen or disappears.
    var watchFullScreen = false
    /// Hidden is an invariant of full-screen playback, not of owner timing:
    /// owners, the watch-page latch, or a cover player (`playing` outside a watch
    /// page is exactly the full-screen cover) each suffice on their own, so a
    /// sheet over the player removing an owner, or a rebuilt player instance,
    /// cannot bring the time and bell back mid-video (R35 on device: the bar
    /// "occasionally disappears, then stays").
    var statusBarHidden: Bool {
        !statusBarHiddenOwners.isEmpty || watchFullScreen
            || (playing != nil && !playsInWatchPage(playing))
    }
    func setStatusBarHidden(_ hidden: Bool, owner: UUID) {
        if hidden { statusBarHiddenOwners.insert(owner) } else { statusBarHiddenOwners.remove(owner) }
    }
    /// R38 diagnostic HUD: how many player instances currently hold the bar hidden.
    var statusBarOwnerCount: Int { statusBarHiddenOwners.count }
    /// The sources that list with the live sources instead of on-demand (R29): live spiders by
    /// themselves, the rest by the viewer's long-press moves, kept the same on both ends.
    private(set) var liveSiteClassification: LiveSiteClassification
    /// Live platforms and playlists the viewer turned off (#601, #837).
    private(set) var sourceOrder: SourceOrder
    /// Keeps the viewer's library the same on their other devices; nil for tests and QA's isolated data. Only the main
    /// profile's library syncs: it is suspended while another profile is open.
    let cloudSync: CloudSync?
    /// The history entry being resumed; another entry, or leaving the page, replaces or cancels it.
    private(set) var resumingHistoryID: String?
    private var resumeTask: Task<Void, Never>?
    /// Every enabled subscription merged in list order, plus configured cloud drives.
    var subscription: Subscription?
    /// The address being typed in to add a subscription.
    var subscriptionAddress: String
    /// What to call the subscription being added; empty shows where it lives instead.
    var subscriptionName = ""
    /// Every subscription the viewer added, in the order they merge.
    var subscriptions: [SubscriptionEntry] = []
    /// Why a subscription last failed to refresh, by address; its last good copy stays in use.
    var subscriptionErrors: [String: String] = [:]
    /// The last good copy of each subscription, by address.
    private(set) var documents: [String: Subscription] = [:]
    private(set) var favorites: Favorites
    /// The listener's own playlists (#1568).
    private(set) var playlists: MusicPlaylists
    /// The series followed from Discover (追剧, #1186).
    private(set) var followedShows: FollowedShows
    var importing = false
    var error: String?
    /// Why the last subscription import failed. It shows under the address field, not in the app-wide alert: on
    /// iPhone and iPad that alert closed the Add Subscription sheet over it and took the viewer out of the form (#357).
    var importError: String?
    var notice: String?
    /// The live playlist the playing channel was picked from, and the group shown: the remote's Up and Down step through it.
    /// Kept as stored values, rebuilt only when the list or the group changes: `Channel.id` builds a string from the
    /// address, so scanning a list of thousands on every view update (as a computed property did) made the player and
    /// the lists slow on a long playlist.
    /// R54: an Xtream/Stalker source opened by groups (Air Client shape):
    /// `liveAll` holds only the opened group's channels, while the group
    /// list is the panel's whole shown list. Picking another group reads
    /// that group then (`pickLiveGroup`); nil for an ordinary playlist.
    @ObservationIgnored var liveIPTV: IPTVSource?
    @ObservationIgnored var liveGroupCache: [String: [Channel]] = [:]
    @ObservationIgnored var liveGroupsOverride: [String]?
    var liveAll: [Channel] = [] {
        didSet {
            var seen = Set<String>()
            liveGroups = liveGroupsOverride ?? liveAll.map(\.group).filter { seen.insert($0).inserted }
            liveIDs = Set(liveAll.map(\.id))
            refreshLiveList()
        }
    }
    var liveGroup: String? { didSet { refreshLiveList() } }
    private(set) var liveGroups: [String] = []
    private(set) var liveIDs: Set<String> = []
    private(set) var liveList: [Channel] = []
    private func refreshLiveList() { liveList = liveGroup == nil ? liveAll : liveAll.filter { $0.group == liveGroup } }
    /// R28, live list sideways swipe: the group a swipe lands on. All (nil) is the first stop, then
    /// each group in playlist order, wrapping at both ends; a swipe left steps forward, right back.
    static func steppedLiveGroup(current: String?, groups: [String], delta: Int) -> String? {
        guard !groups.isEmpty else { return nil }
        let stops: [String?] = [nil] + groups.map { $0 }
        let at = stops.firstIndex(of: current) ?? 0
        return stops[(at + delta % stops.count + stops.count) % stops.count]
    }
    /// Live channels and groups the viewer deleted from the lists: hidden on this device, per profile and per playlist.
    /// The playlist itself is never changed, so a refresh does not bring them back; "Restore" in the playlist's page does.
    struct LiveHidden: Codable, Equatable {
        var channels: Set<String> = []
        var groups: Set<String> = []
        var isEmpty: Bool { channels.isEmpty && groups.isEmpty }
        func hides(_ channel: Channel) -> Bool { groups.contains(channel.group) || channels.contains(channel.id) }
    }
    private static let liveHiddenKey = "xiLiveHidden"
    /// The playlist the open channel list came from.
    var liveSourceID = ""
    private(set) var liveHidden = LiveHidden()
    private func allLiveHidden() -> [String: LiveHidden] {
        guard let data = playbackDefaults.data(forKey: Self.liveHiddenKey) else { return [:] }
        return (try? JSONDecoder().decode([String: LiveHidden].self, from: data)) ?? [:]
    }
    func loadLiveHidden(source: String) {
        liveSourceID = source
        liveHidden = allLiveHidden()[source] ?? LiveHidden()
    }
    private func saveLiveHidden() {
        var all = allLiveHidden()
        all[liveSourceID] = liveHidden.isEmpty ? nil : liveHidden
        if let data = try? JSONEncoder().encode(all) { playbackDefaults.set(data, forKey: Self.liveHiddenKey) }
    }
    func hideLiveChannel(_ channel: Channel) {
        liveHidden.channels.insert(channel.id)
        saveLiveHidden()
        let listed = liveIDs
        liveAll = liveAll.filter { $0.id != channel.id }
        liveIDs = listed // the channel that plays stays a live-list channel, whatever the lists show
    }
    func hideLiveGroup(_ group: String) {
        liveHidden.groups.insert(group)
        saveLiveHidden()
        liveGroupsOverride?.removeAll { $0 == group }
        liveGroupCache[group] = nil
        if liveGroup == group { liveGroup = nil }
        let listed = liveIDs
        liveAll = liveAll.filter { $0.group != group }
        liveIDs = listed
    }
    func restoreLiveHidden() {
        liveHidden = LiveHidden()
        saveLiveHidden()
    }
    /// The channel each live playlist played last (this device, per profile), and the playlist watched last of all:
    /// a playlist's tile and the Live section resume there (T425).
    /// R67: the route (line index) that last played per live source, so
    /// the next channel of the same source starts on that route instead
    /// of always route one; a failure walks to the next route and the
    /// one that plays replaces the memory.
    // R88: line meanings changed (one m3u8 address, name fallback);
    // an old remembered index must not start a channel on the wrong ask.
    private static let liveLineKey = "xiLiveLine2"
    func rememberedLiveLine(source: String) -> Int {
        guard let data = playbackDefaults.data(forKey: Self.liveLineKey),
              let all = try? JSONDecoder().decode([String: Int].self, from: data) else { return 0 }
        return all[source] ?? 0
    }
    func rememberLiveLine(source: String, line: Int) {
        var all: [String: Int] = [:]
        if let data = playbackDefaults.data(forKey: Self.liveLineKey) {
            all = (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
        }
        guard all[source] != line else { return }
        all[source] = line
        if let data = try? JSONEncoder().encode(all) { playbackDefaults.set(data, forKey: Self.liveLineKey) }
    }
    /// R84: how long a live source's channel may load with no bytes
    /// before it is skipped, per source (long-press menu on the
    /// source). Default 20 s; a slow panel can be given more, a fast
    /// one less, without changing every other source.
    private static let liveTimeoutKey = "xiLiveTimeout"
    func liveTimeout(source: String) -> Int {
        guard let data = playbackDefaults.data(forKey: Self.liveTimeoutKey),
              let all = try? JSONDecoder().decode([String: Int].self, from: data) else { return 20 }
        return min(max(all[source] ?? 20, 5), 60)
    }
    func setLiveTimeout(source: String, seconds: Int) {
        var all: [String: Int] = [:]
        if let data = playbackDefaults.data(forKey: Self.liveTimeoutKey) {
            all = (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
        }
        all[source] = min(max(seconds, 5), 60)
        if let data = try? JSONEncoder().encode(all) { playbackDefaults.set(data, forKey: Self.liveTimeoutKey) }
    }
    private static let liveLastKey = "xiLiveLast"
    private static let liveLastSource = "__source__"
    private func allLiveLast() -> [String: String] {
        guard let data = playbackDefaults.data(forKey: Self.liveLastKey) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
    private func rememberLiveLast(_ channel: Channel) {
        guard channel.historyContext == nil, liveIDs.contains(channel.id), !liveSourceID.isEmpty else { return }
        var all = allLiveLast()
        all[liveSourceID] = channel.id
        all[liveSourceID + "|group"] = channel.group
        all[Self.liveLastSource] = liveSourceID
        if let data = try? JSONEncoder().encode(all) { playbackDefaults.set(data, forKey: Self.liveLastKey) }
    }
    /// A playlist is opening straight into playback (its channels are being fetched).
    var liveOpening = false
    /// Plays a live playlist at once: the channel it played last, or its first channel when there is no record (T425).
    /// The live spider whose channels are in `liveAll` (R47): its proxy lines
    /// resolve through its `playerContent` before they play
    /// (`resolvedLiveChannel`). Nil for a playlist, whose lines are direct.
    @ObservationIgnored var liveSpiderClient: CatalogClient?
    func playLive(source: LiveSource) async {
        liveSpiderClient = nil
        if let iptv = IPTVSource.parse(source.url) {
            await playLiveIPTV(iptv, id: source.id)
            return
        }
        liveIPTV = nil; liveGroupsOverride = nil; liveGroupCache = [:]
        await playLive(id: source.id) { try await HTTPClient().liveChannels(source) }
    }

    /// R54: open a panel/portal source by its groups, Air Client style:
    /// read the shown groups, then only the group being opened (the last
    /// watched group, else the first) — not every channel of the account.
    private func playLiveIPTV(_ iptv: IPTVSource, id: String) async {
        guard !liveOpening else {
            showToast(L10n.text("Opening a live source, please wait"))
            return
        }
        liveOpening = true
        defer { liveOpening = false }
        loadLiveHidden(source: id)
        showToast(L10n.text("Opening live source…"))
        do {
            let groups = try await Task.detached(priority: .userInitiated) {
                try await HTTPClient().iptvShownLiveGroups(iptv)
            }.value
            guard let firstGroup = groups.first else {
                showToast(L10n.text("Unable to Load Channels"))
                return
            }
            let lastGroup = allLiveLast()[id + "|group"]
            let openGroup = lastGroup.flatMap { groups.contains($0) ? $0 : nil } ?? firstGroup
            let channels = try await Task.detached(priority: .userInitiated) {
                try await HTTPClient().iptvChannels(iptv, group: openGroup)
            }.value
            let visible = channels.filter { !liveHidden.hides($0) }
            guard let first = visible.first else {
                showToast(L10n.text("Unable to Load Channels"))
                return
            }
            liveIPTV = iptv
            liveGroupsOverride = groups
            liveGroupCache = [openGroup: visible]
            liveAll = visible
            liveGroup = openGroup
            prefetchAdjacentLiveGroups(iptv, around: openGroup)
            let last = allLiveLast()[id]
            playing = visible.first { $0.id == last } ?? first
        } catch is CancellationError {
        } catch {
            Diagnostics.shared.record(.warning, "live", "live source failed: \(error.localizedDescription)")
            showToast(error.localizedDescription)
        }
    }

    /// The channel page handing its already-read group list to the player.
    func adoptLiveList(channels: [Channel], groups: [String]?, group: String?,
                       iptv: IPTVSource?, cache: [String: [Channel]]) {
        liveIPTV = iptv
        liveGroupsOverride = groups
        liveGroupCache = cache
        liveAll = channels
        liveGroup = group
    }

    /// Pick a group in the player's lists. For a panel/portal source the
    /// group's channels are read now, on opening it (cached after); All
    /// reads the whole shown list, only when explicitly picked.
    func pickLiveGroup(_ name: String?) {
        guard let iptv = liveIPTV else { liveGroup = name; return }
        if let name, let cached = liveGroupCache[name] {
            liveAll = cached
            liveGroup = name
            prefetchAdjacentLiveGroups(iptv, around: name)
            return
        }
        showToast(L10n.text("Opening live source…"))
        Task {
            do {
                let channels = try await Task.detached(priority: .userInitiated) {
                    if let name { return try await HTTPClient().iptvChannels(iptv, group: name) }
                    return try await HTTPClient().iptvChannels(iptv)
                }.value
                let visible = channels.filter { !liveHidden.hides($0) }
                if let name { liveGroupCache[name] = visible }
                liveAll = visible
                liveGroup = name
                if let name { prefetchAdjacentLiveGroups(iptv, around: name) }
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    /// R66: the groups beside the playing one are read in the background
    /// (two neighbours, low priority), so stepping group in the player's
    /// lists shows channels at once instead of waiting on the panel.
    private func prefetchAdjacentLiveGroups(_ iptv: IPTVSource, around name: String) {
        guard let groups = liveGroupsOverride,
              let at = groups.firstIndex(of: name) else { return }
        let neighbours = [at - 1, at + 1].filter { groups.indices.contains($0) }
            .map { groups[$0] }.filter { liveGroupCache[$0] == nil }
        guard !neighbours.isEmpty else { return }
        Task(priority: .utility) { @MainActor in
            // R96: never beside an opening/playing panel stream.
            // This prefetch fired as the first channel opened, so
            // player_api asks ran on the account beside the stream
            // ask — two names, two sockets, one connection allowed,
            // and the stream was refused (HTTP 401). The wait lets
            // the channel's own open register first; a group is
            // still read on demand when picked.
            try? await Task.sleep(for: .seconds(8))
            for neighbour in neighbours where liveGroupCache[neighbour] == nil {
                if PanelPlaybackGate.isActive(host: iptv.host) { return }
                let read = try? await Task.detached(priority: .utility) {
                    try await HTTPClient().iptvChannels(iptv, group: neighbour)
                }.value
                if let read, liveGroupCache[neighbour] == nil {
                    liveGroupCache[neighbour] = read.filter { !liveHidden.hides($0) }
                }
            }
        }
    }
    /// R32: a live-classified spider (live_all.py moved to live) plays from the
    /// Live section the same way a playlist does.
    func playLive(site: Site) async {
        liveIPTV = nil; liveGroupsOverride = nil; liveGroupCache = [:]
        guard let config = subscription else { return }
        let client = CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL)
        liveSpiderClient = client
        await playLive(id: LiveSiteClassification.identity(site, origin: config.origin)) { try await client.liveChannels() }
    }
    private func playLive(id: String, load: @escaping @Sendable () async throws -> [Channel]) async {
        guard !liveOpening else {
            showToast(L10n.text("Opening a live source, please wait"))
            return
        }
        liveOpening = true
        defer { liveOpening = false }
        loadLiveHidden(source: id)
        showToast(L10n.text("Opening live source…"))
        do {
            // R44: no 25s cap — a py live spider (live_all.py) with thousands of
            // entries legitimately takes longer, and the cap made it never open.
            // The opening toast + liveOpening guard name the wait instead.
            // R54: load off the main actor. Parsing a panel/portal list of
            // tens of thousands of channels here froze the whole Live page
            // (spinner included) and no other section could be entered.
            let channels = try await Task.detached(priority: .userInitiated) { try await load() }.value
            let visible = channels.filter { !liveHidden.hides($0) }
            guard let first = visible.first else {
                showToast(L10n.text("Unable to Load Channels"))
                return
            }
            liveAll = visible
            liveGroup = nil
            let last = allLiveLast()[id]
            playing = visible.first { $0.id == last } ?? first
        } catch is CancellationError {
        } catch {
            Diagnostics.shared.record(.warning, "live", "live source failed: \(error.localizedDescription)")
            showToast(error.localizedDescription)
        }
    }
    /// The Live section itself: the playlist watched last resumes at its last channel; with no record the list page stays (T425).
    func resumeLive() async {
        let all = allLiveLast()
        guard let id = all[Self.liveLastSource] else { return }
        if let source = subscription?.lives.first(where: { $0.id == id }) {
            await playLive(source: source)
        } else if let config = subscription,
                  let site = config.sites.first(where: { LiveSiteClassification.identity($0, origin: config.origin) == id }) {
            await playLive(site: site)
        }
    }
    /// R47: a live spider channel about to play, resolved through the
    /// spider's `playerContent` as an on-demand episode is — its raw proxy
    /// line can be a stream the player only hears (live_all.py's CDRM
    /// 央视官网 line: sound, black picture). Nil — play the line as it is —
    /// for a playlist channel, a direct address, a channel not in the live
    /// list on screen, or a spider that answers with the line itself.
    func resolvedLiveChannel(_ channel: Channel) async -> Channel? {
        // R52: a Stalker channel resolves through create_link at play time,
        // wherever it was tapped (the live list, a favorite, resume).
        if let stalker = await HTTPClient().resolvedStalkerChannel(channel) { return stalker }
        guard channel.historyContext == nil, let client = liveSpiderClient,
              CatalogClient.isSpiderProxyLine(channel.url),
              liveIDs.contains(channel.id) || liveAll.contains(where: {
                  $0.name == channel.name && $0.group == channel.group
                      && ($0.url == channel.url || $0.alternates.contains { $0.url == channel.url })
              }) else { return nil }
        let resolved = await client.resolveLiveLine(channel)
        if let resolved {
            Diagnostics.shared.record(.info, "live", "spider line resolved name=\(channel.name) host=\(resolved.url.host() ?? "-")")
        }
        return resolved
    }
    /// Moves the live player to the neighbouring channel of `liveList`, wrapping at both ends.
    func stepLive(_ delta: Int) {
        let list = liveList
        guard !list.isEmpty else { return }
        let index = playing.flatMap { current in list.firstIndex { $0.id == current.id } }
        let next = index.map { ($0 + delta + list.count) % list.count } ?? 0
        playing = list[next]
        // The player view is rebuilt for the new channel, so the name is kept here, not in the view.
        let name = list[next].name
        liveToast = name
        Task { try? await Task.sleep(for: .seconds(4)); if liveToast == name { liveToast = nil } }
    }
    /// Live channels that failed one after another; a channel that plays sets it back to 0.
    @ObservationIgnored var liveFailures = 0
    /// The live channel on screen cannot play: the next one starts after a short pause. After as many failures as the list has
    /// channels (at most 12) it stops with a light line, and the player stays usable (the channel list opens, Up and Down move on).
    func liveChannelFailed(_ channel: Channel) {
        guard playing?.id == channel.id else { return }
        liveFailures += 1
        if liveFailures > min(max(liveList.count - 1, 1), 12) {
            showToast(L10n.text("No channel plays right now. Pick another from the list."))
            return
        }
        showToast(L10n.text("%@ can't play, trying the next channel", channel.name))
        // R89: a run of dead channels slows down instead of burning
        // through the list in seconds — the burst itself keeps a
        // one-connection account refused for every next channel.
        let pause = LiveReconnect.skipDelay(failures: liveFailures)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(pause))
            guard let self, self.playing?.id == channel.id else { return }
            self.stepLive(1)
        }
    }
    /// The channel name shown for a moment after Up or Down changes the live channel.
    var liveToast: String?
    /// The Bilibili page's list while one of its videos plays full screen: Up and Down move through it.
    @ObservationIgnored var bilibiliFeed: BilibiliFeed?
    /// A Telegram channel's video feed while one of its posts plays full screen (T559): swipe or Up/Down moves through it.
    @ObservationIgnored var telegramFeed: TelegramFeed?
    /// A list playing as a 刷视频 queue: swipe or Up/Down steps episodes first, then list items.
    @ObservationIgnored var swipeFeed: SwipeFeed?
    /// R55: the list an image source was opened from, so the full-screen viewer can
    /// swipe past a single-photo detail into the neighbouring list items.
    @ObservationIgnored var imageFeed: SwipeFeed?
    @ObservationIgnored var imageBusy = false
    /// Shows a line over the player for a few seconds.
    func showToast(_ text: String) {
        liveToast = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.liveToast == text { self?.liveToast = nil }
        }
    }
    /// The list's video after the one playing, resolved for the player's queue so it plays on without stopping to load;
    /// `advanceBilibili` follows once the queue moved on to it. Nil when the list ends or `channel` is not the one on screen.
    private func upcomingBilibili(after channel: Channel, isCurrent: (Channel) -> Bool) async -> Channel? {
        guard autoPlayNext, let feed = bilibiliFeed, !feed.busy, let part = channel.bilibiliPart, part == feed.playingPart else { return nil }
        let target = feed.index + 1
        if target >= feed.videos.count { await feed.extend() }
        guard target < feed.videos.count, !Task.isCancelled, isCurrent(channel) else { return nil }
        let video = feed.videos[target]
        guard let next = try? await BilibiliHome.channel(bvid: video.id, title: video.name), let nextPart = next.bilibiliPart,
              !Task.isCancelled, isCurrent(channel), part == feed.playingPart else { return nil }
        feed.queued = (nextPart, target)
        return next
    }
    /// The queue started the video `upcomingBilibili` prepared: it is the one on screen, and the list's place moves to it.
    private func advanceBilibili(to next: Channel, from channel: Channel) -> Bool {
        guard let feed = bilibiliFeed, let part = channel.bilibiliPart, part == feed.playingPart,
              let queued = feed.queued, queued.part == next.bilibiliPart, playing == channel else { return false }
        feed.queued = nil
        feed.index = queued.index
        feed.playingPart = queued.part
        playing = next
        return true
    }
    /// The video ended with nothing queued behind it: the list's next one starts the ordinary way.
    func bilibiliEnded(_ channel: Channel) -> Bool {
        guard autoPlayNext, let feed = bilibiliFeed, let part = channel.bilibiliPart, part == feed.playingPart else { return false }
        stepBilibili(1)
        return true
    }
    /// Plays the previous (-1) or next (+1) video of the Bilibili list; the list grows by a page at its end.
    func stepBilibili(_ delta: Int) {
        guard let feed = bilibiliFeed else { return }
        // A video is still being resolved: the press is kept and applied when it is done, not dropped (T407).
        if feed.busy { bilibiliPendingStep += delta; return }
        playBilibili(at: feed.index + delta)
    }
    /// Up or Down presses that came while a video was resolving, added up.
    @ObservationIgnored var bilibiliPendingStep = 0
    /// Videos of the Bilibili list that failed one after another; a video that plays sets it back to 0.
    @ObservationIgnored var bilibiliFailures = 0
    /// The Bilibili video on screen cannot play: the next one starts after a short pause, never the failure page. After
    /// five failures in a row it stops with a light line, and Up and Down still move on.
    func bilibiliPlaybackFailed(_ channel: Channel) {
        guard playing?.id == channel.id, let feed = bilibiliFeed, channel.bilibiliPart != nil, channel.bilibiliPart == feed.playingPart else { return }
        bilibiliFailures += 1
        if bilibiliFailures > 5 {
            showToast(L10n.text("This video can't play. Press Up or Down for another."))
            return
        }
        showToast(L10n.text("%@ can't play, trying the next video", channel.name))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, self.playing?.id == channel.id else { return }
            self.stepBilibili(1)
        }
    }
    /// The list's video after the one playing, resolved for the player's queue so it plays on without stopping to load;
    /// `advanceTelegram` follows once the queue moved on to it. Nil when the feed ends or `channel` is not the one on screen.
    private func upcomingTelegram(after channel: Channel, isCurrent: (Channel) -> Bool) async -> Channel? {
        guard autoPlayNext, let feed = telegramFeed, !feed.busy, let post = channel.telegramPost, post == feed.playingPost else { return nil }
        let target = feed.index + 1
        if target >= feed.posts.count { await feed.extend() }
        guard target < feed.posts.count, !Task.isCancelled, isCurrent(channel) else { return nil }
        guard let next = TelegramSource.feedChannel(feed.posts[target], channel: feed.channel, host: feed.host), let nextPost = next.telegramPost,
              !Task.isCancelled, isCurrent(channel), post == feed.playingPost else { return nil }
        feed.queued = (nextPost, target)
        return next
    }
    /// The queue started the post `upcomingTelegram` prepared: it is the one on screen, and the feed's place moves to it.
    private func advanceTelegram(to next: Channel, from channel: Channel) -> Bool {
        guard let feed = telegramFeed, let post = channel.telegramPost, post == feed.playingPost,
              let queued = feed.queued, queued.post == next.telegramPost, playing == channel else { return false }
        feed.queued = nil
        feed.index = queued.index
        feed.playingPost = queued.post
        playing = next
        return true
    }
    /// The post ended with nothing queued behind it: the feed's next one starts the ordinary way.
    func telegramEnded(_ channel: Channel) -> Bool {
        guard autoPlayNext, let feed = telegramFeed, let post = channel.telegramPost, post == feed.playingPost else { return false }
        stepTelegram(1)
        return true
    }
    /// Plays the previous (-1) or next (+1) post of the Telegram feed; the feed grows by a page at its end.
    func stepTelegram(_ delta: Int) {
        guard let feed = telegramFeed else { return }
        // A post is still being resolved: the press is kept and applied when it is done, not dropped.
        if feed.busy { telegramPendingStep += delta; return }
        playTelegram(at: feed.index + delta)
    }
    /// Up or Down presses that came while a post was resolving, added up.
    @ObservationIgnored var telegramPendingStep = 0
    /// Feed posts that failed one after another; a post that plays sets it back to 0.
    @ObservationIgnored var telegramFailures = 0
    /// The Telegram feed post on screen cannot play: the next one starts after a short pause, never the failure page.
    /// After five failures in a row it stops with a light line, and Up and Down still move on.
    func telegramPlaybackFailed(_ channel: Channel) {
        guard playing?.id == channel.id, let feed = telegramFeed, channel.telegramPost != nil, channel.telegramPost == feed.playingPost else { return }
        telegramFailures += 1
        if telegramFailures > 5 {
            showToast(L10n.text("This video can't play. Press Up or Down for another."))
            return
        }
        showToast(L10n.text("%@ can't play, trying the next video", channel.name))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, self.playing?.id == channel.id else { return }
            self.stepTelegram(1)
        }
    }
    // MARK: 刷视频 queue

    /// 刷视频 on for a client's source (mixed lists follow each item's own source state).
    func swipeOn(_ client: CatalogClient) -> Bool {
        !client.site.isTelegram && !client.site.isCloudFiles
            && swipeVideoSources.contains(client.site, origin: client.origin)
    }

    /// Whether `channel` is the video a 刷视频 queue is playing right now.
    func swipeActive(_ channel: Channel) -> Bool {
        guard let feed = swipeFeed, let context = channel.historyContext else { return false }
        return context.id == feed.currentScope
    }

    /// Opens a list as a 刷视频 queue at the tapped cover: that title plays full screen from
    /// its first episode on its first source, and the queue is the list in display order.
    /// Folders and plugin settings in the list are not videos, so they are not queued (their
    /// own taps keep opening them). `extend` appends the list's next page at its end, as the
    /// Telegram and Bilibili feeds grow; without it the queue stops at the list's end.
    func openSwipeQueue(items: [SwipeFeed.Item], at index: Int,
                        extend: (@MainActor () async -> [SwipeFeed.Item])? = nil) {
        let playable = items.enumerated().filter { !$0.element.video.isFolder && $0.element.video.action == nil }
        guard let start = playable.firstIndex(where: { $0.offset == index }) else { return }
        bilibiliFeed = nil
        telegramFeed = nil
        // The queue plays this list on each title's own first source: a detail page's
        // cross-source failover hooks must not carry a queue item onto another source
        // (which would end the queue), and a switch still resolving for the title before
        // must not land over the queue's first video.
        alternateHooks = nil
        cancelPlayerFailover()
        let feed = SwipeFeed(items: playable.map(\.element), index: start, extend: extend)
        swipeFeed = feed
        playSwipeItem(at: start, feed: feed, initial: true)
    }

    /// One swipe (iOS) or Up/Down press (tvOS) in the queue: episodes first, then the
    /// neighbouring list item at its first episode; both list ends stop.
    func stepSwipe(_ delta: Int) {
        guard let feed = swipeFeed, let channel = playing, swipeActive(channel) else { return }
        if feed.busy { swipePendingStep = delta > 0 ? 1 : -1; return }
        guard let catalog = catalog(for: channel), let context = channel.historyContext else { return }
        let line = SwipeQueue.episodes(catalog.video.episodes, flag: context.episodeFlag)
        let episodeIndex = context.episode(in: line).flatMap { current in line.firstIndex(of: current) } ?? 0
        switch SwipeQueue.step(delta: delta, episodeIndex: episodeIndex, episodeCount: line.count,
                               itemIndex: feed.index, itemCount: feed.items.count) {
        case .episode(let index):
            selectEpisode(line[index], from: channel)
        case .item(let index):
            playSwipeItem(at: index, feed: feed)
        case .stop:
            if delta > 0, feed.extend != nil {
                // The shown list may have another page: grow the queue once, then step again.
                feed.busy = true
                Task { @MainActor in
                    let grew = await extendSwipe(feed)
                    feed.busy = false
                    if grew { stepSwipe(delta) } else { showToast(L10n.text("No more videos")) }
                }
            } else {
                showToast(L10n.text(delta > 0 ? "No more videos" : "This is the first video"))
            }
        }
    }
    /// A swipe that came while the next item was resolving, kept and applied after it.
    @ObservationIgnored var swipePendingStep = 0

    // MARK: Image browsing (R55)

    /// A picture source (500px.py and kin): its name/api says so, or a detail
    /// already proved every episode is an image file (learned, persisted).
    func isImageSite(_ site: Site, origin: URL) -> Bool {
        let key = EpisodeSkipSettings.scope(origin: site.origin(or: origin), source: site.sourceKey, video: "")
        if (UserDefaults.standard.stringArray(forKey: "imageSites.v1") ?? []).contains(key) { return true }
        let text = (site.name + " " + site.api + " " + site.key).lowercased()
        return ["500px", "图片", "摄影", "图库", "壁纸", "photo"].contains { text.contains($0) }
    }
    func markImageSite(_ site: Site, origin: URL) {
        let key = EpisodeSkipSettings.scope(origin: site.origin(or: origin), source: site.sourceKey, video: "")
        var all = UserDefaults.standard.stringArray(forKey: "imageSites.v1") ?? []
        guard !all.contains(key) else { return }
        all.append(key)
        UserDefaults.standard.set(all, forKey: "imageSites.v1")
    }
    /// The shown list, kept for the image viewer's cross-item swipes.
    func rememberImageList(items: [SwipeFeed.Item],
                           extend: (@MainActor () async -> [SwipeFeed.Item])? = nil) {
        imageFeed = SwipeFeed(items: items, index: 0, extend: extend)
    }
    /// One Left/Right step in the full-screen image viewer: photos of this
    /// detail first, then the neighbouring list item (its first photo going
    /// forward, its last going back), loading the next page at the end.
    func stepImage(_ delta: Int, from channel: Channel) {
        guard playing == channel, !imageBusy, resolvingEpisode == nil else { return }
        if let catalog = catalog(for: channel), let context = channel.historyContext {
            let line = SwipeQueue.episodes(catalog.video.episodes, flag: context.episodeFlag)
            if let place = line.firstIndex(where: { $0.id == context.episodeID }) {
                let target = place + (delta > 0 ? 1 : -1)
                if line.indices.contains(target) { selectEpisode(line[target], from: channel); return }
            }
        }
        let feed = swipeActive(channel) ? swipeFeed : imageFeed
        guard let feed else {
            showToast(L10n.text(delta > 0 ? "No more pictures" : "This is the first picture")); return
        }
        let current = swipeActive(channel) ? feed.index
            : feed.items.firstIndex { $0.video.id == catalog(for: channel)?.video.id }
        guard let current else {
            showToast(L10n.text(delta > 0 ? "No more pictures" : "This is the first picture")); return
        }
        imageBusy = true
        Task { @MainActor in
            defer { imageBusy = false }
            var target = current + (delta > 0 ? 1 : -1)
            if target >= feed.items.count, delta > 0, feed.extend != nil {
                if await extendSwipe(feed) { target = current + 1 }
            }
            guard feed.items.indices.contains(target) else {
                showToast(L10n.text(delta > 0 ? "No more pictures" : "This is the first picture")); return
            }
            do {
                let item = feed.items[target]
                let client = subscription.map { item.client.applying($0) } ?? item.client
                let detail: Video
                do { detail = try await client.detail(item.video.id) }
                catch {
                    guard !item.video.episodes.isEmpty else { throw error }
                    detail = item.video
                }
                let video = detail.keepingPoster(item.video.poster, headers: item.video.posterHeaders, name: item.video.name)
                markImageSite(client.site, origin: client.origin)
                guard let flag = SwipeQueue.startingFlag(of: video.episodes) else { return }
                let line = SwipeQueue.episodes(video.episodes, flag: flag)
                guard let episode = delta > 0 ? line.first : line.last else { return }
                let resolved = try await PlayDeadline.run(seconds: PlayDeadline.seconds * 2) {
                    try await client.playback(episode)
                }
                guard playing == channel else { return }
                if swipeFeed === feed { feed.index = target }
                playing = catalogChannel(resolved, video: video, episode: episode, client: client)
            } catch {
                if playing == channel { showToast(error.localizedDescription) }
            }
        }
    }

    /// Grows the queue by the list's next page; true when it actually grew.
    private func extendSwipe(_ feed: SwipeFeed) async -> Bool {
        guard let extend = feed.extend else { return false }
        let grown = await extend().filter { !$0.video.isFolder && $0.video.action == nil }
        guard grown.count > feed.items.count else { return false }
        feed.items = grown
        return true
    }

    /// Resolves list item `index` for the queue: its detail, then its first episode on its
    /// first source (a manual source never carries over to another title).
    private func resolveSwipeItem(at index: Int, feed: SwipeFeed) async throws
        -> (detail: Video, episode: Episode, client: CatalogClient, channel: Channel) {
        let item = feed.items[index]
        let client = subscription.map { item.client.applying($0) } ?? item.client
        let detail: Video
        do { detail = try await client.detail(item.video.id) }
        catch {
            // A listed title that already carries its episodes plays from those.
            guard !item.video.episodes.isEmpty else { throw error }
            detail = item.video
        }
        let video = detail.keepingPoster(item.video.poster, headers: item.video.posterHeaders, name: item.video.name)
        guard let episode = SwipeQueue.firstEpisode(of: video.episodes) else {
            throw TVError.unsupported(L10n.text("This video can't play. Press Up or Down for another."))
        }
        let resolved = try await PlayDeadline.run(seconds: PlayDeadline.seconds * 2) { try await client.playback(episode) }
        // episodeChannel, not catalogChannel: resolving the next item ahead must not
        // replace the playing title's catalog before the queue actually moves to it.
        return (video, episode, client, episodeChannel(resolved, video: video, episode: episode, client: client))
    }

    /// Plays list item `index` of the queue. A failure stays on the current video with a
    /// line saying why (the first open just reports it and leaves no queue behind).
    private func playSwipeItem(at index: Int, feed: SwipeFeed, initial: Bool = false) {
        guard !feed.busy, feed.items.indices.contains(index) else { return }
        feed.busy = true
        feed.queued = nil
        cancelEpisodeSelection()
        cancelPlayerFailover()
        Task { @MainActor in
            defer {
                feed.busy = false
                let pending = swipePendingStep
                swipePendingStep = 0
                if pending != 0, swipeFeed === feed { stepSwipe(pending) }
            }
            do {
                let resolved = try await resolveSwipeItem(at: index, feed: feed)
                guard swipeFeed === feed else { return }
                feed.index = index
                remember(resolved.detail, client: resolved.client, for: resolved.channel)
                playing = resolved.channel
                if !initial { showToast(resolved.detail.name) }
            } catch {
                guard swipeFeed === feed else { return }
                // The first open fails on the list page, where no player toast shows:
                // the app-wide alert says why instead of the tap doing nothing.
                if initial { swipeFeed = nil; self.error = error.localizedDescription }
                else { showToast(error.localizedDescription) }
            }
        }
    }

    /// The queue's next list item, resolved for the player's queue behind the current title's
    /// last episode; nil at the list's end. `advanceSwipe` follows once it starts.
    private func upcomingSwipe(after channel: Channel, isCurrent: (Channel) -> Bool) async -> Channel? {
        guard autoPlayNext, let feed = swipeFeed, !feed.busy, swipeActive(channel) else { return nil }
        var target = feed.index + 1
        if target >= feed.items.count {
            feed.busy = true
            let grew = await extendSwipe(feed)
            feed.busy = false
            guard grew else { return nil }
            target = feed.index + 1
        }
        guard target < feed.items.count else { return nil }
        do {
            let resolved = try await resolveSwipeItem(at: target, feed: feed)
            guard !Task.isCancelled, isCurrent(channel), swipeFeed === feed else { return nil }
            feed.queued = (index: target, detail: resolved.detail, episode: resolved.episode, client: resolved.client)
            return resolved.channel
        } catch {
            if !(error is CancellationError) {
                Diagnostics.shared.failure("catalog", "upcoming swipe item", error)
            }
            return nil
        }
    }

    /// The queue started the item `upcomingSwipe` prepared: the queue's place moves to it,
    /// on its first source again.
    private func advanceSwipe(to next: Channel, from channel: Channel) -> Bool {
        guard let feed = swipeFeed, swipeActive(channel), let queued = feed.queued,
              next.historyContext?.id == SwipeFeed.scope(feed.items[queued.index]), playing == channel else { return false }
        feed.queued = nil
        feed.index = queued.index
        remember(queued.detail, client: queued.client, for: next)
        playing = next
        return true
    }

    /// Queue items that failed one after another; one that plays sets it back to 0.
    @ObservationIgnored var swipeFailures = 0
    /// The queue item on screen cannot play on any of its lines: the next list item starts
    /// after a short pause, never the failure page. After five in a row it stops with a
    /// light line, and swipe/Up/Down still move on.
    func swipePlaybackFailed(_ channel: Channel) {
        guard playing?.id == channel.id, let feed = swipeFeed, swipeActive(channel) else { return }
        swipeFailures += 1
        guard swipeFailures <= 5, feed.index + 1 < feed.items.count else {
            showToast(L10n.text("This video can't play. Press Up or Down for another."))
            return
        }
        showToast(L10n.text("%@ can't play, trying the next video", channel.name))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, self.playing?.id == channel.id, let feed = self.swipeFeed else { return }
            self.playSwipeItem(at: feed.index + 1, feed: feed)
        }
    }

    /// The title ended with nothing queued behind it: the queue's next item starts, unless
    /// another episode of this title comes first (the ordinary next-episode path).
    func swipeEnded(_ channel: Channel) -> Bool {
        guard autoPlayNext, swipeActive(channel), nextEpisode(after: channel) == nil else { return false }
        stepSwipe(1)
        return true
    }

    /// Plays the post at `target` in the Telegram feed (the full-screen list panel's choice, or a step).
    func playTelegram(at target: Int) {
        guard let feed = telegramFeed, !feed.busy else { return }
        feed.busy = true
        Task { @MainActor in
            defer {
                feed.busy = false
                let pending = telegramPendingStep
                telegramPendingStep = 0
                if pending != 0 { playTelegram(at: feed.index + pending) }
            }
            let toast: @MainActor (String) -> Void = { [weak self] in self?.showToast($0) }
            if target < 0 { toast(L10n.text("This is the first video")); return }
            if target >= feed.posts.count { await feed.extend() }
            guard target < feed.posts.count else { toast(L10n.text("No more videos")); return }
            guard let next = TelegramSource.feedChannel(feed.posts[target], channel: feed.channel, host: feed.host) else {
                toast(L10n.text("This video can't play. Press Up or Down for another."))
                return
            }
            feed.index = target
            feed.queued = nil
            feed.playingPost = next.telegramPost
            playing = next
            toast(next.name)
        }
    }
    /// Plays the video at `target` in the Bilibili list (the full-screen list panel's choice, or a step).
    func playBilibili(at target: Int) {
        guard let feed = bilibiliFeed, !feed.busy else { return }
        feed.busy = true
        Task { @MainActor in
            defer {
                feed.busy = false
                let pending = bilibiliPendingStep
                bilibiliPendingStep = 0
                if pending != 0 { playBilibili(at: feed.index + pending) }
            }
            let toast: @MainActor (String) -> Void = { [weak self] in self?.showToast($0) }
            if target < 0 { toast(L10n.text("This is the first video")); return }
            if target >= feed.videos.count { await feed.extend() }
            guard target < feed.videos.count else { toast(L10n.text("No more videos")); return }
            let video = feed.videos[target]
            do {
                let next = BilibiliHome.Resume.applied(to: try await BilibiliHome.channel(bvid: video.id, title: video.name))
                feed.index = target
                feed.queued = nil
                feed.playingPart = next.bilibiliPart
                playing = next
                toast(next.name)
            } catch {
                toast(error.localizedDescription)
            }
        }
    }
    var playing: Channel? {
        // An episode of a listening source (audiobooks, radio, songs) plays in the music player instead (#289).
        didSet {
            // The 刷视频 queue belongs to the video it opened: anything else playing (or the
            // player closing) ends it, so a later detail-page play is never hijacked by it.
            if let feed = swipeFeed, playing?.historyContext?.id != feed.currentScope { swipeFeed = nil }
            if oldValue != playing { failoverToken = UUID(); episodeError = nil; episodeErrorFlag = nil }
            if let channel = playing, let queue = listeningQueue(for: channel) { playing = nil; listen(queue, from: channel) }
            // A live-list channel: remembered for the playlist's tile and the Live section (T425); anything else no-ops.
            if let channel = playing { rememberLiveLast(channel) }
        }
    }
    /// Changes whenever something else starts playing: an automatic source switch still under way checks it after each
    /// wait, and an old one never takes the player from what the viewer chose since.
    @ObservationIgnored var failoverToken = UUID()
    /// The title page's way to other sources of the video playing, while its episode plays.
    @ObservationIgnored var alternateHooks: AlternateHooks?
    /// A source switch the player asked for that is still resolving: a second failure report rides on it instead
    /// of starting a competing one. Cleared when the switch finishes, so a later failure fails over again; the
    /// chain stops only when every source for the episode has been tried (SourceFailoverRunner marks each failed).
    @ObservationIgnored private var playerFailoverActive = false
    /// The automatic source switch under way, so the viewer's own pick cancels it at once instead of racing it:
    /// left running, it could land after the pick was asked for and take the player from it.
    @ObservationIgnored private var playerFailoverTask: Task<Void, Never>?
    @ObservationIgnored private var playerFailoverID: UUID?
    func cancelPlayerFailover() {
        failoverToken = UUID()
        playerFailoverTask?.cancel(); playerFailoverTask = nil; playerFailoverID = nil; playerFailoverActive = false
    }

    /// The stream of `channel` never played on any of its lines: the same episode of the title's other sources, one
    /// after another, when its number is found there for sure. A switched-to source that also fails to play starts the search
    /// again, so one bad source after another is tried until one plays or none is left. False when nothing is tried
    /// (no other source, no hooks for this video); `failed` then gets the reason when the attempt finds nothing.
    func failoverFromPlayer(_ channel: Channel, failed: @escaping (String) -> Void) -> Bool {
        guard playing == channel, let context = channel.historyContext,
              let catalog = catalog(for: channel),
              let episode = catalog.video.episodes.first(where: { $0.id == context.episodeID }) else { return false }
        // The same source's other lines (flags) first: its next line's copy of this episode, found by number, before
        // any other source. A line that can't even resolve moves on to the next one the same way.
        if let line = nextLine(for: episode, of: catalog.video) {
            Diagnostics.shared.record(.warning, "catalog", "line failover: \(episode.flag) -> \(line.flag)")
            selectEpisode(line, from: channel) { [weak self] message in
                if self?.failoverFromPlayer(channel, failed: failed) != true { failed(message) }
            }
            return true
        }
        guard let hooks = alternateHooks, hooks.videoID == catalog.video.id else { return false }
        // A switch already finding another source covers this failure too.
        if playerFailoverActive { return true }
        playerFailoverActive = true
        let list = catalog.video.episodes.filter { $0.flag == episode.flag }
        // The source that failed is marked by its own candidate id: after a switch that is the stand-in, not the
        // source the page first chose (a stale mark would let the runner pick the dead stand-in again and loop).
        let currentID = SourceTitleMatch.candidateID(site: catalog.client.site, videoID: catalog.video.id)
        // Where the switch picks up: the failure's own position, not where the dead source started.
        PlaybackSession.current?.saveHistory()
        let position = PlaybackSession.current?.livePosition ?? channel.resumePosition
        let token = failoverToken
        let failoverID = UUID()
        playerFailoverID = failoverID
        playerFailoverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Only this switch clears the flag: a cancelled one's late exit must not clear its successor's, and a
            // successful one's must clear its own even though starting the stand-in changed the token.
            defer {
                if self.playerFailoverID == failoverID {
                    self.playerFailoverActive = false; self.playerFailoverTask = nil; self.playerFailoverID = nil
                }
            }
            let found = await SourceFailoverRunner.run(hooks: hooks, current: episode, currentID: currentID,
                                                       currentCount: list.filter { !SourceFailover.isExtra($0.name) }.count, token: token, store: self)
            guard self.failoverToken == token, self.playing == channel else { return }
            guard let found else { return failed(L10n.text("No other source could play this episode. Choose a source to try.")) }
            self.playing = self.catalogChannel(found.channel, video: found.detail, episode: found.episode, client: found.client,
                                               resumePosition: position)
            hooks.adopt?(found.sourceID)
            // The chain goes on from the stand-in: its own failure fails over too (the video id guard above).
            self.alternateHooks = hooks.with(videoID: found.detail.id)
        }
        return true
    }
    /// The viewer's own switch to the video's next line (double-click Right on Apple TV): the same episode on the next
    /// line that has it for sure (`SourceFailover.place`), wrapping round to the first. False when there is no other line.
    @discardableResult func switchToNextLine(from channel: Channel) -> Bool {
        guard playing == channel, let context = channel.historyContext, let catalog = catalog(for: channel),
              let playingEpisode = catalog.video.episodes.first(where: { $0.id == context.episodeID }) else { return false }
        // A switch still resolving doesn't swallow the next press: it cycles on from the line being resolved, and
        // `selectEpisode` cancels the earlier resolve. Waiting for it first read as the remote doing nothing.
        let episode = resolvingEpisode.flatMap { catalog.video.episodes.contains($0) ? $0 : nil } ?? playingEpisode
        var flags: [String] = []
        for other in catalog.video.episodes where !flags.contains(other.flag) { flags.append(other.flag) }
        guard let at = flags.firstIndex(of: episode.flag), flags.count > 1 else { return false }
        let current = catalog.video.episodes.filter { $0.flag == episode.flag }
        for step in 1..<flags.count {
            let flag = flags[(at + step) % flags.count]
            let list = catalog.video.episodes.filter { $0.flag == flag }
            guard let place = SourceFailover.place(current: episode.name, currentCount: current.filter { !SourceFailover.isExtra($0.name) }.count,
                                                   other: list.map(\.name)) else { continue }
            Diagnostics.shared.record(.info, "catalog", "line by remote: \(episode.flag) -> \(flag)")
            selectEpisode(list[place], from: channel)
            return true
        }
        return false
    }
    /// Lines (flags) of a video already tried for an episode by an automatic line switch, with when: a later,
    /// unrelated failure of the same episode starts over after a few minutes.
    @ObservationIgnored private var triedLines: [String: (flags: Set<String>, last: String, at: Date)] = [:]

    /// The episode on the video's next untried line that is the same episode as `episode`: its number must match for
    /// sure (`SourceFailover.place`), else that line is skipped. Nil when no other line has it.
    private func nextLine(for episode: Episode, of video: Video) -> Episode? {
        let key = "\(video.id)|\(episode.name)"
        // Only a failure of the line the last automatic switch chose continues the record: a line the viewer chose
        // again starts over.
        var tried = triedLines[key].flatMap { Date().timeIntervalSince($0.at) < 300 && $0.last == episode.flag ? $0.flags : nil } ?? []
        tried.insert(episode.flag)
        let current = video.episodes.filter { $0.flag == episode.flag }
        var flags: [String] = []
        for other in video.episodes where !flags.contains(other.flag) { flags.append(other.flag) }
        for flag in flags where !tried.contains(flag) {
            let list = video.episodes.filter { $0.flag == flag }
            guard let place = SourceFailover.place(current: episode.name, currentCount: current.filter { !SourceFailover.isExtra($0.name) }.count,
                                                   other: list.map(\.name)) else { continue }
            tried.insert(flag)
            triedLines[key] = (tried, flag, Date())
            return list[place]
        }
        triedLines[key] = (tried, episode.flag, Date())
        return nil
    }
    /// Set while a listening source's episode goes to the video player on purpose.
    @ObservationIgnored private var playsAsVideo = false
    /// The videos whose iPhone watch page is on screen (`PlaybackHistoryContext.id`): their episodes play at the top
    /// of the page instead of in the full-screen player.
    var watchPageScopes: Set<String> = []
    func playsInWatchPage(_ channel: Channel?) -> Bool {
        // R46: a picture opens full-screen in the image viewer, not inline at
        // the top of a watch page.
        if let channel, ImageSource.isImage(channel.url) { return false }
        guard let scope = channel?.historyContext?.id else { return false }
        return watchPageScopes.contains(scope)
    }
    /// The catalog search sheets on screen, the topmost last: a video picked in one plays in that sheet, so the
    /// sheet presents the player itself. The app's own cover is under the sheet, and a second presentation from
    /// there tears the sheet down (#1618).
    var catalogSearchSheets: [UUID] = []
    var playbackCatalog: PlaybackCatalog?
    /// The Cloud Files folder the playing file came from; its next file plays after it.
    var filesFolder: CloudFilesFolder?
    var resolvingEpisode: Episode?
    var episodeError: String?
    /// The line (线路) the failed episode was on: its error shows only while that line is the one shown (T492).
    var episodeErrorFlag: String?
    func episodeError(on flag: String) -> String? { episodeError.flatMap { episodeErrorFlag == nil || episodeErrorFlag == flag ? $0 : nil } }
    var autoPlayNext: Bool {
        didSet { if persistsChanges { defaults.set(autoPlayNext, forKey: "autoPlayNextEpisode") } }
    }
    private var episodeRequest = UUID()
    private var episodeTask: Task<Void, Never>?
    /// The next episode's stream, resolved while a short episode plays (#1021, #900): Next, the end of the episode and
    /// the queue start it without asking the source again, so the cover no longer waits on the source each time.
    @ObservationIgnored private var nextAhead: (episode: Episode, resolved: Channel, at: Date)?
    @ObservationIgnored private var nextAheadTask: (episode: Episode, task: Task<Void, Never>)?
    /// Signed links expire: one resolved longer ago than this is asked for again.
    static let nextAheadLifetime: TimeInterval = 5 * 60
    /// Episodes this long or shorter (short dramas, clips) have the next one resolved while they play. A longer one's
    /// is resolved 30 seconds before its end for the queue, as before.
    static let nextAheadLength: Double = 10 * 60
    var section: AppSection = .home
    #if os(tvOS)
    /// Search actions still open results when the Global Search tab is hidden.
    var opensHiddenSearch = false
    #endif
    /// The Mac sidebar folds away while a full-window reader is open, and comes back when it closes.
    /// macOS 26 floats the sidebar over the page, so it covered the left part of the page.
    var hidesSidebar = false
    /// Unlock additional sections once an enabled subscription has sources or live playlists.
    var extrasUnlocked: Bool {
        subscriptions.contains { $0.enabled && documents[$0.address].map { !$0.sites.isEmpty || !$0.lives.isEmpty } == true }
    }
    /// Sections kept out of the tab bar and sidebar. Music is built in like video: deleting every source or
    /// subscription no longer removes it.
    /// Plus the ones the viewer switched off in Settings > Manage Sections (or the iPhone and iPad's Edit Tab Bar). Settings stays.
    var hiddenSections: [AppSection] {
        SectionLayout.hiddenSections(UserDefaults.standard.string(forKey: SectionLayout.hiddenKey) ?? SectionLayout.defaultHidden)
    }
    /// The open profile's defaults: the main defaults for the main profile.
    private var defaults: UserDefaults
    /// The main defaults, which QA's switches are read from.
    private let baseDefaults: UserDefaults
    /// Where the open profile keeps its subscription copies; nil for the main profile's usual place.
    private var profileFolder: URL?
    private let http = HTTPClient()
    /// Rebuilt source rows are expensive (every source is classified and copied) and Watch Now reads
    /// them many times while drawing one frame. The stamp is the inputs, so a later frame reuses the row.
    /// Not observed: views fill these while drawing, and a write would draw every reader again.
    @ObservationIgnored private var siteListStamp = ""
    @ObservationIgnored private var cloudDrivesObserver: NSObjectProtocol?
    private(set) var lxSources = LXSourceLibrary.shared.sources
    @ObservationIgnored private var lxSourcesObserver: NSObjectProtocol?
    @ObservationIgnored private var automaticCache: [Site]?
    @ObservationIgnored private var orderedCache: [Site]?
    @ObservationIgnored private var recommendationCache: [Site]?
    @ObservationIgnored private var groupsCache: [Bool: [SourceGroup]] = [:]
    /// What the cached rows were built from: the merged subscription, which subscriptions are on, and the viewer's pins, hides, and order.
    private func currentSiteListStamp() -> String {
        let imported = subscription?.importedAt.timeIntervalSince1970 ?? 0
        let entries = subscriptions.map { "\($0.address)=\($0.enabled)" }.joined(separator: "\n")
        return "\(subscription?.origin.absoluteString ?? "")|\(imported)|\(subscription?.sites.count ?? 0)|\(entries)|\(pinnedSources.revision)|\(hiddenSources.revision)|\(sourceOrder.revision)"
    }
    private var persistsChanges: Bool { !Self.isolated(baseDefaults) }
    /// QA's `-qaIsolatedData` runs, which save nothing of the library.
    private static func isolated(_ defaults: UserDefaults) -> Bool {
        #if DEBUG
        return defaults.bool(forKey: "qaIsolatedData")
        #else
        return false
        #endif
    }
    /// Where a profile's library lives: the main defaults and the shared history for the main profile (QA's isolated
    /// data keeps the player's apart), the profile's own suite and folder for the others.
    private static func library(for profile: Profile, base: UserDefaults)
        -> (defaults: UserDefaults, playback: UserDefaults, history: PlaybackHistory, folder: URL?) {
        if !profile.isMain, let folder = Profiles.shared.folder(for: profile) {
            let defaults = Profiles.shared.defaults(for: profile)
            return (defaults, defaults, PlaybackHistory(file: folder.appending(path: "playback-history-v1.json"), defaults: defaults), folder)
        }
        if isolated(base) {
            let player = UserDefaults(suiteName: "com.tvbox.yingxia.qa.player") ?? base
            return (base, player, PlaybackHistory(file: URL.cachesDirectory.appending(path: "qa-player-history.json"), defaults: player), nil)
        }
        return (base, base, .shared, nil)
    }
    init(defaults: UserDefaults = .standard) {
        #if os(macOS)
        if defaults === UserDefaults.standard { Self.adoptPreviousBundleDefaults(defaults) }
        #endif
        baseDefaults = defaults
        // Tests and QA's isolated data stay in the main profile.
        let profile = defaults === UserDefaults.standard && !Self.isolated(defaults) ? Profiles.shared.current : Profile.main
        self.profile = profile
        let library = Self.library(for: profile, base: defaults)
        self.defaults = library.defaults
        playbackDefaults = library.playback
        playbackHistory = library.history
        profileFolder = library.folder
        pinnedSources = PinnedSources(defaults: library.playback)
        hiddenSources = HiddenSources(defaults: library.playback)
        landscapePosterSources = LandscapePosterSources(defaults: library.playback)
        swipeVideoSources = SwipeVideoSources(defaults: library.playback)
        liveSiteClassification = LiveSiteClassification(defaults: library.playback)
        #if os(macOS) || os(iOS)
        WebSniff.install(WKWebSniffer())
        #endif
        sourceOrder = SourceOrder(defaults: library.playback)
        cloudSync = defaults === UserDefaults.standard && !Self.isolated(defaults) ? CloudSync() : nil
        favorites = Favorites(defaults: library.defaults)
        playlists = MusicPlaylists(defaults: library.defaults)
        followedShows = FollowedShows(defaults: library.defaults)
        autoPlayNext = library.defaults.object(forKey: "autoPlayNextEpisode") == nil || library.defaults.bool(forKey: "autoPlayNextEpisode")
        subscriptionAddress = ""
        loadSubscriptions(resetting: false)
        // Signing in to a drive or adding a server adds its source; signing out or removing one takes it away.
        cloudDrivesObserver = NotificationCenter.default.addObserver(forName: CloudFiles.drivesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshCloudFilesSources() }
        }
        lxSourcesObserver = NotificationCenter.default.addObserver(forName: LXSourceLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lxSources = LXSourceLibrary.shared.sources }
        }
        searchModel.order = sourceOrder
        DownloadLibrary.shared.useProfile(profile.id)
        MediaCache.shared.useProfile(profile.id)
        DownloadLibrary.shared.resolver = { [weak self] item in
            guard let self else { throw CancellationError() }
            return try await self.resolveDownload(item)
        }
        bindMusicLibrary()
        // Songs that were downloading when the app quit carry on.
        MusicDownloadLibrary.shared.wake()
        setUpListening()
        if profile.isMain { setUpCloudSync() } else { cloudSync?.isSuspended = true }
    }
    /// Reads the open profile's subscription list and the saved copy of each, then merges them.
    private func loadSubscriptions(resetting: Bool) {
        let saved = defaults.data(forKey: "subscriptions").flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) }
        var entries = saved ?? [], copies: [String: Subscription] = [:]
        // Many subscriptions: decode their cached copies in parallel instead of one by
        // one on the main thread at launch (the cache load the viewer waited on).
        let files = entries.map { file(for: $0) }
        let decoded = UnsafeMutableBufferPointer<Subscription?>.allocate(capacity: entries.count)
        decoded.initialize(repeating: nil)
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            if let data = try? Data(contentsOf: files[index]),
               let value = try? JSONDecoder().decode(Subscription.self, from: data) {
                decoded[index] = value.withTelegramDisplayNames().deduplicatingTelegramChannels()
            }
        }
        for (index, entry) in entries.enumerated() { if let value = decoded[index] { copies[entry.address] = value } }
        decoded.deinitialize(); decoded.deallocate()
        // Builds before several subscriptions kept one, in subscription.json, and before that in defaults.
        let legacyAddress = saved == nil && profile.isMain ? defaults.string(forKey: "subscriptionAddress") : nil
        let legacy = legacyAddress == nil ? nil : (try? Data(contentsOf: Self.legacyFile)) ?? defaults.data(forKey: "subscription")
        if let legacyAddress {
            entries = [SubscriptionEntry(address: legacyAddress)]
            copies[legacyAddress] = legacy.flatMap { try? JSONDecoder().decode(Subscription.self, from: $0) }?
                .withTelegramDisplayNames().deduplicatingTelegramChannels()
        }
        subscriptions = entries
        documents = copies
        // A live/on-demand move made before a subscription loaded lands on its sources now (R29).
        for entry in entries {
            if let document = copies[entry.address] {
                liveSiteClassification.applyEntryOverride(address: entry.address, document: document)
            }
        }
        subscriptionErrors = [:]
        if persistsChanges, let legacyAddress {
            if let legacy, copies[legacyAddress] != nil { try? Self.save(legacy, to: file(for: entries[0])) }
            saveSubscriptionList()
            try? FileManager.default.removeItem(at: Self.legacyFile)
            defaults.removeObject(forKey: "subscription")
        }
        rebuildSubscription(resetting: resetting)
    }
    // MARK: Profiles (#1456)

    /// Whether another profile can open now: not while a subscription loads into this one, nor in tests or QA's
    /// isolated data.
    var switchesProfiles: Bool { !importing && baseDefaults === UserDefaults.standard && !Self.isolated(baseDefaults) }

    /// The open profile's own recently played songs and resume point; the main profile keeps the file it always had.
    private func bindMusicLibrary() {
        guard !Self.isolated(baseDefaults) else { return }
        music.library.use(file: profileFolder.map { $0.appending(path: "music-library.json") } ?? MusicLibrary.mainFile)
    }

    /// Copies one subscription of the open profile into another profile (the original stays).
    func copySubscription(_ entry: SubscriptionEntry, to target: Profile) -> Bool {
        Profiles.shared.copySubscription(entry, from: profile, to: target)
    }

    /// Opens another profile's library in place of this one. What plays stops first, so its place is saved to the
    /// profile it belongs to; RootView is rebuilt for the new profile, so no page of the last one stays on screen.
    func openProfile(_ target: Profile, forced: Bool = false) {
        guard target.id != profile.id, forced || switchesProfiles else { return }
        music.stop()
        #if os(iOS)
        // A video floating in Picture in Picture plays on after its player screen closes (#1719). End it with the
        // rest of the leaving profile's session: left afloat, its window shows the old profile's video over the new
        // profile, and its return button reopens the video here, recording it into this profile's history.
        FloatingPlayback.shared.end()
        #endif
        playing = nil
        cancelEpisodeSelection(); cancelResume()
        nextAheadTask?.task.cancel(); nextAheadTask = nil; nextAhead = nil
        playbackCatalog = nil; filesFolder = nil; watchPageScopes = []; episodeError = nil; episodeErrorFlag = nil
        // The main profile's last changes go up before iCloud stops listening to it.
        if profile.isMain { cloudSync?.flushPending() }
        let leavingProfileID = profile.id
        Profiles.shared.select(target)
        profile = Profiles.shared.current
        // Video cache hard isolation (R101): the leaving account's downloads pause and its read-ahead
        // empties; only the new account's cached videos, covers and lists answer from here.
        StreamDiskCache.clearReadAhead(profileID: leavingProfileID)
        DownloadLibrary.shared.useProfile(profile.id)
        MediaCache.shared.useProfile(profile.id)
        let library = Self.library(for: profile, base: baseDefaults)
        defaults = library.defaults
        playbackDefaults = library.playback
        playbackHistory = library.history
        profileFolder = library.folder
        bindMusicLibrary()
        pinnedSources = PinnedSources(defaults: library.playback)
        hiddenSources = HiddenSources(defaults: library.playback)
        landscapePosterSources = LandscapePosterSources(defaults: library.playback)
        swipeVideoSources = SwipeVideoSources(defaults: library.playback)
        liveSiteClassification = LiveSiteClassification(defaults: library.playback)
        sourceOrder = SourceOrder(defaults: library.playback)
        favorites = Favorites(defaults: library.defaults)
        playlists = MusicPlaylists(defaults: library.defaults)
        followedShows = FollowedShows(defaults: library.defaults)
        searchModel.order = sourceOrder
        autoPlayNext = library.defaults.object(forKey: "autoPlayNextEpisode") == nil || library.defaults.bool(forKey: "autoPlayNextEpisode")
        subscriptionAddress = ""; subscriptionName = ""; error = nil; notice = nil; importError = nil
        // The new lists' revisions can match the old ones', so the cached rows go by hand.
        rememberSiteLists("")
        loadSubscriptions(resetting: true)
        section = .home
        if profile.isMain { setUpCloudSync() }
        cloudSync?.isSuspended = !profile.isMain
        Diagnostics.shared.record(.info, "profile", "opened \(profile.isMain ? "main" : "other") profile")
        Task { await restoreSubscription() }
    }

    /// Picks up a new name for the open profile.
    func profileRenamed() {
        if let renamed = Profiles.shared.all.first(where: { $0.id == profile.id }), renamed != profile { profile = renamed }
    }

    /// Removes the app's copy of an imported file, unless another profile lists it too.
    private func removeImportedFile(_ address: String) {
        guard ImportedFiles.isImported(address), !Profiles.shared.lists(address, besides: profile) else { return }
        ImportedFiles.remove(address)
    }

    // MARK: Listening sources (#289)

    /// The music player's queue for an episode of a listening source: the episodes of its line, from it on. Nil for
    /// other sources, for one whose streams turned out to be videos, and when the episode's details aren't at hand.
    private func listeningQueue(for channel: Channel) -> MusicQueue? {
        guard !playsAsVideo, let context = channel.historyContext, let catalog = catalog(for: channel),
              let episode = context.episode(in: catalog.video.episodes) else { return nil }
        // A listening source by name, or a music title from any source (a Telegram music
        // channel's album): the latter is recognized per post, so a source verdict about
        // its videos never blocks its songs.
        let music = AudioSources.isMusic(video: catalog.video, episode: episode)
        guard music || (AudioSources.isCandidate(catalog.client.site)
              && !AudioSourceVerdicts(defaults: playbackDefaults).showsVideo(context)) else { return nil }
        return AudioSources.queue(video: catalog.video, from: episode, site: catalog.client.site, origin: catalog.client.origin)
    }

    /// Plays the queue from the channel's stream, where this chapter stopped last time.
    private func listen(_ queue: MusicQueue, from channel: Channel) {
        var position = channel.resumePosition
        if position == nil, let context = channel.historyContext,
           let saved = playbackHistory.entries.first(where: { $0.id == context.id }),
           saved.context.episodeID == context.episodeID, saved.context.episodeFlag == context.episodeFlag, saved.resumePosition > 1 {
            position = saved.resumePosition
        }
        Diagnostics.shared.record(.info, "music", "listening source \(channel.historyContext?.sourceKey ?? "-") queue=\(queue.tracks.count)")
        music.play(queue, at: position, stream: channel)
        #if os(iOS)
        // Opened as a video opens its player (Apple TV's `play` does the same). The page the chapter was chosen on
        // has no music strip: the iPhone watch page hides the tab bar that holds it, and an iPad shows it only on
        // Music's pages, so the song played with its controls only in Control Center (#570).
        music.presentsPlayer = true
        #endif
    }

    /// The music player gets a source's streams from here, saves where a book is in the playback history, and hands
    /// an episode with a picture, or one it can't play, to the video player.
    private func setUpListening() {
        // A book's intro and outro times are the profile's, as a series' are (#1486).
        music.skipDefaults = { [weak self] in self?.playbackDefaults ?? .standard }
        music.resolveSource = { [weak self] source in
            guard let self else { throw CancellationError() }
            return try await self.resolveListening(source)
        }
        music.recordSource = { [weak self] source, position, duration in
            self?.playbackHistory.record(source.context, position: position, duration: duration)
        }
        music.handOffSource = { [weak self] stream, position, picture, covered in
            guard let self, let context = stream.historyContext else { return }
            if picture { AudioSourceVerdicts(defaults: self.playbackDefaults).recordVideo(context) }
            let channel = Channel(name: stream.name, group: stream.group, url: stream.url, logo: stream.logo, headers: stream.headers,
                                  skipScope: stream.skipScope, historyContext: context, resumePosition: position > 1 ? position : nil,
                                  subtitles: stream.subtitles)
            Task { @MainActor [weak self] in
                // The video player can't open while Now Playing is still closing (as PlayOn waits for the player).
                if covered { try? await Task.sleep(for: .milliseconds(700)) }
                guard let self, self.playing == nil else { return }
                self.playsAsVideo = true
                self.playing = channel
                self.playsAsVideo = false
            }
        }
    }

    /// A chapter's stream from its source, as Continue Watching gets an episode's.
    private func resolveListening(_ source: MusicSourceEpisode) async throws -> Channel {
        let context = source.context
        guard let client = historyClient(PlaybackHistoryEntry(context: context, position: 0, duration: 0, updatedAt: Date())) else {
            throw TVError.unsupported(L10n.text("This history source is no longer in the current subscription. Restore that subscription to continue."))
        }
        let resolved = try await client.playback(source.episode)
        return Channel(name: "\(context.videoName) · \(context.episodeName)", group: resolved.group, url: resolved.url, logo: resolved.logo,
                       headers: resolved.headers, skipScope: context.id, historyContext: context, subtitles: resolved.subtitles)
    }

    /// Reopen the download’s source with its subscription settings for both episode lists and refreshed media links.
    func downloadClient(for item: DownloadItem) throws -> CatalogClient {
        let config = subscription
        guard let site = config?.sites.first(where: { $0.key == item.source.siteKey })
                ?? CloudSources.current?.sites.first(where: { $0.key == item.source.siteKey }) else {
            throw TVError.unsupported(L10n.text("%@ is no longer in your subscription, so caching can't continue.", item.source.siteName))
        }
        let base = CatalogClient(site: site, origin: config?.origin ?? URL(string: "https://example.invalid/")!, jarURL: config?.spiderURL)
        return config.map { base.applying($0) } ?? base
    }

    private func resolveDownload(_ item: DownloadItem) async throws -> Channel {
        let client = try downloadClient(for: item)
        let plan = try await client.preparePlayback(item.source.episode, forDownload: true)
        let channel = try await client.resolvePlayback(plan, choice: plan.choices[0])
        // A cloud-drive file downloads straight from its CDN, as it plays: through the plugin's
        // proxy every part costs the embedded runtime download threads and interpreted TLS.
        // A file of a drive in Cloud Files downloads from the address its stream reads.
        if channel.url.scheme == CloudStreams.scheme, let media = await CloudStreams.source(for: channel.url) {
            CloudStreams.stop(channel.url)
            return Channel(name: channel.name, group: channel.group, url: media.url, headers: media.headers)
        }
        // A drive's HLS copy downloads with the headers its CDN wants.
        if let headers = CloudStreams.playlistHeaders(for: channel.url) {
            CloudStreams.stop(channel.url)
            return Channel(name: channel.name, group: channel.group, url: channel.url, headers: channel.headers.merging(headers) { $1 })
        }
        let address = try await EmbeddedJarHost.shared.recoverProxy(channel.url)
        if let media = await EmbeddedJarHost.shared.directMedia(address) {
            Diagnostics.shared.record(.info, "download", "cloud direct host=\(media.url.host() ?? "-") length=\(media.length)")
            return Channel(name: channel.name, group: channel.group, url: media.url, headers: media.headers)
        }
        return address == channel.url ? channel : Channel(name: channel.name, group: channel.group, url: address, headers: channel.headers)
    }
    /// Large subscriptions run to megabytes, past the defaults size limit that aborts tvOS apps,
    /// so each parsed subscription lives in a file. tvOS only offers Caches, which the system may purge;
    /// `restoreSubscription()` refetches what is gone from the saved addresses.
    private static var subscriptionDirectory: URL {
        #if os(tvOS)
        return URL.cachesDirectory
        #else
        return URL.applicationSupportDirectory
        #endif
    }
    private static var legacyFile: URL { subscriptionDirectory.appending(path: "subscription.json") }
    private func file(for entry: SubscriptionEntry) -> URL {
        (profileFolder ?? Self.subscriptionDirectory).appending(path: "subscriptions").appending(path: entry.cacheName)
    }
    private nonisolated static func save(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }
    /// Lets sources on a shared spider borrow classes from the subscription's other plugin archives.
    private static func registerPlugins(_ subscription: Subscription) {
        let archives = subscription.pluginArchives
        Task { await PluginLocator.shared.use(archives) }
    }
    /// Refetches enabled subscriptions whose cached copy is gone.
    func restoreSubscription() async {
        let missing = subscriptions.filter { $0.enabled && documents[$0.address] == nil }
        guard !missing.isEmpty, !importing else { return }
        importing = true
        defer { importing = false }
        await fetch(missing)
    }
    /// Adds the typed address, or refreshes it when it is already in the list. A directory (多仓)
    /// adds every subscription it lists, switched off, for the viewer to choose from.
    /// `address` is one typed in Settings, or one a link or a file handed over; `name` labels it the way a
    /// typed name does, and stays empty for a file.
    func importSubscription(address: String? = nil, name: String? = nil) async {
        guard !importing else { return }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        var typed = (address ?? subscriptionAddress).trimmingCharacters(in: .whitespacesAndNewlines)
        // Several public Telegram channels at once (T540): ids or t.me addresses split by commas, spaces or lines.
        if let names = TelegramSource.channels(typed: typed) {
            if names.count == 1 { typed = "https://t.me/" + names[0] }
            else {
                var added = 0, skipped = 0
                for name in names {
                    // Already here under any spelling — its own entry, or a channel an
                    // enabled configuration already lists — is not added a second time.
                    let identity = name.lowercased()
                    let known = subscriptions.contains { TelegramSource.identity(ofAddress: $0.address) == identity }
                        || subscriptions.filter(\.enabled).contains { entry in
                            documents[entry.address]?.sites.contains {
                                TelegramSource.identity(of: $0) == TelegramSource.keyPrefix + identity
                            } == true
                        }
                    if known { skipped += 1; continue }
                    guard let url = URL(string: "https://t.me/" + name) else { continue }
                    let entry = SubscriptionEntry(address: url.absoluteString, name: "")
                    subscriptions.append(entry)
                    keep(TelegramSource.subscription(name, origin: url), for: entry)
                    added += 1
                }
                notice = skipped == 0 ? L10n.text("Added %lld Telegram channels.", added)
                    : L10n.text("Added %lld Telegram channels; %lld already there.", added, skipped)
                if address == nil { subscriptionAddress = ""; subscriptionName = "" }
                saveSubscriptionList()
                rebuildSubscription()
                return
            }
        }
        // One channel that is already here under another spelling (`@Foo` after
        // `https://t.me/foo/`) keeps its first entry, place and name: it is switched
        // back on, never added again beside itself. A channel an enabled
        // configuration already lists likewise needs no entry of its own.
        if let identity = TelegramSource.identity(ofAddress: typed) {
            let shown = "@" + (TelegramSource.channelName(typed) ?? identity)
            if let index = subscriptions.firstIndex(where: { TelegramSource.identity(ofAddress: $0.address) == identity }) {
                subscriptions[index].enabled = true
                if documents[subscriptions[index].address] == nil,
                   let url = URL(string: subscriptions[index].address),
                   let channel = TelegramSource.channelName(subscriptions[index].address) {
                    keep(TelegramSource.subscription(channel, origin: url), for: subscriptions[index])
                }
                notice = L10n.text("“%@” is already added.", shown)
                if address == nil { subscriptionAddress = ""; subscriptionName = "" }
                saveSubscriptionList()
                rebuildSubscription()
                return
            }
            let listed = subscriptions.filter(\.enabled).contains { entry in
                documents[entry.address]?.sites.contains {
                    TelegramSource.identity(of: $0) == TelegramSource.keyPrefix + identity
                } == true
            }
            if listed {
                notice = L10n.text("“%@” is already added.", shown)
                if address == nil { subscriptionAddress = ""; subscriptionName = "" }
                return
            }
        }
        do {
            // R52: xtream:// / stalker:// addresses (the add form builds them)
            // are not web addresses; everything else resolves as before.
            let url: URL
            if let iptv = URL(string: typed).flatMap(IPTVSource.parse) {
                url = iptv.address
            } else {
                url = try WebAddress.resolve(typed: typed)
            }
            switch try await http.subscriptionImport(url, fresh: true) {
            case .subscription(let value):
                let title = (address == nil ? subscriptionName : (name ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
                let entry = SubscriptionEntry(address: url.absoluteString, name: title)
                if let index = subscriptions.firstIndex(where: { $0.address == entry.address }) {
                    subscriptions[index].enabled = true
                    if !title.isEmpty { subscriptions[index].name = title }
                } else { subscriptions.append(entry) }
                keep(value, for: entry)
                if persistsChanges { defaults.set(url.absoluteString, forKey: "subscriptionAddress") }
                notice = L10n.text("Imported sources: %lld · Live playlists: %lld", value.sites.count, value.lives.count)
            case .directory(let entries):
                let added = entries.filter { entry in
                    !subscriptions.contains { $0.address == entry.address }
                        && !(TelegramSource.identity(ofAddress: entry.address).map { channel in
                            subscriptions.contains { TelegramSource.identity(ofAddress: $0.address) == channel }
                        } ?? false)
                }
                subscriptions += added
                notice = L10n.text("This address lists %lld subscriptions. They were added switched off; turn on the ones you want.", added.count)
            case .lxMusicSource(let script):
                // An LX Music source plays music, so it joins Music's own sources (#1177). A file's copy has no address
                // to fetch it again from.
                let added = Set(LXSourceLibrary.shared.sources.map(\.id))
                let source = try await LXSourceLibrary.shared.add(script: script, origin: ImportedFiles.isImported(url.absoluteString) ? nil : url)
                notice = added.contains(source.id) ? L10n.text("“%@” is already added.", source.info.name)
                    : L10n.text("Added the LX Music source “%@”. Music plays songs through it; manage it in Music Settings › LX Music Sources.", source.info.name)
            case .alist(let servers):
                // AList servers are browsed in Cloud Files, not merged as sources.
                let saved = try AListServers.add(servers)
                notice = saved.count == 1 ? L10n.text("Added the AList server %@. Browse it in Cloud Files.", saved[0].name)
                    : L10n.text("Added %lld AList servers. Browse them in Cloud Files.", saved.count)
            }
            if address == nil { subscriptionAddress = ""; subscriptionName = "" }
            saveSubscriptionList()
            rebuildSubscription()
        } catch {
            Diagnostics.shared.failure("subscription", "import host=\((try? WebAddress.resolve(typed: typed))?.host() ?? "-")", error)
            importError = L10n.text("Import failed: %@", error.localizedDescription)
        }
    }
    /// Adds a subscription, or one spider script, from a file the viewer picked. The file is copied
    /// into the app (see `ImportedFiles`) and then added like an address.
    func importSubscriptionFile(_ file: URL) async {
        let scoped = file.startAccessingSecurityScopedResource()
        let copied = Result { try ImportedFiles.add(file) }
        if scoped { file.stopAccessingSecurityScopedResource() }
        guard case .success(let url) = copied else {
            if case .failure(let error) = copied {
                Diagnostics.shared.failure("subscription", "import file ext=\(file.pathExtension)", error)
                importError = L10n.text("Import failed: %@", error.localizedDescription)
            }
            return
        }
        let address = url.absoluteString, known = subscriptions.contains { $0.address == address }
        await importSubscription(address: address)
        // A file that added no subscription of its own leaves no copy behind.
        if !known, !subscriptions.contains(where: { $0.address == address }) { removeImportedFile(address) }
    }
    /// Fetches every enabled subscription again; one that fails keeps its last good copy.
    func refreshSubscriptions() async {
        guard !importing else { return }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        await fetch(subscriptions.filter(\.enabled))
        let failed = subscriptions.filter { $0.enabled && subscriptionErrors[$0.address] != nil && !ImportedFiles.isMissing($0.address) }.count
        if failed > 0 { notice = L10n.text("%lld subscriptions could not be refreshed; their last copies stay in use.", failed) }
    }
    /// Fetches this one subscription again, from its page; if it fails its last good copy stays and the page says why.
    func refreshSubscription(_ entry: SubscriptionEntry) async {
        guard !importing, subscriptions.contains(where: { $0.address == entry.address }) else { return }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        await fetch([entry])
        #if DEBUG
        // QA only: tells the QA server what the page holds after a refresh, so a UI test can read it.
        if let address = UserDefaults.standard.string(forKey: "qaSubscription"), var parts = URLComponents(string: address) {
            parts.path = "/qa-report"
            parts.queryItems = [URLQueryItem(name: "text", value: "refresh done: sites=\(documents[entry.address]?.sites.count ?? -1) error=\(subscriptionErrors[entry.address] ?? "-") listed=\(subscriptions.contains { $0.address == entry.address })")]
            if let url = parts.url { Task.detached { _ = try? await URLSession.shared.data(from: url) } }
        }
        #endif
    }
    func setSubscription(_ entry: SubscriptionEntry, enabled: Bool) async {
        guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }) else { return }
        subscriptions[index].enabled = enabled
        saveSubscriptionList()
        if enabled, documents[entry.address] == nil { await restoreSubscription() } else { rebuildSubscription() }
    }
    /// Names a subscription in Settings and Sources; an empty name shows where it lives again.
    func renameSubscription(_ entry: SubscriptionEntry, to name: String) {
        guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }), subscriptions[index].name != name else { return }
        subscriptions[index].name = name
        saveSubscriptionList()
    }
    /// Points a subscription at another address: a mirror, or where it moved (#982). The new address must answer with a
    /// subscription. The entry keeps its name, place and switch, and what was saved against its sources (pins, hides,
    /// the source order, source health, Continue Watching, favorites, intro and outro times) follows it. Nil when it
    /// worked, else why not; nothing changes then.
    func changeSubscriptionAddress(_ entry: SubscriptionEntry, to typed: String) async -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != entry.address, !importing else { return nil }
        importing = true
        defer { importing = false }
        let url: URL, value: Subscription
        do {
            // R68: an Xtream/Stalker account address (Edit Source) reads as
            // the account, exactly as importing one does.
            if let iptv = URL(string: text).flatMap(IPTVSource.parse) {
                url = iptv.address
            } else {
                url = try WebAddress.resolve(typed: text)
            }
            guard url.absoluteString != entry.address else { return nil }
            guard !subscriptions.contains(where: { $0.address == url.absoluteString }) else {
                return L10n.text("Another subscription already uses this address.")
            }
            guard case .subscription(let fetched) = try await http.subscriptionImport(url, fresh: true) else {
                return L10n.text("This address doesn't hold a subscription. Add it as a new one instead.")
            }
            value = fetched
        } catch {
            Diagnostics.shared.failure("subscription", "change address host=\((try? WebAddress.resolve(typed: text))?.host() ?? "-")", error)
            return L10n.text("Couldn't load this address: %@", error.localizedDescription)
        }
        // The list may have changed while the address loaded.
        guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }) else { return nil }
        guard !subscriptions.contains(where: { $0.address == url.absoluteString }) else {
            return L10n.text("Another subscription already uses this address.")
        }
        let old = documents[entry.address]?.origin ?? URL(string: entry.address)
        var moved = subscriptions[index]
        moved.address = url.absoluteString
        subscriptions[index] = moved
        documents[entry.address] = nil; subscriptionErrors[entry.address] = nil
        if persistsChanges { try? FileManager.default.removeItem(at: file(for: entry)) }
        keep(value, for: moved)
        // Another subscription answering from the same place keeps what was saved there.
        if let old, old.absoluteString != value.origin.absoluteString,
           !documents.values.contains(where: { $0.origin.absoluteString == old.absoluteString }) {
            moveSavedState(from: old, to: value.origin)
        }
        saveSubscriptionList()
        rebuildSubscription()
        return nil
    }
    private func moveSavedState(from old: URL, to new: URL) {
        pinnedSources.moveOrigin(from: old, to: new)
        hiddenSources.moveOrigin(from: old, to: new)
        landscapePosterSources.moveOrigin(from: old, to: new)
        swipeVideoSources.moveOrigin(from: old, to: new)
        liveSiteClassification.moveOrigin(from: old, to: new)
        sourceOrder.moveOrigin(from: old, to: new)
        SourceHealth.shared.moveOrigin(from: old, to: new)
        playbackHistory.moveOrigin(from: old, to: new)
        favorites.moveOrigin(from: old, to: new)
        EpisodeSkipSettings.moveOrigin(from: old, to: new, defaults: playbackDefaults)
    }
    func removeSubscription(_ entry: SubscriptionEntry) { removeSubscriptions([entry.address]) }
    /// Removes several subscriptions and their saved copies, then merges what is left once.
    func removeSubscriptions(_ addresses: Set<String>) {
        let removed = subscriptions.filter { addresses.contains($0.address) }
        guard !removed.isEmpty else { return }
        subscriptions.removeAll { addresses.contains($0.address) }
        for entry in removed {
            documents[entry.address] = nil; subscriptionErrors[entry.address] = nil
            if persistsChanges { try? FileManager.default.removeItem(at: file(for: entry)); removeImportedFile(entry.address) }
        }
        saveSubscriptionList()
        rebuildSubscription()
    }
    /// Moves subscriptions to another place, as a drag in Arrange Subscriptions does (#1184).
    func moveSubscriptions(fromOffsets source: IndexSet, toOffset destination: Int) {
        let before = subscriptions.map(\.address)
        subscriptions.move(fromOffsets: source, toOffset: destination)
        guard subscriptions.map(\.address) != before else { return }
        saveSubscriptionList()
        rebuildSubscription()
    }
    /// Moves a subscription to the top or the bottom of the list.
    func moveSubscription(_ entry: SubscriptionEntry, toTop: Bool) {
        guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }) else { return }
        moveSubscriptions(fromOffsets: IndexSet(integer: index), toOffset: toTop ? 0 : subscriptions.count)
    }
    /// Moves a subscription one place up (-1) or down (1); earlier subscriptions win duplicate sources.
    func moveSubscription(_ entry: SubscriptionEntry, by offset: Int) {
        guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }),
              subscriptions.indices.contains(index + offset) else { return }
        subscriptions.swapAt(index, index + offset)
        saveSubscriptionList()
        rebuildSubscription()
    }
    func moveSourceGroup(_ address: String, onto target: String, includeHidden: Bool) {
        let shown = sourceGroups(includeHidden: includeHidden).compactMap { group -> String? in
            guard case .subscription(let value) = group.kind else { return nil }
            return value
        }
        let next = SubscriptionOrder.moving(address, onto: target, in: shown)
        guard next != shown else { return }
        subscriptions = SubscriptionOrder.applying(displayed: next, to: subscriptions)
        saveSubscriptionList()
        rebuildSubscription()
    }

    /// Fetches subscriptions side by side, keeps what arrives, and shows the merged result. A
    /// subscription that turns out to be a directory is replaced by the ones it lists, switched off.
    private func fetch(_ entries: [SubscriptionEntry]) async {
        // A file added on another device has no copy here to read. Its row says so; it is not fetched, counted or
        // reported as a failed refresh (#842).
        let entries = entries.filter { entry in
            guard ImportedFiles.isMissing(entry.address) else { return true }
            subscriptionErrors[entry.address] = ImportedFiles.missingMessage
            return false
        }
        let http = http
        let results = await withTaskGroup(of: (SubscriptionEntry, Result<SubscriptionImport, any Error>).self) { group in
            for entry in entries {
                group.addTask {
                    do { return (entry, .success(try await http.subscriptionImport(WebAddress.resolve(entry.address)))) }
                    catch { return (entry, .failure(error)) }
                }
            }
            var all: [(SubscriptionEntry, Result<SubscriptionImport, any Error>)] = []
            for await result in group { all.append(result) }
            return all
        }
        for (entry, result) in results {
            switch result {
            case .success(.subscription(let value)): keep(value, for: entry)
            case .success(.directory(let listed)):
                guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }) else { continue }
                let known = Set(subscriptions.map(\.address))
                subscriptions.replaceSubrange(index...index, with: listed.filter { !known.contains($0.address) })
            case .success(.alist):
                subscriptionErrors[entry.address] = L10n.text("This address is now an AList server. Add it again to browse it in Cloud Files.")
            case .success(.lxMusicSource):
                subscriptionErrors[entry.address] = L10n.text("This address is now an LX Music source. Add it again to play music through it.")
            case .failure(let error):
                Diagnostics.shared.failure("subscription", "refresh host=\(URL(string: entry.address)?.host() ?? "-")", error)
                subscriptionErrors[entry.address] = error.localizedDescription
            }
        }
        saveSubscriptionList()
        rebuildSubscription()
    }
    private func keep(_ value: Subscription, for entry: SubscriptionEntry) {
        let value = value.withTelegramDisplayNames().deduplicatingTelegramChannels()
        documents[entry.address] = value
        liveSiteClassification.applyEntryOverride(address: entry.address, document: value)
        subscriptionErrors[entry.address] = nil
        if persistsChanges {
            let target = file(for: entry)
            Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(value) { try? Self.save(data, to: target) }
            }
        }
    }
    private func saveSubscriptionList() {
        guard persistsChanges else { return }
        defaults.set(try? JSONEncoder().encode(subscriptions), forKey: "subscriptions")
        cloudSync?.changed("subscriptions")
        cloudSync?.changed("importedFiles")
    }

    /// A backup of every subscription and the saved sign-ins, as one file both platforms read (#T592).
    /// The file holds cookies and passwords; the screens that make and take it say so, and none of it is logged.
    func makeSubscriptionBackup() -> SubscriptionBackup {
        var backup = SubscriptionBackup()
        #if os(tvOS)
        backup.platform = "tvos"
        #else
        backup.platform = "ios"
        #endif
        backup.subscriptions = subscriptions.enumerated().map {
            SubscriptionBackup.Entry(address: $0.element.address, name: $0.element.name, enabled: $0.element.enabled, rank: $0.offset)
        }
        // The restore side's POST caps at MusicExtensionReceiver.sizeLimit (5 MB); keep the file texts under it.
        backup.importedFiles = ImportedFiles.backupTexts(budget: 4 * 1024 * 1024)
        let accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        if !accounts.isEmpty { backup.cloudDriveAccounts = accounts }
        let servers = AListServers.load()
        if !servers.isEmpty { backup.alistServers = servers }
        let bilibili = BilibiliAccount.load()
        if bilibili.signedIn { backup.bilibili = bilibili }
        let douyin = DouyinAccount.load()
        if douyin.signedIn { backup.douyin = douyin }
        return backup
    }

    /// Merges a backup in (#T592: 合并，去重合并): addresses the device does not have join the list (nothing is
    /// removed or replaced), the sign-ins the backup holds replace the saved ones, and file subscriptions' texts
    /// are written back. Returns the summary line the screen shows.
    @discardableResult
    func restoreSubscriptionBackup(_ backup: SubscriptionBackup) -> String {
        let added = backup.addedSubscriptions(current: subscriptions)
        let merged = SubscriptionBackup.merged(current: subscriptions, with: backup.subscriptions)
        let changed = merged != subscriptions
        if changed {
            subscriptions = merged
            saveSubscriptionList()
        }
        if ImportedFiles.adopt(backup.importedFiles) { cloudSync?.changed("importedFiles") }
        if let accounts = backup.cloudDriveAccounts {
            var current = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
            if current.merge(from: accounts) { try? current.save() }
        }
        if let servers = backup.alistServers, !servers.isEmpty { try? AListServers.add(servers) }
        if let bilibili = backup.bilibili, bilibili.signedIn { try? bilibili.save() }
        if let douyin = backup.douyin, douyin.signedIn { try? douyin.save() }
        if subscriptions.contains(where: { $0.enabled && documents[$0.address] == nil }) { Task { await restoreSubscription() } }
        else if changed { rebuildSubscription(resetting: false) }
        return added == 0 ? L10n.text("Nothing new: every subscription in the file is already here.")
            : L10n.text("Restored %lld subscription(s).", added)
    }
    /// Favorites, Continue Watching, subscriptions and the viewer's pins, hides and order follow them to their other
    /// devices. Continue Watching changes every few seconds while a video plays, so it waits longer between writes.
    private func setUpCloudSync() {
        guard let sync = cloudSync else { return }
        let favorites = favorites, history = playbackHistory, pinned = pinnedSources, hidden = hiddenSources, order = sourceOrder
        let landscapePosters = landscapePosterSources
        let swipeVideos = swipeVideoSources
        let liveClassification = liveSiteClassification
        let followed = followedShows
        sync.register("favorites", current: { favorites.syncValues }, apply: { favorites.adopt($0) })
        sync.register("followedShows", current: { followed.syncValues }, apply: { followed.adopt($0) })
        sync.register("history", delay: .seconds(30), modifiedAt: { $0.updatedAt },
                      current: { Dictionary(history.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) },
                      apply: { history.adopt($0.map(\.value)) })
        sync.register("subscriptions", current: { [weak self] in self?.syncedSubscriptions ?? [:] }, apply: { [weak self] in self?.adoptSubscriptions($0) })
        // After the list, so a file arrives in the same merge as the subscription that names it (#1235).
        sync.register("importedFiles", current: { [weak self] in ImportedFiles.syncedTexts(for: self?.subscriptions.map(\.address) ?? []) },
                      apply: { [weak self] items in
                          guard ImportedFiles.adopt(Dictionary(items.map { ($0.id, $0.value) }, uniquingKeysWith: { first, _ in first })) else { return }
                          Task { await self?.restoreSubscription() }
                      })
        sync.register("pinnedSources", current: { CloudSync.ranks(pinned.savedKeys) }, apply: { pinned.adopt(CloudSync.ordered($0)) })
        sync.register("hiddenSources", current: { Dictionary(hidden.savedKeys.map { ($0, true) }, uniquingKeysWith: { first, _ in first }) },
                      apply: { hidden.adopt($0.sorted { ($0.stamp, $0.id) < ($1.stamp, $1.id) }.map(\.id)) })
        sync.register("landscapePosterSources", current: { Dictionary(landscapePosters.savedKeys.map { ($0, true) }, uniquingKeysWith: { first, _ in first }) },
                      apply: { landscapePosters.adopt($0.sorted { ($0.stamp, $0.id) < ($1.stamp, $1.id) }.map(\.id)) })
        sync.register("swipeVideoSources", current: { Dictionary(swipeVideos.savedKeys.map { ($0, true) }, uniquingKeysWith: { first, _ in first }) },
                      apply: { swipeVideos.adopt($0.sorted { ($0.stamp, $0.id) < ($1.stamp, $1.id) }.map(\.id)) })
        // Live vs on-demand moves (R29), signed identities: moving a source on the phone moves it on the TV.
        sync.register("liveSiteClassification", current: { Dictionary(liveClassification.savedKeys.map { ($0, true) }, uniquingKeysWith: { first, _ in first }) },
                      apply: { [weak self] items in
                          liveClassification.adopt(items.sorted { ($0.stamp, $0.id) < ($1.stamp, $1.id) }.map(\.id))
                          // A move made on the other device before its subscription loaded lands here too.
                          guard let self, self.liveSiteClassification === liveClassification else { return }
                          for entry in self.subscriptions {
                              if let document = self.documents[entry.address] {
                                  liveClassification.applyEntryOverride(address: entry.address, document: document)
                              }
                          }
                      })
        sync.register("sourceOrder", current: { CloudSync.ranks(order.savedKeys) }, apply: { order.adopt(CloudSync.ordered($0)) })
        // Only "on" is an item: a new device's default (off) is no change, so it can't switch the order off everywhere.
        sync.register("sourceOrderOn", current: { order.enabled ? ["on": true] : [:] }, apply: { if order.enabled == $0.isEmpty { order.enabled = !$0.isEmpty } })
        favorites.onChange = { sync.changed("favorites") }
        followed.onChange = { sync.changed("followedShows") }
        history.onChange = { sync.changed("history") }
        pinned.onChange = { sync.changed("pinnedSources") }
        hidden.onChange = { sync.changed("hiddenSources") }
        landscapePosters.onChange = { sync.changed("landscapePosterSources") }
        swipeVideos.onChange = { sync.changed("swipeVideoSources") }
        liveClassification.onChange = { sync.changed("liveSiteClassification") }
        order.onChange = { sync.changed("sourceOrder"); sync.changed("sourceOrderOn") }
    }
    private var syncedSubscriptions: [String: SyncedSubscription] {
        Dictionary(subscriptions.enumerated().map { ($0.element.address, SyncedSubscription(entry: $0.element, rank: $0.offset)) },
                   uniquingKeysWith: { first, _ in first })
    }
    /// Subscriptions another device added, renamed, switched, moved or removed. A new one that is on loads.
    private func adoptSubscriptions(_ synced: [CloudSyncItem<SyncedSubscription>]) {
        let next = synced.sorted { ($0.value.rank, $0.id) < ($1.value.rank, $1.id) }.map(\.value.entry)
        guard next != subscriptions else { return }
        let kept = Set(next.map(\.address))
        for entry in subscriptions where !kept.contains(entry.address) {
            documents[entry.address] = nil; subscriptionErrors[entry.address] = nil
            try? FileManager.default.removeItem(at: file(for: entry))
            removeImportedFile(entry.address)
        }
        subscriptions = next
        saveSubscriptionList()
        if subscriptions.contains(where: { $0.enabled && documents[$0.address] == nil }) { Task { await restoreSubscription() } }
        else { rebuildSubscription() }
    }
    /// Shows every enabled subscription that has a copy, merged in list order.
    private func rebuildSubscription(resetting: Bool = true) {
        if resetting { searchModel.reset(); recommendationModel.reset() }
        let enabled = subscriptions.filter(\.enabled).compactMap { documents[$0.address] }
        // Only an explicitly enabled subscription may supply service metadata. Ignore the old automatic cache.
        CloudSources.current = enabled.first(where: CloudSources.accepts)
        subscription = Subscription.merge(enabled)?.withCloudFiles()
        HostRedirects.shared.update(subscription?.hostRedirects ?? [])
        if let subscription {
            // Older downloads only had the last episode in Continue Watching. Keep that position before the
            // viewer moves on to another episode and the show-level entry is replaced.
            for item in DownloadLibrary.shared.items where item.status == .completed && item.watchProgress?[profile.id] == nil {
                if let progress = cachedProgress(item) {
                    DownloadLibrary.shared.recordPlayback(id: item.id, profile: profile.id, position: progress.position,
                                                          duration: progress.duration, now: progress.updatedAt)
                }
            }
            Self.registerPlugins(subscription)
            hiddenSources.restoreBuiltIns(subscription.sites, origin: subscription.origin)
            hiddenSources.restoreAutoHidden(subscription.sites, origin: subscription.origin, health: .shared)
            #if os(iOS) || os(tvOS)
            // Converts the visible JAR sources' likely classes while the app sits idle (issue #274).
            let visible = subscription.sites.filter { !hiddenSources.contains($0, origin: subscription.origin) }
            let origin = subscription.origin, spider = subscription.spiderURL
            Task { await PluginConversionAhead.shared.schedule(sites: visible, origin: origin, spider: spider) }
            #endif
        }
    }
    private func refreshCloudFilesSources() {
        guard let subscription, subscription.sites.filter(\.isCloudFiles) != CloudFilesSource.sites() else { return }
        rebuildSubscription()
    }
    /// The Discover (TMDB) magnifier is Global Search itself (user 2027-01-02): the same page, scope and
    /// results as the Global Search tab, not the TMDB catalog search. Hidden-tab handling matches searchVideos.
    func openGlobalSearch() {
        #if os(tvOS)
        if hiddenSections.contains(.search) { opensHiddenSearch = true; return }
        #endif
        section = .search
    }
    func searchVideos(_ title: String) {
        guard let config = subscription else { return }
        let keyword = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        let old = defaults.data(forKey: "videoSearchHistory").flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        defaults.set(try? JSONEncoder().encode(Array(([keyword] + old.filter { $0 != keyword }).prefix(20))), forKey: "videoSearchHistory")
        searchModel.search(keyword, config: config) { [hiddenSources] site in
            hiddenSources.contains(site, origin: config.origin)
        }
        #if os(tvOS)
        if hiddenSections.contains(.search) { opensHiddenSearch = true; return }
        #endif
        section = .search
    }
    func toggleFavorite(_ channel: Channel) { favorites.toggle(.live(channel)) }
    func isFavorite(_ channel: Channel) -> Bool { favorites.contains(.live(channel)) }

    func catalogClient(for video: FavoriteVideo) -> CatalogClient? {
        guard let config = subscription,
              let site = config.sites.first(where: { $0.origin(or: config.origin) == video.origin && $0.sourceKey == video.sourceKey }) else { return nil }
        return CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL)
    }
    func reportMissingFavoriteSource() {
        error = L10n.text("This favorite's source is no longer in the current subscription. Restore that subscription to open it.")
    }

    func play(_ episode: FavoriteEpisode) {
        guard catalogClient(for: episode.video) != nil else { reportMissingFavoriteSource(); return }
        let position = episode.resumePosition(in: playbackHistory.entries)
        resume(PlaybackHistoryEntry(context: episode.historyContext(), position: position, duration: 0, updatedAt: Date()))
    }

    func play(_ file: FavoriteCloudFile) {
        guard let drive = CloudFiles.drive(key: file.driveKey) else {
            error = L10n.text("This file's drive is no longer in Cloud Files.")
            return
        }
        let cloud = CloudFile(id: file.fileID, name: file.fileName, isFolder: false, size: file.size)
        playFile(cloud, in: CloudFilesFolder(drive: drive, id: file.folderID, name: file.folderName, files: [cloud]))
    }

    /// The Watch Now source row: pinned, then built-in, then the sources page's subscription order.
    func recommendationSites(_ config: Subscription) -> [Site] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = recommendationCache { return cached }
        let leading = automaticSites(config)
        let pinned = leading.filter { pinnedSources.contains($0, origin: config.origin) }
        let builtIn = leading.filter { $0.isBuiltIn && !pinnedSources.contains($0, origin: config.origin) }
        let groups = sourceGroups(includeHidden: false)
        let result = SourceGroups.homeRow(pinned: pinned, builtIn: builtIn, groups: groups)
        rememberSiteLists(stamp)
        recommendationCache = result
        return result
    }

    /// The sources to show, in the viewer's own order while it is on.
    func orderedSites(_ config: Subscription) -> [Site] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = orderedCache { return cached }
        let sites = automaticSites(config)
        let arranged = sourceOrder.enabled ? sourceOrder.arrange(sites, origin: config.origin) : sites
        rememberSiteLists(stamp)
        orderedCache = arranged
        return arranged
    }

    /// The order the app picks: built-in sources, then `SourceStrategy`'s, with pinned sources first. Hidden sources stay out.
    func automaticSites(_ config: Subscription) -> [Site] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = automaticCache { return cached }
        let sites = SourceLists.browsable(config.sites, jarURL: config.spiderURL) { hiddenSources.contains($0, origin: config.origin) }
        let arranged = pinnedSources.arrange(sites.filter(\.isBuiltIn) + sites.filter { !$0.isBuiltIn }, origin: config.origin)
        rememberSiteLists(stamp)
        automaticCache = arranged
        return arranged
    }

    /// Drops cached rows when their inputs changed. Each list fills itself, so a caller that only needs one does not build the others.
    private func rememberSiteLists(_ stamp: String) {
        guard stamp != siteListStamp else { return }
        siteListStamp = stamp
        automaticCache = nil
        orderedCache = nil
        recommendationCache = nil
        groupsCache = [:]
    }

    /// Turns the viewer's own source order on or off. The first time, it starts from the order on
    /// screen, so nothing jumps.
    func setCustomSourceOrder(_ enabled: Bool) {
        if enabled, sourceOrder.isEmpty, let config = subscription { sourceOrder.save(automaticSites(config), origin: config.origin) }
        sourceOrder.enabled = enabled
    }

    /// Moves a source within the viewer's order; `offset` is a position in `orderedSites`, as `move(fromOffsets:toOffset:)` takes it.
    func moveSource(_ site: Site, to offset: Int) {
        guard let config = subscription else { return }
        var sites = orderedSites(config)
        guard let index = sites.firstIndex(where: { $0.id == site.id }) else { return }
        sites.move(fromOffsets: [index], toOffset: max(0, min(offset, sites.count)))
        sourceOrder.save(sites, origin: config.origin)
    }

    /// The sources page's sections: pinned, built-in, then one per subscription.
    func sourceGroups(includeHidden: Bool) -> [SourceGroup] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = groupsCache[includeHidden] { return cached }
        guard let config = subscription else { return [] }
        let pins = pinnedSources.arrange(config.sites, origin: config.origin).filter { pinnedSources.contains($0, origin: config.origin) }
        var groups = SourceGroups.make(entries: subscriptions, documents: documents, builtIns: config.sites.filter(\.isBuiltIn), builtInOrigin: config.origin, mergedSites: config.sites, pinOrder: pins, userHidden: { hiddenSources.contains($0, origin: config.origin) }, includeHidden: includeHidden, jarURL: config.spiderURL)
        // The viewer's own order, while it is on, orders the sources inside each group too.
        if sourceOrder.enabled { groups = sourceOrder.arrange(groups, origin: config.origin) }
        rememberSiteLists(stamp)
        groupsCache[includeHidden] = groups
        return groups
    }

    func catalogChannel(_ resolved: Channel, video: Video, episode: Episode, client: CatalogClient,
                        resumePosition: Double? = nil) -> Channel {
        let saved = DownloadLibrary.shared.item(for: DownloadSource(site: client.site, videoID: video.id, episode: episode))
        let position = resumePosition ?? saved.flatMap { cachedProgress($0)?.resumePosition }
        let channel = episodeChannel(resolved, video: video, episode: episode, client: client, resumePosition: position)
        remember(video, client: client.with(parses: subscription?.parseServices ?? client.parses), for: channel)
        return channel
    }

    /// The channel that plays `episode`, without making its video the one playing.
    private func episodeChannel(_ resolved: Channel, video: Video, episode: Episode, client: CatalogClient,
                                resumePosition: Double? = nil) -> Channel {
        let context = PlaybackHistoryContext(origin: client.origin, site: client.site, video: video, episode: episode)
        return Channel(name: "\(video.name) · \(episode.name)", group: resolved.group, url: resolved.url,
                       logo: resolved.logo, headers: resolved.headers, skipScope: context.id,
                       historyContext: context, resumePosition: resumePosition, subtitles: resolved.subtitles, skips: resolved.skips,
                       bilibiliPart: client.site.isBilibili ? BilibiliAPI.Part(address: episode.address) : nil)
    }

    /// The video and its episode list, for the player's episode buttons and the next episode.
    private func remember(_ video: Video, client: CatalogClient, for channel: Channel) {
        guard let context = channel.historyContext else { return }
        if let data = try? JSONEncoder().encode(video) {
            MediaCache.shared.store(data, for: "detail", kind: .catalog, scope: context.id, ttl: 6 * 3600, ticket: MediaCache.shared.ticket())
        }
        // The Episodes menu's short labels (#318): kept from the episode before on the same video, else worked out off the
        // main thread.
        let kept = playbackCatalog.flatMap { $0.video == video ? $0 : nil }
        playbackCatalog = PlaybackCatalog(video: video, client: client, scope: context.id, labels: kept?.labels ?? [:], details: kept?.details ?? [:])
        guard kept == nil else { return }
        let episodes = video.episodes
        Task { [weak self] in
            let (labels, details) = await Task.detached(priority: .utility) {
                let labels = EpisodeLabels.labels(episodes)
                return (labels, EpisodeFileInfo.details(episodes, labels: labels))
            }.value
            // Still this video, though maybe the next episode by now.
            guard let self, !labels.isEmpty || !details.isEmpty, self.playbackCatalog?.video == video else { return }
            self.playbackCatalog?.labels = labels
            self.playbackCatalog?.details = details
        }
    }

    /// The next episode's stream, resolved ahead so the player can queue it behind this one; nil when
    /// auto-play is off, there is no next episode, or the source can't resolve it now.
    func upcomingEpisode(after channel: Channel) async -> Channel? {
        await upcomingEpisode(after: channel) { [weak self] in self?.playing == $0 }
    }

    /// `isCurrent` says whether `channel` still plays: a video floating in Picture in Picture plays with no `playing`.
    func upcomingEpisode(after channel: Channel, isCurrent: (Channel) -> Bool) async -> Channel? {
        if channel.bilibiliPart != nil, bilibiliFeed?.playingPart == channel.bilibiliPart {
            return await upcomingBilibili(after: channel, isCurrent: isCurrent)
        }
        if channel.telegramPost != nil, telegramFeed?.playingPost == channel.telegramPost {
            return await upcomingTelegram(after: channel, isCurrent: isCurrent)
        }
        if swipeActive(channel), nextEpisode(after: channel) == nil {
            return await upcomingSwipe(after: channel, isCurrent: isCurrent)
        }
        // Only while `channel` still plays: once the queue moves on, this was asked about the one before.
        if CloudFiles.isFile(channel.url) || channel.url.scheme == DownloadLibrary.scheme {
            return autoPlayNext && isCurrent(channel) ? nextFile(after: channel) : nil
        }
        guard autoPlayNext, let catalog = catalog(for: channel), let next = nextEpisode(after: channel) else { return nil }
        do {
            let resolved: Channel
            if let ahead = await nextAhead(for: next) { resolved = ahead }
            else { resolved = try await PlayDeadline.run(seconds: PlayDeadline.seconds * 2) { [client = catalog.client] in try await client.playback(next) } }
            guard !Task.isCancelled, isCurrent(channel) else { return nil }
            return episodeChannel(resolved, video: catalog.video, episode: next, client: catalog.client)
        } catch {
            if !(error is CancellationError) { Diagnostics.shared.failure("catalog", "upcoming episode \(catalog.client.reportContext) flag=\(next.flag)", error) }
            return nil
        }
    }

    /// Resolves the episode after `channel` while it plays, when it lasts `nextAheadLength` or less, once per episode.
    func resolveNextAhead(after channel: Channel, duration: Double) {
        guard duration > 0, duration <= Self.nextAheadLength, playing == channel,
              let catalog = catalog(for: channel), let next = nextEpisode(after: channel) else { return }
        if nextAheadTask?.episode == next { return }
        if let ahead = nextAhead, ahead.episode == next, Date().timeIntervalSince(ahead.at) < Self.nextAheadLifetime { return }
        nextAheadTask?.task.cancel()
        let task = Task { [weak self] in
            do {
                let resolved = try await PlayDeadline.run(seconds: PlayDeadline.seconds * 2) { [client = catalog.client] in try await client.playback(next) }
                guard !Task.isCancelled, let self else { return }
                self.nextAhead = (next, resolved, Date())
                Diagnostics.shared.record(.info, "catalog", "next episode resolved ahead flag=\(next.flag)")
            } catch {
                if !(error is CancellationError) {
                    Diagnostics.shared.record(.warning, "catalog", "next episode not resolved ahead \(Diagnostics.describe(error))")
                }
            }
            if self?.nextAheadTask?.episode == next { self?.nextAheadTask = nil }
        }
        nextAheadTask = (next, task)
    }

    /// The stream resolved ahead for `episode`, waiting for one still on its way; nil when there is none, or it is too
    /// old to trust. It is handed out once: when its address then fails (a video server refusing it with HTTP 403),
    /// the end of the episode, Next or the episode list asks the source again instead of getting the same address (#1413).
    private func nextAhead(for episode: Episode) async -> Channel? {
        // Waiting on the prefetch must not pin the pick: `await task.value` ignores cancellation, so choosing the
        // next episode while its prefetch hung waited on the prefetch instead of resolving (or being cancelled).
        if let pending = nextAheadTask, pending.episode == episode {
            _ = try? await PlayDeadline.run(seconds: PlayDeadline.seconds * 2) { await pending.task.value }
            guard !Task.isCancelled else { return nil }
        }
        guard let ahead = nextAhead, ahead.episode == episode, Date().timeIntervalSince(ahead.at) < Self.nextAheadLifetime else { return nil }
        nextAhead = nil
        return ahead.resolved
    }

    /// The queued episode started playing by itself: it becomes the one playing, as if it had been chosen.
    func advance(to next: Channel, from channel: Channel) {
        if advanceBilibili(to: next, from: channel) { return }
        if advanceTelegram(to: next, from: channel) { return }
        if advanceSwipe(to: next, from: channel) { return }
        if CloudFiles.isFile(next.url) || next.url.scheme == DownloadLibrary.scheme, playing == channel { playing = next; return }
        guard playing == channel, let catalog = catalog(for: channel) else { return }
        cancelEpisodeSelection()
        remember(catalog.video, client: catalog.client, for: next)
        playing = next
    }

    /// The queue moved a video floating in Picture in Picture on to its next episode: the episode list follows, so the
    /// one after can be queued too, and nothing opens over the app (#1719).
    func followFloating(to next: Channel, from channel: Channel) {
        guard let catalog = catalog(for: channel) else { return }
        remember(catalog.video, client: catalog.client, for: next)
    }

    /// A fresh link to the episode playing, from its source: a signed address the server refused (before or while it
    /// played, as B站's mid-episode expiry) is asked of the source again. Nil when the episode is no longer in the
    /// catalog on screen or the source won't answer (T472).
    func renewedChannel(for channel: Channel) async -> Channel? {
        guard let context = channel.historyContext, let catalog = catalog(for: channel),
              let episode = catalog.video.episodes.first(where: { $0.id == context.episodeID && $0.flag == context.episodeFlag })
                ?? catalog.video.episodes.first(where: { $0.id == context.episodeID }) else { return nil }
        do { return try await PlayDeadline.run { [client = catalog.client] in try await client.playback(episode) } }
        catch {
            if !(error is CancellationError) { Diagnostics.shared.failure("catalog", "renew episode \(catalog.client.reportContext) flag=\(episode.flag)", error) }
            return nil
        }
    }

    func catalog(for channel: Channel) -> PlaybackCatalog? {
        guard let catalog = playbackCatalog, catalog.scope == channel.historyContext?.id else { return nil }
        return catalog
    }

    func nextEpisode(after channel: Channel) -> Episode? {
        guard let context = channel.historyContext else { return nil }
        return catalog(for: channel)?.playlist.next(after: context)
    }

    func previousEpisode(before channel: Channel) -> Episode? {
        guard let context = channel.historyContext else { return nil }
        return catalog(for: channel)?.playlist.previous(before: context)
    }

    /// The same episode on a transcoded line (FTY's 智 lines are the drive's own HLS) when the
    /// playing original can't play here. The same drive's line comes first: 夸父原1 → 夸父智1.
    func transcodedLine(for channel: Channel) -> Episode? {
        guard let context = channel.historyContext, let catalog = catalog(for: channel) else { return nil }
        let current = context.episodeFlag
        let candidates = catalog.video.episodes.filter {
            $0.name == context.episodeName && $0.flag != current && $0.flag.contains("智")
        }
        let sameDrive = current.replacingOccurrences(of: "原", with: "智").replacingOccurrences(of: "无限", with: "智")
        return candidates.first { $0.flag == sameDrive } ?? candidates.first
    }

    func selectEpisode(_ episode: Episode, from channel: Channel, failed: ((String) -> Void)? = nil) {
        guard playing == channel, let catalog = catalog(for: channel),
              catalog.video.episodes.contains(episode) else { return }
        // In a 刷视频 queue, the source picked in the controls becomes this title's source
        // for its remaining episodes: stepping reads the playing episode's flag, so the
        // pick sticks for this title, and the next list item (resolved afresh in
        // `resolveSwipeItem`) resets to its own first source.
        // The same pick again while it resolves is one pick: restarting it only re-asks the source.
        if failed == nil, resolvingEpisode == episode { return }
        // The viewer's pick supersedes an automatic source switch still resolving another source.
        cancelPlayerFailover()
        cancelEpisodeSelection()
        let request = episodeRequest
        resolvingEpisode = episode; episodeError = nil; episodeErrorFlag = nil
        // The episode playing, on another line (one too slow to watch, say): it goes on from here, not from the start (#1300).
        PlaybackSession.current?.saveHistory()
        let resume = channel.historyContext.flatMap { context in playbackHistory.entries.first { $0.id == context.id } }
            .flatMap { $0.context.episodeID == channel.historyContext?.episodeID ? $0.resumePosition(for: episode, among: catalog.video.episodes) : nil }
        episodeTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.episodeRequest == request { self.resolvingEpisode = nil; self.episodeTask = nil } }
            do {
                // Resolved ahead while a short episode played, Next starts it at once.
                let resolved: Channel
                if let ahead = await self.nextAhead(for: episode) { resolved = ahead }
                // Bounded like the detail page's play (prepare and resolve together): a line that never answers
                // fails into the next line/source instead of spinning with no end.
                else { resolved = try await PlayDeadline.run(seconds: PlayDeadline.seconds * 2) { [client = catalog.client] in try await client.playback(episode) } }
                guard !Task.isCancelled, self.episodeRequest == request, self.playing == channel else { return }
                self.playing = self.catalogChannel(resolved, video: catalog.video, episode: episode, client: catalog.client, resumePosition: resume)
            } catch {
                guard !Task.isCancelled, self.episodeRequest == request, self.playing == channel else { return }
                Diagnostics.shared.failure("catalog", "episode \(catalog.client.reportContext) flag=\(episode.flag)", error)
                var reason = error.localizedDescription
                // A drive the viewer never signed in to: a plain word, not the plugin's HTTP 500. The line stays in the list: some drives play without a sign-in.
                if catalog.client.site.isCatPawOpen, let provider = CatPawSignIn.provider(for: reason), provider != "ucToken" {
                    reason = L10n.text("This line needs a %@ sign-in. Sign in under Cloud Drive Accounts in Settings, or choose another line.", CatPawSignIn.driveName(provider))
                }
                self.episodeError = reason; self.episodeErrorFlag = episode.flag
                // The message belongs to that try: it goes after 10 seconds, and the line list is never touched.
                let shown = request
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    if let self, self.episodeRequest == shown, self.episodeError == reason { self.episodeError = nil; self.episodeErrorFlag = nil }
                }
                failed?(error.localizedDescription)
            }
        }
    }

    func cancelEpisodeSelection() {
        episodeRequest = UUID()
        episodeTask?.cancel(); episodeTask = nil; resolvingEpisode = nil
    }

    /// Resumes a watched title. Choosing another title while one is still being prepared switches
    /// to it: the earlier request is cancelled, which also stops its plugin call.
    func resume(_ entry: PlaybackHistoryEntry) {
        guard resumingHistoryID != entry.id else { return }
        resumeTask?.cancel()
        resumingHistoryID = entry.id
        resumeTask = Task { await resumeHistory(entry) }
    }

    func cancelResume() {
        resumeTask?.cancel(); resumeTask = nil
        resumingHistoryID = nil
    }

    /// The source a watched title came from. Any enabled subscription can hold it: it is found by its own origin
    /// and original key. Nil for Cloud Files, and once the source is gone.
    func historyClient(_ entry: PlaybackHistoryEntry) -> CatalogClient? {
        guard entry.context.sourceKey != CloudFiles.sourceKey else { return nil }
        if let config = subscription,
           let site = config.sites.first(where: { $0.origin(or: config.origin) == entry.context.origin && $0.sourceKey == entry.context.sourceKey }) {
            return CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL).applying(config)
        }
        // A title of a drive that isn't among the subscription's sources: a WebDAV share's, opened from Cloud Files' posters.
        return CloudFilesSource.drive(sourceKey: entry.context.sourceKey).map { CloudFilesSource.client($0, origin: entry.context.origin) }
    }

    func resumeHistory(_ entry: PlaybackHistoryEntry) async {
        resumingHistoryID = entry.id
        defer { if resumingHistoryID == entry.id, !Task.isCancelled { resumingHistoryID = nil } }
        if entry.context.sourceKey == CloudFiles.sourceKey { return resumeFile(entry) }
        guard let config = subscription, let client = historyClient(entry) else {
            error = L10n.text("This history source is no longer in the current subscription. Restore that subscription to continue.")
            return
        }
        let site = client.site
        // An episode saved on this device plays from it, where it stopped, with no request to the source (#960).
        let savedEpisode = Episode(id: entry.context.episodeID, name: entry.context.episodeName, address: "", flag: entry.context.episodeFlag)
        if !entry.completed, let saved = DownloadLibrary.shared.item(for: DownloadSource(site: site, videoID: entry.context.videoID, episode: savedEpisode)),
           saved.status == .completed {
            playing = savedChannel(saved)
            return
        }
        let previousPlayback = playing
        do {
            // Plugin/API sources resolve an episode again. Direct-file APIs must refresh
            // their detail first so an expiring media address never becomes a resume shortcut.
            let useCache = site.type == 3 || site.type == 4
            var video = try await client.detail(entry.context.videoID, cached: useCache)
            var matched = entry.context.episode(in: video.episodes)
            if matched == nil, useCache {
                // A six-hour detail snapshot can hold an episode list the source has since changed.
                // A fresh search finds it, so ask the source again before giving up.
                try Task.checkCancellation()
                video = try await client.detail(entry.context.videoID)
                matched = entry.context.episode(in: video.episodes)
            }
            guard var episode = matched else {
                throw TVError.unsupported(L10n.text("The saved episode is no longer available from this source. Choose an episode again."))
            }
            let channel: Channel
            do { channel = try await client.playback(episode) }
            catch {
                try Task.checkCancellation()
                video = try await client.detail(entry.context.videoID)
                guard let refreshed = entry.context.episode(in: video.episodes) else { throw error }
                episode = refreshed
                channel = try await client.playback(refreshed)
            }
            guard !Task.isCancelled, playing == previousPlayback, subscription?.origin == config.origin else { return }
            // A source whose details carry no poster keeps the one saved with the entry.
            playing = catalogChannel(channel, video: video.keepingPoster(entry.context.poster, headers: entry.context.posterHeaders),
                                     episode: episode, client: client, resumePosition: entry.resumePosition)
        } catch {
            guard !(error is CancellationError), !Task.isCancelled else { return }
            Diagnostics.shared.failure("catalog", "resume source=\(entry.context.sourceKey)", error)
            self.error = L10n.text("Unable to resume playback: %@", error.localizedDescription)
        }
    }
}

#if os(macOS)
extension Store {
    /// The Developer ID app uses `com.dongxipaopao.ximplayer.macos`. Adopt settings from the previous Mac
    /// domains once, newest first, keeping any values already set in this domain. The app isn't
    /// sandboxed, so it can read the old domains. Application Support and Caches keep their
    /// `com.tvbox.yingxia` folder and need nothing.
    static func adoptPreviousBundleDefaults(_ defaults: UserDefaults) {
        for previous in ["com.jo32.yingxia.mac", "com.tvbox.yingxia.mac"] {
            let done = "adoptedDefaults." + previous
            guard Bundle.main.bundleIdentifier != previous, !defaults.bool(forKey: done) else { continue }
            for (key, value) in defaults.persistentDomain(forName: previous) ?? [:] where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
            defaults.set(true, forKey: done)
        }
    }
}
#endif

/// How this build reaches people. App Store and TestFlight builds are archived with
/// `SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) APPSTORE'`; direct downloads and sideloaded
/// builds leave it out. `-qaAppStore 1` makes a debug build act as one.
enum Distribution {
    static var isAppStore: Bool {
        #if APPSTORE
        return true
        #elseif DEBUG
        return UserDefaults.standard.bool(forKey: "qaAppStore")
        #else
        return false
        #endif
    }

    /// An App Store build installed from TestFlight, which leaves a sandbox receipt. A build promoted to the
    /// App Store gets a production receipt, so it stops sending people to TestFlight. `-qaTestFlight 1` in debug builds.
    static let isTestFlight: Bool = {
        #if APPSTORE
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #elseif DEBUG
        return UserDefaults.standard.bool(forKey: "qaTestFlight")
        #else
        return false
        #endif
    }()
}

// MARK: Cloud Files

/// A Cloud Files folder being played through: its files of the kind chosen, in order.
struct CloudFilesFolder {
    let drive: CloudFilesDrive
    let id: String
    let name: String
    let files: [CloudFile]
    /// The folder's subtitle files and archives (#576), offered beside each of its videos.
    var subtitles: [ExternalSubtitle] = []
}

extension Store {
    /// Plays a file from Cloud Files, where it was left if it was being watched; the folder's other
    /// files follow it.
    func playFile(_ file: CloudFile, in folder: CloudFilesFolder) {
        let channel = CloudFiles.channel(file, in: folder.drive, folder: folder.id, folderName: folder.name, subtitles: folder.subtitles)
        let saved = playbackHistory.entries.first { $0.id == channel.historyContext?.id && $0.context.episodeID == file.id && !$0.completed }
        filesFolder = folder
        playing = saved.map { CloudFiles.channel(file, in: folder.drive, folder: folder.id, folderName: folder.name, resumePosition: $0.resumePosition,
                                                 subtitles: folder.subtitles) } ?? channel
    }

    /// Use an exact episode match, including its source and line. Another episode's newer history belongs to that episode.
    func cachedProgress(_ item: DownloadItem) -> DownloadWatchProgress? {
        let local = item.watchProgress?[profile.id]
        guard let context = item.historyContext(in: subscription),
              let entry = playbackHistory.entries.first(where: { $0.id == context.id }),
              entry.context.episodeID == item.source.episodeID, entry.context.episodeFlag == item.source.flag,
              local.map({ $0.updatedAt < entry.updatedAt }) ?? true else { return local }
        return DownloadWatchProgress(position: entry.position, duration: entry.duration, updatedAt: entry.updatedAt)
    }

    func recordCachedPlayback(_ channel: Channel, position: Double, duration: Double) {
        if let part = channel.bilibiliPart { BilibiliHome.Resume.save(part.address, position: position, duration: duration); return }
        let library = DownloadLibrary.shared
        guard !library.items.isEmpty else { return }
        let id: String?
        if channel.url.scheme == DownloadLibrary.scheme {
            id = channel.url.host()
        } else if let context = channel.historyContext, let config = subscription,
                  let site = config.sites.first(where: { $0.sourceKey == context.sourceKey && $0.origin(or: config.origin) == context.origin }) {
            let episode = Episode(id: context.episodeID, name: context.episodeName, address: "", flag: context.episodeFlag)
            id = library.item(for: DownloadSource(site: site, videoID: context.videoID, episode: episode))?.id
        } else { return }
        if let id { library.recordPlayback(id: id, profile: profile.id, position: position, duration: duration) }
    }

    func savedChannel(_ item: DownloadItem) -> Channel {
        let resume = cachedProgress(item)?.resumePosition
        guard var context = item.historyContext(in: subscription) else { return DownloadLibrary.shared.channel(for: item, resumePosition: resume) }
        let entry = playbackHistory.entries.first { $0.id == context.id }
        if context.year == nil { context.year = entry?.context.year }
        return DownloadLibrary.shared.channel(for: item, context: context, resumePosition: resume)
    }

    func nextFile(after channel: Channel) -> Channel? { file(1, from: channel) }
    func previousFile(before channel: Channel) -> Channel? { file(-1, from: channel) }

    /// The file `offset` places from the playing one in its folder, for the player's Previous and Next. A saved
    /// episode steps through the others saved from its show (#835, #820).
    private func file(_ offset: Int, from channel: Channel) -> Channel? {
        if channel.url.scheme == DownloadLibrary.scheme {
            return DownloadLibrary.shared.neighbor(of: channel.url, offset: offset).map(savedChannel)
        }
        guard let context = channel.historyContext, context.sourceKey == CloudFiles.sourceKey, let folder = filesFolder,
              folder.drive.key == context.episodeFlag, folder.id == context.videoID,
              let index = folder.files.firstIndex(where: { $0.id == context.episodeID }),
              folder.files.indices.contains(index + offset) else { return nil }
        return CloudFiles.channel(folder.files[index + offset], in: folder.drive, folder: folder.id, folderName: folder.name, subtitles: folder.subtitles)
    }

    /// Continue Watching on a Cloud Files folder: the file plays at once, and the folder is listed
    /// again meanwhile so the files after it still follow.
    fileprivate func resumeFile(_ entry: PlaybackHistoryEntry) {
        let context = entry.context
        guard let drive = CloudFiles.drive(key: context.episodeFlag) else {
            error = L10n.text("This file's drive is no longer in Cloud Files.")
            return
        }
        filesFolder = nil
        let channel = CloudFiles.channel(context, resumePosition: entry.resumePosition)
        playing = channel
        Task { [weak self] in
            guard let files = try? await CloudFiles.list(drive, folder: context.videoID), let self, self.playing == channel else { return }
            let kind = CloudFile.kind(of: context.episodeName)
            self.filesFolder = CloudFilesFolder(drive: drive, id: context.videoID, name: context.videoName,
                                                files: files.filter { $0.kind == kind && drive.plays($0) },
                                                subtitles: CloudFiles.subtitles(files, in: drive))
        }
    }
}

struct PlaybackCatalog {
    let video: Video
    let client: CatalogClient
    let scope: String
    /// Short labels (第1集) for lines whose episode names are file names, by episode id.
    var labels: [Episode.ID: String] = [:]
    /// Resolution and size read from file names (4K · 5.2G, #620), or their media badges, shown under the episodes, by
    /// episode id.
    var details: [Episode.ID: EpisodeFileInfo.Detail] = [:]
    var playlist: EpisodePlaylist { EpisodePlaylist(video.episodes) }
}

/// A subscription as iCloud sync keeps it: the entry and its place in the list.
struct SyncedSubscription: Codable, Equatable, Sendable {
    var entry: SubscriptionEntry
    var rank: Int
}

/// The videos of a Bilibili category as the page listed them, the one playing, and where the next page starts.
/// A Telegram channel's video feed (T559): the channel's posts that carry a directly playable video, newest first,
/// grown a preview page at a time as the feed is swiped through.
@MainActor final class TelegramFeed {
    private(set) var posts: [TelegramSource.FeedPost]
    var index: Int
    var playingPost: TelegramPost?
    /// The post resolved for the player's queue, and its place in the feed.
    var queued: (post: TelegramPost, index: Int)?
    var busy = false
    let channel: String
    let host: String
    /// The oldest post id fetched so far: the next page's `before` cursor. Nil when the channel's beginning is reached.
    private var oldest: Int?
    init(channel: String, host: String, posts: [TelegramSource.FeedPost], index: Int, oldest: Int?) {
        self.channel = channel; self.host = host; self.posts = posts; self.index = index; self.oldest = oldest
    }
    /// Appends the next (older) page's video posts, skipping posts already listed. A page whose video posts were all
    /// seen or filtered is walked past, a few pages at most; nothing more to fetch leaves the feed as it is.
    func extend() async {
        var rounds = 0
        while let before = oldest, rounds < 3 {
            rounds += 1
            guard let page = try? await TelegramSource.feed(channel: channel, host: host, before: before) else { return }
            oldest = page.oldest
            var seen = Set(posts.map(\.id))
            let fresh = page.posts.filter { seen.insert($0.id).inserted }
            posts.append(contentsOf: fresh)
            if !fresh.isEmpty || oldest == nil { return }
        }
    }
}

/// A list playing as a 刷视频 queue: the items in display order and the one playing. The
/// current title's source （线路） is its first source, or the one picked by hand in the
/// controls (read back from the playing episode); it resets on the next item.
@MainActor final class SwipeFeed {
    struct Item {
        let video: Video
        let client: CatalogClient
    }
    var items: [Item]
    var index: Int
    /// The next item resolved for the player's queue, and its place in the list.
    var queued: (index: Int, detail: Video, episode: Episode, client: CatalogClient)?
    var busy = false
    /// Appends the list's next page at its end, returning the whole list; nil stops there.
    let extend: (@MainActor () async -> [Item])?
    init(items: [Item], index: Int, extend: (@MainActor () async -> [Item])? = nil) {
        self.items = items; self.index = index; self.extend = extend
    }
    static func scope(_ item: Item) -> String {
        EpisodeSkipSettings.scope(origin: item.client.site.origin(or: item.client.origin),
                                  source: item.client.site.sourceKey, video: item.video.id)
    }
    var currentScope: String { Self.scope(items[index]) }
}

@MainActor final class BilibiliFeed {
    private(set) var videos: [Video]
    var index: Int
    var playingPart: BilibiliAPI.Part?
    /// The video resolved for the player's queue, and its place in the list.
    var queued: (part: BilibiliAPI.Part, index: Int)?
    var busy = false
    private var cursor: String?
    private let category: BilibiliHome.Category
    /// The one UP主 the list is narrowed to (Subscriptions), whose own videos it extends with.
    private let creator: Int?
    init(category: BilibiliHome.Category, videos: [Video], index: Int, cursor: String?, creator: Int? = nil) {
        self.creator = creator; self.category = category; self.videos = videos; self.index = index; self.cursor = cursor
    }
    /// Appends the next page, skipping videos already listed. Nothing more to fetch leaves the list as it is.
    func extend() async {
        var rounds = 0
        while let current = cursor, rounds < 4 {
            rounds += 1
            let fetched: BilibiliHome.Page?
            if let creator { fetched = try? await BilibiliHome.creatorBatch(mid: creator, cursor: current) }
            else { fetched = try? await BilibiliHome.batch(category, cursor: current) }
            guard let page = fetched else { return }
            var seen = Set(videos.map(\.id))
            let fresh = page.videos.filter { seen.insert($0.id).inserted }
            videos.append(contentsOf: fresh)
            cursor = (fresh.isEmpty && category != .subscriptions) ? nil : page.next
            if !fresh.isEmpty { return }
        }
    }
}

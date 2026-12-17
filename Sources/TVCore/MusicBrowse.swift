import Foundation
import Observation

/// One shelf on the Music page with nothing searched, as Discover has for video: charts, playlists or
/// albums. Shelves with the same `id` from different catalogs show as one row, their items taking turns.
public struct MusicBrowseSection: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var collections: [MusicCollection]
    public init(id: String, title: String, collections: [MusicCollection]) {
        self.id = id; self.title = title; self.collections = collections
    }
}

/// Where the shelves come from: a catalog's charts, recommended playlists and new albums. Opening one
/// fetches its tracks from the same catalog's `MusicCollectionSource`.
public protocol MusicBrowseSource: Sendable {
    var platform: MusicPlatform { get }
    /// The catalog's shelves, best first. Throws only when it has none to show.
    func browseSections() async throws -> [MusicBrowseSection]
    /// No shelves is an answer, not a failure: music extensions when none is imported.
    var mayBeEmpty: Bool { get }
}

extension MusicBrowseSource {
    public var mayBeEmpty: Bool { false }
}

public enum MusicBrowse {
    /// Shelf IDs the built-in catalogs share, so their charts land in one row, their playlists in another.
    public static let charts = "charts", playlists = "playlists", albums = "albums", moreCharts = "moreCharts"
    /// Items a catalog puts on one shelf.
    static let shelfSize = 30

    static func title(_ id: String) -> String {
        switch id {
        case charts: L10n.text("Top Charts")
        case playlists: L10n.text("Recommended Playlists")
        case albums: L10n.text("New Albums")
        default: L10n.text("More Charts")
        }
    }

    /// What makes two cards the same list when their IDs differ.
    static func look(_ item: MusicCollection) -> String {
        [item.platform.rawValue, item.kind.rawValue, item.title, item.artwork?.absoluteString ?? ""].joined(separator: "\n")
    }

    /// Every card of the shelves as one list, shelf after shelf, each list once (Immersive Display).
    public static func flatten(_ sections: [MusicBrowseSection]) -> [MusicCollection] {
        var seen = Set<String>(), looks = Set<String>(), items: [MusicCollection] = []
        for item in sections.flatMap(\.collections) where seen.insert(item.id).inserted && looks.insert(look(item)).inserted { items.append(item) }
        return items
    }

    /// The shelves of the imported music extensions carry IDs that start with this.
    public static let extensionShelfPrefix = "ext:"

    /// The kind of shelf an extension's group name says it is (Merge Similar Sections): its key, the English title the
    /// merged shelf is shown under, and the words that name it. Tried in this order, so "推荐新歌" is New Songs.
    static let sectionKinds: [(key: String, title: String, words: [String])] = [
        ("charts", "Merged Charts", ["榜", "chart", "rank", "billboard"]),
        ("albums", "Merged New Albums", ["新碟", "新专辑", "新专", "new album", "新品"]),
        ("songs", "Merged New Songs", ["新歌", "新曲", "new song", "new release", "new music"]),
        ("recommended", "Merged Recommended", ["推荐", "每日", "猜你", "recommend", "daily", "for you"]),
        ("popular", "Merged Popular Playlists", ["热门", "热歌", "流行", "华语", "精选", "歌单", "hot", "popular", "playlist", "pop"]),
    ]

    static func sectionKind(of title: String) -> (key: String, title: String)? {
        let lower = title.lowercased()
        for kind in sectionKinds where kind.words.contains(where: { lower.contains($0) }) { return (kind.key, kind.title) }
        return nil
    }

    /// The imported extensions' shelves with those of one kind put under one shelf, their lists merged and each once. A
    /// shelf whose name says no kind is merged only with a shelf of the same name. Other shelves, and the order the kinds first
    /// appear in, stay as they were.
    public static func mergeSimilar(_ sections: [MusicBrowseSection]) -> [MusicBrowseSection] {
        var order: [String] = [], titles: [String: String] = [:], parts: [String: [MusicBrowseSection]] = [:]
        var passthrough: [String: MusicBrowseSection] = [:]
        for section in sections {
            guard section.id.hasPrefix(extensionShelfPrefix) else { passthrough[section.id] = section; order.append(section.id); continue }
            let kind = sectionKind(of: section.title)
            let key = extensionShelfPrefix + "group:" + (kind?.key ?? "name:" + section.title.lowercased())
            if parts[key] == nil { order.append(key); titles[key] = kind.map { L10n.text($0.title) } ?? section.title }
            parts[key, default: []].append(section)
        }
        return order.compactMap { key in
            if let section = passthrough[key] { return section }
            guard let shelves = parts[key] else { return nil }
            return MusicBrowseSection(id: key, title: titles[key] ?? "", collections: flatten(shelves))
        }
    }

    /// One row per shelf ID, in the order the sources first list them. A shelf several sources share
    /// takes one item from each in turn, so no catalog fills the start of the row; repeats are dropped.
    public static func merge(_ answers: [[MusicBrowseSection]]) -> [MusicBrowseSection] {
        var order: [String] = []
        var parts: [String: [MusicBrowseSection]] = [:]
        for answer in answers {
            for section in answer where !section.collections.isEmpty {
                if parts[section.id] == nil { order.append(section.id) }
                parts[section.id, default: []].append(section)
            }
        }
        return order.compactMap { id in
            guard let shelves = parts[id], let first = shelves.first else { return nil }
            var seen = Set<String>(), looks = Set<String>(), items: [MusicCollection] = []
            for index in 0..<(shelves.map(\.collections.count).max() ?? 0) {
                for shelf in shelves where index < shelf.collections.count {
                    let item = shelf.collections[index]
                    // An extension's card ID is its `ext` text, whose key order is not fixed, so the same list can carry
                    // two IDs; the same title with the same cover is the same list.
                    if seen.insert(item.id).inserted, looks.insert(Self.look(item)).inserted { items.append(item) }
                }
            }
            return MusicBrowseSection(id: id, title: first.title, collections: items)
        }
    }
}

/// The shelves, fetched when the Music page first shows with nothing searched and kept for the session.
/// A catalog that failed is asked again the next time the page shows; all of them after a few hours,
/// since charts change daily. Each catalog's shelves show as soon as it answers.
@MainActor @Observable public final class MusicBrowseModel {
    public private(set) var sections: [MusicBrowseSection] = []
    public private(set) var loading = false
    /// A catalog failed last time; its shelves are missing.
    public private(set) var incomplete = false
    private let sources: [any MusicBrowseSource]
    private var answers: [Int: [MusicBrowseSection]] = [:]
    private var loadedAt: Date?
    static let lifetime: TimeInterval = 6 * 60 * 60

    public init(sources: [any MusicBrowseSource]? = nil) {
        self.sources = sources ?? Self.defaultSources()
    }

    public nonisolated static func defaultSources(transport: MusicTransport = URLSessionMusicTransport()) -> [any MusicBrowseSource] {
        // The imported music extensions' lists come after the built-in catalogs' shelves.
        [QQMusicCatalog(transport: transport), NeteaseMusicCatalog(transport: transport), MusicExtensionCatalog()]
    }

    /// Fetches what is missing or stale; `refresh` fetches everything again. Shelves already shown stay
    /// until their catalog answers anew.
    public func load(refresh: Bool = false, now: Date = Date()) async {
        guard !loading else { return }
        let stale = refresh || loadedAt.map { now.timeIntervalSince($0) > Self.lifetime } == true
        let wanted = sources.indices.filter { stale || answers[$0] == nil }
        guard !wanted.isEmpty else { return }
        loading = true
        defer { loading = false }
        var failed = false
        await withTaskGroup(of: (Int, [MusicBrowseSection]?).self) { group in
            for index in wanted {
                let source = sources[index]
                group.addTask { (index, try? await source.browseSections()) }
            }
            for await (index, answer) in group {
                guard let answer, !answer.isEmpty || sources[index].mayBeEmpty else { failed = true; continue }
                answers[index] = answer
                sections = MusicBrowse.merge(sources.indices.compactMap { answers[$0] })
            }
        }
        // Leaving the page cancels the fetch; that is not a failure, and the next visit finishes it.
        guard !Task.isCancelled else { return }
        incomplete = failed
        // The clock runs from the last time every catalog was asked, not from a retry of one.
        if wanted.count == sources.count { loadedAt = now }
    }

    /// Fetches `platform`'s shelves again, the others staying: after music extensions were added or turned off.
    public func reload(_ platform: MusicPlatform) async {
        // A fetch already under way (the page's own, started before the extension was added) would make `load` return
        // at once and leave the new shelves unfetched; let it finish, then ask again.
        while loading { try? await Task.sleep(nanoseconds: 100_000_000); if Task.isCancelled { return } }
        for index in sources.indices where sources[index].platform == platform { answers[index] = nil }
        sections = MusicBrowse.merge(sources.indices.compactMap { answers[$0] })
        await load()
    }
}

// MARK: - QQ Music

extension QQMusicCatalog: MusicBrowseSource {
    /// QQ's chart groups (巅峰榜 first, then by genre, region and network), the playlist square's
    /// popular lists and the mainland's new albums.
    public func browseSections() async throws -> [MusicBrowseSection] {
        async let charts = try? call(module: "musicToplist.ToplistInfoServer", method: "GetAll", param: [:])
        async let lists = try? call(module: "playlist.PlayListPlazaServer", method: "get_playlist_by_tag",
                                    param: ["id": 10_000_000, "sin": 0, "size": MusicBrowse.shelfSize, "order": 5, "cur_page": 1])
        async let albums = try? call(module: "newalbum.NewAlbumServer", method: "get_new_album_info",
                                     param: ["area": 1, "sin": 0, "num": MusicBrowse.shelfSize])
        let answers = await (charts, lists, albums)
        guard answers.0 != nil || answers.1 != nil || answers.2 != nil else {
            throw MusicProviderError.invalidResponse("QQ browse: no answer")
        }
        return Self.parseBrowse(charts: answers.0, playlists: answers.1, albums: answers.2)
    }

    /// A chart opens as a playlist whose ID is the chart's, marked so `tracks(of:)` asks for the chart.
    static let chartPrefix = "toplist:"
    static func chartID(_ collection: MusicCollection) -> Int? {
        collection.collectionID.hasPrefix(chartPrefix) ? Int(collection.collectionID.dropFirst(chartPrefix.count)) : nil
    }

    func chartTracks(_ topID: Int) async throws -> [MusicTrack] {
        let json = try await call(module: "musicToplist.ToplistInfoServer", method: "GetDetail",
                                  param: ["topId": topID, "offset": 0, "num": MusicCollections.trackLimit, "period": ""])
        return Self.parseChart(json)
    }

    static func parseChart(_ json: JSONValue) -> [MusicTrack] {
        (json[path: "req", "data", "songInfoList"]?.array ?? []).compactMap(track)
    }

    static func parseBrowse(charts: JSONValue?, playlists: JSONValue?, albums: JSONValue?) -> [MusicBrowseSection] {
        var top: [MusicCollection] = [], more: [MusicCollection] = []
        for group in charts?[path: "req", "data", "group"]?.array ?? [] {
            let lists = (group["toplist"]?.array ?? []).compactMap { chart -> MusicCollection? in
                guard let id = chart["topId"]?.int, let title = chart["title"]?.string, !title.isEmpty else { return nil }
                let cover = ["mbFrontPicUrl", "frontPicUrl", "headPicUrl"].lazy.compactMap { chart[$0]?.string }.first { !$0.isEmpty }
                return MusicCollection(kind: .playlist, platform: .qq, collectionID: chartPrefix + String(id), title: title,
                                       artwork: cover.flatMap(URL.init(string:)), trackCount: chart["totalNum"]?.int)
            }
            if group["groupId"]?.int == 0 { top += lists } else { more += lists }
        }
        let lists = (playlists?[path: "req", "data", "v_playlist"]?.array ?? []).compactMap { list -> MusicCollection? in
            guard let id = list["tid"]?.string, !id.isEmpty, id != "0", let title = list["title"]?.string, !title.isEmpty else { return nil }
            let cover = ["cover_url_medium", "cover_url_big", "cover_url_small"].lazy.compactMap { list[$0]?.string }.first { !$0.isEmpty }
            return MusicCollection(kind: .playlist, platform: .qq, collectionID: id, title: MusicText.plain(title),
                                   subtitle: list[path: "creator_info", "nick"]?.string.map(MusicText.plain),
                                   artwork: cover.flatMap(URL.init(string:)), trackCount: list["song_ids"]?.array?.count)
        }
        let newAlbums = (albums?[path: "req", "data", "albums"]?.array ?? []).compactMap { album -> MusicCollection? in
            guard let mid = album["mid"]?.string, !mid.isEmpty, let name = album["name"]?.string, !name.isEmpty else { return nil }
            let singers = (album["singers"]?.array ?? []).compactMap { $0["name"]?.string }
            return MusicCollection(kind: .album, platform: .qq, collectionID: mid, title: MusicText.plain(name),
                                   subtitle: singers.joined(separator: " / "),
                                   artwork: URL(string: "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(mid).jpg"),
                                   year: album["release_time"]?.string.map { String($0.prefix(4)) })
        }
        return [(MusicBrowse.charts, top), (MusicBrowse.playlists, lists), (MusicBrowse.albums, newAlbums), (MusicBrowse.moreCharts, more)]
            .filter { !$0.1.isEmpty }
            .map { MusicBrowseSection(id: $0.0, title: MusicBrowse.title($0.0), collections: Array($0.1.prefix(MusicBrowse.shelfSize * 2))) }
    }
}

// MARK: - NetEase

extension NeteaseMusicCatalog: MusicBrowseSource {
    /// NetEase's charts (its official ones first), recommended playlists and new albums, from its own
    /// web API: none of it counts against GD Studio's budget. Charts are ordinary playlists there.
    public func browseSections() async throws -> [MusicBrowseSection] {
        async let charts = try? neteaseJSON(URL(string: "https://music.163.com/api/toplist")!)
        async let lists = try? neteaseJSON(MusicHTTP.url("https://music.163.com/api/personalized/playlist", [("limit", String(MusicBrowse.shelfSize))]))
        async let albums = try? neteaseJSON(MusicHTTP.url("https://music.163.com/api/album/new", [
            ("area", "ALL"), ("offset", "0"), ("limit", String(MusicBrowse.shelfSize)), ("total", "true"),
        ]))
        let answers = await (charts, lists, albums)
        guard answers.0 != nil || answers.1 != nil || answers.2 != nil else {
            throw MusicProviderError.invalidResponse("NetEase browse: no answer")
        }
        return Self.parseBrowse(charts: answers.0, playlists: answers.1, albums: answers.2)
    }

    static func parseBrowse(charts: JSONValue?, playlists: JSONValue?, albums: JSONValue?) -> [MusicBrowseSection] {
        var top: [MusicCollection] = [], more: [MusicCollection] = []
        for chart in charts?["list"]?.array ?? [] {
            guard let list = playlist(chart) else { continue }
            // The official charts (soaring, new, original, hot) carry a type; the rest are by genre or partner.
            if chart["ToplistType"]?.string?.isEmpty == false { top.append(list) } else { more.append(list) }
        }
        let lists = (playlists?["result"]?.array ?? []).compactMap(playlist)
        let newAlbums = (albums?["albums"]?.array ?? []).compactMap(album)
        return [(MusicBrowse.charts, top), (MusicBrowse.playlists, lists), (MusicBrowse.albums, newAlbums), (MusicBrowse.moreCharts, more)]
            .filter { !$0.1.isEmpty }
            .map { MusicBrowseSection(id: $0.0, title: MusicBrowse.title($0.0), collections: Array($0.1.prefix(MusicBrowse.shelfSize * 2))) }
    }
}

import Foundation
import TVServices

/// Top Shelf: the Discover featured carousel, from the same public catalog feed the page reads.
/// Self-contained on purpose: no App Group or shared container (signing services rename those, which
/// left other sideloaded apps' shelves "Unavailable"), and no TVCore link, whose decoders an extension
/// must not load. When every feed fails the shelf keeps the app's static Top Shelf image.
///
/// R28: the shelf showed only that static image. Three things were wrong or fragile here: items carried
/// a display action but no play action (the carousel templates' two buttons are Play and More Info, so
/// both actions are set now, to the same detail link); the two feeds were tried one after another on a
/// session with the default 60 s timeout, so a slow or unreachable catalog outlived the short time the
/// system gives an extension and the completion never landed; and nothing was kept between calls, so
/// every focus paid that fetch again. Now both feeds race with a short timeout, the last good items are
/// kept in the extension's own defaults, a fresh copy answers at once while a refresh runs behind it,
/// and a stale copy still answers when the network cannot.
final class TopShelfProvider: TVTopShelfContentProvider {
    /// TMDBMatch's catalog endpoint (Sources/TVCore/TMDBMatch.swift). Duplicated rather than shared:
    /// the file it lives in pulls in the whole core.
    private static let endpoint = URL(string: "https://yingxia-tmdb.getmegaportal.com/v1/catalog")!
    private static let cacheKey = "topshelf.items.v1"
    private static let cacheDateKey = "topshelf.items.v1.date"
    /// A cached copy younger than this answers immediately; the refresh behind it asks the system to
    /// re-query when it lands new items.
    private static let freshWindow: TimeInterval = 6 * 60 * 60
    /// The system gives an extension little time; a feed that has not answered by then is not waited for.
    /// R29: 5 s was too tight — the catalog's first answer alone measured over 4 s, so on the
    /// viewer's network every fetch timed out and the shelf stayed the static image.
    private static let fetchTimeout: TimeInterval = 15

    override func loadTopShelfContent(completionHandler: @escaping @Sendable ((any TVTopShelfContent)?) -> Void) {
        // R29: never answer nil. The last good items, or the bundled featured set on a first
        // install, answer at once; the live fetch runs behind the answer and asks the system to
        // re-query when it lands. Waiting on the network first is what left only the static
        // image: a slow catalog outlived the extension's budget and nothing was shown at all.
        let cached = Self.cachedItems()
        completionHandler(Self.content(cached?.items ?? Self.bundledItems))
        if let cached, Date().timeIntervalSince(cached.date) < Self.freshWindow { return }
        Task.detached {
            if let items = await Self.fetchItems() {
                Self.cache(items)
                TVTopShelfContentProvider.topShelfContentDidChange()
            }
        }
    }

    private static func content(_ items: [Item]) -> (any TVTopShelfContent)? {
        let entries = items.filter { $0.backdrop != nil }.prefix(10).map(entry)
        return entries.isEmpty ? nil : TVTopShelfCarouselContent(style: .details, items: entries)
    }

    private static func entry(_ item: Item) -> TVTopShelfCarouselItem {
        let entry = TVTopShelfCarouselItem(identifier: "\(item.mediaType):\(item.id)")
        entry.title = item.name
        if let overview = item.overview, !overview.isEmpty { entry.summary = overview }
        let image = item.backdrop ?? item.poster
        entry.setImageURL(image, for: .screenScale1x)
        entry.setImageURL(image, for: .screenScale2x)
        if let url = TopShelfLink.url(TopShelfLink.Fields(type: item.mediaType, id: item.id, name: item.name,
                                                          original: item.originalName ?? "", year: item.year,
                                                          poster: item.poster, backdrop: item.backdrop)) {
            // Both of the carousel's buttons: Play and More Info open the title's detail, where its
            // sources are; there is no direct-play address for a catalog title.
            entry.displayAction = TVTopShelfAction(url: url)
            entry.playAction = TVTopShelfAction(url: url)
        }
        return entry
    }

    /// The featured charts first, trending as the carousel's fallback, like Discover's own (#631) —
    /// but asked together, so a dead featured feed does not spend the whole budget before trending.
    private static func fetchItems() async -> [Item]? {
        await withTaskGroup(of: (String, [Item]?).self) { group in
            for feed in ["featured", "trending"] {
                group.addTask { (feed, try? await items(feed)) }
            }
            var byFeed: [String: [Item]] = [:]
            for await (feed, items) in group {
                if let items, items.contains(where: { $0.backdrop != nil }) { byFeed[feed] = items }
                // Featured answering settles it; trending alone waits for featured to fail first.
                if byFeed["featured"] != nil { group.cancelAll(); break }
            }
            return byFeed["featured"] ?? byFeed["trending"]
        }
    }

    private static func items(_ feed: String) async throws -> [Item] {
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "feed", value: feed), URLQueryItem(name: "page", value: "1"),
                            URLQueryItem(name: "language", value: language)]
        var request = URLRequest(url: parts.url!, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: fetchTimeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The original Yingxia agent, never XiMPlayer: the catalog Worker 404s any
        // agent containing "ximplayer" (see TMDBMatch.makeRequest in the app).
        request.setValue("Yingxia/1.8.34", forHTTPHeaderField: "User-Agent")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = fetchTimeout
        configuration.timeoutIntervalForResource = fetchTimeout
        configuration.waitsForConnectivity = false
        let (data, response) = try await URLSession(configuration: configuration).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Page.self, from: data).items
    }

    // MARK: - The extension's own cache

    private static func cachedItems() -> (items: [Item], date: Date)? {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: cacheKey),
              let items = try? JSONDecoder().decode([Item].self, from: data), !items.isEmpty else { return nil }
        return (items, defaults.object(forKey: cacheDateKey) as? Date ?? .distantPast)
    }

    private static func cache(_ items: [Item]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        let defaults = UserDefaults.standard
        defaults.set(data, forKey: cacheKey)
        defaults.set(Date(), forKey: cacheDateKey)
    }

    /// TMDB's language for the device's, the mapping TMDBMatch.language uses.
    private static var language: String {
        let code = Locale.preferredLanguages.first ?? "en"
        if code.hasPrefix("zh-Hant") || code.hasPrefix("zh-TW") || code.hasPrefix("zh-HK") { return "zh-TW" }
        if code.hasPrefix("zh") { return "zh-CN" }
        if code.hasPrefix("ja") { return "ja-JP" }
        return "en-US"
    }

    /// A featured set baked into the extension (R29), so a first install — or a catalog the
    /// television cannot reach — still shows the carousel instead of the static image. The live
    /// fetch replaces it as soon as it lands; titles may age, which beats an empty shelf.
    private static let bundledItems: [Item] =
        (try? JSONDecoder().decode([Item].self, from: Data(bundledJSON.utf8))) ?? []
    private static let bundledJSON = #"""[{"id": 1623160, "mediaType": "movie", "name": "以他人之名", "originalName": "En nombre de otro", "year": 2026, "overview": "一名男子走进警局自首，却很快揭露一场更大的阴谋，将众人卷入一场与离奇谋杀案有关的诡谲游戏。", "poster": "https://images.tmdb.org/t/p/w500/otf6KSuCRVil4ZkQfNuMd0gYnNF.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/o8lwVSOsDpSrnxPi3C10lx1bPj3.jpg"}, {"id": 310818, "mediaType": "tv", "name": "云初令", "originalName": "云初令", "year": 2026, "overview": "前世，勋贵之女云初下嫁寒门，为夫君筹谋、为夫家遮风挡雨，却换来背叛毒杀与满门血祭。她发誓，若有来生，必让背叛者尝尽百倍之苦。她拼尽全力挣脱无限命运循环，重生归来，以温婉为刃、冷意为盾，步步为营，暗中搅动朝局风云。她要让欺她之人血债血偿，也要在这乱世之中，为自己而活。", "poster": "https://images.tmdb.org/t/p/w500/c3vQmkd9ZI2zunuZVwTau82Qtxs.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/mNff4Cv49lmJRBqZNAOpWbPUjCw.jpg"}, {"id": 1401459, "mediaType": "movie", "name": "峡湾", "originalName": "Fjord", "year": 2026, "overview": "一对虔诚的罗马尼亚裔挪威夫妇带着五个孩子搬到挪威一座小镇，与邻居逐渐熟络。然而，当女儿带着不明伤痕出现在学校，夫妇二人因涉嫌虐待孩子而受到调查。", "poster": "https://images.tmdb.org/t/p/w500/wPehV9BD0hnhoXSTyV7uslaqUEu.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/rCYzSP07jCA1HuFvrwgaEAPHitT.jpg"}, {"id": 304083, "mediaType": "tv", "name": "此刻的生活", "originalName": "此刻的生活", "year": 2026, "overview": "北京中产夫妻陈岩与宋河为提升家庭生活品质，决定贷款购买别墅。精于投资的陈岩借此进入上流社交圈，却逐渐发现光鲜生活背后的种种隐情。", "poster": "https://images.tmdb.org/t/p/w500/fAbq9BIAipy7NrxX6nPJS0zGNbI.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/k9KsRE7JHrzg1Hb7tfLNxOFF7CL.jpg"}, {"id": 940009, "mediaType": "movie", "name": "雷·古恩：黑暗星城", "originalName": "Ray Gunn", "year": 2026, "overview": "1939 年的平行未来世界，在地下乌托邦这座巨型城市，私家侦探雷蒙德·古恩被卷入一起牵涉外星人、谋杀和多媒体明星韦努斯·诺瓦的案件。", "poster": "https://images.tmdb.org/t/p/w500/ytFdjG6v1gytDfwIMPGcaDp5jJQ.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/un5fEbM3dDqe4V5i0z7VjKX6kmA.jpg"}, {"id": 279405, "mediaType": "tv", "name": "心诉", "originalName": "心诉", "year": 2026, "overview": "冷静理智的检察官徐如林在一次庭审中重逢了昔日徒弟罗迅，已经身为律师的罗迅与师父针锋相对，成了一对知己知彼的敌手。三年前因一桩旧案，罗迅离开检察院。她再次归来带着一个清晰的目标：打败徐如林。而徐如林坦然接招，二人屡屡交手。随着再遇与对垒，罗迅逐渐意识到徐如林的良苦用心，二人对峙的尖", "poster": "https://images.tmdb.org/t/p/w500/6wb8lo1pa8PZKHl9wI7SaLTQZ2T.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/oZhY9CSogvkBTeSixwOALOxYTSL.jpg"}, {"id": 1566225, "mediaType": "movie", "name": "谜底里的谜题", "originalName": "君のクイズ", "year": 2026, "overview": "改编自直木奖作家小川哲的获奖小说。影片由中村伦也主演，神木隆之介共演，讲述了直播答题节目“Q-1大奖赛”决赛中，答题王者三岛玲央目睹对手本庄绊在题目尚未读出的瞬间便精准答对并夺冠，随后为揭开这“零文字正答”背后的惊人真相而展开调查的故事。", "poster": "https://images.tmdb.org/t/p/w500/jJFtTgIarn6XgWHgLQ7AGi7jcYM.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/oxgAwVvCeQqqVE2hU9khwkDuc3L.jpg"}, {"id": 203483, "mediaType": "tv", "name": "两京十五日", "originalName": "两京十五日", "year": 2026, "overview": "该剧改编自马伯庸的同名小说，讲述了大明洪熙元年，当朝太子朱瞻基必须在15天内跑完两千两百余里路，从南京赶至北京去拯救自己，拯救大明的历史传奇故事。", "poster": "https://images.tmdb.org/t/p/w500/oqHkgdVFO9LpGnwTx0zXZcUJ82p.jpg", "backdrop": "https://images.tmdb.org/t/p/w1280/pFTGCQ3oVhFkuOCjnvCPeVsQBaL.jpg"}]"""#

    private struct Page: Decodable { let items: [Item] }
    /// The catalog item's fields the shelf uses (TMDBCatalog.Item's JSON).
    private struct Item: Codable {
        let id: Int
        let mediaType: String
        let name: String
        let originalName: String?
        let year: Int?
        let overview: String?
        let poster: URL?
        let backdrop: URL?
    }
}

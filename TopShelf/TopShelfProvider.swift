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
    private static let fetchTimeout: TimeInterval = 5

    override func loadTopShelfContent(completionHandler: @escaping @Sendable ((any TVTopShelfContent)?) -> Void) {
        let cached = Self.cachedItems()
        if let cached, Date().timeIntervalSince(cached.date) < Self.freshWindow {
            completionHandler(Self.content(cached.items))
            // Refresh behind the answer so the next focus is current; if it lands, the system re-queries.
            Task.detached {
                if let items = await Self.fetchItems() {
                    Self.cache(items)
                    TVTopShelfContentProvider.topShelfContentDidChange()
                }
            }
            return
        }
        Task {
            if let items = await Self.fetchItems() {
                Self.cache(items)
                completionHandler(Self.content(items))
            } else {
                completionHandler(cached.flatMap { Self.content($0.items) })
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

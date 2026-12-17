import TVServices

/// Top Shelf: the Discover featured carousel, from the same public catalog feed the page reads.
/// Self-contained on purpose: no App Group or shared container (signing services rename those, which
/// left other sideloaded apps' shelves "Unavailable"), and no TVCore link, whose decoders an extension
/// must not load. When every feed fails the shelf keeps the app's static Top Shelf image.
final class TopShelfProvider: TVTopShelfContentProvider {
    /// TMDBMatch's catalog endpoint (Sources/TVCore/TMDBMatch.swift). Duplicated rather than shared:
    /// the file it lives in pulls in the whole core.
    private static let endpoint = URL(string: "https://yingxia-tmdb.getmegaportal.com/v1/catalog")!

    override func loadTopShelfContent(completionHandler: @escaping @Sendable ((any TVTopShelfContent)?) -> Void) {
        Task { completionHandler(await Self.content()) }
    }

    private static func content() async -> (any TVTopShelfContent)? {
        // The featured charts first, trending as the carousel's fallback, like Discover's own (#631).
        for feed in ["featured", "trending"] {
            let entries = ((try? await Self.items(feed)) ?? []).filter { $0.backdrop != nil }.prefix(10).map(Self.entry)
            if !entries.isEmpty { return TVTopShelfCarouselContent(style: .details, items: entries) }
        }
        return nil
    }

    private static func entry(_ item: Item) -> TVTopShelfCarouselItem {
        let entry = TVTopShelfCarouselItem(identifier: "\(item.mediaType):\(item.id)")
        entry.title = item.name
        let image = item.backdrop ?? item.poster
        entry.setImageURL(image, for: .screenScale1x)
        entry.setImageURL(image, for: .screenScale2x)
        if let url = TopShelfLink.url(TopShelfLink.Fields(type: item.mediaType, id: item.id, name: item.name,
                                                          original: item.originalName ?? "", year: item.year,
                                                          poster: item.poster, backdrop: item.backdrop)) {
            entry.displayAction = TVTopShelfAction(url: url)
        }
        return entry
    }

    private static func items(_ feed: String) async throws -> [Item] {
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "feed", value: feed), URLQueryItem(name: "page", value: "1"),
                            URLQueryItem(name: "language", value: language)]
        let (data, response) = try await URLSession.shared.data(from: parts.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Page.self, from: data).items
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
    private struct Item: Decodable {
        let id: Int
        let mediaType: String
        let name: String
        let originalName: String?
        let year: Int?
        let poster: URL?
        let backdrop: URL?
    }
}

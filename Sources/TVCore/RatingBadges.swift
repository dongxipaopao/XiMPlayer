import Foundation

/// Douban's and IMDb's scores for one TMDB title, for the badges on Discover's poster cards.
/// Neither source has a public search that answers without a login, so both ids come from
/// Wikidata, which stores TMDB's id beside Douban's (P4529) and IMDb's (P345): one query for
/// both. A title a source doesn't know shows no badge for it; nothing falls back to TMDB's.
public enum RatingBadges {
    public struct Score: Codable, Hashable, Sendable {
        public let value: Double
        public let count: Int
    }
    public struct Scores: Codable, Hashable, Sendable {
        public let douban: Score?
        public let imdb: Score?
        /// Bangumi's score, for animation Douban has no score for.
        public let bangumi: Score?
        public init(douban: Score?, imdb: Score?, bangumi: Score? = nil) {
            self.douban = douban; self.imdb = imdb; self.bangumi = bangumi
        }
    }

    /// Fewer ratings than this say nothing.
    static let fewestRatings = 10
    private static let userAgent = "Yingxia/1 (https://yingxia.getmegaportal.com)"

    /// Both scores for a TMDB title, from the cache or the network; a source that doesn't know
    /// the title comes back nil. Nil itself on network failure, so the card just stays plain.
    public static func scores(tmdbID: Int, mediaType: TMDBMatch.MediaType, titles: [String] = [], year: Int? = nil, anime: Bool = false,
                              session: URLSession = .shared) async -> Scores? {
        let key = "v2-\(mediaType.rawValue)-\(tmdbID)"
        if let cached = Cache.read(key) { return cached.scores }
        // Wikidata links TMDB's id to Douban's and IMDb's; where it has no entry (or is blocked), Douban's own search by
        // the title fills the Douban score in, and Bangumi's search does for animation.
        let linked = try? await externalIDs(tmdbID: tmdbID, mediaType: mediaType, session: session)
        var doubanID = linked?.douban
        if doubanID == nil {
            for title in titles where !title.isEmpty {
                if let id = try? await DoubanRating.suggestID(title: title, year: year, session: session) { doubanID = id; break }
            }
        }
        async let douban = doubanScore(id: doubanID, mediaType: mediaType, session: session)
        async let imdb = imdbScore(id: linked?.imdb, session: session)
        let first = await Scores(douban: douban, imdb: imdb)
        var bangumi: Score?
        if anime, first.douban == nil {
            for title in titles where !title.isEmpty {
                if let score = await bangumiScore(title: title, year: year, session: session) { bangumi = score; break }
            }
        }
        let scores = Scores(douban: first.douban, imdb: first.imdb, bangumi: bangumi)
        let found = scores.douban != nil || scores.imdb != nil || scores.bangumi != nil
        // Offline (Wikidata unreachable and nothing found): ask again next time.
        if !found, linked == nil { return nil }
        Cache.write(key, Entry(scores: scores, date: Date(), lasts: found ? 2 * 86_400 : 7 * 86_400))
        return scores
    }

    /// Bangumi's score for an animation by name, from its public search (free, unsigned, a User-Agent asked for).
    static func bangumiScore(title: String, year: Int?, session: URLSession) async -> Score? {
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, let encoded = wanted.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.bgm.tv/search/subject/\(encoded)?type=2&responseGroup=small&max_results=6") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parseBangumi(data, title: wanted, year: year)
    }

    /// The score of the search result that names the title (and, when known, airs within a year of it).
    static func parseBangumi(_ data: Data, title: String, year: Int?) -> Score? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let list = root["list"] as? [[String: Any]] else { return nil }
        func simple(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let wanted = simple(title)
        guard !wanted.isEmpty else { return nil }
        struct Subject { let names: [String]; let year: Int?; let score: Score? }
        let subjects: [Subject] = list.map { row in
            let names = [row["name_cn"] as? String, row["name"] as? String].compactMap { $0 }.map(simple).filter { !$0.isEmpty }
            let rating = row["rating"] as? [String: Any]
            let score = (rating?["score"] as? NSNumber).flatMap { value -> Score? in
                let count = (rating?["total"] as? NSNumber)?.intValue ?? 0
                return value.doubleValue > 0 && count >= fewestRatings ? Score(value: value.doubleValue, count: count) : nil
            }
            return Subject(names: names, year: (row["air_date"] as? String).flatMap { Int($0.prefix(4)) }, score: score)
        }
        func named(_ subject: Subject) -> Bool { subject.names.contains { $0 == wanted || $0.hasPrefix(wanted) || wanted.hasPrefix($0) } }
        if let year, let match = subjects.first(where: { named($0) && $0.year.map { abs($0 - year) <= 1 } == true && $0.score != nil }) { return match.score }
        return year == nil ? subjects.first(where: { named($0) && $0.score != nil })?.score : nil
    }

    /// The Douban and IMDb ids Wikidata keeps beside the TMDB id (P4947 films, P4983 series).
    static func externalIDs(tmdbID: Int, mediaType: TMDBMatch.MediaType, session: URLSession) async throws -> (douban: String?, imdb: String?) {
        let property = mediaType == .movie ? "P4947" : "P4983"
        let query = "SELECT ?d ?i WHERE { ?s wdt:\(property) \"\(tmdbID)\" . OPTIONAL { ?s wdt:P4529 ?d } OPTIONAL { ?s wdt:P345 ?i } } LIMIT 1"
        var parts = URLComponents(string: "https://query.wikidata.org/sparql")!
        parts.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "format", value: "json")]
        var request = URLRequest(url: parts.url!, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/sparql-results+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TVError.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = (root["results"] as? [String: Any])?["bindings"] as? [[String: Any]] else { return (nil, nil) }
        let row = rows.first ?? [:]
        let douban = ((row["d"] as? [String: Any])?["value"] as? String).flatMap { !$0.isEmpty && $0.allSatisfy(\.isNumber) ? $0 : nil }
        let imdb = ((row["i"] as? [String: Any])?["value"] as? String).flatMap {
            $0.range(of: #"^tt[0-9]{5,12}$"#, options: .regularExpression) != nil ? $0 : nil
        }
        return (douban, imdb)
    }

    /// Douban's score, from the API its mobile site uses, with its Referer, on the device.
    static func doubanScore(id: String?, mediaType: TMDBMatch.MediaType, session: URLSession) async -> Score? {
        guard let id else { return nil }
        let path = mediaType == .movie ? "movie" : "tv"
        var request = URLRequest(url: URL(string: "https://m.douban.com/rexxar/api/v2/\(path)/\(id)")!, timeoutInterval: 15)
        request.setValue(DoubanCatalog.referer, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rating = root["rating"] as? [String: Any],
              let value = (rating["value"] as? NSNumber)?.doubleValue, value > 0,
              let count = (rating["count"] as? NSNumber)?.intValue, count >= fewestRatings else { return nil }
        return Score(value: value, count: count)
    }

    /// IMDb's score, from the GraphQL its own site uses, without a key.
    static func imdbScore(id: String?, session: URLSession) async -> Score? {
        guard let id else { return nil }
        let query = "query { title(id: \"\(id)\") { ratingsSummary { aggregateRating voteCount } } }"
        var request = URLRequest(url: URL(string: "https://api.graphql.imdb.com/")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.imdb.com", forHTTPHeaderField: "Origin")
        request.setValue("https://www.imdb.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let summary = ((root["data"] as? [String: Any])?["title"] as? [String: Any])?["ratingsSummary"] as? [String: Any],
              let value = (summary["aggregateRating"] as? NSNumber)?.doubleValue, value > 0,
              let count = (summary["voteCount"] as? NSNumber)?.intValue, count >= fewestRatings else { return nil }
        return Score(value: value, count: count)
    }

    /// "豆瓣 8.7  IMDb 7.9" for a caption line; empty when neither source knows the title.
    public static func line(_ scores: Scores) -> String {
        var parts: [String] = []
        if let douban = scores.douban { parts.append(L10n.text("Douban") + " " + String(format: "%.1f", douban.value)) }
        if let imdb = scores.imdb { parts.append("IMDb " + String(format: "%.1f", imdb.value)) }
        if let bangumi = scores.bangumi { parts.append("Bangumi " + String(format: "%.1f", bangumi.value)) }
        return parts.joined(separator: "  ")
    }

    // MARK: Cache

    struct Entry: Codable {
        let scores: Scores?
        let date: Date
        let lasts: TimeInterval
    }

    /// Scores move slowly: kept on the device for a couple of days. A title no source knows is
    /// remembered longer, so a shelf doesn't ask Wikidata again each time it shows.
    enum Cache {
        private static let defaultsKey = "rating.badges.v1"
        private static let lock = NSLock()

        static func read(_ key: String) -> Entry? {
            lock.withLock {
                guard let entry = load()[key], entry.date.addingTimeInterval(entry.lasts) > Date() else { return nil }
                return entry
            }
        }

        static func write(_ key: String, _ entry: Entry) {
            lock.withLock {
                var all = load().filter { $0.value.date.addingTimeInterval($0.value.lasts) > Date() }
                all[key] = entry
                if all.count > 400 { all = Dictionary(uniqueKeysWithValues: all.sorted { $0.value.date > $1.value.date }.prefix(400).map { ($0.key, $0.value) }) }
                if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: defaultsKey) }
            }
        }

        private static func load() -> [String: Entry] {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
        }
    }
}

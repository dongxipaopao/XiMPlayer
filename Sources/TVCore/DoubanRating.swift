import Foundation

/// A title's Douban score (#505), for the TMDB match a page already has. Douban has no public search that
/// answers without a login, so the id comes from Wikidata, which stores TMDB's id and Douban's side by side
/// (P4947 for films, P4983 for series, P4529 for Douban). Many titles have no entry; then there's no score.
/// The score is read from the API Douban's mobile site uses, with its Referer, on the device.
public enum DoubanRating {
    public struct Score: Codable, Hashable, Sendable {
        public let value: Double
        public let count: Int
    }

    /// Fewer ratings than this say nothing.
    static let fewestRatings = 10
    private static let userAgent = "Yingxia/1 (https://yingxia.getmegaportal.com)"

    /// The score for a TMDB title, from the cache or the network; nil when Douban doesn't know it.
    public static func score(tmdbID: Int, mediaType: TMDBMatch.MediaType, session: URLSession = .shared) async -> Score? {
        let key = "\(mediaType.rawValue)-\(tmdbID)"
        if let cached = Cache.read(key) { return cached.score }
        do {
            guard let id = try await doubanID(tmdbID: tmdbID, mediaType: mediaType, session: session) else {
                Cache.write(key, Entry(score: nil, date: Date(), lasts: 7 * 86_400))
                return nil
            }
            let score = try await fetchScore(id: id, mediaType: mediaType, session: session)
            Cache.write(key, Entry(score: score, date: Date(), lasts: score == nil ? 86_400 : 2 * 86_400))
            return score
        } catch {
            return nil   // offline, or Douban is limiting this address: ask again next time
        }
    }

    /// The Douban id for a TMDB title, used by the trailer lookup, which then asks Douban's mobile API
    /// whether it lists a trailer. Douban's own suggest search answers first: it is reachable where
    /// Wikidata, the fallback that links TMDB's id and Douban's, is blocked. Each of `titles` (a work's
    /// name in every language the page has) is tried in turn.
    public static func trailerID(tmdbID: Int, mediaType: TMDBMatch.MediaType, titles: [String] = [], year: Int? = nil, session: URLSession = .shared) async -> String? {
        for title in titles {
            if let id = try? await suggestID(title: title, year: year, session: session) { return id }
        }
        return try? await doubanID(tmdbID: tmdbID, mediaType: mediaType, session: session)
    }

    static func doubanID(tmdbID: Int, mediaType: TMDBMatch.MediaType, session: URLSession) async throws -> String? {
        let property = mediaType == .movie ? "P4947" : "P4983"
        let query = "SELECT ?d WHERE { ?s wdt:\(property) \"\(tmdbID)\"; wdt:P4529 ?d } LIMIT 1"
        var parts = URLComponents(string: "https://query.wikidata.org/sparql")!
        parts.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "format", value: "json")]
        var request = URLRequest(url: parts.url!, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/sparql-results+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TVError.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        return parseID(data)
    }

    /// Douban's suggest search, the one its movie site's search box uses: free, unsigned, and reachable
    /// where Wikidata is blocked. Series appear season by season ("怪奇物语 第一季"), so a name matches
    /// by prefix and the year, when known, picks the right one.
    static func suggestID(title: String, year: Int?, session: URLSession) async throws -> String? {
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        var parts = URLComponents(string: "https://movie.douban.com/j/subject_suggest")!
        parts.queryItems = [URLQueryItem(name: "q", value: wanted)]
        var request = URLRequest(url: parts.url!, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TVError.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        return parseSuggest(data, title: wanted, year: year)
    }

    static func parseSuggest(_ data: Data, title: String, year: Int?) -> String? {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let wanted = simplify(title)
        guard !wanted.isEmpty else { return nil }
        struct Subject { let id: String; let names: [String]; let year: Int? }
        let subjects: [Subject] = rows.compactMap { row in
            // "movie" covers series too; the other types name people and awards, which hold no trailer.
            guard row["type"] as? String == "movie", let id = row["id"] as? String, !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
            let names = [row["title"] as? String, row["sub_title"] as? String].compactMap { $0 }.map(simplify).filter { !$0.isEmpty }
            return Subject(id: id, names: names, year: (row["year"] as? String).flatMap(Int.init))
        }
        func named(_ subject: Subject) -> Bool {
            subject.names.contains { $0 == wanted || $0.hasPrefix(wanted) || wanted.hasPrefix($0) }
        }
        if let year, let match = subjects.first(where: { named($0) && $0.year.map { abs($0 - year) <= 1 } == true }) { return match.id }
        return subjects.first(where: named)?.id
    }

    /// Letters and digits only, lowercase: spacing and punctuation differences don't lose a match.
    static func simplify(_ value: String) -> String {
        String(value.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func parseID(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = (root["results"] as? [String: Any])?["bindings"] as? [[String: Any]],
              let value = (rows.first?["d"] as? [String: Any])?["value"] as? String,
              !value.isEmpty, value.allSatisfy(\.isNumber) else { return nil }
        return value
    }

    static func fetchScore(id: String, mediaType: TMDBMatch.MediaType, session: URLSession) async throws -> Score? {
        let path = mediaType == .movie ? "movie" : "tv"
        var request = URLRequest(url: URL(string: "https://m.douban.com/rexxar/api/v2/\(path)/\(id)")!, timeoutInterval: 15)
        request.setValue(DoubanCatalog.referer, forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return nil }
        guard status == 200 else { throw TVError.http(status) }
        return parseScore(data)
    }

    static func parseScore(_ data: Data) -> Score? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rating = root["rating"] as? [String: Any],
              let value = (rating["value"] as? NSNumber)?.doubleValue, value > 0,
              let count = (rating["count"] as? NSNumber)?.intValue, count >= fewestRatings else { return nil }
        return Score(value: value, count: count)
    }

    // MARK: Cache

    struct Entry: Codable {
        let score: Score?
        let date: Date
        let lasts: TimeInterval
    }

    /// Scores move slowly and Douban limits busy addresses: kept on the device for a day or two. A title with no
    /// Douban entry is remembered longer, so a page doesn't ask Wikidata again each time.
    enum Cache {
        private static let defaultsKey = "douban.ratings"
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
                if all.count > 300 { all = Dictionary(uniqueKeysWithValues: all.sorted { $0.value.date > $1.value.date }.prefix(300).map { ($0.key, $0.value) }) }
                if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: defaultsKey) }
            }
        }

        private static func load() -> [String: Entry] {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
        }
    }
}

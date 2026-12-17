import Foundation

/// The link a Top Shelf item opens, built by the Top Shelf extension and read by the app:
/// ximplayer://discover/<movie|tv>/<TMDB id>?name=...&original=...&year=...&poster=...&backdrop=...
/// Pure Foundation: the extension compiles this file alone rather than linking TVCore, whose decoders
/// an extension must not load. The display fields ride along so the detail page has something to show
/// before the catalog answers.
public enum TopShelfLink {
    public static let scheme = "ximplayer"
    public static let host = "discover"

    public struct Fields: Equatable, Sendable {
        public let type: String
        public let id: Int
        public let name: String
        public let original: String
        public let year: Int?
        public let poster: URL?
        public let backdrop: URL?
        public init(type: String, id: Int, name: String, original: String, year: Int?, poster: URL?, backdrop: URL?) {
            self.type = type; self.id = id; self.name = name; self.original = original
            self.year = year; self.poster = poster; self.backdrop = backdrop
        }
    }

    public static func url(_ fields: Fields) -> URL? {
        guard !fields.type.isEmpty, fields.id > 0 else { return nil }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.path = "/\(fields.type)/\(fields.id)"
        var query = [URLQueryItem(name: "name", value: fields.name)]
        if !fields.original.isEmpty { query.append(URLQueryItem(name: "original", value: fields.original)) }
        if let year = fields.year { query.append(URLQueryItem(name: "year", value: String(year))) }
        if let poster = fields.poster { query.append(URLQueryItem(name: "poster", value: poster.absoluteString)) }
        if let backdrop = fields.backdrop { query.append(URLQueryItem(name: "backdrop", value: backdrop.absoluteString)) }
        parts.queryItems = query
        return parts.url
    }

    public static func fields(_ url: URL) -> Fields? {
        guard url.scheme == scheme, url.host == host else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 2, let id = Int(parts[1]) else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        return Fields(type: String(parts[0]), id: id, name: value("name") ?? "", original: value("original") ?? "",
                      year: value("year").flatMap(Int.init),
                      poster: value("poster").flatMap { URL(string: $0) },
                      backdrop: value("backdrop").flatMap { URL(string: $0) })
    }
}

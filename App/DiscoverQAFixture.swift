#if DEBUG
import Foundation
import TVCore

/// QA only (`-qaDiscoverOpen fixture`): an actor and two titles that the Discover pages show without asking TMDB, so the
/// path title -> cast -> actor -> work can be driven and screenshotted offline. The first title lists the actor in its
/// cast, and the actor lists twelve works, the first of which is the second title.
@MainActor enum DiscoverQAFixture {
    static var offline: Bool { ["fixture", "person"].contains(UserDefaults.standard.string(forKey: "qaDiscoverOpen")) }
    private static let art = "http://127.0.0.1:8776/poster.png"
    private static let actorID = 7001

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(json.utf8))
    }
    private static func details(_ id: Int, _ name: String, cast: String) -> TMDBMatch.Details? {
        decode(TMDBMatch.Details.self, """
        {"mediaType":"movie","id":\(id),"name":"\(name)","originalName":"\(name)","tagline":"","overview":"QA fixture title.",
         "year":2023,"genres":["Drama"],"voteCount":10,"countries":["CN"],"poster":"\(art)","backdrop":"\(art)",
         "cast":[\(cast)],"crew":[],"networks":[],"seasons":[],"link":"https://example.invalid/\(id)"}
        """)
    }
    /// Seeds the detail cache the pages read first.
    static func seed() {
        let cast = (0..<8).map { #"{"id":\#($0 == 0 ? actorID : 7100 + $0),"name":"QA Actor \#($0)","role":"Role \#($0)","profile":"\#(art)"}"# }.joined(separator: ",")
        if let value = details(9001, "QA Title One", cast: cast) { DiscoverDetailCache.values["movie:9001"] = value }
        if let value = details(9002, "QA Title Two", cast: cast) { DiscoverDetailCache.values["movie:9002"] = value }
    }
    static var firstItem: TMDBCatalog.Item {
        TMDBCatalog.Item(id: 9001, mediaType: .movie, name: "QA Title One", originalName: "QA Title One", year: 2023, overview: "", poster: URL(string: art),
                         backdrop: URL(string: art), rating: 7, genreIDs: [])
    }
    static func person(_ id: Int) -> TMDBCatalog.PersonProfile? {
        guard offline else { return nil }
        let works = (0..<12).map { index in
            #"{"item":{"id":\#(9002 + index),"mediaType":"movie","name":"QA Title \#(index + 2)","originalName":"QA Title \#(index + 2)","year":2023,"overview":"","poster":"\#(art)","genreIDs":[18]},"date":"2023-01-01","roles":["Role"],"departments":["Acting"]}"#
        }.joined(separator: ",")
        return decode(TMDBCatalog.PersonProfile.self, """
        {"id":\(id),"name":"QA Actor 0","profile":"\(art)","biography":"A fixture biography.","birthday":null,"birthplace":"","department":"Acting","instagram":null,"works":[\(works)]}
        """)
    }
}
#endif

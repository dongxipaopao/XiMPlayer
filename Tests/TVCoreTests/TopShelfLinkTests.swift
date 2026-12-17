import Foundation
import Testing
@testable import TVCore

@Suite struct TopShelfLinkTests {
    @Test func aLinkRoundTripsItsFields() throws {
        let fields = TopShelfLink.Fields(type: "movie", id: 693134, name: "沙丘2", original: "Dune: Part Two",
                                         year: 2024, poster: URL(string: "https://img.example/p.jpg"),
                                         backdrop: URL(string: "https://img.example/b.jpg"))
        let url = try #require(TopShelfLink.url(fields))
        #expect(url.scheme == "ximplayer" && url.host == "discover" && url.path == "/movie/693134")
        #expect(TopShelfLink.fields(url) == fields)
    }

    @Test func optionalFieldsDropOut() throws {
        let fields = TopShelfLink.Fields(type: "tv", id: 1, name: "X", original: "", year: nil, poster: nil, backdrop: nil)
        let url = try #require(TopShelfLink.url(fields))
        #expect(TopShelfLink.fields(url) == fields)
    }

    @Test func fieldsReadBackAsACatalogItem() throws {
        let fields = TopShelfLink.Fields(type: "tv", id: 42, name: "N", original: "O", year: 2025,
                                         poster: URL(string: "https://img.example/p.jpg"), backdrop: nil)
        let item = try #require(fields.catalogItem())
        #expect(item.id == 42 && item.mediaType == .tv && item.name == "N" && item.originalName == "O")
        #expect(item.year == 2025 && item.poster == URL(string: "https://img.example/p.jpg") && item.backdrop == nil)
        #expect(TopShelfLink.Fields(type: "podcast", id: 1, name: "", original: "", year: nil, poster: nil, backdrop: nil).catalogItem() == nil)
    }

    @Test func otherLinksAndBadPathsReadAsNil() {
        #expect(TopShelfLink.fields(URL(string: "ximplayer://import/https://example.com")!) == nil)
        #expect(TopShelfLink.fields(URL(string: "other://discover/movie/1")!) == nil)
        #expect(TopShelfLink.fields(URL(string: "ximplayer://discover/movie/notanumber")!) == nil)
        #expect(TopShelfLink.fields(URL(string: "ximplayer://discover/movie")!) == nil)
        #expect(TopShelfLink.url(TopShelfLink.Fields(type: "", id: 0, name: "", original: "", year: nil, poster: nil, backdrop: nil)) == nil)
    }
}

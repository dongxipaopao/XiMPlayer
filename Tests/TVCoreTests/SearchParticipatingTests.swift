import Testing
@testable import TVCore

@Test @MainActor func participatingSourcesDefaultAllAndFilterChecked() {
    let sites = ["a", "b", "c"].map { Site(key: $0, name: $0, type: 1, api: "https://example.com", raw: [:]) }
    #expect(SearchModel.participating(sites, selected: nil).map(\.key) == ["a", "b", "c"])
    #expect(SearchModel.participating(sites, selected: []).isEmpty)
    #expect(SearchModel.participating(sites, selected: ["b"]).map(\.key) == ["b"])
    #expect(SearchModel.participating(sites, selected: ["a", "c"]).map(\.key) == ["a", "c"])
}

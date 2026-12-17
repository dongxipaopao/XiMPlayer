import Foundation
import Testing
@testable import TVCore

private func source(_ key: String, _ name: String) -> Site { Site(key: key, name: name, type: 1, api: "https://x.example/" + key, raw: [:]) }

@Test func duplicateSourcesAreToldApartByTheirOwnName() {
    #expect(SourceDuplicates.identity("🌕┃片单┃精选") == "片单")
    #expect(SourceDuplicates.identity("Foo Movies") == "foomovies")
}

@Test func theSlowerOfTwoSourcesWithTheSameNameIsTheExtra() {
    let a = source("a", "🎬 光速资源"), b = source("b", "光速资源 | 备用"), c = source("c", "别的")
    #expect(SourceDuplicates.extras([a, b, c]).map(\.key) == ["b"])
    let fastB: (Site) -> Double? = { $0.key == "b" ? 0.5 : ($0.key == "a" ? 3 : nil) }
    #expect(SourceDuplicates.extras([a, b, c], latency: fastB).map(\.key) == ["a"])
    #expect(SourceDuplicates.extras([c]).isEmpty)
}

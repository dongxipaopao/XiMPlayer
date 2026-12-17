import Foundation

extension TopShelfLink.Fields {
    /// The catalog item the link stands for, with the fields the link carried: the detail page opens on
    /// them while the catalog answers. TVCore-only: the Top Shelf extension compiles TopShelfLink alone.
    public func catalogItem() -> TMDBCatalog.Item? {
        guard let mediaType = TMDBMatch.MediaType(rawValue: type) else { return nil }
        return TMDBCatalog.Item(id: id, mediaType: mediaType, name: name, originalName: original, year: year,
                                overview: "", poster: poster, backdrop: backdrop, rating: nil, genreIDs: [])
    }
}

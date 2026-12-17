import SwiftUI
import TVCore

/// A page of the music catalog opened from Now Playing: the artist the song names, or its album.
enum MusicPagePick: Identifiable, Hashable {
    case artist(String)
    case album(title: String, artist: String?)

    var id: String {
        switch self {
        case .artist(let name): "artist:" + name
        case .album(let title, let artist): "album:" + title + "|" + (artist ?? "")
        }
    }
}

/// The path of the stack a Now Playing page opens in. As the app's own stacks do, one opener for its whole life.
@MainActor @Observable private final class MusicPagePath {
    var path = NavigationPath()
    @ObservationIgnored private(set) lazy var opener = RouteOpener { [weak self] in self?.path.append($0) }
}

/// An artist or album page over Now Playing, in a stack of its own so the albums and songs on it open further pages.
struct MusicPageSheet: View {
    let pick: MusicPagePick
    @Environment(\.dismiss) private var dismiss
    @State private var stack = MusicPagePath()

    var body: some View {
        NavigationStack(path: $stack.path) {
            root
                .routeDestinations()
                #if os(iOS)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { Button(L10n.text("Done")) { dismiss() } }
                }
                #endif
        }
        .environment(\.openRoute, stack.opener)
    }

    @ViewBuilder private var root: some View {
        switch pick {
        case .artist(let name): MusicArtistView(name: name)
        case .album(let title, let artist): MusicAlbumLookupView(title: title, artist: artist)
        }
    }
}

/// An album named by a song: found in the catalogs by its title and artist, then shown as any album is, with its songs.
struct MusicAlbumLookupView: View {
    let title: String
    let artist: String?
    @State private var search: MusicSearchModel?

    var body: some View {
        Group {
            if let match = Self.best(search?.collections ?? [], title: title, artist: artist), search?.busy == false {
                MusicCollectionView(collection: match).id(match.id)
            } else if search?.busy == false, search != nil {
                EmptyResults(symbol: "square.stack", title: L10n.text("No Matching Albums"), message: title, fills: true)
                    .screenBackdrop()
                    .screenTitle(title)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).screenBackdrop().screenTitle(title)
            }
        }
        .task {
            guard search == nil else { return }
            let model = MusicSearchModel(catalogs: MusicSearchModel.defaultCatalogs() + [MusicExtensionCatalog()], kind: .albums)
            search = model
            model.search([title, artist].compactMap { $0 }.joined(separator: " "), kind: .albums, immediately: true)
        }
    }

    /// The album with the song's album title, by the song's artist when several carry that title; else the first whose
    /// title holds it. The catalogs' ranking breaks ties.
    static func best(_ collections: [MusicCollection], title: String, artist: String?) -> MusicCollection? {
        let wanted = MusicMatching.normalize(title)
        guard !wanted.isEmpty else { return nil }
        let singer = artist.map(MusicMatching.normalize) ?? ""
        let exact = collections.filter { MusicMatching.normalize($0.title) == wanted }
        if !singer.isEmpty, let match = exact.first(where: { MusicMatching.normalize($0.subtitle ?? "").contains(singer) }) { return match }
        if let match = exact.first { return match }
        return collections.first { MusicMatching.normalize($0.title).contains(wanted) }
    }
}

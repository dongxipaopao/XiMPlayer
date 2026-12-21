import SwiftUI
import TVCore

#if os(macOS) || os(tvOS)

/// Search results in rows, as Music on the Mac and Spotify on Apple TV lay them out: albums and
/// playlists as rows of covers, songs as columns of a few rows, each scrolling sideways. On the
/// Mac a row's title opens all of it; on Apple TV See All, left of the first cover, does.
struct MusicTopResults: View {
    let search: MusicSearchModel
    /// Plays the results from this song.
    let play: (MusicTrack) -> Void

    var body: some View {
        let albums = search.collections.filter { $0.kind == .album }
        let playlists = search.collections.filter { $0.kind == .playlist }
        VStack(alignment: .leading, spacing: MusicBrowseMetrics.sectionSpacing) {
            if !albums.isEmpty { collections(L10n.text("Albums"), albums) }
            if !search.results.isEmpty {
                VStack(alignment: .leading, spacing: MusicBrowseMetrics.headerSpacing) {
                    #if os(macOS)
                    MusicSectionLink(title: L10n.text("Songs")) { MusicSongsPage(title: L10n.text("Songs"), tracks: search.results) }
                    #else
                    WatchNowTVHeading(title: L10n.text("Songs"), gutter: 0)
                    #endif
                    MusicSongGrid(tracks: Array(search.results.prefix(36)), play: play)
                }
            }
            if !playlists.isEmpty { collections(L10n.text("Playlists"), playlists) }
            if search.busy { ProgressView().frame(maxWidth: .infinity) }
        }
        .padding(.top, 4)
    }

    private func collections(_ title: String, _ items: [MusicCollection]) -> some View {
        VStack(alignment: .leading, spacing: MusicBrowseMetrics.headerSpacing) {
            #if os(macOS)
            MusicSectionLink(title: title) { MusicCollectionsPage(title: title, collections: items) }
            ScrollStrip(overlayArrows: true, arrowCenter: MusicBrowseMetrics.cover / 2) { tiles(items) }
                // The strip keeps its place by item: results ranked again as catalogs answer left it
                // scrolled to where the old first item went. A new first item starts it over.
                .id(items.first?.id)
            #else
            // The Music page's rails (`MusicBrowseShelves`), with See All left of the first cover.
            let all = Route { AnyView(MusicCollectionsPage(title: title, collections: items)) }
            WatchNowTVRail(title: title, seeAll: WatchNowTVSeeAll(height: WatchNowTVCover.musicSide, route: all), gutter: MusicBrowseMetrics.inset, contentMargins: true) {
                ForEach(items.prefix(24)) { MusicCollectionTile(collection: $0) }
            }
            .padding(.horizontal, -MusicBrowseMetrics.inset)
            #endif
        }
    }

    private func tiles(_ items: [MusicCollection]) -> some View {
        HStack(alignment: .top, spacing: MusicBrowseMetrics.tileSpacing) {
            ForEach(items.prefix(24)) { MusicCollectionTile(collection: $0, size: MusicBrowseMetrics.cover) }
        }
    }
}

#endif

/// Immersive Display (Music Extensions settings): the extensions' playlists as one wall of covers, with no shelf titles.
enum MusicImmersive { static let key = "music.immersiveExtensions" }

/// The Shuffle button's seed for the Immersive Display wall (T420): 0 keeps the extensions' own order; each press draws a
/// new seed, so every press is a new order. Kept for the session only.
@MainActor @Observable final class MusicWallShuffle {
    static let shared = MusicWallShuffle()
    private(set) var seed: UInt64 = 0
    func reshuffle() {
        var next = UInt64.random(in: 1...UInt64.max)
        if next == seed { next &+= 1 }
        seed = next
    }
    func ordered(_ items: [MusicCollection]) -> [MusicCollection] {
        guard seed != 0 else { return items }
        var generator = SplitMix(state: seed)
        return items.shuffled(using: &generator)
    }
    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}

/// Shuffle for the wall: shown only while Immersive Display is on and an extension has playlists to show.
struct MusicWallShuffleButton: View {
    @AppStorage(MusicImmersive.key) private var immersive = false
    @Environment(Store.self) private var store
    var body: some View {
        if immersive, store.musicBrowse.sections.contains(where: { $0.id.hasPrefix(MusicBrowse.extensionShelfPrefix) }) {
            Button { MusicWallShuffle.shared.reshuffle() } label: { Image(systemName: "shuffle") }
                #if os(tvOS)
                .glassPill()
                #endif
                .accessibilityLabel(L10n.text("Shuffle Extension Playlists"))
                .accessibilityIdentifier("music.wallShuffle")
        }
    }
}
/// Merge Similar Sections (Music Extensions settings): the extensions' shelves of one kind (recommended, new songs, charts) as one.
enum MusicMergeSections { static let key = "music.mergeSimilarSections" }

enum MusicBrowseMetrics {
    #if os(tvOS)
    static let cover = DiscoverLayout.posterWidth, tileSpacing = DiscoverLayout.spacing, sectionSpacing: CGFloat = 50, headerSpacing: CGFloat = 18
    /// The Music pages' margin: `pageContainer`'s gutter and `glassRowInsets`. Rails run out to the page's edge and
    /// take it back as their own gutter, so a row scrolls under the margin and See All has room there.
    static let inset = Layout.gutter + 40
    static let songArt: CGFloat = 72, songColumn: CGFloat = 560, songRows = 3
    #elseif os(iOS)
    static let cover: CGFloat = 118, tileSpacing: CGFloat = 12, sectionSpacing: CGFloat = 24, headerSpacing: CGFloat = 8
    #else
    static let cover: CGFloat = 164, tileSpacing: CGFloat = 18, sectionSpacing: CGFloat = 34, headerSpacing: CGFloat = 10
    static let songArt: CGFloat = 40, songRows = 3
    #endif
}

#if !os(tvOS)
/// A section's title with a chevron; it opens the whole section.
private struct MusicSectionLink<Destination: View>: View {
    let title: String
    @ViewBuilder let destination: () -> Destination
    var body: some View {
        RouteLink(destination: destination) {
            HStack(spacing: 5) {
                Text(title).font(.title3.weight(.bold)).foregroundStyle(.primary)
                Image(systemName: "chevron.right").font(.subheadline.weight(.bold)).foregroundStyle(.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
    }
}
#endif

/// An album or playlist as a cover with its title and artist under it; it opens the list.
struct MusicCollectionTile: View {
    let collection: MusicCollection
    var size: CGFloat?
    /// In Recently Played: takes this album or playlist out of it, from the card's menu.
    var removeFromHistory: (() -> Void)?
    /// Apple TV: the focus scope this cover is the preferred first focus of, if any.
    var firstFocusIn: Namespace.ID?
    #if os(tvOS)
    /// Apple TV: the page's explicit focus, set to the first cover once the shelves are up (See All sits left of it).
    var pageFocus: FocusState<String?>.Binding? = nil
    #endif
    @State private var hovering = false

    var body: some View {
        #if os(tvOS)
        // Watch Now's and Discover's card: the cover lifts and the captions move down from under it.
        let card = RouteLink { MusicCollectionView(collection: collection) } label: {
            WatchNowTVCover(title: collection.title, detail: collection.subtitle ?? collection.platform.name, poster: collection.artwork,
                            square: true, side: size ?? WatchNowTVCover.musicSide, symbol: collection.kind == .album ? "square.stack" : "music.note.list",
                            titleLines: 2)
        }
        // The focus rim follows the square cover's small corner, never a circle.
        .cardButton(.roundedRectangle(radius: MusicLayout.coverCorner))
        .contextMenu { menu }
        if let firstFocusIn {
            if let pageFocus {
                // Every cover registers its own focus value and lifts only while it holds it: the focus environment can
                // stay stale in a reused cell after a fast scroll (user 12-06, T462), this comparison cannot.
                card.prefersDefaultFocus(true, in: firstFocusIn).focused(pageFocus, equals: "music.firstCover")
                    .environment(\.coverLiftOverride, pageFocus.wrappedValue == "music.firstCover")
                    .accessibilityIdentifier("music.firstCover")
            }
            else { card.prefersDefaultFocus(true, in: firstFocusIn) }
        } else if let pageFocus {
            let focusValue = "music.cover.\(collection.id)"
            card.focused(pageFocus, equals: focusValue)
                .environment(\.coverLiftOverride, pageFocus.wrappedValue == focusValue)
        } else { card }
        #else
        let link = RouteLink { MusicCollectionView(collection: collection) } label: {
            VStack(alignment: .leading, spacing: 7) {
                MusicArtwork(url: collection.artwork, size: size, symbol: collection.kind == .album ? "square.stack" : "music.note.list", cornerRadius: MusicLayout.coverCorner)
                    .overlay { RoundedRectangle(cornerRadius: MusicLayout.coverCorner, style: .continuous).fill(.black.opacity(hovering ? 0.12 : 0)) }
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(collection.title).font(Self.titleFont).foregroundStyle(.primary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: Self.titleHeight, alignment: .topLeading)
                    Text(collection.subtitle ?? collection.platform.name).font(Self.subtitleFont).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(.rect)
        }
        link.buttonStyle(.plain)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.15), value: hovering)
            // A right click (a long press on iPhone) likes the whole album or playlist (#720).
            .contextMenu { menu }
        #endif
    }

    @ViewBuilder private var menu: some View {
        MusicCollectionLikeButton(collection: collection)
        if let removeFromHistory {
            Divider()
            Button(role: .destructive, action: removeFromHistory) { Label(L10n.text("Remove from Recently Played"), systemImage: "minus.circle") }
        }
    }

    #if os(iOS)
    private static let titleFont = Font.subheadline.weight(.medium), subtitleFont = Font.caption
    /// Two lines of title, reserved so cards in a row line up however long a name is.
    private static let titleHeight: CGFloat = 40
    #elseif os(macOS)
    private static let titleFont = Font.system(size: 12, weight: .medium), subtitleFont = Font.system(size: 11)
    private static let titleHeight: CGFloat = 30
    #endif
}

/// The Music page with nothing searched, laid out as Discover is for video: a row of covers for each
/// shelf (charts, playlists, new albums), scrolling sideways. On the Mac and iPhone a shelf's title
/// opens all of it as a grid. The shelves come from `MusicBrowseModel`, whatever catalog filled them.
struct MusicBrowseShelves: View {
    let allSections: [MusicBrowseSection]
    /// The listener's imported playlists, as a card row above every other shelf (charts and the rest).
    var importedPlaylists: [MusicPlaylist] = []
    /// Apple TV: the page's focus scope, whose first focus is the first cover of the first shelf.
    var focusScope: Namespace.ID?
    #if os(tvOS)
    @Environment(\.resetFocus) private var resetFocus
    #endif
    /// Apple TV: the page's explicit focus (`.defaultFocus` on the page); the first cover carries "music.firstCover".
    var pageFocus: FocusState<String?>.Binding? = nil
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var compact: Bool { sizeClass == .compact }
    #else
    private var compact: Bool { false }
    #endif
    @AppStorage(MusicImmersive.key) private var immersive = false
    @AppStorage(MusicMergeSections.key) private var mergesSimilar = false
    private var shuffle: MusicWallShuffle { MusicWallShuffle.shared }

    /// The sections as the two switches in Music Extensions settings shape them. With both on, Immersive Display wins on
    /// titles (there are none) and takes the merged shelves' order and lists.
    private var sections: [MusicBrowseSection] { mergesSimilar ? MusicBrowse.mergeSimilar(allSections) : allSections }
    private var immersiveOn: Bool { immersive && sections.contains { $0.id.hasPrefix(MusicBrowse.extensionShelfPrefix) } }
    /// The shelves shown as shelves: all of them, or with Immersive Display the built-in catalogs' only.
    private var shown: [MusicBrowseSection] { immersiveOn ? sections.filter { !$0.id.hasPrefix(MusicBrowse.extensionShelfPrefix) } : sections }

    /// Immersive Display: every extension's playlists merged, each once, wrapping line after line with only the cover and
    /// its words, no shelf titles.
    @ViewBuilder private var immersiveGrid: some View {
        if immersiveOn {
            let items = shuffle.ordered(MusicBrowse.flatten(sections.filter { $0.id.hasPrefix(MusicBrowse.extensionShelfPrefix) }))
            // The extension playlists' wall is named, as the shelves are (user 12-06, T458).
            #if os(tvOS)
            VStack(alignment: .leading, spacing: 0) {
                WatchNowTVHeading(title: L10n.text("Extension Playlists"), gutter: MusicBrowseMetrics.inset)
                MusicImmersiveGrid(items: items, minimum: WatchNowTVCover.musicSide, spacing: DiscoverLayout.spacing, rowSpacing: 30, fixedColumns: nil, exactSide: true) { index, collection, side in
                    let first = index == 0 && shown.isEmpty && importedPlaylists.isEmpty
                    MusicCollectionTile(collection: collection, size: side, firstFocusIn: first ? focusScope : nil, pageFocus: pageFocus)
                }
                .padding(.horizontal, MusicBrowseMetrics.inset)
                // The shelves' rows keep 24 pt above and below their covers for the focus lift; the wall had none, so the
                // lifted cover covered the heading and the row above (T504).
                .padding(.vertical, 24)
                .focusSection()
            }
            #else
            VStack(alignment: .leading, spacing: MusicBrowseMetrics.headerSpacing) {
                Text(L10n.text("Extension Playlists")).font(.title3.weight(.bold)).foregroundStyle(.primary).accessibilityAddTraits(.isHeader)
                // Three covers to a line on a phone, spread evenly across the width; wider windows fit as many as they can.
                MusicImmersiveGrid(items: items, minimum: MusicBrowseMetrics.cover, spacing: 14, rowSpacing: 20, fixedColumns: compact ? 3 : nil) { _, collection, side in
                    MusicCollectionTile(collection: collection, size: side)
                }
            }
            #endif
        }
    }

    var body: some View {
        #if os(tvOS)
        // Watch Now's rails: a heading, covers that lift, and See All waiting left of the first cover.
        VStack(alignment: .leading, spacing: 6) {
            if !importedPlaylists.isEmpty {
                MusicImportedPlaylistsShelf(playlists: importedPlaylists, focusScope: focusScope, pageFocus: pageFocus)
            }
            ForEach(Array(shown.enumerated()), id: \.element.id) { shelf, section in
                let all = Route { AnyView(MusicCollectionsPage(title: section.title, collections: section.collections)) }
                WatchNowTVRail(title: section.title, seeAll: WatchNowTVSeeAll(height: WatchNowTVCover.musicSide, route: all),
                               gutter: MusicBrowseMetrics.inset, contentMargins: true) {
                    ForEach(Array(section.collections.enumerated()), id: \.element.id) { index, collection in
                        let first = shelf == 0 && index == 0 && importedPlaylists.isEmpty
                        MusicCollectionTile(collection: collection, firstFocusIn: first ? focusScope : nil,
                                            pageFocus: pageFocus)
                    }
                }
            }
            immersiveGrid
        }
        .padding(.horizontal, -MusicBrowseMetrics.inset)
        #else
        VStack(alignment: .leading, spacing: MusicBrowseMetrics.sectionSpacing) {
            if !importedPlaylists.isEmpty {
                MusicImportedPlaylistsShelf(playlists: importedPlaylists)
            }
            ForEach(shown) { section in
                VStack(alignment: .leading, spacing: MusicBrowseMetrics.headerSpacing) {
                    MusicSectionLink(title: section.title) {
                        MusicCollectionsPage(title: section.title, collections: section.collections, columns: 3)
                    }
                    ScrollStrip(overlayArrows: true, arrowCenter: MusicBrowseMetrics.cover / 2) { tiles(section.collections) }
                }
            }
            immersiveGrid
        }
        #endif
    }

    private func tiles(_ items: [MusicCollection]) -> some View {
        LazyHStack(alignment: .top, spacing: MusicBrowseMetrics.tileSpacing) {
            ForEach(items) { MusicCollectionTile(collection: $0, size: MusicBrowseMetrics.cover) }
        }
    }
}

/// The imported playlists as a row of covers in the shelves' own format: a rail with See All on
/// Apple TV, a titled strip whose title opens My Playlists elsewhere (#290).
struct MusicImportedPlaylistsShelf: View {
    let playlists: [MusicPlaylist]
    #if os(tvOS)
    /// Apple TV: when this rail is the page's top one, its first cover is the page's first focus.
    var focusScope: Namespace.ID?
    var pageFocus: FocusState<String?>.Binding? = nil
    #endif

    static var title: String { L10n.text("Imported Playlists") }

    var body: some View {
        #if os(tvOS)
        let all = Route { AnyView(MusicPlaylistsView()) }
        WatchNowTVRail(title: Self.title, seeAll: WatchNowTVSeeAll(height: WatchNowTVCover.musicSide, route: all),
                       gutter: MusicBrowseMetrics.inset, contentMargins: true) {
            ForEach(Array(playlists.prefix(24).enumerated()), id: \.element.id) { index, playlist in
                MusicPlaylistTile(playlist: playlist, firstFocusIn: index == 0 ? focusScope : nil,
                                  pageFocus: pageFocus)
            }
        }
        #else
        VStack(alignment: .leading, spacing: MusicBrowseMetrics.headerSpacing) {
            MusicSectionLink(title: Self.title) { MusicPlaylistsView() }
            ScrollStrip(overlayArrows: true, arrowCenter: MusicBrowseMetrics.cover / 2) {
                LazyHStack(alignment: .top, spacing: MusicBrowseMetrics.tileSpacing) {
                    ForEach(playlists.prefix(24)) { MusicPlaylistTile(playlist: $0, size: MusicBrowseMetrics.cover) }
                }
            }
        }
        #endif
    }
}

/// An imported playlist as a cover with its name and song count under it; it opens the playlist (#290).
struct MusicPlaylistTile: View {
    let playlist: MusicPlaylist
    var size: CGFloat?
    #if os(tvOS)
    var firstFocusIn: Namespace.ID?
    var pageFocus: FocusState<String?>.Binding? = nil
    #endif
    @State private var hovering = false

    /// The source's cover before any song art is in, then the first song's.
    private var artwork: URL? { playlist.tracks.first?.artwork ?? playlist.source?.artwork }

    var body: some View {
        #if os(tvOS)
        let card = RouteLink { MusicPlaylistView(id: playlist.id) } label: {
            WatchNowTVCover(title: playlist.name, detail: L10n.text("%lld songs", playlist.tracks.count),
                            poster: artwork, square: true, side: WatchNowTVCover.musicSide, symbol: "music.note.list",
                            titleLines: 2)
        }
        .cardButton(.roundedRectangle(radius: MusicLayout.coverCorner))
        if let firstFocusIn {
            if let pageFocus {
                card.prefersDefaultFocus(true, in: firstFocusIn).focused(pageFocus, equals: "music.firstCover")
                    .environment(\.coverLiftOverride, pageFocus.wrappedValue == "music.firstCover")
                    .accessibilityIdentifier("music.firstCover")
            }
            else { card.prefersDefaultFocus(true, in: firstFocusIn) }
        } else if let pageFocus {
            let focusValue = "music.cover.playlist.\(playlist.id)"
            card.focused(pageFocus, equals: focusValue)
                .environment(\.coverLiftOverride, pageFocus.wrappedValue == focusValue)
        } else { card }
        #else
        RouteLink { MusicPlaylistView(id: playlist.id) } label: {
            VStack(alignment: .leading, spacing: 7) {
                MusicArtwork(url: artwork, size: size, symbol: "music.note.list", cornerRadius: MusicLayout.coverCorner)
                    .overlay { RoundedRectangle(cornerRadius: MusicLayout.coverCorner, style: .continuous).fill(.black.opacity(hovering ? 0.12 : 0)) }
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name).font(Self.titleFont).foregroundStyle(.primary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: Self.titleHeight, alignment: .topLeading)
                    Text(L10n.text("%lld songs", playlist.tracks.count)).font(Self.subtitleFont).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        #endif
    }

    #if os(iOS)
    private static let titleFont = Font.subheadline.weight(.medium), subtitleFont = Font.caption
    private static let titleHeight: CGFloat = 40
    #elseif os(macOS)
    private static let titleFont = Font.system(size: 12, weight: .medium), subtitleFont = Font.system(size: 11)
    private static let titleHeight: CGFloat = 30
    #endif
}

/// Every album or playlist a search found, or a whole shelf of the Music page, as a grid of covers.
struct MusicCollectionsPage: View {
    let title: String
    let collections: [MusicCollection]
    /// iPhone and iPad: a fixed count of covers to a line, spread evenly across the width (every built-in shelf of the Music page, T481/T488; search results keep the default); nil keeps
    /// as many as fit.
    var columns: Int? = nil
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                #if os(macOS)
                Text(title).font(.largeTitle.weight(.bold))
                #endif
                #if os(tvOS)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: WatchNowTVCover.musicSide), spacing: DiscoverLayout.spacing, alignment: .top)],
                          alignment: .leading, spacing: 30) {
                    ForEach(collections) { MusicCollectionTile(collection: $0) }
                }
                .focusSection()
                #else
                #if os(iOS)
                if let columns {
                    MusicImmersiveGrid(items: collections, minimum: MusicBrowseMetrics.cover, spacing: 14, rowSpacing: 20, fixedColumns: columns) { _, collection, side in
                        MusicCollectionTile(collection: collection, size: side)
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: MusicBrowseMetrics.cover, maximum: MusicBrowseMetrics.cover * 1.35), spacing: 20, alignment: .top)],
                              alignment: .leading, spacing: 24) {
                        ForEach(collections) { MusicCollectionTile(collection: $0) }
                    }
                }
                #else
                LazyVGrid(columns: [GridItem(.adaptive(minimum: MusicBrowseMetrics.cover, maximum: MusicBrowseMetrics.cover * 1.35), spacing: 20, alignment: .top)],
                          alignment: .leading, spacing: 24) {
                    ForEach(collections) { MusicCollectionTile(collection: $0) }
                }
                #endif
                #endif
            }
            .pageContainer()
        }
        .screenBackdrop()
        #if os(macOS)
        .navigationTitle(title)
        .toolbar(removing: .title)
        #else
        .screenTitle(title)
        .musicPlayerInset()
        #endif
    }
}

#if os(macOS) || os(tvOS)
/// Songs a few to a column, scrolling sideways: three columns to the width on the Mac.
private struct MusicSongGrid: View {
    let tracks: [MusicTrack]
    let play: (MusicTrack) -> Void

    var body: some View {
        let rows = MusicBrowseMetrics.songRows
        let columns = stride(from: 0, to: tracks.count, by: rows).map { Array(tracks[$0..<min($0 + rows, tracks.count)]) }
        #if os(macOS)
        ScrollStrip(overlayArrows: true) {
            HStack(alignment: .top, spacing: 26) {
                ForEach(columns.indices, id: \.self) { column in
                    self.column(columns[column]).containerRelativeFrame(.horizontal, count: 3, spacing: 26)
                }
            }
        }
        #else
        ChipRow {
            HStack(alignment: .top, spacing: 40) {
                ForEach(columns.indices, id: \.self) { column in
                    self.column(columns[column]).frame(width: MusicBrowseMetrics.songColumn)
                }
            }
        }
        .tvFocusSection()
        #endif
    }

    private func column(_ tracks: [MusicTrack]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(tracks.enumerated()), id: \.offset) { row, track in
                MusicSongCell(track: track, divider: row < tracks.count - 1) { play(track) }
            }
        }
    }
}

/// A song in the grid: cover, title and artist; on the Mac its menu too, on Apple TV a long press.
private struct MusicSongCell: View {
    @Environment(Store.self) private var store
    let track: MusicTrack
    var divider = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let current = store.music.track?.id == track.id
        #if os(tvOS)
        Button(action: action) {
            HStack(spacing: 18) {
                MusicArtwork(url: track.artwork, size: MusicBrowseMetrics.songArt)
                    .overlay { if current { MusicPlayingBadge(current: true) } }
                labels(current: current, title: 26, artist: 21)
            }
            .padding(.vertical, 6)
        }
        .glassRow()
        .contextMenu {
            FavoriteMenuButton(item: .music(track), name: track.title)
            Divider()
            Button { store.music.playNext([track]) } label: { Label(L10n.text("Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button { store.music.addToUpNext([track]) } label: { Label(L10n.text("Add to Up Next"), systemImage: "text.line.last.and.arrowtriangle.forward") }
            MusicPlaylistMenu(tracks: [track])
            MusicArtistMenu(track: track)
            Divider()
            MusicDownloadMenuItems(tracks: [track])
        }
        #else
        HStack(spacing: 10) {
            MusicArtwork(url: track.artwork, size: MusicBrowseMetrics.songArt)
                .overlay { if current || hovering { MusicPlayingBadge(current: current) } }
            labels(current: current, title: 12.5, artist: 11.5)
            MusicTrackMenu(tracks: [track])
        }
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) { if divider { Divider().padding(.leading, 50) } }
        .contentShape(.rect)
        .onTapGesture(perform: action)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
        #endif
    }

    private func labels(current: Bool, title: CGFloat, artist: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(track.title).font(.system(size: title, weight: .medium)).lineLimit(1)
                .foregroundStyle(current ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
            Text(track.artistLine).font(.system(size: artist)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Over a cover: bars while its song plays, a play symbol on hover.
private struct MusicPlayingBadge: View {
    let current: Bool
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.black.opacity(0.42))
            Image(systemName: current ? "waveform" : "play.fill")
                .font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative, isActive: current)
        }
        .accessibilityHidden(true)
    }
}

#if os(macOS)
/// A song's "…": play it next, or after everything queued.
struct MusicTrackMenu: View {
    @Environment(Store.self) private var store
    let tracks: [MusicTrack]
    var body: some View {
        Menu {
            if tracks.count == 1, let track = tracks.first {
                FavoriteMenuButton(item: .music(track), name: track.title)
                Divider()
            }
            Button { store.music.playNext(tracks) } label: { Label(L10n.text("Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button { store.music.addToUpNext(tracks) } label: { Label(L10n.text("Add to Up Next"), systemImage: "text.line.last.and.arrowtriangle.forward") }
            MusicPlaylistMenu(tracks: tracks)
            if tracks.count == 1, let track = tracks.first { MusicArtistMenu(track: track) }
            Divider()
            MusicDownloadMenuItems(tracks: tracks)
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26).contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(L10n.text("More"))
    }
}

/// Songs as a table: cover and title, artist, album and length, as Music lists them. An album's
/// own list numbers the songs instead and leaves out what every row would repeat.
struct MusicSongTable: View {
    let tracks: [MusicTrack]
    var numbered = false
    let play: (Int) -> Void
    @State private var width: CGFloat = 800

    var body: some View {
        let artist = max(110, width * 0.2), album = max(120, width * 0.24)
        LazyVStack(spacing: 0) {
            if !numbered {
                HStack(spacing: 12) {
                    Text(L10n.text("Song")).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 48)
                    Text(L10n.text("Artist")).frame(width: artist, alignment: .leading)
                    Text(L10n.text("Album")).frame(width: album, alignment: .leading)
                    Text(L10n.text("Time")).frame(width: 44, alignment: .trailing)
                    Color.clear.frame(width: 26, height: 1)
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.bottom, 6)
                .overlay(alignment: .bottom) { Divider() }
            }
            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                MusicSongTableRow(index: index, track: track, numbered: numbered, artist: artist, album: album) { play(index) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct MusicSongTableRow: View {
    @Environment(Store.self) private var store
    let index: Int
    let track: MusicTrack
    let numbered: Bool
    let artist: CGFloat
    let album: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let current = store.music.track?.id == track.id
        HStack(spacing: 12) {
            if numbered {
                Group {
                    if current { MusicActivityMark() }
                    else if hovering { Image(systemName: "play.fill").font(.system(size: 11)) }
                    else { Text("\(index + 1)").monospacedDigit() }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)
            } else {
                MusicArtwork(url: track.artwork, size: 36)
                    .overlay { if current || hovering { MusicPlayingBadge(current: current) } }
            }
            HStack(spacing: 6) {
                Text(track.title).lineLimit(1)
                    .fontWeight(current ? .semibold : .regular)
                    .foregroundStyle(current ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                ForEach(track.tags.sorted(), id: \.self) { Pill(text: $0.name) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !numbered {
                Text(track.artistLine).lineLimit(1).foregroundStyle(.secondary).frame(width: artist, alignment: .leading)
                Text(track.album ?? "").lineLimit(1).foregroundStyle(.secondary).frame(width: album, alignment: .leading)
            }
            Text(track.duration.map(MusicTime.text) ?? "").monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            MusicTrackMenu(tracks: [track])
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10).padding(.vertical, numbered ? 9 : 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(hovering ? 0.05 : 0)))
        .overlay(alignment: .bottom) { Divider().padding(.leading, numbered ? 46 : 58) }
        .contentShape(.rect)
        .onTapGesture(perform: action)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(current ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }
}

/// Every song a search found, as a table.
struct MusicSongsPage: View {
    @Environment(Store.self) private var store
    let title: String
    let tracks: [MusicTrack]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(title).font(.largeTitle.weight(.bold))
                MusicSongTable(tracks: tracks) { store.music.play(MusicQueue(tracks: tracks, start: $0)) }
            }
            .pageContainer()
        }
        .screenBackdrop()
        .navigationTitle(title)
        .toolbar(removing: .title)
    }
}

/// An album's or playlist's head: the cover large, the title, who made it, what it is, then Shuffle,
/// Play and Add to Up Next.
struct MusicCollectionHeader: View {
    @Environment(Store.self) private var store
    let collection: MusicCollection
    let tracks: [MusicTrack]

    var body: some View {
        HStack(alignment: .bottom, spacing: 28) {
            MusicArtwork(url: collection.artwork, size: 236, symbol: collection.kind == .album ? "square.stack" : "music.note.list", cornerRadius: MusicLayout.coverCorner)
                .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
            VStack(alignment: .leading, spacing: 4) {
                Text(collection.title).font(.system(size: 26, weight: .bold)).lineLimit(2)
                if let subtitle = collection.subtitle {
                    Text(subtitle).font(.system(size: 22)).lineLimit(1)
                        .foregroundStyle(collection.kind == .album ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                }
                Text(details).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 2)
                Spacer(minLength: 18)
                HStack(spacing: 10) {
                    Button { store.music.play(MusicQueue.shuffled(tracks, collection: collection)) } label: {
                        Image(systemName: "shuffle").frame(width: 34, height: 34)
                    }
                    .buttonStyle(MusicHeaderButtonStyle()).help(L10n.text("Shuffle")).accessibilityLabel(L10n.text("Shuffle"))
                    Button { store.music.play(MusicQueue(tracks: tracks, collection: collection)) } label: {
                        Label(L10n.text("Play"), systemImage: "play.fill").frame(width: 92, height: 34)
                    }
                    .buttonStyle(MusicHeaderButtonStyle())
                    Button { store.music.addToUpNext(tracks) } label: {
                        Image(systemName: "plus").frame(width: 34, height: 34)
                    }
                    .buttonStyle(MusicHeaderButtonStyle()).help(L10n.text("Add to Up Next")).accessibilityLabel(L10n.text("Add to Up Next"))
                    MusicDownloadButton(tracks: tracks, collection: collection, side: 34).buttonStyle(MusicHeaderButtonStyle())
                    MusicCollectionLikeButton(collection: collection, iconOnly: true, side: 34).buttonStyle(MusicHeaderButtonStyle())
                        .help(L10n.text(store.favorites.contains(collection) ? "Unlike" : "Like"))
                }
                .disabled(tracks.isEmpty)
            }
            .frame(height: 236, alignment: .topLeading)
            .padding(.vertical, 6)
        }
    }

    private var details: String {
        [L10n.text(collection.kind == .album ? "Album" : "Playlist"), collection.year,
         collection.trackCount.map { L10n.text("%lld songs", $0) }, collection.platform.name]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

private struct MusicHeaderButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Brand.accent)
            .background(Color.primary.opacity(configuration.isPressed ? 0.14 : 0.07), in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? 1 : 0.45)
    }
}
#endif
#endif

/// Immersive Display's wall of covers: the columns share the width evenly and each cover is centred in its column, so
/// no gap is left on the right. `fixedColumns` pins the count (three on a phone); otherwise as many as `minimum` allows.
private struct MusicImmersiveGrid<Tile: View>: View {
    let items: [MusicCollection]
    let minimum: CGFloat
    let spacing: CGFloat
    let rowSpacing: CGFloat
    let fixedColumns: Int?
    /// Apple TV: every cover is exactly `minimum` wide, as on the shelves above, and as many fit a line as the width allows
    /// (the wall's covers had grown to fill five columns, much larger than the shelves' (T503)).
    var exactSide = false
    @ViewBuilder let tile: (Int, MusicCollection, CGFloat) -> Tile
    @State private var width: CGFloat = 0

    private var count: Int { fixedColumns ?? max(1, Int((width + spacing) / (minimum + spacing))) }
    private var side: CGFloat { exactSide ? minimum : max(40, floor((width - spacing * CGFloat(count - 1)) / CGFloat(count))) }

    var body: some View {
        LazyVGrid(columns: Array(repeating: exactSide ? GridItem(.fixed(minimum), spacing: spacing, alignment: .top) : GridItem(.flexible(), spacing: spacing, alignment: .top), count: count), alignment: exactSide ? .leading : .center, spacing: rowSpacing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, collection in
                tile(index, collection, side).frame(maxWidth: exactSide ? nil : .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity)
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { width = proxy.size.width }
                .onChange(of: proxy.size.width) { _, new in width = new }
        })
    }
}

/// A fixed number of square covers a row, sharing the page width evenly: six on the TV and three on a
/// phone (user 12-12), each cover stretching to its column so no gap is left on the right. On the Mac
/// as many columns as 180-point covers allow. Search's albums and playlists, Liked albums and
/// playlists, Recently Played and My Playlists use it.
struct MusicSquareCoverGrid<Item: Identifiable, Tile: View>: View {
    let items: [Item]
    @ViewBuilder let tile: (Item, CGFloat) -> Tile
    @State private var width: CGFloat = 0

    #if os(tvOS)
    private let spacing: CGFloat = 40, rowSpacing: CGFloat = 40
    #else
    private let spacing: CGFloat = 16, rowSpacing: CGFloat = 20
    #endif
    private var columns: Int {
        #if os(tvOS)
        6
        #elseif os(macOS)
        max(1, Int((width + spacing) / (180 + spacing)))
        #else
        3
        #endif
    }
    private var side: CGFloat { max(40, floor((width - spacing * CGFloat(columns - 1)) / CGFloat(columns))) }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: columns),
                  alignment: .center, spacing: rowSpacing) {
            ForEach(items) { tile($0, side) }
        }
        .frame(maxWidth: .infinity)
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { width = proxy.size.width }
                .onChange(of: proxy.size.width) { _, new in width = new }
        })
    }
}

import SwiftUI
import TVCore

struct FavoritesView: View {
    @Environment(Store.self) private var store
    /// The category the chips show alone; empty shows both. Favorites are films and series only: liked songs live
    /// on the Music page, and saved live channels and cloud files stay in the data but are not listed here.
    @AppStorage("favoritesFilter") private var filter = ""
    /// The film favorites: videos saved with one episode, and films saved on a Discover page.
    private var filmVideos: [FavoriteVideo] { videos.filter { $0.series != true } }
    private var filmTitles: [TMDBCatalog.Item] { store.favorites.discoverTitles.filter { $0.mediaType == .movie } }
    /// The series favorites: videos saved with several episodes, series saved on a Discover page, and single episodes.
    private var seriesVideos: [FavoriteVideo] { videos.filter { $0.series == true } }
    private var seriesTitles: [TMDBCatalog.Item] { store.favorites.discoverTitles.filter { $0.mediaType == .tv } }
    private var videos: [FavoriteVideo] {
        store.favorites.items(.video).compactMap { item in
            if case .video(let video) = item { return video }
            return nil
        }
    }
    private var episodes: [FavoriteItem] { store.favorites.items(.episode) }
    private var isEmpty: Bool {
        videos.isEmpty && episodes.isEmpty && store.favorites.discoverTitles.isEmpty
    }
    private var hasFilms: Bool { !filmVideos.isEmpty || !filmTitles.isEmpty }
    private var hasSeries: Bool { !seriesVideos.isEmpty || !seriesTitles.isEmpty || !episodes.isEmpty }
    private var showsFilms: Bool { (filter.isEmpty || filter == "film") && hasFilms }
    private var showsSeries: Bool { (filter.isEmpty || filter == "series") && hasSeries }
    var body: some View {
        Group {
            if isEmpty {
                EmptyPage(symbol: AppSection.favorites.icon, title: L10n.text("No Favorites Yet"),
                          message: L10n.text("Save a film or a series with the heart."),
                          action: AppSection.discover.title, actionSymbol: AppSection.discover.icon, perform: { store.section = .discover })
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                        if let error = store.favorites.persistenceError {
                            StatusNotice(text: L10n.text("Unable to save favorites: %@", error))
                        }
                        if hasFilms && hasSeries { filterBar }
                        if showsFilms { filmSection }
                        if showsSeries { seriesSection }
                    }
                    .pageContainer()
                }
            }
        }
        .screenBackdrop()
        .tabTitle(L10n.text("Favorites"))
    }

    /// The categories, when both have favorites: everything, only the films, or only the series.
    private var filterBar: some View {
        ChipRow {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    Chip(title: L10n.text("All"), selected: filter.isEmpty) { filter = "" }
                        .accessibilityIdentifier("favorites.filter.all")
                    if hasFilms {
                        Chip(title: L10n.text("Films"), selected: filter == "film") { filter = "film" }
                            .accessibilityIdentifier("favorites.filter.film")
                    }
                    if hasSeries {
                        Chip(title: L10n.text("TV Series"), selected: filter == "series") { filter = "series" }
                            .accessibilityIdentifier("favorites.filter.series")
                    }
                }
            }.padding(.vertical, 4)
        }
        .tvFocusSection()
    }

    private var filmSection: some View {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            SectionHeader(title: L10n.text("Films"))
            LazyVGrid(columns: Layout.posterColumns, spacing: Layout.gridRowSpacing) {
                ForEach(filmVideos, id: \.self) { video in FavoriteFilmCard(video: video, queue: filmVideos) }
                ForEach(filmTitles) { title in discoverCard(title) }
            }
        }
        .tvFocusSection()
    }

    private var seriesSection: some View {
        VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
            if !seriesVideos.isEmpty || !seriesTitles.isEmpty {
                VStack(alignment: .leading, spacing: Layout.headerSpacing) {
                    SectionHeader(title: L10n.text("TV Series"))
                    LazyVGrid(columns: Layout.posterColumns, spacing: Layout.gridRowSpacing) {
                        ForEach(seriesVideos, id: \.self) { video in FavoriteFilmCard(video: video, queue: seriesVideos) }
                        ForEach(seriesTitles) { title in discoverCard(title) }
                    }
                }
                .tvFocusSection()
            }
            if !episodes.isEmpty { episodeSection }
        }
    }

    /// A title saved with the heart on a Discover page; opening it shows that page again.
    private func discoverCard(_ title: TMDBCatalog.Item) -> some View {
        RouteLink { DiscoverDetailView(item: title) } label: {
            VStack(alignment: .leading, spacing: 8) {
                PosterImage(url: title.poster).aspectRatio(2 / 3, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 12))
                Text(title.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
        }
        .cardButton()
        .contextMenu { Button(L10n.text("Remove from Favorites")) { store.favorites.toggle(title) } }
        .accessibilityIdentifier("favorites.discover.\(title.key)")
    }

    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            SectionHeader(title: L10n.text("Saved Episodes"))
            LazyVGrid(columns: Layout.posterColumns, spacing: Layout.gridRowSpacing) {
                ForEach(episodes) { item in
                    if case .episode(let episode) = item { FavoriteEpisodeCard(episode: episode) }
                }
            }
        }
        .tvFocusSection()
    }
}

/// Opens a saved film on its detail page, or reports that the source is gone.
struct FavoriteVideoOpener<Label: View>: View {
    @Environment(Store.self) private var store
    @Environment(\.stripDrag) private var drag
    private let video: FavoriteVideo
    /// The list this card sits in, in display order: with 刷视频 on for the title's source
    /// the tap plays that list as a queue instead of opening the detail page.
    private let queue: [FavoriteVideo]
    private let label: Label

    init(video: FavoriteVideo, queue: [FavoriteVideo] = [], @ViewBuilder label: () -> Label) {
        self.video = video
        self.queue = queue
        self.label = label()
    }

    var body: some View {
        if let listing = video.listingVideo(), let client = store.catalogClient(for: video) {
            if store.swipeOn(client), !listing.isFolder, listing.action == nil {
                Button {
                    guard drag?.active != true else { return }
                    let listed = queue.isEmpty ? [video] : queue
                    let items = listed.compactMap { item -> SwipeFeed.Item? in
                        guard let video = item.listingVideo(), let client = store.catalogClient(for: item) else { return nil }
                        return SwipeFeed.Item(video: video, client: client)
                    }
                    let index = items.firstIndex { $0.video.id == listing.id && $0.client.site.sourceKey == client.site.sourceKey } ?? 0
                    store.openSwipeQueue(items: items, at: index)
                } label: { label }
                .buttonStyle(IgnoreStripDragCardStyle(drag: drag))
            } else {
                RouteLink { VideoDetailView(video: listing, client: client) } label: { label }
                    .buttonStyle(IgnoreStripDragCardStyle(drag: drag))
            }
        } else {
            Button {
                if drag?.active != true { store.reportMissingFavoriteSource() }
            } label: { label }
            .cardButton()
        }
    }
}

/// NavigationLink activates on mouse-up; ignore that click while the home strip is dragging.
private struct IgnoreStripDragCardStyle: PrimitiveButtonStyle {
    var drag: StripDrag?
    func makeBody(configuration: Configuration) -> some View {
        Button {
            if drag?.active != true { configuration.trigger() }
        } label: {
            configuration.label
        }
        .cardButton()
    }
}

/// A saved film. The heart is a sibling of the poster button, so it does not open the title.
struct FavoriteFilmCard: View {
    let video: FavoriteVideo
    var queue: [FavoriteVideo] = []
    @State private var hovering = false
    private var heartRevealed: Bool {
        #if os(macOS)
        hovering
        #else
        true
        #endif
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            FavoriteVideoOpener(video: video, queue: queue) {
                if let listing = video.listingVideo() {
                    PosterCard(video: listing)
                } else {
                    Text(video.videoName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                }
            }
            .favoriteMenu(.video(video), name: video.videoName)
            #if !os(tvOS)
            FavoriteHeartButton(item: .video(video), name: video.videoName, onArtwork: true, revealed: heartRevealed)
                .fixedSize()
                .padding(8)
            #endif
        }
        #if os(macOS)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.15), value: hovering)
        #endif
    }
}

/// A saved episode. Playing it does not remove the film favorite, and the heart removes only this episode.
struct FavoriteEpisodeCard: View {
    @Environment(Store.self) private var store
    let episode: FavoriteEpisode
    @State private var hovering = false
    private var heartRevealed: Bool {
        #if os(macOS)
        hovering
        #else
        true
        #endif
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Button { store.play(episode) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if let listing = episode.video.listingVideo() {
                        PosterCard(video: listing)
                    } else {
                        Text(episode.video.videoName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    }
                    Text(episode.episodeName).font(.caption).foregroundStyle(.secondary).lineLimit(1).cardCaption()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .cardButton()
            .favoriteMenu(.episode(episode), name: episode.video.videoName)
            #if !os(tvOS)
            FavoriteHeartButton(item: .episode(episode), name: episode.video.videoName, onArtwork: true, revealed: heartRevealed)
                .fixedSize()
                .padding(8)
            #endif
        }
        .overlay(alignment: .topTrailing) { if hovering { detailsLink.padding(8).transition(.opacity) } }
        #if !os(tvOS)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.15), value: hovering)
        #endif
    }

    /// The title's page, where a click on the card only plays the episode. A pointer shows it, as on history cards.
    @ViewBuilder private var detailsLink: some View {
        if let listing = episode.video.listingVideo(), let client = store.catalogClient(for: episode.video) {
            RouteLink { VideoDetailView(video: listing, client: client) } label: {
                Image(systemName: "info").font(.system(size: 11, weight: .bold)).foregroundStyle(.white).artworkBadge()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Show Details")).help(L10n.text("Show Details"))
        }
    }
}

/// A saved cloud file, using the same panel as a channel card and the file row's label.
private struct FavoriteCloudRow: View {
    @Environment(Store.self) private var store
    let file: FavoriteCloudFile

    var body: some View {
        let cloud = CloudFile(id: file.fileID, name: file.fileName, isFolder: false, size: file.size)
        let driveName = CloudFiles.drive(key: file.driveKey)?.name ?? file.driveKey
        HStack(spacing: 10) {
            Button { store.play(file) } label: {
                FileRowLabel(symbol: cloud.symbol, tint: cloud.tint, title: file.fileName, subtitle: driveName)
            }
            .glassRow()
            .favoriteMenu(.cloud(file), name: file.fileName)
            #if !os(tvOS)
            FavoriteHeartButton(item: .cloud(file), name: file.fileName)
                .fixedSize()
            #endif
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel()
    }
}

import SwiftUI
import TVCore

#if os(tvOS)
/// Watch Now on Apple TV, laid out as Discover is: what you were watching last fills the top of the screen over its own
/// artwork, which tints the page, and every section below is a row of covers that lift under focus, with captions that
/// move down with them.
struct WatchNowTVPage: View {
    private var openSection = SectionOpener()
    @Environment(Store.self) private var store
    let config: Subscription
    let sections: Set<HomeSection>
    @State private var hero = WatchNowHeroState()
    /// Pinned Sources folded to its heading.
    @AppStorage("watchNow.pinnedSourcesCollapsed") private var pinnedCollapsed = false

    /// The ten most recent history titles, for the top carousel.
    private var upNext: [PlaybackHistoryEntry] {
        guard sections.contains(.upNext) else { return [] }
        return Array(store.playbackHistory.entries.prefix(10))
    }

    var body: some View {
        GeometryReader { proxy in
            let heroHeight = DiscoverLayout.heroHeight(proxy.size.width)
            let entries = upNext
            ZStack(alignment: .top) {
                WatchNowTVBackdrop(state: hero, width: proxy.size.width, height: heroHeight)
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 30) {
                            if !entries.isEmpty {
                                WatchNowTVHero(entries: entries, state: hero).frame(width: proxy.size.width, height: heroHeight)
                            }
                            rows
                        }
                        // Without the hero (nothing watched yet) the first row would sit under the sidebar's Watch Now
                        // pill, as on Discover.
                        .padding(.top, entries.isEmpty ? 150 : 0)
                        .padding(.bottom, 60)
                        // As Discover (#3412): the geometry reader only on tvOS 17, where there is no onScrollGeometryChange.
                        .modifier(DiscoverScrollReader(space: "watchNowScroll"))
                    }
                    .coordinateSpace(name: "watchNowScroll")
                    // Stops at the hero's foot, where the backdrop has faded out, as on Discover.
                    .modifier(DiscoverScrollObserver { value in
                        let y = min(value, heroHeight)
                        if hero.scrollY != y { hero.scrollY = y }
                    })
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()
                    #if DEBUG
                    // `-qaScroll <row>` (continue, recommendations, favorites, live) scrolls there, for screenshots.
                    .task { if let target = QALaunch.scrollTarget { try? await Task.sleep(for: .seconds(8)); reader.scrollTo(target, anchor: .top) } }
                    #endif
                }
            }
            .task(id: entries.map(\.id)) { await hero.load(entries) }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }

    @ViewBuilder private var rows: some View {
        if sections.contains(.continueWatching), !store.playbackHistory.entries.isEmpty {
            WatchNowTVRail(title: L10n.text("Continue Watching"), seeAll: WatchNowTVSeeAll(height: WatchNowTVCover.height) { openSection(.history) }) {
                ForEach(store.playbackHistory.entries.prefix(12)) { HistoryCard(entry: $0) }
            }
            .id("continue")
        }
        // Order Dong set (T478): Continue Watching, then Favorites, then Pinned Sources, then the recommendations.
        if sections.contains(.favorites), !store.favorites.filmsAndSeries.isEmpty {
            WatchNowTVRail(title: L10n.text("Favorites"), seeAll: WatchNowTVSeeAll(height: WatchNowTVCover.height) { openSection(.favorites) }) {
                ForEach(Array(store.favorites.filmsAndSeries.prefix(20))) { WatchNowTVFavorite(item: $0) }
            }
            .id("favorites")
        }
        if sections.contains(.pinnedSources) {
            let pinned = store.orderedSites(config).filter { store.pinnedSources.contains($0, origin: config.origin) }
            if !pinned.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    // The heading folds the grid away and back; the choice is kept.
                    Button { withAnimation(.easeInOut(duration: 0.2)) { pinnedCollapsed.toggle() } } label: {
                        HStack(spacing: 12) {
                            Text(L10n.text("Pinned Sources")).font(.system(size: DiscoverLayout.heading, weight: .semibold)).lineLimit(1)
                            Image(systemName: pinnedCollapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: DiscoverLayout.heading * 0.8, weight: .semibold))
                        }
                        .frame(height: DiscoverLayout.headingHeight, alignment: .top)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, DiscoverLayout.gutter)
                    .accessibilityIdentifier("home.pinnedSources.fold")
                    .accessibilityValue(pinnedCollapsed ? "Collapsed" : "Expanded")
                    .accessibilityAddTraits(.isHeader)
                    if !pinnedCollapsed {
                        LazyVGrid(columns: Layout.cardColumns, spacing: Layout.cardSpacing) {
                            ForEach(pinned) { site in
                                RouteLink { SiteView(site: site, origin: config.origin, jarURL: config.spiderURL) } label: { SiteCard(site: site, marksPinned: false) }
                                    .tileButton().contextMenu { PinSourceButton(site: site, origin: config.origin) }
                                    .accessibilityIdentifier("home.pinned." + site.key)
                            }
                        }
                        .padding(.horizontal, DiscoverLayout.gutter).padding(.vertical, 24)
                        .focusSection()
                    }
                }
                .accessibilityIdentifier("home.pinnedSources")
            }
        }
        if sections.contains(.recommendations) { RecommendationsView(config: config, rails: true).id("recommendations") }
    }
}

/// The shown title's artwork behind the whole page, fading as the page scrolls, as on Discover.
private struct WatchNowTVBackdrop: View {
    let state: WatchNowHeroState
    let width: CGFloat
    let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        DiscoverBackdrop(paint: state.paint, width: width, heroHeight: height, scrollY: state.scrollY, trailer: nil, playsTrailer: false)
            .id(state.selected)
            .transition(.opacity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: state.selected)
    }
}

/// Up Next: the title's logo or name, where you are in it, Resume and its page; the dots move between the newest
/// titles not finished yet, and Select on one resumes it.
private struct WatchNowTVHero: View {
    @Environment(Store.self) private var store
    @Environment(\.openHistoryDetails) private var openDetails
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entries: [PlaybackHistoryEntry]
    let state: WatchNowHeroState
    @FocusState private var focus: Focus?
    @AppStorage(HistoryFileDetails.key) private var showsFileDetails = false
    private enum Focus: Hashable { case resume, details, played, page(Int) }

    private var entry: PlaybackHistoryEntry { entries.first { $0.id == state.selected } ?? entries[0] }

    var body: some View {
        let entry = entry
        let details = state.details[entry.id]
        VStack(alignment: .leading, spacing: 12) {
            Spacer(minLength: 0)
            Text(L10n.text("Up Next")).font(.system(size: 24, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
            Group {
                if let logo = details?.logo {
                    WatchNowTVLogo(url: logo).id(logo)
                } else {
                    Text(entry.context.videoName).font(.system(size: 64, weight: .bold)).lineLimit(2)
                        .frame(maxWidth: 900, alignment: .leading)
                }
            }
            .accessibilityAddTraits(.isHeader)
            Text([EpisodeLabels.historyLabel(entry.context.episodeName, showsDetails: showsFileDetails), SourceLabel(entry.context.sourceName).text, HistoryFormat.status(entry)]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.system(size: 24)).monospacedDigit().lineLimit(1)
            if let overview = details?.overview, !overview.isEmpty {
                Text(overview).font(.system(size: 24)).lineSpacing(4).lineLimit(2)
                    .frame(width: 760, alignment: .leading).foregroundStyle(.white.opacity(0.85))
            }
            if entry.duration > 0, !entry.completed {
                WatchNowProgressRing(progress: entry.progress, size: 44, line: 6)
                    .foregroundStyle(.white)
                    .padding(.top, 4)
            }
            HStack(spacing: 20) {
                GlassGroup(spacing: 20) {
                    HStack(spacing: 20) {
                        Button { store.resume(entry) } label: {
                            Label(L10n.text("Resume"), systemImage: store.resumingHistoryID == entry.id ? "hourglass" : "play.fill")
                        }
                        .focused($focus, equals: .resume)
                        .accessibilityIdentifier("home.upNext.resume")
                        if let route = detailsRoute(entry) {
                            Button { openDetails?(route) } label: { Label(L10n.text("Show Details"), systemImage: "info.circle") }
                                .focused($focus, equals: .details)
                                .accessibilityIdentifier("home.upNext.details")
                        }
                        Button { store.playbackHistory.markPlayed(entry.id) } label: { Label(L10n.text("Mark as Played"), systemImage: "checkmark.circle") }
                            .focused($focus, equals: .played)
                            .accessibilityIdentifier("home.upNext.played")
                    }
                    .controlButton()
                }
                if entries.count > 1 { dots }
            }
            .padding(.top, 18)
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, DiscoverLayout.gutter).padding(.bottom, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background {
            // No TMDB backdrop: the page is tinted by the title's own cover, blurred, so show that cover itself too.
            if state.paints[entry.id] != nil, details?.backdrop == nil, state.searched[entry.id] == nil, let poster = entry.context.poster {
                WatchNowTVHeroArt(url: poster, headers: entry.context.posterHeaders ?? [:])
                    .id(entry.id).transition(.opacity)
            }
        }
        .focusSection()
        .defaultFocus($focus, .resume)
        .onChange(of: focus) { _, value in
            guard case .page(let index) = value, entries.indices.contains(index) else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { state.selected = entries[index].id }
        }
    }

    /// One dot a title; focus shows it, Select resumes it.
    private var dots: some View {
        HStack(spacing: 0) {
            ForEach(entries.indices, id: \.self) { index in
                let shown = entries[index].id == entry.id
                Button { store.resume(entries[index]) } label: {
                    Circle().fill(.white.opacity(shown ? 1 : 0.35))
                        .frame(width: focus == .page(index) ? 13 : 8, height: focus == .page(index) ? 13 : 8)
                        .frame(width: 28, height: 48).contentShape(Rectangle())
                }
                .buttonStyle(WatchNowTVDotStyle())
                .focused($focus, equals: .page(index))
                .accessibilityLabel(entries[index].context.videoName)
                .accessibilityAddTraits(shown ? [.isSelected] : [])
                .accessibilityIdentifier("home.upNext.page.\(index)")
            }
        }
        .padding(.horizontal, 16)
        .background { Capsule().fill(.white.opacity(isPage ? 0.16 : 0)) }
        .overlay { Capsule().strokeBorder(.white.opacity(isPage ? 0.6 : 0), lineWidth: 2).allowsHitTesting(false) }
        .padding(.leading, 12)
    }

    private var isPage: Bool { if case .page = focus { true } else { false } }

    private func detailsRoute(_ entry: PlaybackHistoryEntry) -> Route? {
        guard openDetails != nil, let client = store.historyClient(entry) else { return nil }
        let video = entry.listVideo
        return Route { AnyView(VideoDetailView(video: video, client: client)) }
    }
}

/// A title's own cover in the hero when TMDB has no backdrop. A landscape one (Bilibili's, a drive's still) fills the
/// hero as a backdrop does, dark toward the text and fading into the page; a portrait one stands whole on the right,
/// where filling the hero would crop most of it away.
private struct WatchNowTVHeroArt: View {
    let url: URL
    let headers: [String: String]
    @State private var image: CGImage?
    var body: some View {
        // A clear base, so the loading task runs before there is anything to show.
        ZStack {
            Color.clear
            if let image, image.width * 10 >= image.height * 13 {
                // From the top: covers put their titles there, and the foot fades into the page anyway.
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).clipped()
                    .overlay {
                        LinearGradient(stops: [.init(color: .black.opacity(0.75), location: 0), .init(color: .black.opacity(0.3), location: 0.45),
                                               .init(color: .clear, location: 0.7)], startPoint: .leading, endPoint: .trailing)
                    }
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0.55), .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
            } else if image != nil {
                WatchNowTVHeroCover(url: url, headers: headers).padding(.trailing, DiscoverLayout.gutter)
            }
        }
        .animation(.easeOut(duration: 0.3), value: image == nil)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: url) { image = await TMDBArtwork.load(url, maxPixels: 2400, headers: headers) }
    }
}

/// A title's own cover, whole and sharp, on the right of the hero: a portrait one keeps its shape.
private struct WatchNowTVHeroCover: View {
    let url: URL
    let headers: [String: String]
    @State private var aspect: CGFloat?
    var body: some View {
        GeometryReader { proxy in
            let box = CGSize(width: proxy.size.width * 0.4, height: proxy.size.height * 0.62)
            let shape = aspect ?? 2.0 / 3.0
            let size = shape > box.width / max(box.height, 1)
                ? CGSize(width: box.width, height: box.width / shape) : CGSize(width: box.height * shape, height: box.height)
            PosterImage(url: url, headers: headers, aspect: $aspect)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1) }
                .shadow(color: .black.opacity(0.5), radius: 34, y: 18)
                .opacity(aspect == nil ? 0 : 1)
                .animation(.easeOut(duration: 0.25), value: aspect == nil)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .trailing)
                .offset(y: 36)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct WatchNowTVDotStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.scaleEffect(configuration.isPressed ? 0.85 : 1) }
}

private struct WatchNowTVLogo: View {
    let url: URL
    @State private var aspect: CGFloat?
    var body: some View {
        TMDBArtwork(url: url, maxPixels: 1200, fill: false, aspect: $aspect)
            .frame(width: min(580, 160 * (aspect ?? 3.2)), height: 160, alignment: .leading)
    }
}

/// A section's name, as Discover's: plain, large, and not a button.
struct WatchNowTVHeading: View {
    let title: String
    /// The page's margin: Discover's by default; Manga's pages keep their own.
    var gutter = DiscoverLayout.gutter
    var body: some View {
        Text(title).font(.system(size: DiscoverLayout.heading, weight: .semibold)).lineLimit(1)
            .frame(height: DiscoverLayout.headingHeight, alignment: .top)
            .padding(.horizontal, gutter)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A section as a row of covers under its name.
struct WatchNowTVRail<Content: View>: View {
    let title: String
    var seeAll: WatchNowTVSeeAll? = nil
    var gutter = DiscoverLayout.gutter
    /// The row's start and end room as scroll-content margins (see `WatchNowTVRow`).
    var contentMargins = false
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WatchNowTVHeading(title: title, gutter: gutter)
            WatchNowTVRow(seeAll: seeAll, gutter: gutter, contentMargins: contentMargins, content: content)
        }
    }
}

/// A row of covers with room for the focus lift. See All waits at the start of the row, as on Discover: a sliver in the
/// margin, invisible, that Left from the first cover lands on and opens; it closes again when focus leaves it.
struct WatchNowTVRow<Content: View>: View {
    var seeAll: WatchNowTVSeeAll? = nil
    var gutter = DiscoverLayout.gutter
    /// The room before the first cover and after the last as the scroll view's content margins instead of padding on its
    /// content: the focus engine scrolls to a margin's edge, where it took padding as part of the row and (Music, whose
    /// rails run out to the page's edge and take the margin back as their gutter) drifted the covers left of their
    /// heading, further with each row focus passed.
    var contentMargins = false
    @ViewBuilder let content: () -> Content
    @FocusState private var seeAllFocused: Bool
    @State private var revealed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var leading: CGFloat { seeAll != nil && !revealed ? gutter - DiscoverLayout.spacing - 1 : gutter }
    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: DiscoverLayout.spacing) {
                if let seeAll { seeAll.revealing(revealed).focused($seeAllFocused) }
                content()
            }
            .padding(.leading, contentMargins ? 0 : leading)
            .padding(.trailing, contentMargins ? 0 : gutter).padding(.vertical, 24)
        }
        .contentMargins(.leading, contentMargins ? leading : 0, for: .scrollContent)
        .contentMargins(.trailing, contentMargins ? gutter : 0, for: .scrollContent)
        .scrollClipDisabled().scrollIndicators(.hidden)
        .focusSection()
        .onChange(of: seeAllFocused) { _, focused in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { revealed = focused }
        }
    }
}

/// A title as Discover shows one on the TV: the cover, lifted by the system under focus, over centred captions.
/// Landscape for videos whose covers are 16:9 (Bilibili's), at Discover's landscape width.
struct WatchNowTVCover: View {
    static let width = DiscoverLayout.posterWidth
    static let height = DiscoverLayout.posterWidth * 1.5
    /// The side of Music's square covers. Every music cover takes the extension wall's size (user 12-06: unify the
    /// built-in shelves and the extension playlists to the extension covers' size, T458): five columns with the
    /// wall's margins land at about 265 points on a 1920 screen, a fifth wider than a poster.
    static let musicSide = DiscoverLayout.posterWidth * 1.2
    static let landscapeWidth = DiscoverLayout.landscapeWidth
    static let landscapeHeight = DiscoverLayout.landscapeWidth * 9 / 16
    let title: String
    let detail: String
    let poster: URL?
    var headers: [String: String] = [:]
    var landscape = false
    /// A word on the cover's corner (LIVE), painted into it so it lifts with the picture.
    var badge: (text: String, color: Color)? = nil
    /// Square, at the poster's width: an album's or a playlist's cover.
    var square = false
    /// The side of a square cover when it is not the poster's width.
    var side: CGFloat? = nil
    /// Shown until the cover loads, and when there is none.
    var symbol = "film"
    /// Lines the title may take, reserved in full so neighbours line up: Music's square covers
    /// give an album's or playlist's name two, posters keep one.
    var titleLines = 1
    private var width: CGFloat { landscape ? Self.landscapeWidth : square ? (side ?? Self.width) : Self.width }
    private var height: CGFloat { landscape ? Self.landscapeHeight : square ? (side ?? Self.width) : Self.height }
    var body: some View {
        VStack(spacing: 5) {
            PosterImage(url: poster, headers: headers, symbol: symbol).frame(width: width, height: height)
                .coverOverlay(alignment: .topLeading) {
                    if let badge {
                        Text(badge.text).font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(badge.color, in: Capsule()).padding(12)
                    }
                }
            VStack(spacing: 0) {
                Text(title).font(.system(size: 26)).lineLimit(titleLines)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: titleLines > 1 ? 64 : nil, alignment: .top)
                Text(detail.isEmpty ? " " : detail).font(.system(size: 22, weight: .medium)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
            }
            .cardCaption(drop: square ? 0.09 : 0.06)
        }
        .frame(width: width)
    }
}

/// The end of a row: a dim plate as tall as the covers that turns light under focus, as Discover's See All.
struct WatchNowTVSeeAll: View {
    let height: CGFloat
    var destination: Route? = nil
    var action: () -> Void = {}
    /// Hidden to a one-point sliver until the row opens it (`WatchNowTVRow`).
    private var isRevealed = true
    init(height: CGFloat, action: @escaping () -> Void) { self.height = height; self.action = action }
    init(height: CGFloat, route: Route) { self.height = height; self.destination = route }
    func revealing(_ revealed: Bool) -> Self { var copy = self; copy.isRevealed = revealed; return copy }
    @Environment(\.openRoute) private var openRoute
    var body: some View {
        Button { if let destination { openRoute?(destination) } else { action() } } label: {
            VStack(spacing: 12) {
                Text(L10n.text("See All")).font(.system(size: 26, weight: .medium)).multilineTextAlignment(.center)
                Image(systemName: "chevron.right.circle.fill").font(.system(size: 26, weight: .medium))
            }
            .fixedSize()
            .frame(width: isRevealed ? 120 : 1, height: height)
            .clipped()
        }
        .buttonStyle(WatchNowTVPlateStyle())
        // Not 0: the focus engine passes over a fully transparent view, and Left from the first cover then opened the
        // sidebar instead of See All. A one-point sliver this faint is still invisible.
        .opacity(isRevealed ? 1 : 0.02)
        // As tall as a cover with its captions: it opens the row, and a lazy row takes its height from its first item.
        .frame(height: height + DiscoverLayout.captionHeight, alignment: .top)
        .accessibilityHidden(!isRevealed)
        .accessibilityLabel(L10n.text("See All"))
        .accessibilityIdentifier("watchnow.more")
    }
}

/// A card that draws its own plate: dim at rest, light with dark text and lifted under focus.
struct WatchNowTVPlateStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Plate(configuration: configuration) }
    private struct Plate: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            configuration.label
                .foregroundStyle(focused ? Color.black : Color.white)
                .background(Color(white: focused ? 0.88 : 1, opacity: focused ? 1 : 0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .scaleEffect(configuration.isPressed ? 1.04 : focused ? 1.08 : 1)
                .shadow(color: .black.opacity(focused ? 0.35 : 0), radius: 18, y: 10)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
        }
    }
}

/// A favorite in the Favorites row: videos and episodes by their cover; channels, songs and drive files on a plate
/// with their logo, artwork or symbol, the same size. Press and hold removes it.
private struct WatchNowTVFavorite: View {
    @Environment(Store.self) private var store
    let item: FavoriteItem

    var body: some View {
        switch item {
        case .video(let video):
            let cover = WatchNowTVCover(title: video.videoName, detail: SourceLabel(video.sourceName).text, poster: video.poster, headers: video.posterHeaders)
            if let listing = video.listingVideo(), let client = store.catalogClient(for: video) {
                RouteLink { VideoDetailView(video: listing, client: client) } label: { cover }
                    .cardButton().contextMenu { FavoriteMenuButton(item: item, name: video.videoName) }
            } else {
                Button { store.reportMissingFavoriteSource() } label: { cover }
                    .cardButton().contextMenu { FavoriteMenuButton(item: item, name: video.videoName) }
            }
        case .episode(let episode):
            Button { store.play(episode) } label: {
                WatchNowTVCover(title: episode.video.videoName, detail: episode.episodeName, poster: episode.video.poster, headers: episode.video.posterHeaders)
            }
            .cardButton().contextMenu { FavoriteMenuButton(item: item, name: episode.video.videoName) }
        case .live:
            EmptyView()
        case .music(let track):
            plate(title: track.title, detail: track.artistLine, action: { store.music.play(track) }) {
                MusicArtwork(url: track.artwork, size: 170)
            }
        case .cloud(let file):
            let cloud = CloudFile(id: file.fileID, name: file.fileName, isFolder: false, size: file.size)
            plate(title: file.fileName, detail: CloudFiles.drive(key: file.driveKey)?.name ?? file.driveKey, action: { store.play(file) }) {
                Image(systemName: cloud.symbol).font(.system(size: 72, weight: .medium)).foregroundStyle(cloud.tint)
            }
        }
    }

    private var name: String {
        switch item {
        case .live: ""
        case .music(let track): track.title
        case .cloud(let file): file.fileName
        case .video(let video): video.videoName
        case .episode(let episode): episode.video.videoName
        }
    }

    private func plate<Art: View>(title: String, detail: String, action: @escaping () -> Void, @ViewBuilder art: () -> Art) -> some View {
        Button(action: action) {
            VStack(spacing: 14) {
                art().frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 2) {
                    Text(title).font(.system(size: 24, weight: .semibold))
                    Text(detail.isEmpty ? " " : detail).font(.system(size: 20)).opacity(0.6)
                }
                .lineLimit(1).padding(.horizontal, 12)
            }
            .padding(.vertical, 22)
            .frame(width: WatchNowTVCover.width, height: WatchNowTVCover.height)
        }
        .buttonStyle(WatchNowTVPlateStyle())
        .contextMenu { FavoriteMenuButton(item: item, name: name) }
    }
}

/// A row of a source's category on Watch Now: its first page. Rows come and go as the page scrolls (it is lazy), so
/// what they loaded is kept in `WatchNowRows`: scrolling back shows it at once instead of loading it again.
struct WatchNowTVCategoryRail: View {
    @Environment(Store.self) private var store
    let title: String
    let category: String
    let client: CatalogClient
    let seeAll: Route
    private var isIndex: Bool { (client.site.raw["indexs"]?.int ?? 0) == 1 }
    private var key: String { WatchNowRows.key(category: category, client: client) }

    var body: some View {
        let row = WatchNowRows.shared.rows[key]
        Group {
            if let row, row.videos.isEmpty {
                // An empty or failing category leaves no row behind.
                Color.clear.frame(height: 0)
            } else {
                WatchNowTVRail(title: title, seeAll: row == nil ? nil : WatchNowTVSeeAll(height: WatchNowTVCover.height, route: seeAll)) {
                    if let row {
                        ForEach(Array(row.videos.prefix(20).enumerated()), id: \.offset) { index, video in
                            let cover = WatchNowTVCover(title: video.name, detail: video.remarks, poster: video.poster, headers: video.posterHeaders)
                            if isIndex {
                                Button { store.searchVideos(video.name) } label: { cover }.cardButton()
                            } else if store.swipeOn(client), !video.isFolder, video.action == nil {
                                Button {
                                    store.openSwipeQueue(items: row.videos.prefix(20).map { SwipeFeed.Item(video: $0, client: client) }, at: index)
                                } label: { cover }.cardButton()
                            } else {
                                RouteLink { CatalogDestination(video: video, client: client) } label: { cover }.cardButton()
                            }
                        }
                    } else {
                        // As tall as the covers and captions that replace them, so nothing below moves when they come.
                        ForEach(0..<6, id: \.self) { _ in
                            SkeletonBlock(cornerRadius: 12).frame(width: WatchNowTVCover.width, height: WatchNowTVCover.height)
                                .frame(height: WatchNowTVCover.height + DiscoverLayout.captionHeight, alignment: .top)
                        }
                    }
                }
            }
        }
        .task(id: key) { WatchNowRows.shared.load(category: category, client: client) }
    }
}

#endif

/// The hero's selection and artwork, read only by the hero and the backdrop: scrolling and paging must not evaluate the
/// rows again.
@MainActor @Observable final class WatchNowHeroState {
    var selected: String?
    var scrollY: CGFloat = 0
    var paints: [String: DiscoverPaint] = [:]
    var details: [String: TMDBMatch.Details] = [:]
    /// A TMDB backdrop found by searching the title and year, for titles with no match kept on this device (T509).
    var searched: [String: URL] = [:]
    var paint: DiscoverPaint? { selected.flatMap { paints[$0] } }

    /// Artwork for each title, two at a time, the shown one first: on Apple TV the TMDB backdrop this device already has
    /// for it (from its page), else one found by a TMDB search for its name and year, else its own poster, blurred; on
    /// iPhone the TMDB cover, else its own.
    func load(_ entries: [PlaybackHistoryEntry]) async {
        if selected == nil || !entries.contains(where: { $0.id == selected }) { selected = entries.first?.id }
        let missing = entries.filter { paints[$0.id] == nil }
        await withTaskGroup(of: (String, TMDBMatch.Details?, URL?, DiscoverPaint?).self) { group in
            var remaining = missing.makeIterator()
            func enqueue(_ entry: PlaybackHistoryEntry) {
                group.addTask {
                    let details = await Self.knownDetails(entry.context)
                    #if os(tvOS)
                    let found = details == nil ? await Self.searchedBackdrop(entry.context) : nil
                    let paint: DiscoverPaint? = if let backdrop = details?.backdrop ?? found {
                        await DiscoverPainter.shared.paint(backdrop)
                    } else if let poster = entry.context.poster {
                        await DiscoverPainter.shared.paint(poster, headers: entry.context.posterHeaders ?? [:], soft: true)
                    } else { nil }
                    #else
                    // The phone's hero is portrait: a cover fills it, sharp at the top, as Discover's.
                    let paint: DiscoverPaint? = if let poster = details?.heroPoster ?? details?.poster {
                        await DiscoverPainter.shared.paint(poster)
                    } else if let poster = entry.context.poster {
                        await DiscoverPainter.shared.paint(poster, headers: entry.context.posterHeaders ?? [:])
                    } else { nil }
                    #endif
                    #if os(tvOS)
                    return (entry.id, details, found, paint)
                    #else
                    return (entry.id, details, nil, paint)
                    #endif
                }
            }
            for _ in 0..<2 { if let entry = remaining.next() { enqueue(entry) } }
            for await (id, details, found, paint) in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                if let details { self.details[id] = details }
                if let found { searched[id] = found }
                if let paint { paints[id] = paint }
                if let entry = remaining.next() { enqueue(entry) }
            }
        }
    }

    /// Titles with no match on this device: TMDB's search for the name, taking its backdrop only when a result has the
    /// same name and the same year (a title with no year needs exactly one such result). Anything less sure gives nothing,
    /// and the hero falls back to the title's own cover. A title the viewer said is not on TMDB is never searched.
    nonisolated static func searchedBackdrop(_ context: PlaybackHistoryContext) async -> URL? {
        guard TMDBMatch.enabled else { return nil }
        let key = TMDBMatchStore.key(source: context.sourceKey, video: context.videoID)
        if case .some(.none) = await TMDBMatchStore.shared.choice(for: key) { return nil }
        func plain(_ text: String) -> String {
            String(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }
        let name = plain(context.videoName)
        guard name.count >= 2, let results = try? await TMDBMatch.search(context.videoName) else { return nil }
        let same = results.filter { plain($0.name) == name || ($0.originalName.map(plain) ?? "") == name }
        let year = context.year.flatMap { Int($0.prefix(4)) }
        let sure = year.map { wanted in same.filter { $0.year == wanted } } ?? (same.count == 1 ? same : [])
        guard let first = sure.first(where: { $0.backdrop != nil }), sure.count == 1 || sure.dropFirst().allSatisfy({ $0.backdrop == nil || $0.id == first.id }) else { return nil }
        return first.backdrop
    }

    /// The details the title's page found: the work the viewer chose for it, else a match kept on this device.
    nonisolated static func knownDetails(_ context: PlaybackHistoryContext) async -> TMDBMatch.Details? {
        guard TMDBMatch.enabled else { return nil }
        let key = TMDBMatchStore.key(source: context.sourceKey, video: context.videoID)
        switch await TMDBMatchStore.shared.choice(for: key) {
        case .some(.none): return nil
        case .some(.work(let type, let id, let season)): return try? await TMDBMatch.details(type, id: id, season: season)
        case nil: return await TMDBMatchStore.shared.answer(for: key)?.details
        }
    }
}

/// Watch Now's category rows, kept for the app's life. A row older than ten minutes loads again when it comes on
/// screen, showing the old covers until the new ones arrive; a load runs to the end even if the row scrolls away. Apple TV and iPhone share it.
@MainActor @Observable final class WatchNowRows {
    static let shared = WatchNowRows()
    struct Row { var videos: [Video]; var date: Date }
    private(set) var rows: [String: Row] = [:]
    @ObservationIgnored private var loading: Set<String> = []

    static func key(category: String, client: CatalogClient) -> String { "\(client.origin)|\(client.site.key)|\(category)" }

    func load(category: String, client: CatalogClient) {
        let key = Self.key(category: category, client: client)
        if let row = rows[key], Date().timeIntervalSince(row.date) < 600 { return }
        guard loading.insert(key).inserted else { return }
        Task {
            defer { loading.remove(key) }
            do {
                // Rows of one plugin source start together (Discover starts four at once), and its queue turns
                // away calls past the few it holds: wait and ask again, or the row would be gone for ten minutes.
                let page = try await PluginQueue.retrying { try await client.list(category: category, query: "", page: 1) }
                var seen = Set<String>()
                let videos = page.videos.filter { seen.insert($0.id).inserted }
                if rows[key]?.videos != videos { rows[key] = Row(videos: videos, date: Date()) } else { rows[key]?.date = Date() }
            } catch {
                Diagnostics.shared.failure("catalog", "watch now row \(client.reportContext)", error)
                // Keep covers already shown; a row that never loaded goes away.
                if rows[key] == nil { rows[key] = Row(videos: [], date: Date()) }
            }
            if rows.count > 40, let oldest = rows.min(by: { $0.value.date < $1.value.date })?.key { rows[oldest] = nil }
        }
    }
}

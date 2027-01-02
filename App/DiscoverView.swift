import SwiftUI
import TVCore

/// Catalog browsing is independent of the subscription; opening a title can search the viewer's sources.
@MainActor @Observable private final class DiscoverModel {
    private(set) var pages: [TMDBCatalog.Feed: TMDBCatalog.Page] = [:]
    private(set) var failures = Set<TMDBCatalog.Feed>()
    private(set) var collections: TMDBCatalog.Collections?
    private(set) var collectionsFailed = false
    private(set) var loading = false
    /// The first load finished. Before it the page is still loading, not empty: its first frame comes before `load` starts.
    private(set) var loaded = false
    /// The featured charts answered once, with titles or not: until then the carousel doesn't fall back to trending.
    private(set) var featuredAnswered = false
    /// The hero feeds' first round answered (titles, a trending fallback, or neither):
    /// the page stops reserving the hero's slot then, instead of holding a hero-sized
    /// blank until every shelf and every hero retry has finished.
    private(set) var heroSettled = false
    /// Douban's hot lists, only fetched while their section is shown. A list that fails is just left out.
    private(set) var douban: [DoubanCatalog.Feed: [DoubanCatalog.Item]] = [:]
    private var doubanLoading = false
    /// This week's airing calendars (the Airing Today shelves). One that fails is just left out.
    private(set) var calendar: [TMDBCalendar.Kind: TMDBCalendar.Week] = [:]
    /// The followed series' schedules (the Following Calendar shelf), by TMDB id: the kept copies at once, then fresh ones.
    private(set) var following: [Int: AirSchedule] = [:]
    static let feeds: [TMDBCatalog.Feed] = [.featured, .trending, .nowPlaying, .onTheAir, .variety, .chinese, .animation, .topMovies, .topTelevision, .family, .kids, .netflix, .disney, .appleTV, .hbo, .warner, .universal, .paramount, .sony]
    func items(_ feed: TMDBCatalog.Feed) -> [TMDBCatalog.Item] { pages[feed]?.items ?? [] }

    // R29: the hero carousel vanished whenever featured+trending lost the race against the
    // other seventeen feeds (or one slow answer) — the shelves below loaded, the big picture
    // never came, and the source capsule sat on the first shelf. The hero feeds now answer
    // from the last success at once, are fetched first, and get one retry before giving up.
    private static let heroFeeds: [TMDBCatalog.Feed] = [.featured, .trending]
    init() {
        // Every TMDB shelf seeds from its last success (R29: TMDB vanished wholesale on the
        // viewer's network and only the Douban shelves remained); fresh answers replace them.
        for feed in Self.feeds {
            if let data = UserDefaults.standard.data(forKey: "discover.feed.\(feed.rawValue)"),
               let page = try? JSONDecoder().decode(TMDBCatalog.Page.self, from: data), !page.items.isEmpty {
                pages[feed] = page
            }
        }
        featuredAnswered = pages[.featured] != nil
        // A cached hero shows at once; without one the first round settles it.
        heroSettled = pages[.featured] != nil
    }
    private func keepHero(_ feed: TMDBCatalog.Feed, _ page: TMDBCatalog.Page) { keep(feed, page) }
    private func keep(_ feed: TMDBCatalog.Feed, _ page: TMDBCatalog.Page) {
        guard !page.items.isEmpty, let data = try? JSONEncoder().encode(page) else { return }
        UserDefaults.standard.set(data, forKey: "discover.feed.\(feed.rawValue)")
    }

    func load(refresh: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false; loaded = true }
        // Hero feeds refresh behind their cached copy every visit; the rest only when missing.
        let pending = Self.feeds.filter { refresh || !loaded || pages[$0] == nil || Self.heroFeeds.contains($0) }
        async let metadata = try? TMDBCatalog.collections()
        async let anime = try? TMDBCalendar.week(.anime)
        async let series = try? TMDBCalendar.week(.tv, region: .all)
        // The hero feeds first, on their own, with one retry: they are the page's top, and
        // asking all nineteen at once starved them behind shelves nobody sees yet.
        let heroPending = pending.filter { Self.heroFeeds.contains($0) }
        // R30: the hero retry must not hold the other shelves hostage (a slow featured
        // answer left a hero-sized blank over the Douban shelves), and featuredAnswered
        // must land even when featured fails — R29 only set it on success, so the
        // trending fallback never armed and the first shelf slid under the capsule.
        let heroTask = Task { @MainActor in
            if heroPending.isEmpty { featuredAnswered = true; heroSettled = true }
            for attempt in 0..<3 {
                let missing = heroPending.filter { pages[$0] == nil || refresh && attempt == 0 }
                if missing.isEmpty { break }
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                await withTaskGroup(of: (TMDBCatalog.Feed, TMDBCatalog.Page?).self) { group in
                    for feed in missing { group.addTask { (feed, try? await TMDBCatalog.page(feed, timeout: 15)) } }
                    for await (feed, page) in group where !Task.isCancelled {
                        if let page, !page.items.isEmpty {
                            pages[feed] = page; failures.remove(feed); keepHero(feed, page)
                        }
                    }
                }
                // The first round settles the hero, as the original page did when the
                // featured feed answered either way: the trending fallback arms at once
                // and the reserved hero slot is released. Retries carry on behind the
                // page; a late success still brings the carousel in. Waiting for all
                // three rounds (up to ~47 s of timeouts) was the hero-sized blank,
                // and shrinking the slot meanwhile let the small shelves jump up
                // under the capsule and over each other's captions.
                if attempt == 0 { featuredAnswered = true; heroSettled = true }
            }
            featuredAnswered = true; heroSettled = true
        }
        await withTaskGroup(of: (TMDBCatalog.Feed, TMDBCatalog.Page?).self) { group in
            for feed in pending where !Self.heroFeeds.contains(feed) {
                group.addTask { (feed, try? await TMDBCatalog.page(feed)) }
            }
            for await (feed, page) in group {
                guard !Task.isCancelled else { continue }
                if let page { pages[feed] = page; failures.remove(feed); keep(feed, page) }
                else if pages[feed] == nil { failures.insert(feed) }
            }
        }
        await heroTask.value
        let fresh = await metadata
        let weeks = (anime: await anime, series: await series)
        if !Task.isCancelled {
            if let week = weeks.anime { calendar[.anime] = week }
            if let week = weeks.series { calendar[.tv] = week }
        }
        if !Task.isCancelled {
            if let fresh { collections = fresh; collectionsFailed = false }
            else { collectionsFailed = true }
        }
    }

    func loadFollowing(_ ids: [Int]) async {
        guard !ids.isEmpty else { following = [:]; return }
        let kept = await AirSchedules.shared.cached(ids)
        if following.isEmpty { following = kept }
        let fresh = await AirSchedules.shared.schedules(ids)
        if !Task.isCancelled { following = kept.merging(fresh) { _, new in new } }
    }

    func loadDouban(refresh: Bool = false) async {
        guard !doubanLoading else { return }
        doubanLoading = true
        defer { doubanLoading = false }
        let pending = DoubanCatalog.Feed.allCases.filter { refresh || douban[$0] == nil }
        await withTaskGroup(of: (DoubanCatalog.Feed, [DoubanCatalog.Item]?).self) { group in
            for feed in pending {
                group.addTask {
                    do { return (feed, try await DoubanCatalog.items(feed)) } catch {
                        if !(error is CancellationError) { Diagnostics.shared.record(.warning, "douban", "list=\(feed.rawValue) failed=\(String(reflecting: error))") }
                        return (feed, nil)
                    }
                }
            }
            for await (feed, items) in group where !Task.isCancelled {
                if let items, !items.isEmpty { douban[feed] = items }
            }
        }
    }
}

/// Catalog layout: a 1.5:1 portrait hero, 17 pt gutters,
/// 116 × 174 pt covers, and a wider landscape rail for the weekly trend list.
/// The TMDB library page. `DiscoverView` wraps it with the content-source menu (iPhone, iPad, Mac).
struct DiscoverLibraryView: View {
    @Environment(Store.self) private var store
    @State private var model = DiscoverModel()
    @State private var heroState = DiscoverHeroState()
    @State private var onScreen = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var editing = false
    @State private var searchShown = false
    /// Scrolled past the hero's foot: on the Mac the toolbar's scroll edge comes back.
    @State private var pastHero = false
    @Environment(\.openRoute) private var openRoute
    /// The content-source button, drawn in the first row on Apple TV beside the magnifier (`DiscoverView` supplies both).
    var sourceTitle: String = "TMDB"
    var onSwitchSource: (() -> Void)? = nil
    /// The source list was just dismissed with Back: the next Back on the capsule keeps going to the sidebar instead of
    /// reopening the list (user 12-06 23:23, T461). Cleared when the focus leaves the capsule.
    @Binding var menuBackedOut: Bool
    #if os(tvOS)
    @FocusState private var tvFocus: DiscoverTVFocus?
    @State private var tvDefaultFocused = false
    /// Armed only by a Right from the source capsule (Dong, T599): the magnifier stays out of the focus graph until
    /// then, so the engine's own picks (entering the page, an Up from below, a re-pick after a reload) can never
    /// land on it, and a Right always can. Disarmed again when the focus leaves it.
    @State private var searchArmed = false
    /// Just switched to this page in the Discover tab's menu: the first hero cover takes focus once it loads (T581).
    @Environment(\.tvDiscoverSwitched) private var discoverSwitched
    /// Bumped to scroll the page back to its top (Back from below, to reach the first row again).
    @State private var tvScrollTop = 0
    /// R44: scrolled down, the top row (TMDB source switch + search) hides instead of
    /// covering the shelves; back at the top it shows again, as inside a source.
    private var tvRowHidden: Bool { heroState.scrollY > 60 }
    #endif
    @AppStorage("discover.hiddenSections") private var hiddenSections = ""
    /// Comma-separated section ids in the viewer's order (Edit Layout, drag to reorder). Featured Titles stays first.
    @AppStorage("discover.sectionOrder") private var sectionOrder = ""
    /// Douban's lists are in Chinese: shown by default only when the app is.
    @AppStorage("discover.doubanShown") private var doubanShown = TMDBMatch.language.hasPrefix("zh")
    /// IMDb's and Douban's charts of the day (#631), or this week's TMDB trending titles when those didn't load.
    /// Not trending while they still may: the carousel would change under the viewer.
    private var featured: [TMDBCatalog.Item] {
        let charts = model.items(.featured).filter { $0.poster != nil }
        guard charts.isEmpty, model.featuredAnswered else { return Array(charts.prefix(10)) }
        return Array(model.items(.trending).filter { $0.poster != nil }.prefix(8))
    }
    var body: some View {
        #if DEBUG
        // QA fixture: no Discover request; the page just opens the fixture title.
        if DiscoverQAFixture.offline { Color.black.ignoresSafeArea().task { await qaFollowing() } } else { pageBody }
        #else
        pageBody
        #endif
    }
    @ViewBuilder private var pageBody: some View {
        // Turning Featured Titles off in Edit Layout also drops its backdrop, trailer and colours (#447).
        let heroShown = visible(.hero)
        // The hero's first round has not answered: its slot is reserved at full hero
        // height (the original page's spinner), so the shelves below — Douban's small
        // covers included — start under the slot and never jump up under the source
        // capsule or over the hero's captions when the carousel lands. The slot is
        // released as soon as that round answers, titles or not (`heroSettled`), so
        // a dead hero feed cannot hold a hero-sized blank over the page.
        let waitingHero = heroShown && featured.isEmpty && !model.heroSettled
        // Edit Layout and the TMDB note sit at the foot of the page: under the spinner they showed for a moment on every
        // first visit, then the shelves pushed them away (#2036).
        let waiting = waitingHero || (featured.isEmpty && model.douban.isEmpty
                                       && model.pages.values.allSatisfy { $0.items.isEmpty }
                                       && (model.loading || !model.loaded))
        GeometryReader { proxy in
            let heroHeight = DiscoverLayout.heroHeight(proxy.size.width)
            ZStack(alignment: .top) {
                if heroShown {
                    DiscoverHeroBackground(state: heroState, items: featured, width: proxy.size.width, height: heroHeight,
                                           active: onScreen && scenePhase == .active)
                } else {
                    DiscoverBackdrop(paint: nil, width: proxy.size.width, heroHeight: heroHeight, scrollY: 0, trailer: nil, playsTrailer: false)
                }
                ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 30) {
                        if waiting {
                            // Full hero height while the hero is undecided, however many
                            // shelves have already loaded beneath it: a shrunken slot is
                            // what let the small covers slide up under the capsule and
                            // then jump back down when the big picture arrived.
                            ProgressView().frame(maxWidth: .infinity)
                                .frame(height: waitingHero ? heroHeight : 180)
                        }
                        ForEach(orderedSections.filter(visible)) { section in
                            sectionView(section, width: proxy.size.width)
                        }
                        if !model.failures.isEmpty || model.collectionsFailed {
                            Button { Task { await model.load() } } label: {
                                Label(L10n.text("Some lists couldn't load. Try again."), systemImage: "arrow.clockwise")
                                    #if !os(tvOS)
                                    .font(.subheadline).frame(maxWidth: .infinity).padding()
                                    #endif
                            }
                            #if os(tvOS)
                            .controlButton().frame(maxWidth: .infinity)
                            #else
                            .buttonStyle(.plain)
                            #endif
                            .accessibilityIdentifier("discover.retry")
                        }
                        if !model.loading, model.loaded, model.pages.values.allSatisfy({ $0.items.isEmpty }) {
                            EmptyResults(symbol: "film", title: L10n.text("No Titles Available"), message: L10n.text("Please try again later."),
                                         // The failure row above already offers a retry.
                                         action: model.failures.isEmpty && !model.collectionsFailed ? L10n.text("Try Again") : nil) { Task { await model.load() } }
                        }
                        if !waiting {
                            Button { editing = true } label: {
                                Label(L10n.text("Edit Layout"), systemImage: "slider.horizontal.3")
                                    #if !os(tvOS)
                                    .font(.subheadline).padding(18).glassSurface(.regular, in: Capsule())
                                    #endif
                            }
                            // On tvOS .plain lays its focus platter under the glass capsule; one glass control instead.
                            #if os(tvOS)
                            .controlButton()
                            #else
                            .buttonStyle(.plain)
                            #endif
                            .frame(maxWidth: .infinity).padding(.top, 10)
                            HStack(spacing: 8) {
                                TMDBBadge()
                                Text(L10n.text("This product uses the TMDB API but is not endorsed or certified by TMDB."))
                                    .font(.caption2).foregroundStyle(.white.opacity(0.5))
                            }.padding(.horizontal, DiscoverLayout.gutter).padding(.vertical, 20)
                        }
                    }
                    .id("discover.top")
                    .padding(.bottom, 28)
                    // With hero titles (or their reserved slot) the carousel itself is
                    // the page's top and the capsule floats over its backdrop, clear of
                    // the title at its foot, as the original page draws it. Without
                    // them the first shelf must clear the capsule: on tvOS the overlay
                    // row ends at 114 pt, so 150; on iOS the page no longer ignores
                    // the top safe area (below), so the shelf starts under the
                    // toolbar's capsule by construction and only needs a gutter.
                    #if os(tvOS)
                    .padding(.top, heroShown && !featured.isEmpty || waiting ? 0 : 150)
                    #elseif os(iOS)
                    .padding(.top, heroShown && !featured.isEmpty || waiting ? 0 : 16)
                    #endif
                    .modifier(DiscoverScrollReader(space: "discoverScroll"))
                }
                .coordinateSpace(name: "discoverScroll")
                #if os(tvOS)
                .onChange(of: tvScrollTop) { _, _ in withAnimation { reader.scrollTo("discover.top", anchor: .top) } }
                #endif
                .modifier(DiscoverScrollObserver { value in
                    // Past the hero's foot the backdrop has faded out and nothing else follows the scroll: the offset
                    // stops there, so scrolling the shelves no longer draws the backdrop again on every frame (#3412).
                    let y = min(value, heroHeight)
                    if heroState.scrollY != y { heroState.scrollY = y }
                    // Only crossing the hero's foot changes the toolbar, so scrolling doesn't evaluate the page again.
                    let past = value > heroHeight - 140
                    if pastHero != past { pastHero = past }
                })
                .scrollIndicators(.hidden)
                .refreshable {
                    if doubanShown {
                        async let douban: Void = model.loadDouban(refresh: true)
                        await model.load(refresh: true)
                        await douban
                    } else { await model.load(refresh: true) }
                }
                }
            }
            #if os(macOS)
            // The reader's own frame ignoring the safe area isn't enough on the Mac: what it holds still starts below the
            // window toolbar, leaving a band over the hero.
            .ignoresSafeArea(edges: heroShown && (!featured.isEmpty || waiting) ? .top : [])
            #endif
        }
        .modifier(DiscoverHeroTheme(state: heroState, hero: heroShown))
        .navigationTitle("")
        #if !os(macOS)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        #if os(tvOS)
        .toolbarColorScheme(.dark, for: .navigationBar)
        #else
        .toolbarColorScheme(heroShown && heroState.paint?.isDark == false ? .light : .dark, for: .navigationBar)
        #endif
        #endif
        #if os(tvOS)
        .overlay(alignment: .topLeading) {
            // One row, one focus section: the source button right after the page's own "Discover" pill, the magnifier at the
            // right end. Two full-width sections stacked on the same row (one for each button) left the source button
            // unreachable: Up from the hero always chose the other one.
            HStack(spacing: 0) {
                if let onSwitchSource {
                    Button(action: onSwitchSource) {
                        HStack(spacing: 6) {
                            if sourceTitle == "TMDB" { TMDBLogo(height: 26) } else { Text(sourceTitle).lineLimit(1) }
                            Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold))
                        }.font(.system(size: 30, weight: .semibold))
                    }
                    .glassPill()
                    .focused($tvFocus, equals: .source)
                    // R29: with no hero titles this handler consumed Down and moved nowhere —
                    // focus was locked on the capsule, the shelves below unreachable. Without
                    // a hero the engine moves by itself (and the magnifier stays reachable).
                    .onMoveCommand(perform: featured.isEmpty ? nil : { direction in
                        // Right is the magnifier's only entrance (Dong, T599): arm it first, then focus it a tick
                        // later, once the focusable change has landed.
                        if direction == .right { searchArmed = true; Task { @MainActor in tvFocus = .search } }
                        else if direction == .down, heroShown, !featured.isEmpty {
                            tvFocus = .page(featured.firstIndex { $0.key == heroState.id } ?? 0)
                        }
                    })
                    .accessibilityLabel(L10n.text("Switch Source"))
                    .accessibilityValue(sourceTitle)
                    .accessibilityIdentifier("discover.source")
                    // A third of the R33 gap after the collapsed tab pill (user 23:33: the gap measured ~164px on the
                    // device photo, so ~55px stays). Every source's capsule keeps this same gap (user 23:34).
                    .padding(.leading, 225)
                }
                Spacer(minLength: 0)
                // R106: the TMDB catalog search stays as it was; a second magnifier after it opens
                // Global Search (user: 前面那个保留原来的tmdb搜索功能，后面再增加一个🔍实现全局搜索).
                Button { searchShown = true } label: { Image(systemName: "text.magnifyingglass") }
                    .glassRoundIcon(side: 76)
                    .focused($tvFocus, equals: .search)
                    // Out of the focus graph until the capsule arms it (Dong, T599): Up and Down moves skip it, they
                    // never enter, so there is nothing to bounce back. With no capsule it stays reachable, as before.
                    // With no hero titles the capsule cannot arm it (its handler is off, above), so it stays reachable too.
                    .focusable(onSwitchSource == nil || searchArmed || featured.isEmpty)
                    .onMoveCommand(perform: featured.isEmpty ? nil : { direction in
                        if direction == .left, onSwitchSource != nil { tvFocus = .source }
                        else if direction == .right { tvFocus = .globalSearch }
                        else if direction == .down, heroShown, !featured.isEmpty {
                            tvFocus = .page(featured.firstIndex { $0.key == heroState.id } ?? 0)
                        }
                    })
                    .accessibilityLabel(L10n.text("Search Catalog"))
                    .accessibilityIdentifier("discover.home.search")
                Button { store.openGlobalSearch() } label: { Image(systemName: "magnifyingglass") }
                    .glassRoundIcon(side: 76)
                    .focused($tvFocus, equals: .globalSearch)
                    .focusable(onSwitchSource == nil || searchArmed || featured.isEmpty)
                    .onMoveCommand(perform: featured.isEmpty ? nil : { direction in
                        if direction == .left { tvFocus = .search }
                        else if direction == .down, heroShown, !featured.isEmpty {
                            tvFocus = .page(featured.firstIndex { $0.key == heroState.id } ?? 0)
                        }
                    })
                    .accessibilityLabel(L10n.text("Global Search"))
                    .accessibilityIdentifier("discover.home.globalSearch")
                    .padding(.leading, 16)
                    .padding(.trailing, 50)
            }
            .frame(maxWidth: .infinity).focusSection()
            // 38, not 50: the 76-point circle sets the row's height, and at 50 the row's center measured ~12 points
            // below the back pill's center on the R33 device photo (user 23:33).
            .padding(.top, 38)
            // R44: TMDB switch + search hide scrolled down, show back at the top.
            .opacity(tvRowHidden ? 0 : 1)
            .disabled(tvRowHidden)
            .animation(.easeOut(duration: 0.2), value: tvRowHidden)
        }
        // R43: navigation is strictly layered, in and out in reverse. This is the tab's
        // outermost layer, so Back is the system's: to the sidebar （换栏目）, and Back
        // there leaves the app. No capsule/menu detours on the way out.
        .onExitCommand(perform: nil)
        .onChange(of: tvFocus) { old, focus in
            if focus != .source, menuBackedOut { menuBackedOut = false }
            // The switch's first-cover move landed: the flag is spent whatever path brought the focus there.
            if case .page = focus, discoverSwitched?.wrappedValue == true { discoverSwitched?.wrappedValue = false }
            // The magnifier was left: disarm it, so the engine's next vertical pick skips it again (Dong, T599).
            if (old == .search || old == .globalSearch), focus != .search, focus != .globalSearch { searchArmed = false }
        }
        // Entering the page lands on the source capsule (the magnifier only when there is no source switch), once (T476).
        // defaultFocus makes the engine's own first pick that button, so nothing moves afterwards and the page
        // does not shift when a later correction lands.
        .defaultFocus($tvFocus, discoverSwitched?.wrappedValue == true && heroShown && !featured.isEmpty ? DiscoverTVFocus.page(0)
                      : (onSwitchSource != nil ? DiscoverTVFocus.source : DiscoverTVFocus.search))
        // After a source switch the first cover takes focus (Dong, T581): the hero loads after the page appears, so the
        // move waits for it and is retried once, as the Back-chain moves are.
        .onChange(of: featured.first?.key) { _, key in
            guard key != nil, discoverSwitched?.wrappedValue == true else { return }
            discoverSwitched?.wrappedValue = false
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                tvFocus = .page(0)
                try? await Task.sleep(for: .milliseconds(450))
                if tvFocus != .page(0) { tvFocus = .page(0) }
            }
        }
        .task {
            guard !tvDefaultFocused else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !tvDefaultFocused else { return }
            tvDefaultFocused = true
            // Dong, T476: the source capsule is the default, not the magnifier. Only set it when focus is not
            // already there or on the page's own items he moved to (no focus yet, or the magnifier the engine picked).
            // Right after a source switch the target is the first cover instead (T581).
            let target: DiscoverTVFocus = discoverSwitched?.wrappedValue == true && heroShown && !featured.isEmpty ? .page(0)
                : (onSwitchSource != nil ? .source : .search)
            if tvFocus == nil || tvFocus == .search { tvFocus = target }
        }
        #else
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { searchShown = true } label: { Image(systemName: "text.magnifyingglass") }
                    .accessibilityLabel(L10n.text("Search Catalog"))
                    .accessibilityIdentifier("discover.home.search")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { store.openGlobalSearch() } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel(L10n.text("Global Search"))
                    .accessibilityIdentifier("discover.home.globalSearch")
            }
        }
        #endif
        .modifier(DiscoverSearchPresentation(isPresented: $searchShown))
        #if os(tvOS)
        .ignoresSafeArea()
        #else
        // Only the hero (or its reserved slot while it loads) runs under the status and
        // navigation bars. Hero section shown but no hero titles — every TMDB feed
        // failed — must not ignore the top either: the first shelf then started under
        // the source capsule, its covers and captions overlapped by it.
        .ignoresSafeArea(edges: heroShown && (!featured.isEmpty || waiting) ? .top : [])
        #endif
        #if os(macOS)
        .heroUnderToolbar(heroShown && !pastHero)
        #endif
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        .task { await model.load() }
        // R28: the featured hero is a carousel, not a still: it advances by itself every five
        // seconds while the page is on screen at its top. A drag, a scroll past the hero, or
        // (on tvOS) focus resting on the page dots pauses it, so it never moves under the
        // viewer's hand or focus; manual swiping and the dots work as before, and tapping a
        // title still opens its detail. No featured titles, no carousel and no placeholder.
        .task(id: featured.map(\.key)) {
            guard featured.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, onScreen, scenePhase == .active, heroShown,
                      !heroState.dragging, heroState.scrollY < 60, featured.count > 1 else { continue }
                #if os(tvOS)
                if case .page = tvFocus { continue }
                #endif
                let at = featured.firstIndex { $0.key == heroState.id } ?? 0
                withAnimation(.easeInOut(duration: 0.45)) {
                    heroState.id = featured[(at + 1) % featured.count].key
                }
            }
        }
        // `-qaEditLayout 1` opens Edit Layout once the page is up, for screenshots.
        .task { if UserDefaults.standard.bool(forKey: "qaEditLayout") { try? await Task.sleep(for: .seconds(3)); editing = true } }
        .task(id: doubanShown) { if doubanShown { await model.loadDouban() } }
        .task(id: store.followedShows.shows.map(\.id)) { if visible(.following) { await model.loadFollowing(store.followedShows.shows.map(\.id)) } }
        .modifier(DiscoverToastHost())
        #if DEBUG
        .task { await qaFollowing() }
        #endif
        #if os(tvOS)
        .fullScreenCover(isPresented: $editing) {
            DiscoverTVEditLayout(sections: orderedSections, title: { $0.title }, isShown: { visible($0) },
                                 toggle: { section in shown(section).wrappedValue.toggle() },
                                 move: { index, delta in moveSections(from: IndexSet(integer: index), to: delta < 0 ? index - 1 : index + 2) },
                                 done: { editing = false })
        }
        #else
        .sheet(isPresented: $editing) {
            NavigationStack {
                Form {
                    ForEach(orderedSections) { section in
                        Toggle(section.title, isOn: shown(section))
                            #if !os(tvOS)
                            .settingsSwitch()
                            #endif
                            .moveDisabled(section == .hero)
                    }
                    .onMove(perform: moveSections)
                }
                #if os(iOS)
                .environment(\.editMode, .constant(.active))
                #endif
                .navigationTitle(L10n.text("Edit Layout"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { editing = false } } }
            }.preferredColorScheme(.dark).discoverSheetSize(width: 420, height: 560)
        }
        #endif
    }

    /// The sections in the viewer's saved order: Featured Titles first, then the saved ids, then any the order doesn't know yet.
    private var orderedSections: [DiscoverSection] {
        let saved = sectionOrder.split(separator: ",").compactMap { DiscoverSection(rawValue: String($0)) }.filter { $0 != .hero }
        var seen = Set<DiscoverSection>()
        let rest = (saved + DiscoverSection.allCases.filter { $0 != .hero }).filter { seen.insert($0).inserted }
        return [.hero] + rest
    }

    private func moveSections(from source: IndexSet, to destination: Int) {
        var list = orderedSections
        list.move(fromOffsets: source, toOffset: destination)
        // Featured Titles is pinned first, whatever was dragged past it.
        list.removeAll { $0 == .hero }
        sectionOrder = list.map(\.rawValue).joined(separator: ",")
    }

    private func visible(_ section: DiscoverSection) -> Bool {
        section == .douban ? doubanShown : !hiddenSections.split(separator: ",").contains(Substring(section.rawValue))
    }

    /// Whether Edit Layout shows the section on the page.
    private func shown(_ section: DiscoverSection) -> Binding<Bool> {
        Binding(get: { visible(section) }, set: { shown in
            if section == .douban { doubanShown = shown; return }
            var hidden = Set(hiddenSections.split(separator: ",").map(String.init))
            if shown { hidden.remove(section.rawValue) } else { hidden.insert(section.rawValue) }
            hiddenSections = hidden.sorted().joined(separator: ",")
        })
    }

    @ViewBuilder private func sectionView(_ section: DiscoverSection, width: CGFloat) -> some View {
        switch section {
        case .hero:
            if !featured.isEmpty {
                #if os(tvOS)
                DiscoverHeroCarousel(items: featured, state: heroState, width: width, tvFocus: $tvFocus, hasSourceButton: onSwitchSource != nil).padding(.bottom, -15)
                #else
                DiscoverHeroCarousel(items: featured, state: heroState, width: width).padding(.bottom, -15)
                #endif
            }
        case .douban: doubanShelves
        case .following: following
        case .airingAnime: airing(.anime)
        case .airingSeries: airing(.tv)
        case .nowPlaying: shelf(.nowPlaying)
        case .onTheAir: shelf(.onTheAir)
        case .trending: shelf(.trending, landscape: true)
        case .collections: collections(width: width)
        case .animation: shelf(.animation)
        case .people: people
        case .networks: brands(model.collections?.networks ?? [], title: section.title, width: 302)
        case .genres: genreCards
        case .rankings: rankings(width: width)
        case .companies: brands(model.collections?.companies ?? [], title: section.title, width: 197, studio: true)
        }
    }

    #if DEBUG
    /// QA: `-qaFollowShows 261315,…` follows those TMDB series; `-qaDiscoverOpen tv:<id>|following` opens that page.
    private func qaFollowing() async {
        let defaults = UserDefaults.standard
        if let ids = defaults.string(forKey: "qaFollowShows"), !DiscoverQA.followSeeded {
            DiscoverQA.followSeeded = true
            // Unstructured, so the page being rebuilt at launch (the Mac's sidebar) doesn't cancel it halfway.
            let followed = store.followedShows
            await Task { @MainActor in
                for id in ids.split(separator: ",").compactMap({ Int($0) }) where !followed.contains(id) {
                    guard let value = try? await TMDBMatch.details(.tv, id: id, season: nil) else { continue }
                    followed.follow(TMDBCatalog.Item(id: id, mediaType: .tv, name: value.name, originalName: value.originalName, year: value.year,
                                                     overview: value.overview, poster: value.poster, backdrop: value.backdrop, rating: value.rating, genreIDs: []))
                }
            }.value
        }
        if let page = defaults.string(forKey: "qaDiscoverOpen"), !DiscoverQA.pageOpened {
            DiscoverQA.pageOpened = true
            if page == "fixture" {
                DiscoverQAFixture.seed()
                openRoute?(Route { AnyView(DiscoverDetailView(item: DiscoverQAFixture.firstItem)) })
            }
            else if page == "following" { openRoute?(Route { AnyView(DiscoverFollowingView()) }) }
            else if page == "person" {
                // The fixture's actor page as the first page of the stack, so the work page it opens is one level deep.
                DiscoverQAFixture.seed()
                openRoute?(Route { AnyView(DiscoverPersonView(id: 7001, name: "QA Actor 0", profile: nil)) })
            }
            else if page.hasPrefix("douban:") {
                // `douban:<title>` opens that title as a Douban list does: matched to TMDB while its own card shows.
                let item = DoubanCatalog.Item(id: "qa-" + page, title: String(page.dropFirst(7)), year: nil, rating: nil, cover: nil, mediaType: .tv)
                openRoute?(Route { AnyView(DoubanTitleView(item: item)) })
            }
            else if page.hasPrefix("tv:"), let id = Int(page.dropFirst(3)) {
                let item = TMDBCatalog.Item(id: id, mediaType: .tv, name: "", originalName: "", year: nil, overview: "", poster: nil, backdrop: nil, rating: nil, genreIDs: [])
                openRoute?(Route { AnyView(DiscoverDetailView(item: item)) })
            }
        }
    }
    #endif

    /// The followed series (#1186), the next to air first, with when and which episodes; its heading opens the coming
    /// weeks. Only once the viewer follows something.
    @ViewBuilder private var following: some View {
        let shows = store.followedShows.shows
        if !shows.isEmpty {
            let today = DiscoverFollowing.today
            let entries = AirSchedule.upcoming(shows, schedules: model.following, today: today)
            VStack(alignment: .leading, spacing: 0) {
                #if os(tvOS)
                sectionHeading(DiscoverSection.following.title)
                DiscoverTVNativeShelf(entries: entries.map(DiscoverFollowing.entry), identifier: "following") { index in
                    if let index {
                        let show = entries[index].show
                        openRoute?(Route { AnyView(DiscoverDetailView(item: show.catalogItem)) })
                    } else {
                        let schedules = model.following
                        openRoute?(Route { AnyView(DiscoverFollowingView(initial: schedules)) })
                    }
                }.frame(height: DiscoverLayout.posterWidth * 1.5 + DiscoverLayout.captionHeight + 48)
                #else
                moreHeading(DiscoverSection.following.title, identifier: "discover.more.following") {
                    DiscoverFollowingView(initial: model.following)
                }
                DiscoverRail(arrowCenter: 87) {
                    LazyHStack(alignment: .top, spacing: DiscoverLayout.spacing) {
                        ForEach(entries) { entry in
                            DiscoverFollowingLink(show: entry.show) {
                                DiscoverFollowingTile(show: entry.show, caption: DiscoverFollowing.caption(entry, today: today),
                                                      highlight: entry.day?.date == today).frame(width: DiscoverLayout.posterWidth)
                            }
                        }
                    }.padding(.horizontal, DiscoverLayout.gutter)
                }
                #endif
            }
        }
    }

    /// Today's anime or series from the one before the next to air, as a shelf; its heading opens the week.
    @ViewBuilder private func airing(_ kind: TMDBCalendar.Kind) -> some View {
        if let today = model.calendar[kind]?.today(), !today.items.isEmpty {
            let next = DiscoverAiring.next(today.items)
            VStack(alignment: .leading, spacing: 0) {
                #if os(tvOS)
                // The native row, as the TMDB shelves: Left from the first title brings out See All (the week page).
                sectionHeading(kind.shelfTitle)
                let items = DiscoverAiring.fromNow(today.items)
                DiscoverTVNativeShelf(entries: items.map { DiscoverAiring.entry($0, next: $0.id == next) }, identifier: "calendar.\(kind.rawValue)") { index in
                    if let index {
                        let item = items[index]
                        openRoute?(Route { AnyView(DiscoverAiring.destination(item)) })
                    } else {
                        openRoute?(Route { AnyView(DiscoverCalendarView(initial: model.calendar, kind: kind)) })
                    }
                }.frame(height: DiscoverLayout.posterWidth * 1.5 + DiscoverLayout.captionHeight + 48)
                #else
                moreHeading(kind.shelfTitle, identifier: "discover.more.calendar.\(kind.rawValue)") {
                    DiscoverCalendarView(initial: model.calendar, kind: kind)
                }
                DiscoverRail(arrowCenter: 87) {
                    LazyHStack(alignment: .top, spacing: DiscoverLayout.spacing) {
                        ForEach(DiscoverAiring.fromNow(today.items)) { item in
                            DiscoverAiringLink(item: item) {
                                DiscoverAiringTile(item: item, next: item.id == next).frame(width: DiscoverLayout.posterWidth)
                            }
                            .accessibilityIdentifier("discover.calendar.\(item.id)")
                        }
                    }.padding(.horizontal, DiscoverLayout.gutter)
                }
                #endif
            }
            #if DEBUG
            .task {
                // QA: -qaCalendarOpen anime|tv opens the week page (with -qaCalendar for a local Worker).
                if kind == .anime, let value = UserDefaults.standard.string(forKey: "qaCalendarOpen"), !DiscoverQA.calendarOpened {
                    DiscoverQA.calendarOpened = true
                    let kind = TMDBCalendar.Kind(rawValue: value) ?? .anime
                    openRoute?(Route { AnyView(DiscoverCalendarView(initial: model.calendar, kind: kind)) })
                }
            }
            #endif
        }
    }

    #if !os(tvOS)
    /// A shelf's heading that opens its full list, as the TMDB shelves' do.
    private func moreHeading<Destination: View>(_ title: String, identifier: String,
                                                @ViewBuilder destination: @escaping @MainActor () -> Destination) -> some View {
        RouteLink(destination: destination) {
            HStack {
                Text(title).font(.system(size: DiscoverLayout.heading, weight: .semibold))
                Spacer()
                Image(systemName: "chevron.forward").font(.system(size: 14, weight: .semibold))
            }.frame(height: DiscoverLayout.headingHeight, alignment: .top).contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.horizontal, DiscoverLayout.gutter)
        .accessibilityIdentifier(identifier)
    }
    #endif

    private func sectionHeading(_ title: String) -> some View {
        Text(title).font(.system(size: DiscoverLayout.heading, weight: .semibold))
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: DiscoverLayout.headingHeight, alignment: .top)
            .padding(.horizontal, DiscoverLayout.gutter)
    }

    @ViewBuilder private var people: some View {
        if let people = model.collections?.people, !people.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                sectionHeading(L10n.text("People"))
                #if os(tvOS)
                // Round photos that take the system's focus lift and glass rim themselves, as in Rex: a card plate
                // drew a rectangle around the circle.
                DiscoverTVRow {
                    ForEach(people) { person in
                        RouteLink {
                            DiscoverPersonView(id: person.id, name: person.name, profile: person.profile)
                        } label: {
                            VStack(spacing: 16) {
                                PosterImage(url: person.profile, symbol: "person.fill").frame(width: 200, height: 200)
                                Text(person.name).font(.system(size: 26, weight: .medium)).lineLimit(1).cardCaption()
                            }.frame(width: 200)
                        }
                        .cardButton(.circle)
                        .accessibilityIdentifier("discover.person.\(person.id)")
                    }
                }
                #else
                DiscoverRail(arrowCenter: 41.5) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(people) { person in
                            RouteLink {
                                DiscoverPersonView(id: person.id, name: person.name, profile: person.profile)
                            } label: {
                                VStack(spacing: 7) {
                                    PosterImage(url: person.profile, symbol: "person.fill").frame(width: DiscoverLayout.personWidth, height: DiscoverLayout.personWidth).clipShape(Circle())
                                    Text(person.name).font(.system(size: DiscoverLayout.caption)).lineLimit(1)
                                }.frame(width: DiscoverLayout.personWidth)
                            }.tmdbCardButton()
                        }
                    }.padding(.horizontal, DiscoverLayout.gutter)
                }
                #endif
            }
        }
    }

    @ViewBuilder private func brands(_ brands: [TMDBCatalog.Brand], title: String, width: CGFloat, studio: Bool = false) -> some View {
        if !brands.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                sectionHeading(title)
                #if os(tvOS)
                DiscoverTVRow {
                    ForEach(brands) { brand in
                        RouteLink { DiscoverBrowseView(title: brand.name, filter: brand.feed.brandFilter, logo: brand.logo) } label: {
                            if studio {
                                DiscoverTVStudioCard(brand: brand, backdrop: model.items(brand.feed).lazy.compactMap(\.backdrop).first)
                            } else {
                                DiscoverTVNetworkCard(brand: brand, items: Array(model.items(brand.feed).filter { $0.poster != nil }.prefix(9)))
                            }
                        }.panelCardButton(cornerRadius: studio ? 20 : 24).accessibilityLabel(brand.name)
                    }
                }
                #else
                DiscoverRail {
                    LazyHStack(spacing: 13) {
                        ForEach(brands) { brand in
                            RouteLink { DiscoverBrowseView(title: brand.name, filter: brand.feed.brandFilter, logo: brand.logo) } label: {
                                DiscoverBrandCard(brand: brand, items: Array(model.items(brand.feed).prefix(4)), width: width)
                            }.tmdbCardButton().accessibilityLabel(brand.name)
                        }
                    }.padding(.horizontal, DiscoverLayout.gutter)
                }
                #endif
            }
        }
    }

    private var genreCards: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeading(L10n.text("Browse by Genre"))
            #if os(tvOS)
            DiscoverTVRow {
                ForEach(tvGenres) { genre in
                    RouteLink { DiscoverBrowseView(title: genre.title, filter: genre.filter) } label: {
                        DiscoverTVGenreCard(title: genre.title, posters: genre.posters)
                    }.panelCardButton(cornerRadius: 20).accessibilityIdentifier("discover.genre.\(genre.id)")
                }
            }
            #else
            DiscoverRail {
                // Lazy, as the other rails: an eager stack laid out every card of the row each time it scrolled in.
                LazyHStack(spacing: 13) {
                    ForEach([TMDBCatalog.Feed.family, .animation, .kids], id: \.self) { feed in
                        RouteLink { DiscoverBrowseView(title: feed.title, filter: .genre(feed == .family ? 10751 : feed == .kids ? 10762 : 16, type: feed == .family ? .movie : .tv)) } label: {
                            HStack(spacing: 15) {
                                ZStack {
                                    ForEach(Array(model.items(feed).prefix(3).enumerated()).reversed(), id: \.element.key) { index, item in
                                        PosterImage(url: item.poster).frame(width: 49, height: 73).clipShape(RoundedRectangle(cornerRadius: 6))
                                            .rotationEffect(.degrees(Double(index) * 5)).offset(x: CGFloat(index) * 9)
                                    }
                                }.frame(width: 72, height: 80)
                                Text(feed.title).font(.system(size: 19, weight: .semibold))
                            }
                            .frame(width: 197, height: 92).background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 22))
                        }.tmdbCardButton()
                    }
                }.padding(.horizontal, DiscoverLayout.gutter)
            }
            #endif
        }
    }

    #if os(tvOS)
    /// Family, animation and kids from their own feeds, then the common genres with covers from every loaded row.
    private var tvGenres: [DiscoverTVGenre] {
        let feeds: [(TMDBCatalog.Feed, Int, TMDBMatch.MediaType)] = [(.family, 10751, .movie), (.animation, 16, .tv), (.kids, 10762, .tv)]
        var genres = feeds.map { feed, id, type in DiscoverTVGenre(id: id, title: feed.title, filter: .genre(id, type: type), posters: model.items(feed).compactMap(\.poster)) }
        let loaded = model.pages.values.flatMap(\.items)
        for id in [878, 28, 35, 80, 18, 9648, 53, 27, 10749, 14, 12, 99] where !genres.contains(where: { $0.id == id }) {
            var seen = Set<URL>()
            let posters = loaded.filter { $0.genreIDs.contains(id) }.compactMap(\.poster).filter { seen.insert($0).inserted }
            guard posters.count >= 3, let name = DiscoverGenres.names[id] else { continue }
            genres.append(DiscoverTVGenre(id: id, title: L10n.text(name), filter: .genre(id, type: .movie), posters: posters))
        }
        return genres
    }
    #endif

    private func rankings(width: CGFloat) -> some View {
        #if os(tvOS)
        DiscoverTVRow {
            ForEach([TMDBCatalog.Feed.topTelevision, .topMovies], id: \.self) { feed in
                RouteLink { DiscoverListView(feed: feed, initial: model.pages[feed]) } label: {
                    DiscoverTVRankingCard(title: feed.title, items: Array(model.items(feed).filter { $0.poster != nil }.prefix(18)))
                }.panelCardButton(cornerRadius: 28).accessibilityIdentifier("discover.ranking.\(feed.rawValue)")
            }
        }
        #else
        DiscoverRail {
            LazyHStack(spacing: 13) {
                ForEach([TMDBCatalog.Feed.topTelevision, .topMovies], id: \.self) { feed in
                    RouteLink { DiscoverListView(feed: feed, initial: model.pages[feed]) } label: {
                        DiscoverRankingCard(feed: feed, items: Array(model.items(feed).prefix(15)), width: min(width - 33, 520))
                    }.tmdbCardButton()
                }
            }.padding(.horizontal, DiscoverLayout.gutter)
        }
        #endif
    }

    /// Douban's hot lists, captioned with Douban's score. A title opens as the TMDB one it matches.
    private var doubanShelves: some View {
        VStack(alignment: .leading, spacing: 30) {
            ForEach(DoubanCatalog.Feed.allCases, id: \.self) { feed in
                let items = model.douban[feed] ?? []
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        #if os(tvOS)
                        // The native row, as the TMDB shelves: Left from the first title brings out See All.
                        sectionHeading(feed.title)
                        DiscoverTVNativeShelf(entries: items.map { .init(key: $0.id, title: $0.title, detail: $0.caption, image: $0.cover) },
                                              identifier: "douban.\(feed.rawValue)") { index in
                            if let index {
                                let item = items[index]
                                openRoute?(Route { AnyView(DoubanTitleView(item: item)) })
                            } else {
                                openRoute?(Route { AnyView(DoubanListView(feed: feed, initial: items)) })
                            }
                        }.frame(height: DiscoverLayout.posterWidth * 1.5 + DiscoverLayout.captionHeight + 48)
                        #else
                        moreHeading(feed.title, identifier: "discover.more.douban.\(feed.rawValue)") {
                            DoubanListView(feed: feed, initial: items)
                        }
                        DiscoverRail(arrowCenter: 87) {
                            LazyHStack(alignment: .top, spacing: DiscoverLayout.spacing) {
                                ForEach(items) { item in
                                    RouteLink { DoubanTitleView(item: item) } label: {
                                        DoubanTile(item: item).frame(width: DiscoverLayout.posterWidth)
                                    }
                                    .tmdbCardButton()
                                    .accessibilityIdentifier("discover.douban.\(feed.rawValue).\(item.id)")
                                }
                            }.padding(.horizontal, DiscoverLayout.gutter)
                        }
                        #endif
                    }
                }
            }
        }
    }

    @ViewBuilder private func shelf(_ feed: TMDBCatalog.Feed, landscape: Bool = false) -> some View {
        let items = model.items(feed)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                #if os(tvOS)
                sectionHeading(feed.title)
                #else
                RouteLink { DiscoverListView(feed: feed, initial: model.pages[feed]) } label: {
                    HStack {
                        Text(feed.title).font(.system(size: DiscoverLayout.heading, weight: .semibold))
                        Spacer()
                        Image(systemName: "chevron.forward").font(.system(size: 14, weight: .semibold))
                    }.frame(height: DiscoverLayout.headingHeight, alignment: .top).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.horizontal, DiscoverLayout.gutter)
                .accessibilityIdentifier("discover.more.\(feed.rawValue)")
                #endif
                #if os(tvOS)
                DiscoverTVShelf(feed: feed, items: items, initial: model.pages[feed], landscape: landscape)
                #else
                DiscoverRail(arrowCenter: landscape ? 50 : 87) {
                    LazyHStack(alignment: .top, spacing: DiscoverLayout.spacing) {
                        ForEach(items, id: \.key) { item in
                            RouteLink { DiscoverDetailView(item: item) } label: {
                                DiscoverTile(item: item, landscape: landscape)
                                    .frame(width: landscape ? DiscoverLayout.landscapeWidth : DiscoverLayout.posterWidth)
                            }
                            .tmdbCardButton()
                            .accessibilityIdentifier("discover.title.\(feed.rawValue).\(item.key)")
                        }
                    }.padding(.horizontal, DiscoverLayout.gutter)
                }
                #endif
            }
        }
    }

    @ViewBuilder private func collections(width: CGFloat) -> some View {
        let feeds: [TMDBCatalog.Feed] = [.variety, .chinese]
        if feeds.contains(where: { !model.items($0).isEmpty }) {
            #if os(tvOS)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 50) {
                    ForEach(feeds.filter { !model.items($0).isEmpty }, id: \.self) { feed in
                        DiscoverTVCollection(feed: feed, items: Array(model.items(feed).prefix(10)))
                    }
                }.padding(.horizontal, DiscoverLayout.gutter).padding(.vertical, 24)
            }.scrollClipDisabled().focusSection()
            #else
            DiscoverRail {
                // Lazy: each collection card holds a rail of its own, and an eager stack laid out every card and every
                // title in them whenever the row scrolled into view (35-45 ms on an M5 simulator, many dropped frames).
                LazyHStack(spacing: 13) {
                    ForEach(feeds, id: \.self) { feed in
                        if !model.items(feed).isEmpty {
                            DiscoverCollection(feed: feed, items: Array(model.items(feed).prefix(8)))
                                .frame(width: min(width - 33, 520))
                        }
                    }
                }.padding(.horizontal, DiscoverLayout.gutter)
            }
            #endif
        }
    }
}

/// Interaction state is read only by the hero and its background. A scroll offset or page
/// change must not re-evaluate all of the poster rails and their navigation destinations.
@MainActor @Observable private final class DiscoverHeroState {
    var id: String?
    var scrollY: CGFloat = 0
    var details: [String: TMDBMatch.Details] = [:]
    var paints: [String: DiscoverPaint] = [:]
    var firstKey: String?
    var pageProgress: CGFloat = 0
    var dragging = false
    var paint: DiscoverPaint? { paints[id ?? firstKey ?? ""] ?? paints[firstKey ?? ""] }
    var trailer: TMDBMatch.Trailer? { details[id ?? firstKey ?? ""]?.trailer }
}

private struct DiscoverHeroTheme: ViewModifier {
    let state: DiscoverHeroState
    /// Off: Featured Titles is hidden, and the page keeps the plain dark backdrop's colours.
    let hero: Bool
    func body(content: Content) -> some View {
        #if os(tvOS)
        content.foregroundStyle(.white).environment(\.colorScheme, .dark)
        #else
        let light = hero && state.paint?.isDark == false
        content.foregroundStyle(light ? Color.black : Color.white)
            .environment(\.colorScheme, light ? .light : .dark)
        #endif
    }
}

private struct DiscoverHeroBackground: View {
    let state: DiscoverHeroState
    let items: [TMDBCatalog.Item]
    let width: CGFloat
    let height: CGFloat
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Group {
            if state.dragging, !items.isEmpty {
                let position = min(max(state.pageProgress, 0), CGFloat(items.count - 1))
                let first = Int(position.rounded(.down))
                let next = min(first + 1, items.count - 1)
                let mix = position - CGFloat(first)
                ZStack {
                    DiscoverBackdrop(paint: state.paints[items[first].key] ?? state.paint, width: width, heroHeight: height, scrollY: state.scrollY,
                                     trailer: nil, playsTrailer: false)
                    DiscoverBackdrop(paint: state.paints[items[next].key] ?? state.paint, width: width, heroHeight: height, scrollY: state.scrollY,
                                     trailer: nil, playsTrailer: false).opacity(mix)
                }
            } else {
                DiscoverBackdrop(paint: state.paint, width: width, heroHeight: height, scrollY: state.scrollY,
                                 trailer: state.trailer, playsTrailer: active && state.scrollY < height * 0.35)
                #if os(tvOS)
                    .id(state.id ?? items.first?.key)
                    .transition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: state.id)
                #endif
            }
        }
            .task(id: items.first?.key) {
                state.firstKey = items.first?.key
                // A small bounded warm-up runs outside the main actor. Cache logos and processed
                // covers before a swipe so the drag itself performs no image decode or network work.
                await withTaskGroup(of: (String, TMDBMatch.Details?, DiscoverPaint?).self) { group in
                    var remaining = items.makeIterator()
                    func enqueue(_ item: TMDBCatalog.Item) {
                        group.addTask {
                            let details = try? await TMDBMatch.details(item.mediaType, id: item.id, season: nil)
                            #if os(tvOS)
                            let url = details?.backdrop ?? item.backdrop ?? item.poster
                            #else
                            let url = details?.heroPoster ?? item.poster
                            #endif
                            let paint = if let url { await DiscoverPainter.shared.paint(url) } else { nil as DiscoverPaint? }
                            return (item.key, details, paint)
                        }
                    }
                    for _ in 0..<2 { if let item = remaining.next() { enqueue(item) } }
                    for await (key, details, paint) in group {
                        guard !Task.isCancelled else { group.cancelAll(); break }
                        if let details { state.details[key] = details }
                        if let paint { state.paints[key] = paint }
                        if let item = remaining.next() { enqueue(item) }
                    }
                }
            }
    }
}

private struct DiscoverHeroCarousel: View {
    let items: [TMDBCatalog.Item]
    let state: DiscoverHeroState
    let width: CGFloat
    #if os(macOS)
    @State private var hovering = false
    @Environment(\.openRoute) private var openRoute
    #endif
    #if os(tvOS)
    var tvFocus: FocusState<DiscoverTVFocus?>.Binding
    /// Up from the page dots: the source button when there is one (T505).
    var hasSourceButton = false
    #endif
    var body: some View {
        let height = DiscoverLayout.heroHeight(width)
        let selectedID = state.id ?? items.first?.key
        ZStack(alignment: .bottom) {
            #if os(tvOS)
            DiscoverTVHeroPager(items: items, details: state.details, selection: Binding(get: { selectedID }, set: { state.id = $0 }), focus: tvFocus,
                              upTarget: hasSourceButton ? .source : .search)
                .frame(width: width, height: height)
            #elseif os(iOS)
            DiscoverNativeHeroPager(items: items, details: state.details, dark: state.paint?.isDark ?? true, selection: Binding(get: { selectedID }, set: { state.id = $0 }),
                                    progress: { state.pageProgress = $0 }, dragging: { state.dragging = $0 })
            #elseif os(macOS)
            // One title at a time: in the split view's detail a horizontal scroll view takes the sidebar's width as
            // a content inset, which shifted every page. The arrows and the dots move between titles.
            let index = items.firstIndex { $0.key == selectedID } ?? 0
            // A plain button pushes the title: a NavigationLink here also took the clicks on the arrows over it, so
            // an arrow moved to the next title and then opened it.
            ZStack {
                Button {
                    let item = items[index]
                    openRoute?(Route { AnyView(DiscoverDetailView(item: item)) })
                } label: {
                    DiscoverHero(item: items[index], details: state.details[items[index].key])
                        .frame(width: width, height: height)
                }
                .buttonStyle(.plain).id(items[index].key).transition(.opacity)
                .accessibilityIdentifier("discover.hero.\(items[index].key)")
                HStack {
                    heroArrow("chevron.left", label: L10n.text("Previous"), to: index - 1)
                    Spacer()
                    heroArrow("chevron.right", label: L10n.text("Next"), to: index + 1)
                }.padding(.horizontal, 20).opacity(hovering ? 1 : 0).animation(.easeOut(duration: 0.2), value: hovering)
            }
            .onHover { hovering = $0 }
            #else
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(items, id: \.key) { item in
                        RouteLink { DiscoverDetailView(item: item) } label: {
                            DiscoverHero(item: item, details: state.details[item.key])
                                .frame(width: width, height: height)
                        }
                        .buttonStyle(.plain).id(item.key)
                        .accessibilityIdentifier("discover.hero.\(item.key)")
                    }
                }.scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: Binding(get: { state.id ?? items.first?.key }, set: { state.id = $0 }))
            .scrollIndicators(.hidden)
            #endif
            #if os(iOS)
            DiscoverPageControl(count: items.count, selection: Binding(get: {
                items.firstIndex { $0.key == (state.id ?? items.first?.key) } ?? 0
            }, set: { index in
                guard items.indices.contains(index) else { return }
                state.dragging = true
                withAnimation(.easeInOut(duration: 0.35)) { state.id = items[index].key }
            })).frame(height: 24).padding(.bottom, 0)
            #elseif os(tvOS)
            // The tvOS pager supplies a focusable group of page dots.
            #else
            HStack(spacing: 8) {
                ForEach(items, id: \.key) { item in
                    Button {
                        withAnimation(.easeInOut(duration: 0.35)) { state.id = item.key }
                    } label: {
                        Circle().fill(Color.primary.opacity(item.key == (state.id ?? items.first?.key) ? 1 : 0.3))
                            .frame(width: 7, height: 7).frame(width: 18, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.name)
                    .accessibilityIdentifier("discover.pageDot.\(item.key)")
                    .accessibilityAddTraits(item.key == (state.id ?? items.first?.key) ? [.isSelected] : [])
                }
            }.padding(.bottom, 0)
            #endif
        }
        .frame(height: height)
    }

    #if os(macOS)
    private func heroArrow(_ symbol: String, label: String, to index: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.35)) { state.id = items[(index + items.count) % items.count].key }
        } label: {
            // A plain button takes clicks only on what it draws: without the shape a click between the chevron's
            // strokes fell through to the title under it and opened that.
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44).glassSurface(.regular, in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).accessibilityLabel(label)
    }
    #endif
}

#if os(iOS)
/// Native paging keeps touch tracking and deceleration in UIKit. Cells and destinations stay
/// stable while the finger moves; SwiftUI receives only the final selection and backdrop progress.
private struct DiscoverNativeHeroPager: UIViewRepresentable {
    @Environment(\.openRoute) private var openRoute
    let items: [TMDBCatalog.Item]
    let details: [String: TMDBMatch.Details]
    let dark: Bool
    @Binding var selection: String?
    let progress: (CGFloat) -> Void
    let dragging: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0; layout.minimumInteritemSpacing = 0
        let view = HeroPagerCollectionView(frame: .zero, collectionViewLayout: layout)
        view.page = { [weak coordinator = context.coordinator] in coordinator?.selectedIndex ?? 0 }
        view.backgroundColor = .clear; view.isPagingEnabled = true
        view.isDirectionalLockEnabled = true; view.decelerationRate = .fast
        view.showsHorizontalScrollIndicator = false
        view.contentInsetAdjustmentBehavior = .never
        view.dataSource = context.coordinator; view.delegate = context.coordinator
        view.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "hero")
        return view
    }
    func updateUIView(_ view: UICollectionView, context: Context) {
        let previous = context.coordinator.parent
        context.coordinator.parent = self
        if previous.items != items || previous.details != details || previous.dark != dark { context.coordinator.needsReload = true }
        guard !view.isDragging, !view.isDecelerating else { return }
        if context.coordinator.needsReload { context.coordinator.needsReload = false; view.reloadData() }
        if let selection, let index = items.firstIndex(where: { $0.key == selection }), view.bounds.width > 0 {
            let target = CGFloat(index) * view.bounds.width
            if abs(view.contentOffset.x - target) > 1 {
                dragging(true)
                view.setContentOffset(CGPoint(x: target, y: 0), animated: context.transaction.animation != nil)
                if context.transaction.animation == nil { context.coordinator.finish(view) }
            }
        }
    }
    @MainActor final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
        var parent: DiscoverNativeHeroPager
        var needsReload = false
        init(_ parent: DiscoverNativeHeroPager) { self.parent = parent }
        var selectedIndex: Int { parent.selection.flatMap { key in parent.items.firstIndex { $0.key == key } } ?? 0 }
        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { parent.items.count }
        func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize { collectionView.bounds.size }
        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "hero", for: indexPath)
            let item = parent.items[indexPath.item]
            let details = parent.details[item.key]
            let open = parent.openRoute
            let dark = parent.dark
            cell.backgroundColor = .clear
            cell.contentConfiguration = UIHostingConfiguration {
                Button { open?(Route { AnyView(DiscoverDetailView(item: item)) }) } label: {
                    DiscoverHero(item: item, details: details).frame(maxWidth: .infinity, maxHeight: .infinity)
                }.buttonStyle(.plain).foregroundStyle(dark ? Color.white : Color.black)
                    .accessibilityIdentifier("discover.hero.\(item.key)")
            }.margins(.all, 0)
            return cell
        }
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { parent.dragging(true) }
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard scrollView.bounds.width > 0 else { return }
            parent.progress(scrollView.contentOffset.x / scrollView.bounds.width)
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finish(scrollView) }
        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { finish(scrollView) }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { finish(scrollView) } }
        func finish(_ scrollView: UIScrollView) {
            guard scrollView.bounds.width > 0, !parent.items.isEmpty else { parent.dragging(false); return }
            let index = min(max(Int((scrollView.contentOffset.x / scrollView.bounds.width).rounded()), 0), parent.items.count - 1)
            parent.selection = parent.items[index].key
            parent.dragging(false)
            if needsReload, let view = scrollView as? UICollectionView { needsReload = false; view.reloadData() }
        }
    }
}

/// Each page is as wide as the pager. When the pager changes size (an iPhone turned sideways, an iPad window resized),
/// the flow layout kept the old page size and the old offset, so the titles slid out of line (#516). A new size lays
/// the pages out again and goes back to the selected one.
private final class HeroPagerCollectionView: UICollectionView {
    var page: () -> Int = { 0 }
    private var pageSize: CGSize = .zero
    override func layoutSubviews() {
        guard bounds.size != pageSize, bounds.width > 0 else { return super.layoutSubviews() }
        pageSize = bounds.size
        collectionViewLayout.invalidateLayout()
        super.layoutSubviews()
        guard !isDragging, !isDecelerating else { return }
        let x = min(CGFloat(page()) * bounds.width, max(0, contentSize.width - bounds.width))
        if abs(contentOffset.x - x) > 0.5 { contentOffset = CGPoint(x: x, y: 0) }
    }
}

private struct DiscoverPageControl: UIViewRepresentable {
    let count: Int
    @Binding var selection: Int
    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }
    func makeUIView(context: Context) -> UIPageControl {
        let view = UIPageControl()
        view.numberOfPages = count
        view.pageIndicatorTintColor = UIColor.label.withAlphaComponent(0.3)
        view.currentPageIndicatorTintColor = .label
        view.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        view.accessibilityIdentifier = "discover.pageControl"
        return view
    }
    func updateUIView(_ view: UIPageControl, context: Context) {
        context.coordinator.selection = $selection
        view.numberOfPages = count
        view.currentPage = selection
    }
    @MainActor final class Coordinator: NSObject {
        var selection: Binding<Int>
        init(selection: Binding<Int>) { self.selection = selection }
        @objc func changed(_ sender: UIPageControl) { selection.wrappedValue = sender.currentPage }
    }
}
#endif

struct DiscoverCanvas: View {
    let poster: URL?
    @State private var paint: DiscoverPaint?
    var body: some View {
        (paint?.color ?? Color(white: 0.06))
            .overlay(.black.opacity(0.4)).discoverFullBleed()
            .task(id: poster) {
                guard let poster else { return }
                let value = await DiscoverPainter.shared.paint(poster)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.4)) { paint = value }
            }
    }
}

/// A horizontal rail. On the Mac, where a mouse wheel scrolls only up and down, it is a `ScrollStrip`: it can be
/// dragged like a swipe, and arrows float over its ends, centred `arrowCenter` from the top (the middle of the
/// artwork rather than of artwork and caption).
struct DiscoverRail<Content: View>: View {
    var arrowCenter: CGFloat? = nil
    @ViewBuilder let content: Content
    var body: some View {
        #if os(macOS)
        ScrollStrip(leftLabel: "Previous", rightLabel: "Next", overlayArrows: true, arrowCenter: arrowCenter) { content }
        #else
        ScrollView(.horizontal) { content }.scrollIndicators(.hidden)
        #endif
    }
}

/// A button in a rail. On the Mac the card under the pointer gets the mouse-up that ends a drag, which must not
/// press it.
struct DiscoverButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @Environment(\.stripDrag) private var drag
    var body: some View { Button { if drag?.active != true { action() } } label: { label } }
}

struct DiscoverScrollKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// The scroll offset as a preference, for `DiscoverScrollObserver` on iOS 17 and tvOS 17, which have no
/// `onScrollGeometryChange`. Later systems leave it out: it changed on every frame of a scroll and went up through the
/// whole page for nothing (#3412).
struct DiscoverScrollReader: ViewModifier {
    let space: String
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, tvOS 18, *) {
            content
        } else {
            content.background {
                GeometryReader { geometry in
                    Color.clear.preference(key: DiscoverScrollKey.self, value: -geometry.frame(in: .named(space)).minY)
                }
            }
        }
    }
}

/// Hands the scroll offset to `action` on every change. An action, not a `Binding`: SwiftUI reads a binding's value
/// whenever it updates the view holding it, so a getter reading the page's scroll state made the page depend on the
/// offset, and every frame of a scroll evaluated it again.
struct DiscoverScrollObserver: ViewModifier {
    let action: (CGFloat) -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, tvOS 18, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, value in action(value) }
        } else {
            content.onPreferenceChange(DiscoverScrollKey.self) { action($0) }
        }
    }
}

private struct DiscoverHero: View {
    let item: TMDBCatalog.Item
    let details: TMDBMatch.Details?
    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Group {
                    if let logo = details?.logo {
                        TMDBArtwork(url: logo, maxPixels: 1000, fill: false)
                            .accessibilityLabel(item.name)
                    } else {
                        Text(item.name).font(.system(size: 40, weight: .semibold))
                            .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.6)
                    }
                }
                .frame(width: proxy.size.width * 0.8, height: 145, alignment: .bottom)
                .padding(.bottom, 15)
                Text([details?.genres.prefix(2).joined(separator: " / ") ?? item.genreNames,
                      details?.date ?? item.year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 14)).lineLimit(1).frame(height: 17)
                Text("「\(item.name)」" + item.overview)
                    .font(.system(size: 12)).lineLimit(2).multilineTextAlignment(.center)
                    .frame(height: 34, alignment: .top).padding(.top, 5)
                HStack(spacing: 4) {
                    if let rating = item.rating {
                        TMDBBadge()
                        Text(rating, format: .number.precision(.fractionLength(1))).font(.system(size: 11))
                    }
                }.frame(height: 14).padding(.top, 5)
            }
            .padding(.horizontal, 30).padding(.bottom, 42)
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
    }
}

struct DiscoverTile: View {
    let item: TMDBCatalog.Item
    var landscape = false
    /// Shows the score under the title, as the lists' pages do (#467).
    var showsRating = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.aspectRatio(landscape ? 16.0 / 9 : 2.0 / 3, contentMode: .fit)
                .overlay { PosterImage(url: landscape ? item.backdrop ?? item.poster : item.poster) }
                .posterClip(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5) }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).font(.system(size: DiscoverLayout.caption)).lineLimit(1)
                HStack(spacing: 5) {
                    if let year = item.year { Text(String(year)) }
                    DiscoverTileRatings(item: item)
                    if landscape, !item.genreNames.isEmpty { Text(item.genreNames).lineLimit(1) }
                    if showsRating, let rating = item.rating {
                        Text("★ " + rating.formatted(.number.precision(.fractionLength(1))))
                    }
                }.font(.system(size: DiscoverLayout.secondary, design: .rounded)).foregroundStyle(.primary.opacity(0.56))
            }.frame(maxWidth: .infinity, alignment: .leading).frame(height: DiscoverLayout.captionHeight)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A tile's Douban and IMDb badges beside its year, in the detail page's badge style: each only
/// when that source knows the title, neither falling back to TMDB's score. Both ids come from one
/// Wikidata lookup and the scores are cached on the device, so a shelf asks once per title.
private struct DiscoverTileRatings: View {
    let item: TMDBCatalog.Item
    @State private var scores: RatingBadges.Scores?

    var body: some View {
        Group {
            if let douban = scores?.douban {
                Text(L10n.text("Douban")).foregroundStyle(Color(red: 0.16, green: 0.69, blue: 0.42))
                    + Text(" " + douban.value.formatted(.number.precision(.fractionLength(1)))).foregroundStyle(.primary.opacity(0.56))
            }
            if let imdb = scores?.imdb {
                Text("IMDb").foregroundStyle(Color(red: 0.96, green: 0.77, blue: 0.19))
                    + Text(" " + imdb.value.formatted(.number.precision(.fractionLength(1)))).foregroundStyle(.primary.opacity(0.56))
            }
            if let bangumi = scores?.bangumi {
                Text("Bangumi").foregroundStyle(Color(red: 0.94, green: 0.45, blue: 0.55))
                    + Text(" " + bangumi.value.formatted(.number.precision(.fractionLength(1)))).foregroundStyle(.primary.opacity(0.56))
            }
        }
        .task(id: item.key) {
            scores = await RatingBadges.scores(tmdbID: item.id, mediaType: item.mediaType, titles: [item.name, item.originalName], year: item.year,
                                               anime: item.genreIDs.contains(16))
        }
    }
}

/// Scale the 450-point editorial composition as a unit to preserve its proportions across phones.
private struct DiscoverCollection: View {
    let feed: TMDBCatalog.Feed
    let items: [TMDBCatalog.Item]
    @State private var paint: DiscoverPaint?
    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / 450
            VStack(alignment: .leading, spacing: 0) {
                RouteLink { DiscoverListView(feed: feed, initial: nil) } label: {
                    ZStack(alignment: .bottom) {
                        PosterImage(url: items.first?.backdrop ?? items.first?.poster)
                        LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                        HStack(spacing: 12) {
                            Image(systemName: "laurel.leading").font(.system(size: 38))
                            VStack(spacing: 4) {
                                Text(feed.collectionTitle).font(.system(size: 34, weight: .semibold))
                                Text(items.first?.name ?? "").font(.system(size: 14)).opacity(0.8)
                            }
                            Image(systemName: "laurel.trailing").font(.system(size: 38))
                        }.padding(.horizontal, 16).padding(.bottom, 24)
                    }.frame(width: 450, height: 270).clipped()
                }.buttonStyle(.plain)
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 27.5) {
                        ForEach(items, id: \.key) { item in
                            RouteLink { DiscoverDetailView(item: item) } label: {
                                DiscoverTile(item: item, landscape: true).frame(width: 160)
                            }.tmdbCardButton()
                        }
                    }.padding(.horizontal, 20).padding(.top, 20)
                }.scrollIndicators(.hidden).frame(height: 180, alignment: .top)
            }
            .frame(width: 450, height: 450)
            .background(paint?.color ?? Color(white: 0.12))
            .foregroundStyle(.white)
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: proxy.size.width, height: proxy.size.width, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
        }.aspectRatio(1, contentMode: .fit)
        .task(id: items.first?.poster) {
            if let url = items.first?.poster { paint = await DiscoverPainter.shared.paint(url) }
        }
    }
}

#if os(tvOS)
/// A collection on the TV, measured from Rex's running app (BoardListFeatureCell): an 855×676 card on the banner's
/// colour; the banner is not a button, a More pill on it opens the list, and the titles on the rail below lift one
/// at a time with their captions.
private struct DiscoverTVCollection: View {
    let feed: TMDBCatalog.Feed
    let items: [TMDBCatalog.Item]
    @State private var paint: DiscoverPaint?
    private var tint: Color { paint?.color ?? Color(white: 0.14) }
    private var cover: URL? { items.first?.backdrop ?? items.first?.poster }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            banner
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 35) {
                    ForEach(items, id: \.key) { item in
                        RouteLink { DiscoverDetailView(item: item) } label: { tile(item) }
                            .cardButton()
                            .accessibilityIdentifier("discover.collection.\(feed.rawValue).\(item.key)")
                    }
                }.padding(28)
            }
            .scrollClipDisabled()
            .frame(width: 855, height: 276)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12).opacity(0.38))
        }
        .frame(width: 855, height: 676, alignment: .top)
        .background(tint)
        .foregroundStyle(.white)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 1) }
        .focusSection()
        .task(id: cover) {
            if let cover { paint = await DiscoverPainter.shared.paint(cover) }
        }
    }

    private var banner: some View {
        ZStack(alignment: .bottom) {
            PosterImage(url: cover).frame(width: 855, height: 400)
            LinearGradient(colors: [.clear, tint], startPoint: .center, endPoint: .bottom)
            HStack(spacing: 15) {
                Image(systemName: "laurel.leading").font(.system(size: 52)).frame(width: 64, height: 64)
                VStack(spacing: 2) {
                    Text(feed.collectionTitle).font(.system(size: 64, weight: .semibold))
                    Text(items.first?.name ?? "").font(.system(size: 29, weight: .medium)).opacity(0.75)
                }.lineLimit(1).minimumScaleFactor(0.7)
                Image(systemName: "laurel.trailing").font(.system(size: 52)).frame(width: 64, height: 64)
                Spacer(minLength: 20)
                RouteLink { DiscoverListView(feed: feed, initial: nil) } label: {
                    HStack(spacing: 10) {
                        Text(L10n.text("More"))
                        Image(systemName: "chevron.right.circle.fill")
                    }
                }
                .buttonStyle(DiscoverTVMoreStyle())
                .accessibilityIdentifier("discover.collection.\(feed.rawValue)")
            }
            .padding(.horizontal, 28).padding(.bottom, 28)
        }.frame(width: 855, height: 400)
    }

    private func tile(_ item: TMDBCatalog.Item) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            PosterImage(url: item.backdrop ?? item.poster).frame(width: 263, height: 148)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).font(.system(size: 29))
                HStack(spacing: 6) {
                    if let year = item.year { Text(String(year)) }
                    if item.year != nil, item.genre != nil { Circle().fill(.white.opacity(0.5)).frame(width: 3, height: 3) }
                    if let genre = item.genre { Text(genre) }
                }.font(.system(size: 23, weight: .medium)).foregroundStyle(.white.opacity(0.5))
            }.lineLimit(1).cardCaption()
        }.frame(width: 263, alignment: .leading)
    }
}

private extension TMDBCatalog.Item {
    /// The first of the genres, for a short caption.
    var genre: String? {
        genreNames.split(separator: "/").first.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// The More pill on a collection's banner: words and a chevron that gain a light glass capsule under focus, as in Rex.
private struct DiscoverTVMoreStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { More(configuration: configuration) }
    private struct More: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .font(.system(size: 29, weight: .medium))
                .padding(.horizontal, 24).frame(height: 64)
                .glassSurface(focused ? .regular.tint(.white.opacity(0.3)).interactive() : .identity, in: Capsule())
                .scaleEffect(configuration.isPressed ? 0.96 : focused ? 1.06 : 1)
                .animation(.easeOut(duration: 0.18), value: focused)
        }
    }
}

/// A list of titles on the TV, as Rex's View All: the name centred at the top, optional filter chips, then six
/// 224×336 covers a row, centred, each over centred captions that move down as the cover lifts.
struct DiscoverTVGrid<Chips: View, Footer: View>: View {
    let title: String
    let items: [TMDBCatalog.Item]
    let identifier: String
    /// Shows the score under the title, as the lists' pages do (#467).
    var showsRating = false
    let reachedEnd: () async -> Void
    @ViewBuilder let chips: () -> Chips
    @ViewBuilder let footer: () -> Footer
    private static var width: CGFloat { 6 * 224 + 5 * 51 }
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Text(title).font(.system(size: 52, weight: .semibold)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                    .frame(maxWidth: .infinity).padding(.top, 60)
                HStack(spacing: 20) { chips() }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 56).focusSection()
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(224), spacing: 51, alignment: .top), count: 6), spacing: 66) {
                    ForEach(items, id: \.key) { item in
                        RouteLink { DiscoverDetailView(item: item) } label: { tile(item) }
                            .cardButton()
                            .accessibilityIdentifier("\(identifier).\(item.key)")
                            .task { if item.key == items.last?.key { await reachedEnd() } }
                    }
                }.padding(.top, 54)
                footer().padding(40)
            }
            .frame(width: Self.width).frame(maxWidth: .infinity)
            .padding(.bottom, 80)
        }
        .scrollClipDisabled()
        .ignoresSafeArea(edges: .top)
        .toolbar(.hidden, for: .navigationBar)
    }

    private func tile(_ item: TMDBCatalog.Item) -> some View {
        let caption = [item.date ?? item.year.map(String.init),
                       showsRating ? item.rating.map { "★ " + $0.formatted(.number.precision(.fractionLength(1))) } : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return VStack(spacing: 5) {
            PosterImage(url: item.poster).frame(width: 224, height: 336)
            VStack(spacing: 0) {
                Text(item.name).font(.system(size: 29))
                Text(caption.isEmpty ? " " : caption).font(.system(size: 23, weight: .medium)).foregroundStyle(.white.opacity(0.5))
            }.lineLimit(1).cardCaption()
        }.frame(width: 224)
    }
}

/// A row of cards with room for the focus lift, as the collections row has.
private struct DiscoverTVRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: DiscoverLayout.spacing) { content() }
                .padding(.horizontal, DiscoverLayout.gutter).padding(.vertical, 24)
        }.scrollClipDisabled().focusSection()
    }
}

/// A network's or studio's logo in white, or its name until the logo loads.
private struct DiscoverTVLogo: View {
    let brand: TMDBCatalog.Brand
    var body: some View {
        AsyncImage(url: brand.logo) { phase in
            if let image = phase.image { image.renderingMode(.template).resizable().scaledToFit() }
            else { Text(brand.name).font(.system(size: 32, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6) }
        }
    }
}

/// A network: its logo on the left, a tilted wall of its shows on the right.
private struct DiscoverTVNetworkCard: View {
    let brand: TMDBCatalog.Brand
    let items: [TMDBCatalog.Item]
    var body: some View {
        ZStack(alignment: .leading) {
            Color(white: 0.09)
            HStack(alignment: .top, spacing: 12) {
                ForEach(0..<3) { column in
                    VStack(spacing: 12) {
                        ForEach(Array(items.enumerated()).filter { $0.offset % 3 == column }, id: \.element.key) { _, item in
                            PosterImage(url: item.poster).frame(width: 96, height: 144)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }.offset(y: column == 1 ? -70 : -10)
                }
            }
            .rotationEffect(.degrees(12))
            .frame(maxWidth: .infinity, alignment: .trailing).offset(x: 24)
            LinearGradient(stops: [.init(color: Color(white: 0.09), location: 0.38), .init(color: Color(white: 0.09).opacity(0), location: 0.62)],
                           startPoint: .leading, endPoint: .trailing)
            DiscoverTVLogo(brand: brand).frame(width: 200, height: 84).padding(.leading, 34)
        }
        .frame(width: 520, height: 236).clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous)).foregroundStyle(.white)
    }
}

/// A studio: a still from one of its films behind its logo.
private struct DiscoverTVStudioCard: View {
    let brand: TMDBCatalog.Brand
    let backdrop: URL?
    var body: some View {
        ZStack {
            Color(white: 0.12)
            if let backdrop { TMDBArtwork(url: backdrop, maxPixels: 800) }
            Color.black.opacity(0.42)
            DiscoverTVLogo(brand: brand).frame(width: 220, height: 76).shadow(color: .black.opacity(0.5), radius: 8)
        }
        .frame(width: 316, height: 136).clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous)).foregroundStyle(.white)
    }
}

struct DiscoverTVGenre: Identifiable {
    let id: Int
    let title: String
    let filter: TMDBCatalog.Filter
    let posters: [URL]
}

/// A genre: a small fan of its covers beside its name.
private struct DiscoverTVGenreCard: View {
    let title: String
    let posters: [URL]
    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                ForEach(Array(posters.prefix(3).enumerated()).reversed(), id: \.offset) { index, url in
                    PosterImage(url: url).frame(width: 62, height: 93)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .shadow(color: .black.opacity(0.45), radius: 5, x: 3)
                        .rotationEffect(.degrees(Double(index) * 7), anchor: .bottom)
                        .offset(x: CGFloat(index) * 15)
                }
            }.frame(width: 110, alignment: .leading)
            Text(title).font(.system(size: 30, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
        }
        .padding(.leading, 24).padding(.trailing, 12)
        .frame(width: 316, height: 136)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 20, style: .continuous)).foregroundStyle(.white)
    }
}

/// Top rated: three staggered rows of covers over the title.
private struct DiscoverTVRankingCard: View {
    let title: String
    let items: [TMDBCatalog.Item]
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 24) {
                ForEach(0..<3) { row in
                    HStack(spacing: 22) {
                        ForEach(Array(items.enumerated()).filter { $0.offset % 3 == row }, id: \.element.key) { _, item in
                            PosterImage(url: item.poster).frame(width: 120, height: 178)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }.offset(x: [-30, -96, -8][row])
                }
            }
            .padding(.top, 22)
            .frame(width: 720, height: 610, alignment: .topLeading).clipped()
            Text(title).font(.system(size: 40, weight: .bold)).frame(maxHeight: .infinity)
        }
        .frame(width: 720, height: 700)
        .background(Color(white: 0.1)).clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous)).foregroundStyle(.white)
    }
}
#endif

private struct DiscoverBrandCard: View {
    let brand: TMDBCatalog.Brand
    let items: [TMDBCatalog.Item]
    let width: CGFloat
    var body: some View {
        ZStack(alignment: .trailing) {
            Color(white: 0.06)
            if let url = items.first?.backdrop {
                TMDBArtwork(url: url, maxPixels: 100).blur(radius: 28).opacity(0.3)
            }
            HStack(spacing: 8) {
                ForEach(items, id: \.key) { item in
                    PosterImage(url: item.poster).frame(width: width * 0.21, height: width * 0.44)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.15), lineWidth: 0.5) }
                }
            }.rotationEffect(.degrees(16)).offset(x: width * 0.38, y: 6)
            LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .leading, endPoint: .trailing)
            HStack {
                AsyncImage(url: brand.logo) { phase in
                    if let image = phase.image { image.renderingMode(.template).resizable().scaledToFit() }
                    else { Text(brand.name).font(.system(size: 24, weight: .semibold)) }
                }.frame(width: width * 0.44, height: 64)
                Spacer(minLength: 0)
            }.padding(.leading, 20)
        }
        .frame(width: width, height: width == 302 ? 144.667 : 92)
        .foregroundStyle(.white)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
    }
}

private struct DiscoverRankingCard: View {
    let feed: TMDBCatalog.Feed
    let items: [TMDBCatalog.Item]
    let width: CGFloat
    var body: some View {
        ZStack(alignment: .bottom) {
            Color(white: 0.1)
            HStack(alignment: .top, spacing: width * 0.025) {
                ForEach(0..<5) { column in
                    VStack(spacing: width * 0.025) {
                        ForEach(Array(items.enumerated()).filter { $0.offset % 5 == column }, id: \.element.key) { _, item in
                            PosterImage(url: item.poster).frame(width: width * 0.215, height: width * 0.3225)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }.offset(y: column.isMultiple(of: 2) ? -width * 0.1 : -width * 0.22)
                }
            }.frame(width: width, height: width, alignment: .top)
            LinearGradient(stops: [.init(color: .clear, location: 0.4), .init(color: .black.opacity(0.85), location: 0.88)], startPoint: .top, endPoint: .bottom)
            Text(feed.title).font(.system(size: 31, weight: .semibold)).padding(.bottom, 28)
        }
        .frame(width: width, height: width).foregroundStyle(.white)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 0.5) }
    }
}

private struct DiscoverListView: View {
    let feed: TMDBCatalog.Feed
    let initial: TMDBCatalog.Page?
    @State private var items: [TMDBCatalog.Item] = []
    @State private var page = 0
    @State private var totalPages = 1
    @State private var loading = false
    @State private var failed = false
    init(feed: TMDBCatalog.Feed, initial: TMDBCatalog.Page?) {
        self.feed = feed; self.initial = initial
        _items = State(initialValue: initial?.items ?? [])
        _page = State(initialValue: initial?.page ?? 0)
        _totalPages = State(initialValue: initial?.totalPages ?? 1)
    }
    var body: some View {
        #if os(tvOS)
        DiscoverTVGrid(title: feed.title, items: items, identifier: "discover.list.title", showsRating: true, reachedEnd: loadMore) {
            EmptyView()
        } footer: {
            if failed { Button(L10n.text("Try Again")) { Task { await loadMore() } } }
            else if loading { ProgressView() }
        }
        .background { DiscoverCanvas(poster: items.first?.poster) }
        .foregroundStyle(.white).preferredColorScheme(.dark)
        .task {
            if items.isEmpty { await loadMore() }
        }
        #else
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: DiscoverLayout.posterWidth), spacing: DiscoverLayout.spacing)], alignment: .leading, spacing: 22) {
                ForEach(items, id: \.key) { item in
                    RouteLink { DiscoverDetailView(item: item) } label: { DiscoverTile(item: item, showsRating: true) }.tmdbCardButton()
                        .accessibilityIdentifier("discover.list.title.\(item.key)")
                        .task {
                            if item.key == items.last?.key { await loadMore() }
                        }
                }
            }.padding(DiscoverLayout.gutter)
            if failed {
                Button(L10n.text("Try Again")) { Task { await loadMore() } }.padding()
            } else if loading {
                ProgressView().padding()
            } else if page < totalPages {
                Button(L10n.text("More")) { Task { await loadMore() } }.padding()
                    .accessibilityIdentifier("discover.loadMore")
            }
        }
        .background { DiscoverCanvas(poster: items.first?.poster) }
        .foregroundStyle(.white).preferredColorScheme(.dark)
        .navigationTitle(feed.title)
        .task {
            if items.isEmpty { await loadMore() }
        }
        #endif
    }
    private func loadMore() async {
        guard !loading, page < totalPages else { return }
        loading = true; failed = false
        defer { loading = false }
        do {
            let result = try await TMDBCatalog.page(feed, page: page + 1)
            guard !Task.isCancelled else { return }
            var seen = Set(items.map(\.key))
            items += result.items.filter { seen.insert($0.key).inserted }
            page = result.page; totalPages = result.totalPages
        } catch { if !Task.isCancelled { failed = true } }
    }
}

private extension TMDBCatalog.Feed {
    var title: String {
        switch self {
        case .featured: DiscoverSection.hero.title
        case .trending: L10n.text("Trending This Week")
        case .nowPlaying: L10n.text("In Theaters")
        case .onTheAir: L10n.text("On the Air")
        case .animation: L10n.text("Popular Animation")
        case .movies: L10n.text("Popular Movies")
        case .television: L10n.text("Popular TV Shows")
        case .topMovies: L10n.text("Top Rated Movies")
        case .topTelevision: L10n.text("Top Rated TV Shows")
        case .upcoming: L10n.text("Coming Soon")
        case .chinese: L10n.text("Chinese TV Shows")
        case .korean: L10n.text("Korean TV Shows")
        case .variety: L10n.text("Variety Shows")
        case .family: L10n.text("Family")
        case .kids: L10n.text("Kids")
        case .netflix: "Netflix"
        case .disney: "Disney+"
        case .appleTV: "Apple TV+"
        case .hbo: "HBO"
        case .warner: "Warner Bros."
        case .universal: "Universal"
        case .paramount: "Paramount"
        case .sony: "Sony Pictures"
        }
    }
    var collectionTitle: String {
        self == .variety ? L10n.text("Popular Variety Shows") : L10n.text("Popular Chinese Dramas")
    }
}

#if DEBUG
@MainActor private enum DiscoverQA { static var calendarOpened = false, followSeeded = false, pageOpened = false }
#endif

private enum DiscoverSection: String, CaseIterable, Identifiable {
    case hero, following, airingAnime, airingSeries, douban, nowPlaying, onTheAir, trending, collections, animation, people, networks, genres, rankings, companies
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hero: L10n.text("Featured Titles")
        case .following: L10n.text("Following Calendar")
        case .airingAnime: TMDBCalendar.Kind.anime.shelfTitle
        case .airingSeries: TMDBCalendar.Kind.tv.shelfTitle
        case .douban: L10n.text("Douban Hot Lists")
        case .nowPlaying: L10n.text("In Theaters")
        case .onTheAir: L10n.text("On the Air")
        case .trending: L10n.text("Trending This Week")
        case .collections: L10n.text("Featured Collections")
        case .animation: L10n.text("Popular Animation")
        case .people: L10n.text("People")
        case .networks: L10n.text("Networks")
        case .genres: L10n.text("Browse by Genre")
        case .rankings: L10n.text("Top Rated Collections")
        case .companies: L10n.text("Film Studios")
        }
    }
}

extension TMDBCatalog.Item {
    var genreNames: String { genreIDs.prefix(2).compactMap { DiscoverGenres.names[$0] }.map { L10n.text($0) }.joined(separator: " / ") }
}

enum DiscoverGenres {
    static func ids(for kind: TMDBCatalog.SearchKind) -> [Int] {
        kind == .tv ? [10759,16,35,80,99,18,10751,10762,9648,10763,10764,10765,10766,10767,10768,37]
            : [28,12,16,35,80,99,18,10751,14,36,27,10402,9648,10749,878,10770,53,10752,37]
    }

    static let names = [28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy", 80: "Crime", 99: "Documentary",
                        18: "Drama", 10751: "Family", 14: "Fantasy", 36: "Historical", 27: "Horror", 10402: "Music",
                        9648: "Mystery", 10749: "Romance", 878: "Science Fiction", 53: "Thriller", 10752: "War", 37: "Western",
                        10759: "Action & Adventure", 10762: "Kids", 10763: "News", 10764: "Reality", 10765: "Sci-Fi & Fantasy", 10767: "Talk", 10770: "TV Movie", 10766: "Soap", 10768: "War & Politics"]
}

extension TMDBMatch.SearchResult {
    var catalogItem: TMDBCatalog.Item {
        // Both server responses share the same title identity and artwork fields.
        TMDBCatalog.Item(id: id, mediaType: mediaType, name: name, originalName: originalName ?? "", year: year,
                         overview: overview ?? "", poster: poster, backdrop: backdrop, rating: nil, genreIDs: [])
    }
}

extension TMDBMatch.Candidate {
    var catalogItem: TMDBCatalog.Item {
        TMDBCatalog.Item(id: id, mediaType: mediaType, name: name, originalName: originalName ?? "", year: year,
                         overview: overview ?? "", poster: poster, backdrop: nil, rating: nil, genreIDs: [])
    }
}

private extension TMDBCatalog.Feed {
    var brandFilter: TMDBCatalog.Filter {
        let mapping: [Self: (Int, TMDBMatch.MediaType)] = [.netflix: (213, .tv), .disney: (2739, .tv), .appleTV: (2552, .tv), .hbo: (49, .tv), .warner: (174, .movie), .universal: (33, .movie), .paramount: (4, .movie), .sony: (34, .movie)]
        let value = mapping[self]!
        return .studio(value.0, type: value.1)
    }
}

#if os(tvOS)
private struct DiscoverTVShelf: View {
    let feed: TMDBCatalog.Feed
    let items: [TMDBCatalog.Item]
    let initial: TMDBCatalog.Page?
    let landscape: Bool
    @Environment(\.openRoute) private var openRoute
    var body: some View {
        DiscoverTVNativeShelf(items: items, identifier: feed.rawValue, landscape: landscape) { item in
            if let item {
                openRoute?(Route { AnyView(DiscoverDetailView(item: item)) })
            } else {
                openRoute?(Route { AnyView(DiscoverListView(feed: feed, initial: initial)) })
            }
        }.frame(height: (landscape ? DiscoverLayout.landscapeWidth * 9 / 16 : 330) + DiscoverLayout.captionHeight + 48)
    }
}
#endif

// MARK: Douban

extension DoubanCatalog.Feed {
    var title: String {
        switch self {
        case .movies: L10n.text("Douban Hot Movies")
        case .television: L10n.text("Douban Hot Series")
        case .variety: L10n.text("Douban Hot Variety Shows")
        }
    }
}

private extension DoubanCatalog.Item {
    var caption: String {
        [year.map(String.init), rating.map { L10n.text("Douban") + " " + $0.formatted(.number.precision(.fractionLength(1))) }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// The caption with the source's name in its colour (Douban green) and the rest in `secondary`, as the tile ratings under other covers.
    func captionText(secondary: Color) -> Text {
        var text = Text(year.map(String.init) ?? "").foregroundStyle(secondary)
        if let rating {
            if year != nil { text = text + Text(" · ").foregroundStyle(secondary) }
            text = text + Text(L10n.text("Douban")).foregroundStyle(Color(red: 0.16, green: 0.69, blue: 0.42))
                + Text(" " + rating.formatted(.number.precision(.fractionLength(1)))).foregroundStyle(secondary)
        }
        return text
    }
}

/// A Douban title as Discover draws its covers, with the year and Douban's score under it.
private struct DoubanTile: View {
    let item: DoubanCatalog.Item
    var body: some View {
        #if os(tvOS)
        VStack(spacing: 5) {
            PosterImage(url: item.cover).frame(width: DiscoverLayout.posterWidth, height: DiscoverLayout.posterWidth * 1.5)
            VStack(spacing: 0) {
                Text(item.title).font(.system(size: DiscoverLayout.caption))
                (item.caption.isEmpty ? Text(" ") : item.captionText(secondary: .white.opacity(0.5))).font(.system(size: DiscoverLayout.secondary, weight: .medium))
            }.lineLimit(1).cardCaption()
        }.frame(width: DiscoverLayout.posterWidth)
        #else
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.aspectRatio(2.0 / 3, contentMode: .fit)
                .overlay { PosterImage(url: item.cover) }
                .posterClip(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5) }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.system(size: DiscoverLayout.caption)).lineLimit(1)
                item.captionText(secondary: .primary.opacity(0.56)).lineLimit(1)
                    .font(.system(size: DiscoverLayout.secondary, design: .rounded))
            }.frame(maxWidth: .infinity, alignment: .leading).frame(height: DiscoverLayout.captionHeight)
        }
        .accessibilityElement(children: .combine)
        #endif
    }
}

/// A whole Douban list, as Discover's See All pages: Douban's lists run to a few hundred titles, 30 at a time.
private struct DoubanListView: View {
    let feed: DoubanCatalog.Feed
    @State private var items: [DoubanCatalog.Item]
    @State private var loading = false
    @State private var failed = false
    @State private var ended = false
    init(feed: DoubanCatalog.Feed, initial: [DoubanCatalog.Item]) {
        self.feed = feed
        _items = State(initialValue: initial)
    }
    var body: some View {
        ScrollView {
            #if os(tvOS)
            Text(feed.title).font(.system(size: 52, weight: .semibold)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                .frame(maxWidth: .infinity).padding(.top, 60)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(DiscoverLayout.posterWidth), spacing: 55, alignment: .top), count: 6), spacing: 66) {
                cells
            }.padding(.top, 54)
            #else
            LazyVGrid(columns: [GridItem(.adaptive(minimum: DiscoverLayout.posterWidth), spacing: DiscoverLayout.spacing)], alignment: .leading, spacing: 22) {
                cells
            }.padding(DiscoverLayout.gutter)
            #endif
            if failed {
                Button(L10n.text("Try Again")) { Task { await loadMore() } }.padding()
            } else if loading {
                ProgressView().padding()
            }
        }
        #if os(tvOS)
        .scrollClipDisabled()
        .ignoresSafeArea(edges: .top)
        .toolbar(.hidden, for: .navigationBar)
        #else
        .navigationTitle(feed.title)
        #endif
        .background { DiscoverCanvas(poster: items.first?.cover) }
        .foregroundStyle(.white).preferredColorScheme(.dark)
        .task { if items.isEmpty { await loadMore() } }
    }
    private var cells: some View {
        ForEach(items) { item in
            RouteLink { DoubanTitleView(item: item) } label: {
                #if os(tvOS)
                DoubanTile(item: item)
                #else
                DoubanTile(item: item).frame(maxWidth: .infinity)
                #endif
            }
            #if os(tvOS)
            .cardButton()
            #else
            .tmdbCardButton()
            #endif
            .accessibilityIdentifier("discover.douban.list.\(item.id)")
            .task { if item.id == items.last?.id { await loadMore() } }
        }
    }
    private func loadMore() async {
        guard !loading, !ended else { return }
        loading = true; failed = false
        defer { loading = false }
        do {
            let page = try await DoubanCatalog.items(feed, start: items.count)
            guard !Task.isCancelled else { return }
            var seen = Set(items.map(\.id))
            let fresh = page.filter { seen.insert($0.id).inserted }
            items += fresh
            ended = fresh.isEmpty
        } catch { if !Task.isCancelled { failed = true } }
    }
}

/// A Douban title opens as the TMDB title of the same kind, name and year, with its seasons, cast and Search
/// Sources. Without one it keeps Douban's card, and Search Sources looks for it by its Douban name.
private struct DoubanTitleView: View {
    @Environment(Store.self) private var store
    let item: DoubanCatalog.Item
    @State private var match: TMDBCatalog.Item?
    @State private var looked = false
    init(item: DoubanCatalog.Item) {
        self.item = item
        // A title looked up before opens at once; the cover, name and facts Douban already gave show while a new one is matched.
        let cached = DoubanMatchCache.items[item.id]
        _match = State(initialValue: cached)
        _looked = State(initialValue: cached != nil)
    }
    var body: some View {
        Group {
            if let match { DiscoverDetailView(item: match) }
            else { card }
        }
        .task(id: item.id) {
            guard !looked else { return }
            let started = ContinuousClock.now
            #if DEBUG
            // A controlled slow match for screenshots: with `-qaDiscoverOpen`, the lookup waits 20s first, so the card's
            // waiting state shows (the simulator has no network, so the lookup would otherwise end at once).
            if UserDefaults.standard.string(forKey: "qaDiscoverOpen") != nil { try? await Task.sleep(for: .seconds(20)) }
            #endif
            let results = (try? await TMDBMatch.search(DoubanCatalog.searchTitle(item))) ?? []
            guard !Task.isCancelled else { return }
            match = DoubanCatalog.match(item, in: results)?.catalogItem
            if let match { DoubanMatchCache.items[item.id] = match }
            looked = true
            Diagnostics.shared.record(.info, "perf", "douban title matched in \(ContinuousClock.now - started), found=\(match != nil)")
        }
    }

    private var card: some View {
        ScrollView {
            VStack(spacing: 16) {
                PosterImage(url: item.cover).frame(width: 220, height: 330).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text(item.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                if !item.caption.isEmpty { Text(item.caption).font(.headline).opacity(0.7) }
                if !item.subtitle.isEmpty { Text(item.subtitle).font(.subheadline).opacity(0.6).multilineTextAlignment(.center) }
                if looked {
                    DiscoverFindSourcesButton(title: item.title).padding(.top, 8).accessibilityIdentifier("discover.douban.findSources")
                } else {
                    ProgressView().padding(.top, 8).accessibilityIdentifier("discover.douban.matching")
                }
            }.padding(40).frame(maxWidth: .infinity)
        }
        .background { DiscoverCanvas(poster: item.cover) }
        .foregroundStyle(.white).preferredColorScheme(.dark)
    }
}

extension Store {
    /// The subscription a live playlist was added as on its own (an M3U or TXT address), if it was.
    func ownLiveEntry(_ source: LiveSource) -> SubscriptionEntry? {
        subscriptions.first { entry in
            guard let document = documents[entry.address], document.sites.isEmpty, document.lives.count == 1 else { return false }
            return document.lives[0].url == source.url
        }
    }
    /// A live playlist's name as the viewer entered it in its subscription; the playlist's own name when none was.
    func liveName(_ source: LiveSource) -> String {
        if let entry = ownLiveEntry(source) {
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return IPTVSource.shortenedTitle(name) }
        }
        return IPTVSource.shortenedTitle(source.name)
    }
}

/// Douban titles already matched to TMDB this session, so opening one again skips the lookup.
@MainActor enum DoubanMatchCache { static var items: [String: TMDBCatalog.Item] = [:] }

/// What the Discover tab shows: the TMDB library page, an on-demand source's page, or a live playlist's channels.
enum DiscoverContent: Equatable {
    case library
    /// "<subscription origin>|<site key>", or a bare key from older saves. Keys alone
    /// collide across subscriptions (every TVBox config has a Douban), and picking by
    /// key alone opened another subscription's same-key source on Discover — empty,
    /// while global search (per-site provenance) worked.
    case site(String)
    case live(String)
    static func site(_ site: Site, fallbackOrigin: URL?) -> DiscoverContent {
        // Origin|key, then the entry's name and api: one subscription can list
        // the same key twice under different names (cat sources do), and
        // origin|key alone made those entries one identity — several cards
        // showed selected and tapping another changed nothing, a dead tap.
        // Older saves without the tail still match by origin|key.
        .site(site.origin(or: fallbackOrigin ?? URL(string: "about:blank")!).absoluteString + "|" + site.key
              + "\u{1}" + site.name + "\u{1}" + site.api)
    }
    func matches(_ site: Site, fallbackOrigin: URL?) -> Bool {
        guard case .site(let value) = self else { return false }
        let parts = value.split(separator: "\u{1}", omittingEmptySubsequences: false).map(String.init)
        let head = parts.first ?? value
        if let bar = head.lastIndex(of: "|") {
            // R48: name+api is the entry's identity across restarts; the merged
            // origin and a clash-renamed key can differ after relaunch, which
            // made the saved pick unmatchable and Discover fell back to TMDB.
            if parts.count >= 3 { return parts[1] == site.name && parts[2] == site.api }
            return String(head[head.index(after: bar)...]) == site.key
                && String(head[..<bar]) == site.origin(or: fallbackOrigin ?? URL(string: "about:blank")!).absoluteString
        }
        return value == site.key
    }
    init(saved: String) {
        if saved.hasPrefix("site:") { self = .site(String(saved.dropFirst(5))) }
        else if saved.hasPrefix("live:") { self = .live(String(saved.dropFirst(5))) }
        else { self = .library }
    }
    var saved: String {
        switch self {
        case .library: ""
        case .site(let key): "site:" + key
        case .live(let url): "live:" + url
        }
    }
}

extension EnvironmentValues {
    /// True for a source page shown inside the Discover tab: the tab's own source menu replaces the page's name button and
    /// covers-layout toggle.
    @Entry var inDiscover: Bool = false
    /// Opens the Discover tab's source menu. A source page inside the tab draws the menu's capsule in its own top row
    /// (the magnifier's row), so the row's focus section reaches it and the magnifier keeps its right-only rule (T581).
    @Entry var discoverSwitchSource: (() -> Void)? = nil
    /// Set when the viewer just picked another source in the Discover tab's menu: the new page focuses its first cover
    /// once the covers load, instead of opening on the source capsule (Dong, T581). The page clears it when applied.
    @Entry var tvDiscoverSwitched: Binding<Bool>? = nil
}

#if os(tvOS)
@MainActor @Observable final class DiscoverRowScrolled { var scrolled = false }

/// The overlay switch capsule as its own view: it alone reads the scrolled flag,
/// so a scroll crossing never re-renders the Discover page under it (R44).
private struct DiscoverOverlayCapsule: View {
    let box: DiscoverRowScrolled
    let title: String
    let isSite: Bool
    let rowInset: CGFloat
    let action: () -> Void
    var body: some View {
        // The same place as the TMDB page's source button: the name replaces the logo, the menu does not move.
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold))
            }.font(.system(size: 30, weight: .semibold))
        }
        .glassPill()
        .accessibilityLabel(L10n.text("Switch Source"))
        .accessibilityValue(title)
        .accessibilityIdentifier("discover.source")
        // R44: hides scrolled down, shows back at the top, as the other top rows.
        // The same gap after the tab pill as the TMDB page's capsule: 225 (user 23:34).
        .padding(.top, isSite ? 0 : 47).padding(.leading, 225) // R49: centre 76, the TMDB/site row line; the switch capsule never moves between sources
        .opacity(box.scrolled ? 0 : 1)
        .disabled(box.scrolled)
        .animation(.easeOut(duration: 0.2), value: box.scrolled)
        .focusSection()
        .offset(y: isSite ? 47 - rowInset : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// R48: the scroll watch + geometry + overlay, attached only when the overlay
/// capsule actually shows (live / 盘搜 / 频道搜索). Inactive, it is identity:
/// no preference subscription, no geometry reader, no extra backdrop over the
/// source page, so Discover renders a cat/py source exactly as 点播源 does.
private struct DiscoverOverlayWatch: ViewModifier {
    let active: Bool
    let box: DiscoverRowScrolled
    let title: String
    let isSite: Bool
    @Binding var rowInset: CGFloat
    let action: () -> Void
    func body(content: Content) -> some View {
        if active {
            content
                .onPreferenceChange(TVTopRowScrolledKey.self) { box.scrolled = $0 }
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { rowInset = proxy.safeAreaInsets.top }
                        .onChange(of: proxy.safeAreaInsets.top) { _, new in rowInset = new }
                })
                .overlay(alignment: .topLeading) {
                    DiscoverOverlayCapsule(box: box, title: title, isSite: isSite,
                                           rowInset: rowInset, action: action)
                }
        } else {
            content
        }
    }
}

#endif

/// The Discover tab. A menu at the top left picks what the page shows: the library (TMDB, as before), any on-demand
/// source, or a live playlist; the choice is saved. On Apple TV the menu button sits at the top left of the library page
/// and at the top centre of a source's page, clear of that page's own source name and magnifier.
struct DiscoverView: View {
    @Environment(Store.self) private var store
    @AppStorage("discover.contentSource") private var saved = ""
    @State private var choosing = false
    /// The source list was just dismissed with Back: the capsule's next Back goes to the sidebar, not the list (T461).
    @State private var menuBackedOut = false
    /// A source was just picked in the menu: the page it opens focuses its first cover, not the capsule (T581).
    @State private var tvSwitched = false

    private var sites: [Site] { store.sourceGroups(includeHidden: true).flatMap(\.sites) }
    private var lives: [LiveSource] { store.subscription?.lives ?? [] }
    private var content: DiscoverContent {
        let value = DiscoverContent(saved: saved)
        switch value {
        case .library: return value
        // R48: a saved pick stays picked across restarts. While subscriptions are
        // still loading (or the source is hidden) sites/lives are empty and the old
        // fallback showed TMDB every launch; only an explicit TMDB pick is library.
        case .site, .live: return value
        }
    }
    private var title: String {
        switch content {
        case .library: return "TMDB"
        case .site(let key):
            if let name = sites.first(where: { content.matches($0, fallbackOrigin: store.subscription?.origin) })?.name { return IPTVSource.shortenedTitle(name) }
            // R56: unresolved (still loading / renamed) — show the saved name,
            // not a false TMDB, so the capsule says what is being waited on.
            let parts = key.split(separator: "\u{1}", omittingEmptySubsequences: false).map(String.init)
            return parts.count >= 2 && !parts[1].isEmpty ? parts[1] : L10n.text("Switch Source")
        case .live(let url): return lives.first { $0.url.absoluteString == url }.map { store.liveName($0) } ?? L10n.text("Switch Source")
        }
    }

    @ViewBuilder private var page: some View {
        switch content {
        case .library:
            DiscoverLibraryView(sourceTitle: title, onSwitchSource: { choosing = true }, menuBackedOut: $menuBackedOut)
        case .site(let key):
            if let config = store.subscription, let site = sites.first(where: { content.matches($0, fallbackOrigin: config.origin) }) {
                // R32: a live-classified source opens its channel list, the same
                // as in the Live section, not the on-demand source page.
                if store.liveSiteClassification.isLive(site, origin: config.origin) {
                    LiveChannelsView(source: LiveSource(name: site.name, url: config.origin), site: site).id(key)
                        .environment(\.inDiscover, true)
                } else {
                    SiteView(site: site, origin: config.origin, jarURL: config.spiderURL).id(key)
                        .environment(\.inDiscover, true)
                }
            } else {
                unresolvedPage
            }
        case .live(let url):
            if let source = lives.first(where: { $0.url.absoluteString == url }) {
                LiveChannelsView(source: source).id(url)
                    .environment(\.inDiscover, true)
            } else {
                unresolvedPage
            }
        }
    }

    /// R56: the saved pick is kept across restarts (R48), but while its
    /// subscription is still loading — or the source was renamed/removed so
    /// it never resolves — `page` had no else branch and rendered an empty
    /// view: a black Discover tab with no toolbar capsule to escape through
    /// (iOS, R53). Never blank: show the loading state and both exits; the
    /// saved pick itself is untouched, so the page swaps in by itself the
    /// moment the source resolves.
    private var unresolvedPage: some View {
        VStack(spacing: 18) {
            ProgressView()
            Text(L10n.text("Loading source content…"))
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Button(L10n.text("Switch Source")) { choosing = true }
                Button("TMDB") { saved = DiscoverContent.library.saved }
            }
            #if os(tvOS)
            .controlButton()
            #else
            .buttonStyle(.bordered)
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("discover.unresolved")
        .task {
            // Deleted-source case (user: 删除py源还是黑屏): once every enabled
            // subscription has its cached copy loaded or has errored, a pick
            // that still does not resolve is gone, not loading — fall back to
            // TMDB by itself instead of waiting forever. While any enabled
            // subscription is still loading (no copy, no error yet) the pick
            // is kept, so a restart never drops it back to TMDB (R48).
            for _ in 0..<60 {
                if Task.isCancelled { return }
                let settled = store.subscriptions.filter(\.enabled).allSatisfy {
                    store.documents[$0.address] != nil || store.subscriptionErrors[$0.address] != nil
                }
                if settled { saved = DiscoverContent.library.saved; return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// R44: boxed so a scroll crossing re-renders only the overlay capsule that
    /// reads it, not the whole Discover page under it — switching to later
    /// py/cat sources in Discover lagged while the same switch in 点播源 was fine.
#if os(tvOS)
    @State private var rowScrolledBox = DiscoverRowScrolled()
#endif
    @State private var rowInset: CGFloat = 0
    private var isSite: Bool { if case .site = content { return true } else { return false } }
    /// R29: 频道搜索/盘搜 pages draw no top row of their own, so the source capsule
    /// vanished there and Discover was locked on that page. They take the overlay
    /// capsule like a live playlist does.
    private var needsOverlayCapsule: Bool {
        switch content {
        case .live: return true
        case .site: return sites.first { content.matches($0, fallbackOrigin: store.subscription?.origin) }
            .map { $0.isTelegramSearch || $0.isPanSou } ?? false
        case .library: return false
        }
    }

    private var menuLabel: some View {
        HStack(spacing: 6) {
            if case .library = content { TMDBLogo(height: 15) } else { Text(title).lineLimit(1) }
            Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold))
        }
    }

    var body: some View {
        // R48: resolve content/title/overlay once per body. The computed properties
        // each re-flattened every source group and re-matched the saved pick, and the
        // scroll preference + geometry reader below were attached to the whole page
        // even when no overlay capsule showed: on tvOS a cat/py source in Discover
        // re-rendered through all of it on every scroll/focus move (all actions and
        // the sidebar lagged, focus vanished), while the same source in 点播源 —
        // no such wrapper — was fine. Now a source page carries none of it.
        let overlay = needsOverlayCapsule
        let site = isSite
        let heading = title
        page
            // R59: no extra top padding for the overlay-capsule pages (盘搜/频道搜索).
            // The old 96 sat on top of the tvOS safe area (110) plus the page's own
            // container padding, leaving a huge gap under the capsule, and it pushed
            // the page's backdrop down so the band above it showed the root canvas —
            // the two-tone split the user kept reporting. The safe area alone already
            // clears the capsule row (centre 76), and the page backdrop now fills the
            // whole screen in one colour.
            .environment(\.discoverSwitchSource, { choosing = true })
            .environment(\.tvDiscoverSwitched, $tvSwitched)
            #if os(tvOS)
            .modifier(DiscoverOverlayWatch(active: overlay, box: rowScrolledBox, title: heading,
                                           isSite: site, rowInset: $rowInset) { choosing = true })
            #else
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { choosing = true } label: { menuLabel }
                        .accessibilityLabel(L10n.text("Switch Source"))
                        .accessibilityValue(heading)
                        .accessibilityIdentifier("discover.source")
                }
            }
            #endif
            #if os(tvOS)
            .onChange(of: choosing) { _, isChoosing in if isChoosing { menuBackedOut = false } }
            // A wide panel, not the system sheet: more rows fit, and the magnifier stays in the panel's top row.
            .fullScreenCover(isPresented: $choosing, onDismiss: { menuBackedOut = true }) {
                ContentSourceMenu(current: content) { tvSwitched = true; saved = $0.saved }
                    .preferredColorScheme(.dark)
                    .frame(maxWidth: 1400, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: 40).fill(Color(white: 0.16)))
                    .padding(.vertical, 40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.6).ignoresSafeArea())
            }
            #else
            .sheet(isPresented: $choosing, onDismiss: { menuBackedOut = true }) {
                ContentSourceMenu(current: content) { tvSwitched = true; saved = $0.saved }
                    .preferredColorScheme(.dark)
                    #if os(iOS)
                    .presentationDetents([.medium, .large])
                    #endif
            }
            #endif
    }
}

/// Lays its children out left to right, wrapping to the next line when a row is full.
private struct WrapLayout: SwiftUI.Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: widest, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

#if os(iOS)
/// Single-line text that scrolls inside its box when it is wider: pauses, slides left to the end,
/// pauses, and slides back (SourceMarqueeText).
private struct MarqueeText: View {
    let text: String
    @State private var container: CGFloat = 0

    var body: some View {
        // The slot is measured from the card's column, never from the text: a long channel name
        // (@cloudriveresources) marquees inside its own column instead of overlapping the next.
        Color.clear.frame(height: 20).frame(maxWidth: .infinity)
            .background(GeometryReader { geo in
                Color.clear.onAppear { container = geo.size.width }
                    .onChange(of: geo.size.width) { _, width in container = width }
            })
            .overlay(alignment: .leading) {
                if container > 0 {
                    SourceMarqueeText(text: text, slotWidth: container, alignment: .leading)
                        .allowsHitTesting(false) // the scrolling text ate taps on the picker card
                }
            }
            .clipped()
            .allowsHitTesting(false) // the whole marquee, measuring frame included: the card takes the tap
    }
}
#endif

/// The content-source menu: a search field; TMDB; the subscriptions as chips that wrap; and under them that
/// subscription's on-demand sources and live playlists. Playlists the viewer added on their own are always first in the
/// live list. A search looks through every subscription at once.
private struct ContentSourceMenu: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let current: DiscoverContent
    let choose: (DiscoverContent) -> Void
    @State private var query = ""
    @State private var chip: String?
    /// The pick just tapped, so its card/row shows selected at once, before the menu closes.
    @State private var picked: DiscoverContent?
    /// A playlist the viewer long-pressed to remove; asked once before it goes.
    @State private var removing: SubscriptionEntry?
    /// Live playlists the viewer hid from this list (their addresses, JSON); long-press one to hide it, and the
    /// "Hidden" group at the bottom brings it back.
    @AppStorage("discover.hiddenLives") private var hiddenJSON = ""
    @State private var showHidden = false
    #if os(tvOS)
    @FocusState private var focus: String?
    /// The sub-source each group last had chosen, so coming back to a group lands on it: [group id: DiscoverContent.saved].
    @AppStorage("discover.groupLast") private var groupLastJSON = ""
    #endif

    private var typed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func matches(_ text: String) -> Bool { typed.isEmpty || text.localizedCaseInsensitiveContains(typed) }

    /// Playlists added as a subscription of their own (an M3U or TXT address): no sources, one playlist.
    private var ownLives: [LiveSource] {
        store.subscriptions.compactMap { entry in
            guard let document = store.documents[entry.address], document.sites.isEmpty, document.lives.count == 1,
                  // R74: an Xtream/Stalker account's live side never lists
                  // in Discover — TV点播 is its movies and series only,
                  // its channels are in the Live section.
                  IPTVSource.parse(document.lives[0].url) == nil else { return nil }
            return document.lives[0]
        }
    }
    private func lives(of group: SourceGroup) -> [LiveSource] {
        guard case .subscription(let address) = group.kind, let document = store.documents[address] else { return [] }
        let own = Set(ownLives.map(\.url))
        // R74: as ownLives — no Xtream/Stalker live entry under TV点播
        // (it duplicated the account: one movie entry, one live entry).
        return document.lives.filter { !own.contains($0.url) && IPTVSource.parse($0.url) == nil }
    }
    /// The chip that aggregates every live playlist across the subscriptions (iOS): it sits at the end of the
    /// chip row like a group and unfolds the live playlists in the same two-column grid.
    private static let liveChip = "\u{1}live"

    private func selectedChip(_ groups: [SourceGroup]) -> String {
        if let chip, chip == Self.liveChip || groups.contains(where: { $0.id == chip }) { return chip }
        if case .site = current, let holder = groups.first(where: { $0.sites.contains { current.matches($0, fallbackOrigin: store.subscription?.origin) } }) { return holder.id }
        #if os(iOS)
        if case .live = current { return Self.liveChip }
        #endif
        return groups.first?.id ?? ""
    }

    private func row(_ name: String, symbol: String, selected: Bool, pick: DiscoverContent) -> some View {
        Button { picked = pick; choose(pick); dismiss() } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 28)
                Text(name).lineLimit(1)
                Spacer(minLength: 8)
                if picked.map({ $0 == pick }) ?? selected { Image(systemName: "checkmark") }
            }
            #if os(tvOS)
            .font(.system(size: 30, weight: .medium)).padding(.horizontal, 28).padding(.vertical, 18)
            #else
            .padding(.horizontal, 14).padding(.vertical, 12)
            #endif
            .contentShape(Rectangle())
        }
        .glassRow()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    #if os(iOS)
    /// A source tile in the iOS two-column picker: icon and name in a rounded card; the current pick turns blue
    /// with a check badge in the corner. Long names scroll in place (MarqueeText).
    private func card(_ name: String, symbol: String, selected: Bool, pick: DiscoverContent) -> some View {
        let selected = picked.map { $0 == pick } ?? selected
        return Button { picked = pick; choose(pick); dismiss() } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.subheadline).frame(width: 20).allowsHitTesting(false)
                MarqueeText(text: name).font(.subheadline)
            }
            .padding(.horizontal, 12).padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .clipped()
            .background(selected ? Color.blue : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill").font(.caption)
                        .foregroundStyle(Color.white, Color.blue)
                        .padding(5)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    #endif

    /// R29: live spiders (live_all.py) and sources moved to live list with the
    /// playlists, not among on-demand sources. Long-press moves one either way.
    private func isLiveSite(_ site: Site) -> Bool {
        // R74: an Xtream/Stalker title source is TV点播 (movies/series),
        // never a live source in Discover, however it was moved before.
        !site.isIPTV && store.liveSiteClassification.isLive(site, origin: store.subscription?.origin)
    }
    @ViewBuilder private func siteMenu(_ site: Site) -> some View {
        if site.isIPTV {
            // TV点播 only (R74): no move to live to offer.
            EmptyView()
        } else if isLiveSite(site) {
            Button { store.liveSiteClassification.toggle(site, origin: store.subscription?.origin) } label: {
                Label(L10n.text("Move to On-Demand"), systemImage: "play.rectangle")
            }
        } else {
            Button { store.liveSiteClassification.toggle(site, origin: store.subscription?.origin) } label: {
                Label(L10n.text("Move to Live"), systemImage: "dot.radiowaves.left.and.right")
            }
        }
    }
    private var hiddenSet: Set<String> {
        Set((try? JSONDecoder().decode([String].self, from: Data(hiddenJSON.utf8))) ?? [])
    }
    private func setHidden(_ url: String, _ hide: Bool) {
        var set = hiddenSet
        if hide { set.insert(url) } else { set.remove(url) }
        hiddenJSON = (try? String(data: JSONEncoder().encode(set.sorted()), encoding: .utf8)) ?? ""
    }
    /// The long-press menu of a live playlist: hide it (or show it again), and remove it when it is a subscription of its own.
    @ViewBuilder private func liveMenu(url: String, entry: SubscriptionEntry?) -> some View {
        if hiddenSet.contains(url) {
            Button { setHidden(url, false) } label: { Label(L10n.text("Show Again"), systemImage: "eye") }
        } else {
            Button { setHidden(url, true) } label: { Label(L10n.text("Hide"), systemImage: "eye.slash") }
        }
        if let entry {
            Button(role: .destructive) { removing = entry } label: { Label(L10n.text("Remove Playlist"), systemImage: "trash") }
        }
    }

    private var removeTitle: String { removing.map { L10n.text("Remove the playlist %@?", $0.title) } ?? "" }
    private var removeBinding: Binding<Bool> { Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }) }
    @ViewBuilder private var removeButtons: some View {
        Button(L10n.text("Remove Playlist"), role: .destructive) { if let removing { store.removeSubscription(removing) }; removing = nil }
        Button(L10n.text("Cancel"), role: .cancel) { removing = nil }
    }
    private var removeMessage: some View { Text(L10n.text("It was added as a subscription of its own, so the subscription is removed too.")) }

    private func heading(_ text: String) -> some View {
        Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 6)
    }

    #if os(tvOS)
    private struct TVItem { let id: String; let name: String; let symbol: String; let pick: DiscoverContent; var entry: SubscriptionEntry? = nil }
    private func itemID(_ content: DiscoverContent) -> String {
        switch content {
        case .library: return "tmdb"
        case .site(let key): return "s:" + key
        case .live(let url): return "l:" + url
        }
    }
    private var groupLast: [String: String] {
        get { (try? JSONDecoder().decode([String: String].self, from: Data(groupLastJSON.utf8))) ?? [:] }
        nonmutating set { groupLastJSON = (try? String(data: JSONEncoder().encode(newValue), encoding: .utf8)) ?? "" }
    }
    private func items(of group: SourceGroup) -> [TVItem] {
        var seen = Set<URL>()
        let siteItems = group.sites.filter { matches($0.name) && !isLiveSite($0) }.map { TVItem(id: "s:" + DiscoverContent.site($0, fallbackOrigin: store.subscription?.origin).saved, name: $0.name, symbol: "play.rectangle", pick: DiscoverContent.site($0, fallbackOrigin: store.subscription?.origin)) }
        let liveSiteItems = group.sites.filter { matches($0.name) && isLiveSite($0) }.map { TVItem(id: "s:" + DiscoverContent.site($0, fallbackOrigin: store.subscription?.origin).saved, name: $0.name, symbol: "dot.radiowaves.left.and.right", pick: DiscoverContent.site($0, fallbackOrigin: store.subscription?.origin)) }
        let liveItems = lives(of: group).filter { matches(store.liveName($0)) && !hiddenSet.contains($0.url.absoluteString) && seen.insert($0.url).inserted }
            .map { TVItem(id: "l:" + $0.url.absoluteString, name: store.liveName($0), symbol: "dot.radiowaves.left.and.right", pick: .live($0.url.absoluteString), entry: store.ownLiveEntry($0)) }
        return siteItems + liveItems + liveSiteItems
    }
    /// Where focus lands when a group opens: its remembered sub-source, else the current one if it is in it, else the first.
    private func landing(_ group: SourceGroup) -> String? {
        let list = items(of: group)
        if let saved = groupLast[group.id], let hit = list.first(where: { $0.pick.saved == saved }) { return hit.id }
        if let hit = list.first(where: { $0.pick == current }) { return hit.id }
        return list.first?.id
    }
    private func shift(_ delta: Int, in groups: [SourceGroup], from active: String) {
        guard let index = groups.firstIndex(where: { $0.id == active }) else { return }
        let next = index + delta
        guard groups.indices.contains(next) else { return }
        chip = groups[next].id
        let target = landing(groups[next])
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            focus = target
        }
    }
    /// The popup's top, left, right and bottom margin: all four the same.
    private static let panelInset: CGFloat = 44
    @ViewBuilder private func tvBody(groups: [SourceGroup], active: String) -> some View {
        let shownGroups = typed.isEmpty ? groups.filter { $0.id == active } : groups
        let list: [TVItem] = {
            var seen = Set<String>()
            let own = typed.isEmpty ? [] : ownLives.filter { matches(store.liveName($0)) && !hiddenSet.contains($0.url.absoluteString) }
                .map { TVItem(id: "l:" + $0.url.absoluteString, name: store.liveName($0), symbol: "dot.radiowaves.left.and.right", pick: .live($0.url.absoluteString), entry: store.ownLiveEntry($0)) }
            // R29: TMDB also lists as a row — as only the small top-left logo it
            // read as missing from the source list on the TV.
            let tmdb = matches("TMDB") ? [TVItem(id: "tmdb.row", name: "TMDB", symbol: "film", pick: .library)] : []
            return (tmdb + own + shownGroups.flatMap { items(of: $0) }).filter { seen.insert($0.id).inserted }
        }()
        var seenHidden = Set<URL>()
        let hiddenItems: [TVItem] = !typed.isEmpty ? [] : (ownLives + groups.flatMap { lives(of: $0) })
            .filter { hiddenSet.contains($0.url.absoluteString) && seenHidden.insert($0.url).inserted }
            .map { TVItem(id: "h:" + $0.url.absoluteString, name: store.liveName($0), symbol: "eye.slash", pick: .live($0.url.absoluteString), entry: store.ownLiveEntry($0)) }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if typed.isEmpty, groups.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(groups) { group in
                                    Button { chip = group.id } label: { Text(L10n.text(group.title)).lineLimit(1) }
                                        .glassPill(selected: group.id == active)
                                        .accessibilityAddTraits(group.id == active ? .isSelected : [])
                                }
                            }.padding(.vertical, 8)
                        }.scrollClipDisabled()
                        // Down from any group chip goes straight to the list's first item (Dong, T582): with a short
                        // left-aligned list the engine found nothing under a mid-row chip and ignored the move.
                        .onMoveCommand { direction in
                            if direction == .down, let first = list.first { focus = first.id }
                        }
                    }
                    TVSourcePickerGrid {
                        ForEach(Array(list.enumerated()), id: \.element.id) { index, item in
                            Button {
                                if let group = groups.first(where: { $0.id == active }), typed.isEmpty {
                                    var saved = groupLast; saved[group.id] = item.pick.saved; groupLast = saved
                                }
                                picked = item.pick; choose(item.pick); dismiss()
                            } label: {
                                TVSourcePickerLabel(name: item.name, symbol: item.symbol,
                                                    selected: picked.map { $0 == item.pick } ?? (current == item.pick))
                            }
                            .glassRow()
                            .focused($focus, equals: item.id)
                            .contextMenu {
                                if case .live(let url) = item.pick { liveMenu(url: url, entry: item.entry) }
                                else if case .site = item.pick,
                                        let site = groups.flatMap(\.sites).first(where: { item.pick.matches($0, fallbackOrigin: store.subscription?.origin) }) {
                                    siteMenu(site)
                                }
                            }
                            .accessibilityAddTraits(current == item.pick ? .isSelected : [])
                            // Left or right past the list's edge switches the group; between the three columns it moves as usual.
                            .onMoveCommand { direction in
                                guard typed.isEmpty else { return }
                                if direction == .left, index % TVSourcePickerGridLayout.columnCount == 0 { shift(-1, in: groups, from: active) }
                                else if direction == .right, index % TVSourcePickerGridLayout.columnCount == TVSourcePickerGridLayout.columnCount - 1 || index == list.count - 1 { shift(1, in: groups, from: active) }
                            }
                        }
                    }
                    // Playlists the viewer hid: folded away here, a long press brings one back.
                    if !hiddenItems.isEmpty {
                        Button { showHidden.toggle() } label: {
                            Label(L10n.text("Hidden: %lld", hiddenItems.count), systemImage: showHidden ? "chevron.up" : "chevron.down")
                        }
                        .glassPill()
                        if showHidden {
                            TVSourcePickerGrid {
                                ForEach(hiddenItems, id: \.id) { item in
                                    Button { choose(item.pick); dismiss() } label: {
                                        TVSourcePickerLabel(name: item.name, symbol: item.symbol, selected: false)
                                    }
                                    .glassRow()
                                    .contextMenu { if case .live(let url) = item.pick { liveMenu(url: url, entry: item.entry) } }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Self.panelInset).padding(.top, 8).padding(.bottom, Self.panelInset)
            }
            // The top row is fixed: TMDB at the left, the magnifier at the right; nothing floats above or below it.
            .tvSearchEntry(text: $query, prompt: L10n.text("Find a source"), leading: AnyView(
                Button { choose(.library); dismiss() } label: { TMDBLogo(height: 18) }
                    .glassPill(selected: current == .library)
                    .focused($focus, equals: "tmdb")
            ), inset: Self.panelInset)
            .task {
                guard focus == nil else { return }
                try? await Task.sleep(for: .milliseconds(250))
                if let group = groups.first(where: { $0.id == active }) { focus = landing(group) }
            }
            .confirmationDialog(removeTitle, isPresented: removeBinding, titleVisibility: .visible) { removeButtons } message: { removeMessage }
        }
    }
    #endif

    var body: some View {
        let groups = store.sourceGroups(includeHidden: false)
        let active = selectedChip(groups)
        #if os(tvOS)
        tvBody(groups: groups, active: active)
        #else
        iosBody(groups: groups, active: active)
        #endif
    }

    @ViewBuilder private func iosBody(groups: [SourceGroup], active: String) -> some View {
        // Searching ignores the chips; otherwise only the chosen subscription's sources show.
        let shownGroups = typed.isEmpty ? groups.filter { $0.id == active } : groups
        var seenAll = Set<URL>()
        let allLives = (ownLives + groups.flatMap { lives(of: $0) }).filter { seenAll.insert($0.url).inserted }
        #if os(iOS)
        // The live chip shows every playlist aggregated; the group chips show on-demand sources only.
        let liveMode = typed.isEmpty && active == Self.liveChip
        let sites = liveMode ? [] : shownGroups.flatMap(\.sites).filter { matches($0.name) && !isLiveSite($0) }
        let liveSites = (liveMode || !typed.isEmpty)
            ? groups.flatMap(\.sites).filter { matches($0.name) && isLiveSite($0) } : []
        let liveList = (liveMode || !typed.isEmpty) ? allLives.filter { matches(store.liveName($0)) && !hiddenSet.contains($0.url.absoluteString) } : []
        let hiddenList = liveMode ? allLives.filter { hiddenSet.contains($0.url.absoluteString) } : []
        #else
        let sites = shownGroups.flatMap(\.sites).filter { matches($0.name) && !isLiveSite($0) }
        let liveSites = shownGroups.flatMap(\.sites).filter { matches($0.name) && isLiveSite($0) }
        var seen = Set<URL>()
        let liveList = (ownLives + shownGroups.flatMap { lives(of: $0) }).filter { matches(store.liveName($0)) && !hiddenSet.contains($0.url.absoluteString) && seen.insert($0.url).inserted }
        let hiddenList: [LiveSource] = []
        #endif
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if matches("TMDB") {
                        row("TMDB", symbol: "film", selected: current == .library, pick: .library)
                    }
                    #if os(iOS)
                    let showChips = typed.isEmpty && (groups.count > 1 || !allLives.isEmpty)
                    #else
                    let showChips = typed.isEmpty && groups.count > 1
                    #endif
                    if showChips {
                        WrapLayout(spacing: 10) {
                            ForEach(groups) { group in
                                Button { chip = group.id } label: {
                                    #if os(tvOS)
                                    Text(L10n.text(group.title)).lineLimit(1)
                                    #else
                                    Text(L10n.text(group.title)).lineLimit(1).font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(group.id == active ? Color.white.opacity(0.22) : Color.white.opacity(0.08), in: Capsule())
                                        .contentShape(Capsule())
                                    #endif
                                }
                                #if os(tvOS)
                                .glassPill(selected: group.id == active)
                                #else
                                .buttonStyle(.plain)
                                #endif
                                .accessibilityAddTraits(group.id == active ? .isSelected : [])
                            }
                            #if os(iOS)
                            if !allLives.isEmpty || groups.flatMap(\.sites).contains(where: isLiveSite) {
                                Button { chip = Self.liveChip } label: {
                                    Text(L10n.text("Live Sources")).lineLimit(1).font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(active == Self.liveChip ? Color.white.opacity(0.22) : Color.white.opacity(0.08), in: Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(active == Self.liveChip ? .isSelected : [])
                            }
                            #endif
                        }.padding(.vertical, 4)
                    }
                    if !sites.isEmpty {
                        heading(sites.allSatisfy(\.isIPTV) ? "TV点播" : L10n.text("Sources"))
                        #if os(iOS)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            // Unique row identity even when keys repeat (Site.id is the key alone):
                            // duplicate ids in a lazy grid leave some cards dead.
                            ForEach(Array(sites.enumerated()), id: \.offset) { _, site in
                                card(IPTVSource.shortenedTitle(site.name), symbol: "play.rectangle", selected: current.matches(site, fallbackOrigin: store.subscription?.origin), pick: DiscoverContent.site(site, fallbackOrigin: store.subscription?.origin))
                                    .contextMenu { siteMenu(site) }
                            }
                        }
                        #else
                        ForEach(Array(sites.enumerated()), id: \.offset) { _, site in
                            row(IPTVSource.shortenedTitle(site.name), symbol: "play.rectangle", selected: current.matches(site, fallbackOrigin: store.subscription?.origin), pick: DiscoverContent.site(site, fallbackOrigin: store.subscription?.origin))
                                .contextMenu { siteMenu(site) }
                        }
                        #endif
                    }
                    if !liveList.isEmpty || !liveSites.isEmpty {
                        #if os(iOS)
                        heading(L10n.text("Live Sources"))
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            ForEach(Array(liveSites.enumerated()), id: \.offset) { _, site in
                                card(IPTVSource.shortenedTitle(site.name), symbol: "dot.radiowaves.left.and.right",
                                     selected: current.matches(site, fallbackOrigin: store.subscription?.origin),
                                     pick: DiscoverContent.site(site, fallbackOrigin: store.subscription?.origin))
                                    .contextMenu { siteMenu(site) }
                            }
                            ForEach(liveList, id: \.url) { source in
                                card(store.liveName(source), symbol: "dot.radiowaves.left.and.right",
                                     selected: current == .live(source.url.absoluteString), pick: .live(source.url.absoluteString))
                                    .contextMenu { liveMenu(url: source.url.absoluteString, entry: store.ownLiveEntry(source)) }
                            }
                        }
                        #else
                        heading(L10n.text("Live TV"))
                        ForEach(Array(liveSites.enumerated()), id: \.offset) { _, site in
                            row(IPTVSource.shortenedTitle(site.name), symbol: "dot.radiowaves.left.and.right",
                                selected: current.matches(site, fallbackOrigin: store.subscription?.origin),
                                pick: DiscoverContent.site(site, fallbackOrigin: store.subscription?.origin))
                                .contextMenu { siteMenu(site) }
                        }
                        ForEach(liveList, id: \.url) { source in
                            row(store.liveName(source), symbol: "dot.radiowaves.left.and.right",
                                selected: current == .live(source.url.absoluteString), pick: .live(source.url.absoluteString))
                                .contextMenu { liveMenu(url: source.url.absoluteString, entry: store.ownLiveEntry(source)) }
                        }
                        #endif
                    }
                    #if os(iOS)
                    // Playlists the viewer hid: folded away here, a long press brings one back.
                    if !hiddenList.isEmpty {
                        Button { withAnimation { showHidden.toggle() } } label: {
                            HStack {
                                Text(L10n.text("Hidden: %lld", hiddenList.count)).font(.footnote.weight(.semibold))
                                Spacer()
                                Image(systemName: showHidden ? "chevron.up" : "chevron.down").font(.footnote)
                            }
                            .foregroundStyle(.secondary).padding(.top, 6).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if showHidden {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                ForEach(hiddenList, id: \.url) { source in
                                    card(store.liveName(source), symbol: "eye.slash",
                                         selected: current == .live(source.url.absoluteString), pick: .live(source.url.absoluteString))
                                        .contextMenu { liveMenu(url: source.url.absoluteString, entry: store.ownLiveEntry(source)) }
                                }
                            }
                        }
                    }
                    #endif
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            #if os(tvOS)
            .tvSearchEntry(text: $query, prompt: L10n.text("Find a source"))
            #else
            .searchable(text: $query, prompt: Text(L10n.text("Find a source")))
            #endif
            .navigationTitle(L10n.text("Switch Source"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if !os(tvOS)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss() } } }
            #endif
            .confirmationDialog(removeTitle, isPresented: removeBinding, titleVisibility: .visible) { removeButtons } message: { removeMessage }
        }
    }
}

#if os(tvOS)
/// The tvOS Edit Layout: a dark panel with a row per section. The name and its switch toggle the section; the two
/// square buttons at the right move it one place up or down (the same saved order as drag on iOS and Mac).
private struct DiscoverTVEditLayout: View {
    let sections: [DiscoverSection]
    let title: (DiscoverSection) -> String
    let isShown: (DiscoverSection) -> Bool
    let toggle: (DiscoverSection) -> Void
    let move: (Int, Int) -> Void
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.text("Edit Layout")).font(.system(size: 44, weight: .bold))
                Spacer()
                Button(L10n.text("Done"), action: done).glassPill()
            }
            .padding(.horizontal, 36).padding(.top, 30).padding(.bottom, 18)
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                        HStack(spacing: 12) {
                            Button { toggle(section) } label: { EditLayoutRow(name: title(section), on: isShown(section)) }
                                .buttonStyle(EditLayoutRowStyle())
                            if section == .hero {
                                Text(L10n.text("Pinned")).font(.system(size: 24)).foregroundStyle(.secondary).frame(width: 150)
                            } else {
                                moveButton("chevron.up", enabled: index > 1) { move(index, -1) }
                                moveButton("chevron.down", enabled: index < sections.count - 1) { move(index, 1) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 36).padding(.vertical, 12)
            }
            .scrollClipDisabled()
        }
        .frame(maxWidth: 1000)
        .background(RoundedRectangle(cornerRadius: 36).fill(Color(white: 0.09)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 50)
        .background(Color.black.opacity(0.6).ignoresSafeArea())
        .onExitCommand(perform: done)
    }

    private func moveButton(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 28, weight: .semibold)).frame(width: 70, height: 76)
        }
        .buttonStyle(EditLayoutMoveStyle())
        .disabled(!enabled)
    }
}

private struct EditLayoutRow: View {
    let name: String
    let on: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
        HStack(spacing: 16) {
            Text(name).font(.system(size: 30, weight: .medium)).lineLimit(1)
            Spacer(minLength: 8)
            Text(L10n.text(on ? "On" : "Off")).font(.system(size: 24)).opacity(0.7)
            Capsule().fill(on ? Color.green : Color.gray.opacity(0.6)).frame(width: 78, height: 44)
                .overlay(alignment: on ? .trailing : .leading) { Circle().fill(.white).frame(width: 36, height: 36).padding(4) }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, minHeight: 76, maxHeight: 76)
        .foregroundStyle(focused ? Color.black : Color.white)
        .background(RoundedRectangle(cornerRadius: 24).fill(focused ? Color(white: 0.94) : Color(white: 0.17)))
        .scaleEffect(focused ? 1.03 : 1)
    }
}

private struct EditLayoutRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

private struct EditLayoutMoveStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(focused ? Color.black : Color.white)
            .background(RoundedRectangle(cornerRadius: 20).fill(focused ? Color(white: 0.94) : Color(white: 0.17)))
            .opacity(enabled ? 1 : 0.3)
            .scaleEffect(focused ? 1.06 : 1)
    }
}
#endif

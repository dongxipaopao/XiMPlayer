import SwiftUI
import TVCore

/// Music: search songs, albums or playlists by name (and artist), and play from the best channel
/// found. With no search, the page offers to continue where listening stopped, then shelves of
/// charts, playlists and new albums as Discover has for video, then what played recently.
struct MusicView: View {
    @Environment(Store.self) private var store
    #if DEBUG
    /// Tells the QA server what a `-qaMusicExtension` step did, so the UI test can read it (the app's own log can't be).
    private static func qaReport(_ address: URL, _ text: String) async {
        var parts = URLComponents()
        parts.scheme = address.scheme; parts.host = address.host(); parts.port = address.port; parts.path = "/qa-report"
        parts.queryItems = [URLQueryItem(name: "text", value: String(text.prefix(400)))]
        if let url = parts.url { _ = try? await URLSession.shared.data(from: url) }
    }
    #endif
    @State private var query = ""
    /// The query Return was pressed for: its direct hit plays once the search knows it. Typing
    /// something else clears it.
    @State private var autoPlayQuery: String?
    /// A successful share opens Liked with its Playlists filter selected.
    @State private var showsLikedPlaylists = false
    /// The link text being resolved, and the text that failed, so one paste resolves once.
    @State private var resolvingLink: String?
    @State private var failedLink: String?
    @State private var showsSettings = false
    @State private var linkTask: Task<Void, Never>?
    @State private var linkMessage: String?
    /// The keyboard screen of the magnifier in the page's first row (tvOS); other platforms only pass it along.
    @State private var searching = false
    /// Apple TV opens on the first playlist shelf's first cover, not on the search.
    @Namespace private var focusScope
    #if os(tvOS)
    @FocusState private var musicFocus: String?
    /// The search magnifier's gate (Dong, T600): armed only by a Right from the top row's last button.
    @State private var magnifierArmed = false
    @FocusState private var magnifierFocus: Bool
    @AppStorage(MusicImmersive.key) private var immersive = false
    #endif
    #if DEBUG
    /// `-qaMusicOpen 1` opens the first album or playlist found, for screenshots.
    @State private var qaOpened: MusicCollection?
    /// `-qaMusicDownload <n>` downloads the first n songs found, once; `-qaMusicDownloads 1` opens
    /// Downloaded Songs.
    @State private var qaDownloaded = false
    @State private var qaDownloads = UserDefaults.standard.bool(forKey: "qaMusicDownloads")
    /// `-qaMusicLiked albums|playlists` opens Liked on that chip; `-qaMyPlaylists 1` opens My Playlists.
    @State private var qaLikedAlbums = UserDefaults.standard.string(forKey: "qaMusicLiked") == "albums"
    @State private var qaLikedPlaylists = UserDefaults.standard.string(forKey: "qaMusicLiked") == "playlists"
    @State private var qaMyPlaylists = UserDefaults.standard.bool(forKey: "qaMyPlaylists")
    #endif

    /// The Apple TV's keyboard opens from the magnifier fixed at the top right; elsewhere the page's own control opens it.
    private var searchExternal: Binding<Bool>? {
        #if os(tvOS)
        nil
        #else
        $searching
        #endif
    }

    #if os(tvOS)
    private var musicTopLift: CGFloat { TVSearchEntry.topRowLift }

    /// Where the page's focus lands on entry (user 23:40): Now Playing while a track is loaded, else the Continue
    /// card, then the first content row that exists (Liked, Playlists, Downloads, Recent), else the first cover.
    /// Anything else scrolled the page down to a cover on entry (23:39, T460).
    private var entryFocus: String {
        if store.music.track != nil { return "music.nowPlaying" }
        if store.music.library.resumePoint != nil { return "music.continue" }
        if !store.favorites.musicTracks.isEmpty || !store.favorites.favoriteArtists.isEmpty || !store.favorites.musicCollections.isEmpty { return "music.liked" }
        if !store.playlists.playlists.isEmpty { return "music.playlists" }
        if !MusicDownloadLibrary.shared.items.isEmpty { return "music.downloads" }
        if !store.music.library.history.isEmpty { return "music.recent" }
        return "music.firstCover"
    }
    /// The top row's left side: clear of the sidebar's own "Music" label, the Now Playing pill follows it, never over it.
    private var musicTopLeading: AnyView? {
        let search = store.musicSearch
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // The capsule starts a fixed gap after the back pill, which lines its left edge up with the first row's icon (T451).
        // The pill's width follows the title's language: 90 clears the two-character Chinese title, a longer one pushes it on.
        let title = L10n.text("Music") as NSString
        let titleWidth = title.size(withAttributes: [.font: UIFont.systemFont(ofSize: 29, weight: .semibold)]).width
        let lead = 90 + max(0, titleWidth - 58)
        return AnyView(HStack(alignment: .center, spacing: 0) {
            Color.clear.frame(width: lead, height: 1)
            if typed.isEmpty || typed == search.query { MusicNowPlayingButton(inTopRow: true).focused($musicFocus, equals: "music.nowPlaying").frame(maxWidth: 760, alignment: .leading) }
        })
    }
    /// Music Settings as an icon, before the magnifier: at the bottom of the page it was hard to find.
    private var musicTopTrailing: AnyView? {
        // The magnifier's gate opens from the button just left of it (T600): the shuffle when it shows, else the gear.
        let shuffleShown = immersive && store.musicBrowse.sections.contains(where: { $0.id.hasPrefix(MusicBrowse.extensionShelfPrefix) })
        return AnyView(HStack(spacing: 20) {
            // After Music Settings, the same size and row; only while Immersive Display is on (T420).
            Button { showsSettings = true } label: { Image(systemName: "gearshape") }
                .glassPill()
                .accessibilityLabel(L10n.text("Music Settings"))
                .accessibilityIdentifier("music.settings")
                .onMoveCommand(perform: shuffleShown ? nil : { direction in if direction == .right { magnifierGate.enter() } })
            MusicWallShuffleButton()
                .onMoveCommand { direction in if direction == .right { magnifierGate.enter() } }
        })
    }
    /// The search magnifier's horizontal-only gate (Dong, T600): armed by a Right from the top row's last button.
    private var magnifierGate: TVMagnifierGate { TVMagnifierGate(armed: $magnifierArmed, focus: $magnifierFocus) }
    private var tvGate: TVMagnifierGate? { magnifierGate }
    #else
    private var musicTopLift: CGFloat { 0 }
    private var musicTopLeading: AnyView? { nil }
    private var musicTopTrailing: AnyView? { nil }
    private var tvGate: TVMagnifierGate? { nil }
    #endif

    var body: some View {
        let search = store.musicSearch
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                if resolvingLink != nil { ProgressView(linkMessage ?? L10n.text("Reading the link")) }
                else if let linkMessage { Text(linkMessage).foregroundStyle(.secondary) }
                #if os(tvOS)
                let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                // Now Playing, Music Settings and the magnifier sit in the fixed top row (`tvSearchEntry` below), level with
                // the sidebar's "Music" label, so nothing here but the search results' own button.
                if !typed.isEmpty, typed != search.query, resolvingLink == nil {
                    SearchQueryButton(query: typed) { if !openLinkedPlaylist(typed, retry: true) { search.search(typed, immediately: true) } }
                        #if DEBUG
                        .accessibilityIdentifier("music.search.submit")
                        #endif
                        .padding(.bottom, 12)
                }
                #endif
                #if !os(macOS)
                if !search.query.isEmpty { kinds(search) }
                #endif
                if !search.query.isEmpty { filters(search) }
                content(search)
            }
            .glassRowInsets()
            .pageContainer()
            #if os(tvOS)
            .padding(.top, 14) // clear of the lifted top row; halved, the Continue card sat too far under it (T442)
            #endif
            .tvFocusSection()
        }
        #if os(tvOS)
        .focusScope(focusScope)
        .defaultFocus($musicFocus, entryFocus)
        // Search results sit on the Music page itself, so Back used to leave for the sidebar. It steps back to the Music
        // page first; only on the page without results does Back reach the sidebar (T418).
        .onExitCommand(perform: search.query.isEmpty ? nil : {
            search.clear(); query = ""
            musicFocus = entryFocus
        })
        #endif
        .screenBackdrop()
        // 59, not the catalog pages' 50: this page's back pill sits lower, and at 50 the top row's center measured
        // 9 points above the pill's (the user's R33 photo, T458).
        .tvSearchEntry(text: $query, prompt: L10n.text("Song, artist, album or playlist"), leading: musicTopLeading, trailing: musicTopTrailing,
                       lift: musicTopLift, external: searchExternal, top: 59, gate: tvGate) {
            guard !openLinkedPlaylist(query, retry: true) else { return }
            autoPlayQuery = search.kind == .songs || search.kind == .top ? query.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            search.search(query, kind: Self.searchKind, immediately: true); playDirectHitIfReady()
        }
        .onChange(of: query) { _, text in
            let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if typed != autoPlayQuery { autoPlayQuery = nil }
            if let resolvingLink, typed != resolvingLink {
                linkTask?.cancel(); linkTask = nil; self.resolvingLink = nil; linkMessage = nil
            }
            if let failedLink, typed != failedLink { self.failedLink = nil; linkMessage = nil }
            if !typed.isEmpty, resolvingLink == nil, failedLink == nil { linkMessage = nil }
            #if os(tvOS)
            // As in Global Search: typing only edits the query, and results change when it is
            // submitted. Results replaced under the keyboard took focus away from the letters.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { search.clear() }
            #else
            if !openLinkedPlaylist(text) { search.search(text, kind: Self.searchKind) }
            #endif
        }
        .onSubmit(of: .search) {
            guard !openLinkedPlaylist(query, retry: true) else { return }
            autoPlayQuery = search.kind == .songs || search.kind == .top ? query.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            search.search(query, kind: Self.searchKind, immediately: true); playDirectHitIfReady()
        }
        .onChange(of: search.busy) {
            playDirectHitIfReady()
            #if DEBUG
            if !search.busy, UserDefaults.standard.bool(forKey: "qaMusicOpen"), qaOpened == nil { qaOpened = search.collections.first }
            let count = UserDefaults.standard.integer(forKey: "qaMusicDownload")
            if !search.busy, count > 0, !qaDownloaded, !search.results.isEmpty {
                qaDownloaded = true
                MusicDownloadLibrary.shared.download(Array(search.results.prefix(count)))
            }
            #endif
        }
        #if DEBUG && os(tvOS)
        // `-qaNowPlayingTab 1` (with `-qaMusicPlay 1 -qaMusicStayOnPage 1`) moves to the sidebar's
        // Now Playing once the song is loaded, for screenshots.
        .onChange(of: store.music.track != nil) { _, loaded in
            if loaded, UserDefaults.standard.bool(forKey: "qaNowPlayingTab") { store.section = .nowPlaying }
        }
        #endif
        #if DEBUG
        .navigationDestination(isPresented: $qaDownloads) {
            #if os(macOS)
            MusicDownloadsView().musicBar()
            #else
            MusicDownloadsView()
            #endif
        }
        #endif
        #if DEBUG
        .navigationDestination(item: $qaOpened) {
            #if os(macOS)
            MusicCollectionView(collection: $0).musicBar()
            #else
            MusicCollectionView(collection: $0)
            #endif
        }
        #endif
        #if DEBUG
        .navigationDestination(isPresented: $qaLikedAlbums) {
            #if os(macOS)
            MusicLikedView(initialKind: .albums).musicBar()
            #else
            MusicLikedView(initialKind: .albums)
            #endif
        }
        .navigationDestination(isPresented: $qaLikedPlaylists) {
            #if os(macOS)
            MusicLikedView(initialKind: .playlists).musicBar()
            #else
            MusicLikedView(initialKind: .playlists)
            #endif
        }
        .navigationDestination(isPresented: $qaMyPlaylists) {
            #if os(macOS)
            MusicPlaylistsView().musicBar()
            #else
            MusicPlaylistsView()
            #endif
        }
        #endif
        .navigationDestination(isPresented: $showsLikedPlaylists) {
            #if os(macOS)
            MusicLikedView(initialKind: .playlists).musicBar()
            #else
            MusicLikedView(initialKind: .playlists)
            #endif
        }
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
        // The shelves load the first time the page shows with nothing searched, not at launch.
        .task(id: search.query.isEmpty) { if search.query.isEmpty { await store.musicBrowse.load() } }
        .tabTitle(L10n.text("Music"))
        #if !os(tvOS)
        .toolbar {
            MusicWallShuffleButton()
            Button { showsSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                .accessibilityLabel(L10n.text("Music Settings"))
        }
        #endif
        #if os(tvOS)
        .fullScreenCover(isPresented: $showsSettings) { MusicSettingsView() }
        #else
        .sheet(isPresented: $showsSettings) { MusicSettingsView() }
        #endif
        #if DEBUG
        // `-qaQueryAfterSettings <text>` searches songs for that text when Music Settings closes, the way typing it would.
        .onChange(of: showsSettings) { _, open in
            guard !open, let text = UserDefaults.standard.string(forKey: "qaQueryAfterSettings") else { return }
            query = text
            search.search(text, kind: .songs, immediately: true)
        }
        #endif
        .task {
            if query.isEmpty, !search.query.isEmpty { query = search.query }
            if let kind = Self.searchKind, search.kind != kind { search.search(search.query, kind: kind) }
            #if DEBUG
            // `-qaMusicDecade 2000 -qaMusicGenre pop -qaMusicLanguage mandarin` turns search filters on first.
            let qaFilter = MusicSearchFilter(
                decade: UserDefaults.standard.string(forKey: "qaMusicDecade").flatMap { Int($0) }.flatMap(MusicDecade.init(rawValue:)),
                genre: UserDefaults.standard.string(forKey: "qaMusicGenre").flatMap(MusicGenre.init(rawValue:)),
                language: UserDefaults.standard.string(forKey: "qaMusicLanguage").flatMap(MusicLanguage.init(rawValue:)))
            if !qaFilter.isEmpty { search.setFilter(qaFilter) }
            // `-qaMusicExtension <address>` adds that music extension (the same download, start and check as Add from Address),
            // then reloads the extension shelves, before any search below runs.
            if let address = UserDefaults.standard.string(forKey: "qaMusicExtension"), let url = URL(string: address) {
                do {
                    let item = try await MusicExtensionLibrary.shared.add(script: MusicExtensionLibrary.download(url), origin: url)
                    Diagnostics.shared.record(.info, "qa", "music extension \(item.name) functions=\(item.functions.joined(separator: ","))")
                    await Self.qaReport(url, "added name=\(item.name) functions=\(item.functions.joined(separator: ",")) enabled=\(item.enabled)")
                    await store.musicBrowse.reload(.ext)
                    let shelves = store.musicBrowse.sections.map(\.title).joined(separator: "|")
                    await Self.qaReport(url, "reloaded shelves=\(shelves) libraryItems=\(MusicExtensionLibrary.shared.extensions.count) enabled=\(MusicExtensionLibrary.shared.enabled.count)")
                } catch {
                    Diagnostics.shared.record(.warning, "qa", "music extension not added: \(error.localizedDescription)")
                    await Self.qaReport(url, "failed \(error.localizedDescription)")
                }
            }
            // `-qaSection music -qaQuery <text> [-qaMusicKind albums] [-qaMusicPlay 1]` searches, and plays the direct hit.
            if query.isEmpty, let text = UserDefaults.standard.string(forKey: "qaQuery") {
                #if os(tvOS)
                if UserDefaults.standard.bool(forKey: "qaMusicShareFixture") {
                    // Seed the draft but leave Submit to the remote. Pushing from launch bypasses normal tvOS focus setup.
                    query = text
                    if UserDefaults.standard.bool(forKey: "qaMusicShareDirect") {
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        _ = openLinkedPlaylist(text)
                    }
                    return
                }
                #endif
                if UserDefaults.standard.bool(forKey: "qaMusicPlay") { autoPlayQuery = text }
                query = text
                if !openLinkedPlaylist(text) {
                    search.search(text, kind: UserDefaults.standard.string(forKey: "qaMusicKind").flatMap(MusicSearchKind.init(rawValue:)), immediately: true)
                }
            }
            // `-qaMusicSettings 1` opens Music Settings.
            if UserDefaults.standard.bool(forKey: "qaMusicSettings") { showsSettings = true }
            #endif
        }
    }

    /// Apple TV leads with All, its results in rows; a phone or iPad has only the kinds.
    private static var chips: [MusicSearchKind] {
        #if os(tvOS)
        [.top] + MusicSearchKind.filters
        #else
        MusicSearchKind.filters
        #endif
    }

    /// The Mac shows every kind at once, in rows, with no chips; elsewhere the chips choose one.
    private static var searchKind: MusicSearchKind? {
        #if os(macOS)
        .top
        #else
        nil
        #endif
    }

    /// A supported playlist share is saved from the search field, without a preview step.
    /// Other text uses ordinary search; pasting a handwritten list does not import it.
    private func openLinkedPlaylist(_ text: String, retry: Bool = false) -> Bool {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MusicSharedLink.mentionsNetEasePlaylist(typed) else { return false }
        if resolvingLink == typed || (!retry && failedLink == typed) { return true }
        failedLink = nil
        linkTask?.cancel()
        resolvingLink = typed
        linkMessage = nil
        autoPlayQuery = nil
        store.musicSearch.clear()
        linkTask = Task { @MainActor in
            defer {
                if !Task.isCancelled, resolvingLink == typed { resolvingLink = nil; linkTask = nil }
            }
            do {
                let imported: (collection: MusicCollection, tracks: [MusicTrack])
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "qaMusicShareFixture") {
                    imported = (MusicCollection(kind: .playlist, platform: .netease, collectionID: "qa-share", title: "QA Shared Playlist"), [])
                } else {
                    imported = try await MusicSharedLink.neteasePlaylistWithTracks(in: typed)
                }
                #else
                imported = try await MusicSharedLink.neteasePlaylistWithTracks(in: typed)
                #endif
                guard !Task.isCancelled, query.trimmingCharacters(in: .whitespacesAndNewlines) == typed else { return }
                store.favorites.saveSharedPlaylist(imported.collection)
                store.playlists.saveSharedPlaylist(imported.collection, tracks: imported.tracks)
                resolvingLink = nil; linkTask = nil
                query = ""
                searching = false
                showsLikedPlaylists = true
            } catch {
                guard !Task.isCancelled, query.trimmingCharacters(in: .whitespacesAndNewlines) == typed else { return }
                failedLink = typed
                linkMessage = error.localizedDescription
            }
        }
        return true
    }

    private func playDirectHitIfReady() {
        let search = store.musicSearch
        guard let wanted = autoPlayQuery, wanted == search.query, !search.busy else { return }
        autoPlayQuery = nil
        var hit = search.directHit
        #if DEBUG
        // `-qaMusicPlay 1` plays the first result when no single one is clearly meant.
        if hit == nil, UserDefaults.standard.bool(forKey: "qaMusicPlay") { hit = search.results.first }
        #endif
        if let hit, store.music.track?.id != hit.id { playResults(from: hit) }
    }

    private func kinds(_ search: MusicSearchModel) -> some View {
        ChipRow {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Self.chips, id: \.self) { kind in
                        Chip(title: kind.name, selected: search.kind == kind) { search.search(query, kind: kind, immediately: true) }
                    }
                }
            }.padding(.vertical, 4)
        }
        .padding(.bottom, 8)
        .tvFocusSection()
    }

    /// The platform chips get a row of their own: one catalog, or every catalog at once.
    @ViewBuilder private func filters(_ search: MusicSearchModel) -> some View {
        ChipRow {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    Chip(title: L10n.text("All"), selected: search.platform == nil) { search.setPlatform(nil) }
                        .accessibilityIdentifier("music.filter.platform.all")
                    ForEach(MusicSearchModel.platformFilters, id: \.self) { platform in
                        Chip(title: platform.name, selected: search.platform == platform) { search.setPlatform(platform) }
                            .accessibilityIdentifier("music.filter.platform." + platform.rawValue)
                    }
                }
            }.padding(.vertical, 4)
        }
        .padding(.bottom, 8)
        .tvFocusSection()
    }

    @ViewBuilder private func content(_ search: MusicSearchModel) -> some View {
        if search.query.isEmpty {
            #if os(tvOS)
            MusicHome(focusScope: focusScope, pageFocus: $musicFocus) { showsSettings = true }
            #else
            MusicHome(focusScope: focusScope, pageFocus: nil) { showsSettings = true }
            #endif
        } else if search.results.isEmpty && search.collections.isEmpty && search.busy {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 80)
        } else if search.failed {
            ErrorState(title: L10n.text("Unable to Search Music"), message: L10n.text("Check your network connection and try again."),
                           details: failureDetails(search), retry: { search.search(query, immediately: true) }, busy: search.busy)
                .padding(.vertical, 24).tvFocusSection()
        } else if search.kind == .artists {
            // The Artists kind lists people, not their songs; a song's filters don't narrow it.
            ForEach(search.failures.sorted { $0.key.rawValue < $1.key.rawValue }, id: \.key) { platform, error in
                StatusNotice(text: failureNotice(platform, error))
                    .padding(.bottom, 10)
            }
            if search.artistHits.isEmpty {
                if !search.busy { EmptyResults(symbol: "music.mic", title: L10n.text("No Matching Artists"), message: L10n.text("Try the artist's full name.")) }
            } else {
                // Artists are people, not covers: a large round picture with the name under it, as
                // Discover lays out its people; albums and playlists below stay square.
                MusicArtistGrid {
                    ForEach(search.artistHits) { hit in MusicArtistCard(name: hit.name, artwork: hit.artwork) }
                }
                .tvFocusSection()
                .padding(.top, 12)
            }
        } else if search.filteredOut {
            EmptyResults(symbol: "line.3.horizontal.decrease", title: L10n.text("No Matches"),
                         message: L10n.text("No results match these filters. Only songs QQ Music lists have a year, genre and language."),
                         action: L10n.text("Reset Filters"), actionSymbol: "arrow.counterclockwise") { search.setFilter(MusicSearchFilter()) }
        } else if search.empty {
            EmptyResults(symbol: "music.note", title: L10n.text("No Matching Songs"), message: L10n.text("Try the song's full name, or add the artist."))
        } else {
            ForEach(search.failures.sorted { $0.key.rawValue < $1.key.rawValue }, id: \.key) { platform, error in
                StatusNotice(text: failureNotice(platform, error))
                    .padding(.bottom, 10)
            }
            if search.kind == .top {
                #if os(macOS) || os(tvOS)
                MusicTopResults(search: search) { playResults(from: $0) }
                #endif
            } else if search.kind == .songs {
                ForEach(search.results) { track in MusicTrackRow(track: track) { playResults(from: track) } }
            } else if search.kind != .artists {
                // Albums and playlists are square covers with their words under them, as on the
                // Music home's shelves and in Liked, not rows beside a small picture.
                MusicSquareCoverGrid(items: search.collections) { collection, side in
                    MusicCollectionTile(collection: collection, size: side)
                }
                .tvFocusSection()
                .padding(.top, 12)
            }
        }
    }

    /// A song from the results plays with the results after it queued, so the next one follows.
    private func playResults(from track: MusicTrack) {
        let results = store.musicSearch.results
        guard let index = results.firstIndex(of: track) else { store.music.play(track); return }
        store.music.play(MusicQueue(tracks: results, start: index))
    }

    /// One catalog's failure, worded by cause: risk control and rate limits lift on their own.
    private func failureNotice(_ platform: MusicPlatform, _ error: MusicProviderError) -> String {
        switch error {
        case .rateLimited, .upstreamRisk, .ownThrottle:
            L10n.text("%@ is limiting requests, so these results are from the other catalogs. Try again in a few minutes.", platform.name)
        default:
            L10n.text("%@ didn't answer, so these results are from the other catalogs.", platform.name)
        }
    }

    private func failureDetails(_ search: MusicSearchModel) -> String {
        search.failures.map { "\($0.key.name): \($0.value.localizedDescription) (\($0.value.detail))" }.sorted().joined(separator: "\n")
    }
}

enum MusicLayout {
    #if os(tvOS)
    static let rowSpacing: CGFloat = 8, art: CGFloat = 76, gap: CGFloat = 22, header: CGFloat = 260
    /// An artist's round picture: as wide as a Discover poster, a little under a square cover's side.
    static let artistAvatar: CGFloat = 220
    #else
    static let rowSpacing: CGFloat = 2, art: CGFloat = 48, gap: CGFloat = 14, header: CGFloat = 150
    /// An artist's round picture: a little under a square cover's side, well over a row's picture.
    static let artistAvatar: CGFloat = 108
    #endif
    /// A square cover's corner, the same however large the cover is: a frame, never a circle.
    static let coverCorner: CGFloat = 12
}

/// The Music page with nothing searched: continue listening, shelves to browse, and what played recently.
extension View {
    /// Apple TV: a candidate for the Music page's entry focus (user 23:40/23:41, T460). A no-op without the page's
    /// focus binding and off tvOS.
    @ViewBuilder func musicFocusValue(_ pageFocus: FocusState<String?>.Binding?, _ value: String) -> some View {
        #if os(tvOS)
        if let pageFocus { self.focused(pageFocus, equals: value) } else { self }
        #else
        self
        #endif
    }
}

private struct MusicHome: View {
    @Environment(Store.self) private var store
    let focusScope: Namespace.ID
    let pageFocus: FocusState<String?>.Binding?
    let openSettings: () -> Void

    var body: some View {
        let library = store.music.library
        let browse = store.musicBrowse
        let resumable = store.music.track == nil ? library.resumePoint : nil
        let downloads = !MusicDownloadLibrary.shared.items.isEmpty
        let empty = library.history.isEmpty && resumable == nil && !downloads && browse.sections.isEmpty && !browse.loading && store.playlists.playlists.isEmpty
        if let point = resumable, let track = point.queue.current {
            MusicContinueCard(point: point, track: track).musicFocusValue(pageFocus, "music.continue").padding(.bottom, 20)
        }
        let liked = store.favorites.musicTracks.count + store.favorites.favoriteArtists.count + store.favorites.musicCollections.count
        if liked > 0 { MusicLikedLink(count: liked).musicFocusValue(pageFocus, "music.liked").padding(.bottom, 20) }
        let playlists = store.playlists.playlists.count
        if playlists > 0 { MusicPlaylistsLink(count: playlists).musicFocusValue(pageFocus, "music.playlists").padding(.bottom, 20) }
        if downloads { MusicDownloadsLink().musicFocusValue(pageFocus, "music.downloads").padding(.bottom, 20) }
        if !library.history.isEmpty { MusicRecentLink(count: library.history.count).musicFocusValue(pageFocus, "music.recent").padding(.bottom, 20) }
        if !browse.sections.isEmpty {
            MusicBrowseShelves(allSections: browse.sections, importedPlaylists: store.playlists.playlists.filter { $0.source != nil },
                               focusScope: focusScope, pageFocus: pageFocus).padding(.bottom, 28)
        } else if browse.loading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 60)
        }
        if browse.incomplete && !browse.loading {
            Button { Task { await browse.load() } } label: {
                Label(L10n.text("Some lists couldn't load. Try again."), systemImage: "arrow.clockwise")
                    #if !os(tvOS)
                    .font(.subheadline).frame(maxWidth: .infinity).padding(.vertical, 8)
                    #endif
            }
            #if os(tvOS)
            .controlButton().frame(maxWidth: .infinity)
            #else
            .buttonStyle(.plain)
            #endif
            .padding(.bottom, 20)
        }
        // Apple TV's Music Settings is the icon in the top row (T428); the page no longer ends with a button for it.
        if empty {
            EmptyPage(symbol: "music.note", title: L10n.text("Search for a Song"),
                      message: L10n.text("Type a song's name, or its name and the artist. Yingxia finds the recording and plays it from the best channel available, lossless first."),
                      action: L10n.text("Music Settings"), actionSymbol: "slider.horizontal.3", perform: openSettings)
                .frame(minHeight: 420)
        }
    }
}

private struct MusicContinueCard: View {
    @Environment(Store.self) private var store
    let point: MusicResumePoint
    let track: MusicTrack

    var body: some View {
        Button { store.music.resume() } label: {
            HStack(spacing: MusicLayout.gap) {
                MusicArtwork(url: track.artwork, size: MusicLayout.art * 1.4)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("Continue Playing")).font(.caption.weight(.semibold)).foregroundStyle(Brand.accent)
                    Text(track.title).font(.headline).lineLimit(1)
                    Text([track.artistLine, point.queue.source, L10n.text("Stopped at %@", MusicTime.text(point.position))]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "play.circle.fill").font(.system(size: MusicLayout.art * 0.6)).foregroundStyle(Brand.accent)
            }
            .padding(14)
            .contentPanel(cornerRadius: 20)
            .contentShape(Rectangle())
        }
        .panelCardButton(cornerRadius: 20)
    }
}

struct MusicTrackRow: View {
    @Environment(Store.self) private var store
    let track: MusicTrack
    /// Its place in an album or playlist, shown instead of the cover.
    var number: Int?
    /// Off when a heart beside the row removes the favorite, so the row does not show a second heart.
    var showsFavoriteMark = true
    /// In Recently Played: takes this song out of it, from the row's menu.
    var removeFromHistory: (() -> Void)?
    /// On a playlist's page: takes this song out of the playlist, from the row's menu.
    var removeFromPlaylist: (() -> Void)?
    let action: () -> Void

    var body: some View {
        let current = store.music.track?.id == track.id
        Button(action: action) {
            HStack(spacing: MusicLayout.gap) {
                if let number {
                    Text("\(number)").font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: MusicLayout.art * 0.6, alignment: .trailing)
                } else {
                    MusicArtwork(url: track.artwork, size: MusicLayout.art)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title).font(.headline).lineLimit(1)
                        .foregroundStyle(current ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.primary))
                    Text([track.artistLine, number == nil ? track.album : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                ForEach(track.tags.sorted(), id: \.self) { tag in Pill(text: tag.name) }
                if current { MusicActivityMark() }
                // A slot for the download state on every row, saved or not, and lengths at least as wide
                // as "00:00", trailing: the marks and the lengths each stay in a column.
                Group {
                    if let saved = MusicDownloadLibrary.shared.item(for: track) { DownloadState(status: saved.status, fraction: saved.fraction) }
                }
                .frame(width: DownloadState.size * 1.2)
                if showsFavoriteMark, store.favorites.contains(.music(track)) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: DownloadState.size, weight: .semibold))
                        .foregroundStyle(Brand.rose)
                        .accessibilityHidden(true)
                }
                if let duration = track.duration {
                    ZStack(alignment: .trailing) {
                        Text(verbatim: "00:00").hidden()
                        Text(MusicTime.text(duration))
                    }
                    .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, number == nil ? 6 : 10)
            .contentShape(Rectangle())
        }
        .glassRow()
        // On Apple TV, a long press.
        .contextMenu {
            FavoriteMenuButton(item: .music(track), name: track.title)
            Button { store.music.playNext([track]) } label: { Label(L10n.text("Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button { store.music.addToUpNext([track]) } label: { Label(L10n.text("Add to Up Next"), systemImage: "text.line.last.and.arrowtriangle.forward") }
            MusicPlaylistMenu(tracks: [track])
            MusicArtistMenu(track: track)
            Divider()
            MusicDownloadMenuItems(tracks: [track])
            if let removeFromHistory { MusicRemoveFromHistoryButton(action: removeFromHistory) }
            if let removeFromPlaylist {
                Divider()
                Button(role: .destructive, action: removeFromPlaylist) { Label(L10n.text("Remove from Playlist"), systemImage: "minus.circle") }
            }
        }
        .accessibilityLabel(Text([track.title, track.artistLine].joined(separator: ", ")))
    }
}

private struct MusicRemoveFromHistoryButton: View {
    let action: () -> Void
    var body: some View {
        Divider()
        Button(role: .destructive, action: action) { Label(L10n.text("Remove from Recently Played"), systemImage: "minus.circle") }
    }
}

/// "Go to Artist" in a song's menu (#1755): the artist's songs on a page of their own, one item for each artist
/// when several sing it. Left out where no stack can take the page.
struct MusicArtistMenu: View {
    @Environment(\.openRoute) private var openRoute
    let track: MusicTrack

    var body: some View {
        let artists = track.artists.filter { !$0.isEmpty }
        if let openRoute, let first = artists.first {
            if artists.count == 1 {
                button(first, label: L10n.text("Go to Artist"), openRoute)
            } else {
                Menu {
                    ForEach(artists, id: \.self) { button($0, label: $0, openRoute) }
                } label: {
                    Label(L10n.text("Go to Artist"), systemImage: "music.mic")
                }
            }
        }
    }

    private func button(_ artist: String, label: String, _ openRoute: RouteOpener) -> some View {
        Button { openRoute(Route { AnyView(MusicArtistView(name: artist)) }) } label: { Label(label, systemImage: "music.mic") }
    }
}

/// Likes an album or playlist, or unlikes it: Liked Albums & Playlists on the Music page keeps them (#720).
struct MusicCollectionLikeButton: View {
    @Environment(Store.self) private var store
    let collection: MusicCollection
    /// Only the heart, for a row of round buttons, in a square this wide when given.
    var iconOnly = false
    var side: CGFloat?

    var body: some View {
        let on = store.favorites.contains(collection)
        Button { store.favorites.toggle(collection) } label: {
            let label = Label(L10n.text(on ? "Unlike" : "Like"), systemImage: on ? (iconOnly ? "heart.fill" : "heart.slash") : "heart")
            if iconOnly { label.labelStyle(.iconOnly).frame(width: side, height: side) } else { label }
        }
        .accessibilityLabel(on ? L10n.text("Remove %@ from favorites", collection.title) : L10n.text("Add %@ to favorites", collection.title))
    }
}

/// Likes the artist, or unlikes them: Liked Artists on the Music page keeps them.
private struct MusicArtistLikeButton: View {
    @Environment(Store.self) private var store
    let name: String
    var artwork: URL?
    var body: some View {
        let on = store.favorites.contains(artist: name)
        Button {
            // A like without a picture keeps one an earlier like saved.
            let artwork = artwork ?? store.favorites.favoriteArtists.first { $0.name == name }?.artwork
            store.favorites.toggle(artist: FavoriteArtist(name: name, artwork: artwork))
        } label: {
            Label(L10n.text(on ? "Unlike" : "Like"), systemImage: on ? "heart.fill" : "heart")
        }
        .controlButton()
    }
}

/// An artist's picture, always a large circle: the picture when there is one, else a filled
/// circle with the name's first character (a microphone when the name has none). A picture that
/// fails to load keeps `MusicArtwork`'s microphone placeholder, still round.
struct MusicArtistAvatar: View {
    let name: String
    let artwork: URL?
    var size: CGFloat = MusicLayout.artistAvatar

    private var initial: String? {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() }
    }

    var body: some View {
        MusicArtwork(url: artwork, size: size, symbol: "music.mic", cornerRadius: size / 2)
            // Painted into the cover on Apple TV, so the placeholder lifts and tilts with the
            // focus rim instead of staying behind while the picture grows.
            .coverOverlay {
                if artwork == nil {
                    ZStack {
                        Circle().fill(Brand.indigo.gradient)
                        if let initial {
                            Text(initial).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(.white)
                        } else {
                            Image(systemName: "music.mic").font(.system(size: size * 0.34, weight: .semibold)).foregroundStyle(.white)
                        }
                    }
                    .frame(width: size, height: size)
                    .accessibilityHidden(true)
                }
            }
    }
}

/// Artists as cards in a grid: a large round picture with the name centred under it, two lines
/// of name reserved so a long one wraps instead of pushing the next row or being cut to one
/// line. Search's Artists kind and Liked Artists share it.
private struct MusicArtistGrid<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        #if os(tvOS)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: MusicLayout.artistAvatar), spacing: 40, alignment: .top)],
                  alignment: .leading, spacing: 40) { content() }
        #else
        LazyVGrid(columns: [GridItem(.adaptive(minimum: MusicLayout.artistAvatar), spacing: 16, alignment: .top)],
                  alignment: .leading, spacing: 20) { content() }
        #endif
    }
}

/// One artist as a card: large round picture, name under it; opens their page of songs and
/// albums. On Apple TV the focus rim is the circle itself (`cardButton(.circle)`, as Discover's
/// people take it), and the name drops as the picture lifts. A liked artist's long press unlikes.
private struct MusicArtistCard: View {
    let name: String
    let artwork: URL?
    var unlike: (() -> Void)?

    var body: some View {
        if let unlike {
            card.contextMenu {
                Button(L10n.text("Unlike"), systemImage: "heart.slash", action: unlike)
            }
        } else { card }
    }

    private var card: some View {
        RouteLink {
            MusicArtistView(name: name)
        } label: {
            VStack(spacing: Self.gap) {
                MusicArtistAvatar(name: name, artwork: artwork)
                Text(name)
                    .font(Self.nameFont).foregroundStyle(.primary)
                    .multilineTextAlignment(.center).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: Self.nameHeight, alignment: .top)
                    .cardCaption(drop: 0.09)
            }
            .frame(width: MusicLayout.artistAvatar)
        }
        .cardButton(.circle)
        .accessibilityLabel(name)
    }

    #if os(tvOS)
    private static let gap: CGFloat = 16, nameHeight: CGFloat = 64
    private static let nameFont = Font.system(size: 26, weight: .medium)
    #else
    private static let gap: CGFloat = 8, nameHeight: CGFloat = 40
    private static let nameFont = Font.subheadline.weight(.medium)
    #endif
}

/// An artist's songs (#1755): what searching the catalogs by the artist's name finds, the best known first.
struct MusicArtistView: View {
    let name: String
    @Environment(Store.self) private var store
    /// Its own search, so the Music page keeps what was searched there. Made when the page first shows.
    @State private var search: MusicSearchModel?
    /// The artist in Apple Music's catalog: picture, notes, and which songs are their best known.
    @State private var apple: AppleMusicCatalog.Artist?
    /// Songs or albums, as NetEase's artist page has them: the songs first, the best known on top.
    @State private var showsAlbums = false
    /// The artist's albums: what searching the catalogs for albums by the name finds, the artist's own only.
    @State private var albumSearch: MusicSearchModel?
    private var albums: [MusicCollection] {
        let singer = MusicMatching.normalize(name)
        return (albumSearch?.collections ?? []).filter { MusicMatching.normalize($0.subtitle ?? "").contains(singer) }
    }
    /// The header's round picture: Apple's, else the one search found for this artist, else a
    /// liked artist's saved one; nil leaves the placeholder circle.
    private var headerArtwork: URL? {
        AppleMusicCatalog.artwork(apple?.artwork, side: Int(MusicLayout.artistAvatar * 3))
            ?? search?.artistHits.first { MusicMatching.normalize($0.name) == MusicMatching.normalize(name) }?.artwork
            ?? store.favorites.favoriteArtists.first { $0.name == name }?.artwork
    }

    var body: some View {
        let tracks = AppleMusicCatalog.ranked(search?.results ?? [], top: apple?.topSongs ?? [])
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                #if os(tvOS)
                MusicNowPlayingButton()
                #endif
                header(tracks).padding(.bottom, 20)
                if showsAlbums {
                    albumsList
                } else if let search {
                    if tracks.isEmpty && (search.busy || search.query.isEmpty) {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 60)
                    } else if search.failed {
                        ErrorState(title: L10n.text("Unable to Search Music"), message: L10n.text("Check your network connection and try again."),
                                   details: search.failures.map { "\($0.key.name): \($0.value.localizedDescription) (\($0.value.detail))" }.sorted().joined(separator: "\n"),
                                   retry: { search.search(name, kind: .artists, immediately: true) }, busy: search.busy)
                            .padding(.vertical, 24).tvFocusSection()
                    } else if search.empty {
                        EmptyResults(symbol: "music.mic", title: L10n.text("No Matching Songs"))
                    }
                }
                if !showsAlbums {
                    #if os(macOS)
                    MusicSongTable(tracks: tracks) { store.music.play(MusicQueue(tracks: tracks, start: $0, source: name)) }
                    #else
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        MusicTrackRow(track: track) { store.music.play(MusicQueue(tracks: tracks, start: index, source: name)) }
                    }
                    #endif
                }
            }
            .glassRowInsets()
            .pageContainer()
        }
        .screenBackdrop()
        .screenTitle(name)
        #if os(macOS)
        .toolbar(removing: .title)
        #endif
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
        .task {
            guard search == nil else { return }
            let model = MusicSearchModel(catalogs: MusicSearchModel.defaultCatalogs() + [MusicExtensionCatalog()], kind: .artists)
            search = model
            model.search(name, kind: .artists, immediately: true)
            let albumModel = MusicSearchModel(catalogs: MusicSearchModel.defaultCatalogs() + [MusicExtensionCatalog()], kind: .albums)
            albumSearch = albumModel
            albumModel.search(name, kind: .albums, immediately: true)
            apple = await AppleMusicCatalog.shared.artist(named: name)
        }
    }

    private func header(_ tracks: [MusicTrack]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("Artist")).font(.caption.weight(.semibold)).foregroundStyle(Brand.accent)
            #if os(macOS)
            Text(name).font(.largeTitle.weight(.bold))
            if let apple { MusicAppleArtistSummary(artist: apple) }
            #else
            // The large round picture with the name centred under it, as on the artist cards;
            // Apple's notes follow without repeating the picture. With no picture anywhere the
            // placeholder circle carries the name's first character.
            VStack(alignment: .center, spacing: 10) {
                MusicArtistAvatar(name: name, artwork: headerArtwork)
                Text(name).font(.title2.weight(.bold)).multilineTextAlignment(.center).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: MusicLayout.artistAvatar, alignment: .center)
            }
            if let apple { MusicAppleArtistSummary(artist: apple, showsPicture: false) }
            #endif
            Picker("", selection: $showsAlbums) {
                Text(L10n.text("Songs")).tag(false)
                Text(L10n.text("Albums")).tag(true)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 420)
            .accessibilityIdentifier("music.artist.tabs")
            HStack(spacing: 10) {
                Group {
                    Button { store.music.play(MusicQueue(tracks: tracks, start: 0, source: name)) } label: {
                        Label(L10n.text("Play Top Songs"), systemImage: "play.fill")
                    }
                    .controlButton(prominent: true)
                    Button { store.music.play(MusicQueue.shuffled(tracks, source: name)) } label: {
                        Label(L10n.text("Shuffle"), systemImage: "shuffle")
                    }
                    .controlButton()
                }
                .disabled(tracks.isEmpty)
                MusicArtistLikeButton(name: name, artwork: AppleMusicCatalog.artwork(apple?.artwork, side: 256))
            }
            .fixedSize()
            .tvFocusSection()
        }
    }
}

extension MusicArtistView {
    /// The artist's albums as covers, newest catalog order, with a spinner while the catalogs answer.
    @ViewBuilder fileprivate var albumsList: some View {
        if albums.isEmpty {
            if albumSearch?.busy ?? true {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 60)
            } else {
                EmptyResults(symbol: "square.stack", title: L10n.text("No Matching Albums"))
            }
        } else {
            #if os(tvOS)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 40)], alignment: .leading, spacing: 40) {
                ForEach(albums) { MusicCollectionTile(collection: $0) }
            }
            .tvFocusSection()
            #else
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], alignment: .leading, spacing: 20) {
                ForEach(albums) { MusicCollectionTile(collection: $0) }
            }
            #endif
        }
    }
}

/// An album or playlist: its tracks, Play and Shuffle. Playing a track queues the whole list from it.
struct MusicCollectionView: View {
    let collection: MusicCollection
    @Environment(Store.self) private var store
    @Environment(\.openRoute) private var openRoute
    @State private var tracks: [MusicTrack] = []
    @State private var loading = false
    @State private var error: String?
    /// The album in Apple Music's catalog, for its notes, release date and label.
    @State private var apple: AppleMusicCatalog.Album?
    #if os(tvOS)
    @Namespace private var rows
    @Environment(\.resetFocus) private var resetFocus
    #endif

    static func details(_ collection: MusicCollection) -> String {
        [collection.subtitle, collection.trackCount.map { L10n.text("%lld songs", $0) }, collection.year, collection.platform.name]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        let playing = store.music.track.flatMap { current in tracks.firstIndex { $0.id == current.id } }
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                #if os(tvOS)
                MusicNowPlayingButton()
                #endif
                #if os(macOS)
                MusicCollectionHeader(collection: collection, tracks: tracks).padding(.bottom, 28)
                #else
                header(playing: playing) {
                    guard let playing else { return }
                    withAnimation { proxy.scrollTo(playing, anchor: .center) }
                    #if os(tvOS)
                    // The list moves first, then focus follows to the row that is playing.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { resetFocus(in: rows) }
                    #endif
                }.padding(.bottom, 24)
                #endif
                if loading && tracks.isEmpty { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 60) }
                if let error {
                    ErrorState(title: L10n.text("Unable to Load Songs"), message: L10n.text("Check your network connection and try again."),
                                   details: error, retry: { Task { await load() } }, busy: loading)
                        .padding(.vertical, 24).tvFocusSection()
                }
                #if os(macOS)
                MusicSongTable(tracks: tracks, numbered: collection.kind == .album) {
                    store.music.play(MusicQueue(tracks: tracks, start: $0, collection: collection))
                }
                #else
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    let row = MusicTrackRow(track: track, number: index + 1) {
                        store.music.play(MusicQueue(tracks: tracks, start: index, collection: collection))
                    }
                    #if os(tvOS)
                    row.prefersDefaultFocus(index == playing, in: rows)
                    #else
                    row
                    #endif
                }
                #endif
                if let apple, MusicAppleAlbumAbout.shows(apple) { MusicAppleAlbumAbout(album: apple) }
            }
            #if os(tvOS)
            .focusScope(rows)
            #endif
            .glassRowInsets()
            .pageContainer()
        }
        }
        .screenBackdrop()
        .screenTitle(collection.title)
        #if os(macOS)
        // The header already names it in large type.
        .toolbar(removing: .title)
        #endif
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
        .task {
            if tracks.isEmpty { await load() }
            if collection.kind == .album, apple == nil {
                apple = await AppleMusicCatalog.shared.album(title: collection.title, artist: collection.subtitle)
            }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "qaMusicPlay"), store.music.track == nil, !tracks.isEmpty {
                store.music.play(MusicQueue(tracks: tracks, collection: collection))
            }
            // `-qaMusicSaveCollection 1` downloads the album or playlist, for its shelf in Downloaded Songs.
            if UserDefaults.standard.bool(forKey: "qaMusicSaveCollection"), !tracks.isEmpty {
                MusicDownloadLibrary.shared.download(tracks, from: collection)
            }
            #endif
        }
    }

    private func header(playing: Int?, locate: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: MusicLayout.gap * 1.4) {
                MusicArtwork(url: collection.artwork, size: MusicLayout.header, symbol: collection.kind == .album ? "square.stack" : "music.note.list", cornerRadius: MusicLayout.coverCorner)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text(collection.kind == .album ? "Album" : "Playlist")).font(.caption.weight(.semibold)).foregroundStyle(Brand.accent)
                    Text(collection.title).font(.title2.weight(.bold)).lineLimit(2)
                    Text(Self.details(collection)).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                    // As NetEase's album page links its artist: a tap opens the artist's songs and albums.
                    if collection.kind == .album, let artist = collection.subtitle, let openRoute {
                        Button { openRoute(Route { AnyView(MusicArtistView(name: artist)) }) } label: {
                            Label(artist, systemImage: "music.mic").font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.plain).foregroundStyle(Brand.accent)
                    }
                }
            }
            HStack(spacing: 10) {
                    Button { store.music.play(MusicQueue(tracks: tracks, collection: collection)) } label: {
                        Label(L10n.text("Play"), systemImage: "play.fill")
                    }
                    .controlButton(prominent: true)
                    Button { store.music.play(MusicQueue.shuffled(tracks, collection: collection)) } label: {
                        Label(L10n.text("Shuffle"), systemImage: "shuffle")
                    }
                    .controlButton()
                    MusicDownloadButton(tracks: tracks, collection: collection).controlButton()
                    MusicCollectionLikeButton(collection: collection, iconOnly: true).controlButton()
                    // Scrolls to the song that is playing, when this list has it; greyed out when it does not.
                    Button(action: locate) {
                        Label(L10n.text("Show Playing Song"), systemImage: "scope").labelStyle(.iconOnly)
                    }
                    .controlButton()
                    .disabled(playing == nil)
                    .accessibilityIdentifier("collection.locate")
            }
            .fixedSize()
            .disabled(tracks.isEmpty)
        }
        .tvFocusSection()
    }

    private func load() async {
        guard let source = store.musicSearch.source(for: collection.platform) else { return }
        loading = true; error = nil
        defer { loading = false }
        do { tracks = try await source.tracks(of: collection) }
        catch { self.error = MusicProviderError(error).localizedDescription + " (" + MusicProviderError(error).detail + ")" }
    }
}

/// The way to liked songs, at the top of the Music page: every song saved with Like, played as one list.
struct MusicLikedLink: View {
    let count: Int

    var body: some View {
        RouteLink { MusicLikedView() } label: {
            HStack(spacing: MusicLayout.gap) {
                #if os(iOS)
                SectionGlyph(section: .favorites, size: MusicLayout.art)
                #else
                Image(systemName: AppSection.favorites.icon)
                    .font(.system(size: MusicLayout.art * 0.46, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: MusicLayout.art, height: MusicLayout.art)
                    .background(Brand.rose.gradient, in: RoundedRectangle(cornerRadius: MusicLayout.art * 0.3, style: .continuous))
                    .accessibilityHidden(true)
                #endif
                VStack(alignment: .leading, spacing: 3) {
                    Text(MusicLikedView.title).font(.headline).lineLimit(1).foregroundStyle(.primary)
                    Text(L10n.text("%lld items", count)).font(.subheadline).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .glassRow()
        .accessibilityIdentifier("music.liked")
    }
}

/// Everything saved with Like, as one page: the songs first, and the chips under the search switch to
/// the liked artists, albums and playlists. Play, Shuffle and Add to Up Next treat the songs as one
/// list, so liking songs is all it takes to build a playlist.
struct MusicLikedView: View {
    @Environment(Store.self) private var store

    static var title: String { L10n.text("Liked") }
    /// Narrows what the chosen kind shows; on Songs, Play and Shuffle then take what shows (#1854).
    @State private var filter = ""
    /// The chip chosen: songs, artists, albums or playlists.
    @State private var kind: MusicSearchKind

    init(initialKind: MusicSearchKind = .songs) { _kind = State(initialValue: initialKind) }
    /// The chips, Songs first.
    private static let kinds: [MusicSearchKind] = [.songs, .artists, .albums, .playlists]

    var body: some View {
        let liked = store.favorites.musicTracks
        let tracks = filter.isEmpty ? liked : liked.filter { $0.matches(filter) }
        let artists = store.favorites.favoriteArtists
        let shownArtists = filter.isEmpty ? artists : artists.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        let collections = store.favorites.musicCollections.filter { $0.kind == (kind == .albums ? MusicCollection.Kind.album : .playlist) }
        let shownCollections = filter.isEmpty ? collections : collections.filter {
            $0.title.localizedCaseInsensitiveContains(filter) || ($0.subtitle ?? "").localizedCaseInsensitiveContains(filter)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                chips.padding(.bottom, 12)
                switch kind {
                case .songs: songs(liked: liked, tracks: tracks)
                case .artists: people(saved: artists, shown: shownArtists)
                default: lists(saved: collections, shown: shownCollections)
                }
            }
            .glassRowInsets()
            .pageContainer()
        }
        // Not on Apple TV: the system search there takes the top of the page for its keyboard row.
        #if !os(tvOS)
        .catalogSearchable(text: $filter, prompt: L10n.text(kind == .songs ? "Search Liked Songs" : kind == .artists ? "Search Liked Artists" : kind == .albums ? "Search Liked Albums" : "Search Liked Playlists"), endsWhenIdle: true)
        #endif
        .screenBackdrop()
        .screenTitle(Self.title)
        #if os(macOS)
        // The header names it in large type, as on the other Music pages.
        .toolbar(removing: .title)
        #endif
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
    }

    private var chips: some View {
        ChipRow {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Self.kinds, id: \.self) { item in
                        Chip(title: item.name, selected: kind == item) { kind = item }
                    }
                }
            }.padding(.vertical, 4)
        }
        .tvFocusSection()
    }

    @ViewBuilder private func songs(liked: [MusicTrack], tracks: [MusicTrack]) -> some View {
        header(tracks).padding(.bottom, 20)
        if liked.isEmpty {
            EmptyResults(symbol: "heart", title: L10n.text("No Liked Songs"),
                         message: L10n.text("Like a song from its menu, and it waits here, ready to play as one list."))
        } else if tracks.isEmpty {
            EmptyResults(symbol: "magnifyingglass", title: L10n.text("No Matching Songs"))
        }
        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
            HStack(spacing: 10) {
                MusicTrackRow(track: track, showsFavoriteMark: false) {
                    store.music.play(MusicQueue(tracks: tracks, start: index, source: Self.title))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The row's own menu has Unlike, which is how the remote removes it.
                #if !os(tvOS)
                FavoriteHeartButton(item: .music(track), name: track.title)
                    .fixedSize()
                #endif
            }
        }
    }

    @ViewBuilder private func people(saved: [FavoriteArtist], shown: [FavoriteArtist]) -> some View {
        Text(L10n.text("%lld artists", shown.count))
            .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        if saved.isEmpty {
            EmptyResults(symbol: "heart", title: L10n.text("No Liked Artists"),
                         message: L10n.text("Like an artist on their page, and they wait here."))
        } else if shown.isEmpty {
            EmptyResults(symbol: "magnifyingglass", title: L10n.text("No Matches"))
        }
        // Round pictures with the name under each, as in search's Artists kind.
        MusicArtistGrid {
            ForEach(shown) { artist in
                MusicArtistCard(name: artist.name, artwork: artist.artwork) { store.favorites.toggle(artist: artist) }
            }
        }
        .tvFocusSection()
    }

    @ViewBuilder private func lists(saved: [MusicCollection], shown: [MusicCollection]) -> some View {
        Text(L10n.text(kind == .albums ? "%lld albums" : "%lld playlists", shown.count))
            .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        if saved.isEmpty {
            EmptyResults(symbol: "heart", title: L10n.text(kind == .albums ? "No Liked Albums" : "No Liked Playlists"),
                         message: L10n.text("Like an album or playlist on its page, and it waits here."))
        } else if shown.isEmpty {
            EmptyResults(symbol: "magnifyingglass", title: L10n.text("No Matches"))
        }
        // The Music home's square covers (user 12-12): six a row on the TV, three on a phone.
        MusicSquareCoverGrid(items: shown) { collection, side in
            MusicCollectionTile(collection: collection, size: side)
        }
        #if os(tvOS)
        .tvFocusSection()
        #endif
    }

    private func header(_ tracks: [MusicTrack]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(macOS)
            Text(Self.title).font(.largeTitle.weight(.bold))
            #endif
            Text(L10n.text("%lld songs", tracks.count))
                .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Group {
                    Button { store.music.play(MusicQueue(tracks: tracks, start: 0, source: Self.title)) } label: {
                        Label(L10n.text("Play"), systemImage: "play.fill")
                    }
                    .controlButton(prominent: true)
                    Button { store.music.play(MusicQueue.shuffled(tracks, source: Self.title)) } label: {
                        Label(L10n.text("Shuffle"), systemImage: "shuffle")
                    }
                    .controlButton()
                    Button { store.music.addToUpNext(tracks) } label: {
                        Label(L10n.text("Add to Up Next"), systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    .controlButton()
                }
                .disabled(tracks.isEmpty)
            }
            .fixedSize()
            .tvFocusSection()
        }
    }
}

/// The Recently Played page, from under Cached Songs on the Music home.
struct MusicRecentLink: View {
    let count: Int

    var body: some View {
        RouteLink { MusicRecentView() } label: {
            HStack(spacing: MusicLayout.gap) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: MusicLayout.art * 0.46, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: MusicLayout.art, height: MusicLayout.art)
                    .background(Brand.amber.gradient, in: RoundedRectangle(cornerRadius: MusicLayout.art * 0.3, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(MusicRecentView.title).font(.headline).lineLimit(1).foregroundStyle(.primary)
                    Text(L10n.text("%lld items", count)).font(.subheadline).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .glassRow()
    }
}

/// What played recently, newest first: the songs as one playable list, and the albums and playlists
/// their plays came from, switched under the search. Play and Shuffle treat the songs as one list.
struct MusicRecentView: View {
    @Environment(Store.self) private var store

    static var title: String { L10n.text("Recently Played") }
    /// Narrows what the chosen kind shows; on Songs, Play and Shuffle then take what shows.
    @State private var filter = ""
    /// The chip chosen: songs, or the albums and playlists.
    @State private var kind = MusicSearchKind.songs
    /// The chips, Songs first.
    private static let kinds: [MusicSearchKind] = [.songs, .playlists]

    var body: some View {
        let history = store.music.library.history
        let allSongs = history.filter { $0.track != nil }
        let shownSongs = filter.isEmpty ? allSongs : allSongs.filter { $0.track?.matches(filter) ?? false }
        let lists = history.filter { $0.collection != nil }
        let shownLists = filter.isEmpty ? lists : lists.filter {
            ($0.collection?.title ?? "").localizedCaseInsensitiveContains(filter) || ($0.collection?.subtitle ?? "").localizedCaseInsensitiveContains(filter)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                chips.padding(.bottom, 12)
                switch kind {
                case .songs: songs(all: allSongs, shown: shownSongs)
                default: collections(all: lists, shown: shownLists)
                }
            }
            .glassRowInsets()
            .pageContainer()
        }
        // Not on Apple TV: the system search there takes the top of the page for its keyboard row.
        #if !os(tvOS)
        .catalogSearchable(text: $filter, prompt: L10n.text("Search Recently Played"), endsWhenIdle: true)
        #endif
        .screenBackdrop()
        .screenTitle(Self.title)
        #if os(macOS)
        // The header names it in large type, as on the other Music pages.
        .toolbar(removing: .title)
        #endif
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
    }

    private var chips: some View {
        ChipRow {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Self.kinds, id: \.self) { item in
                        Chip(title: item.name, selected: kind == item) { kind = item }
                    }
                }
            }.padding(.vertical, 4)
        }
        .tvFocusSection()
    }

    @ViewBuilder private func songs(all: [MusicHistoryEntry], shown: [MusicHistoryEntry]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(macOS)
            Text(Self.title).font(.largeTitle.weight(.bold))
            #endif
            Text(L10n.text("%lld songs", shown.count))
                .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Group {
                    Button { store.music.play(MusicQueue(tracks: shown.compactMap(\.track), start: 0, source: Self.title)) } label: {
                        Label(L10n.text("Play"), systemImage: "play.fill")
                    }
                    .controlButton(prominent: true)
                    Button { store.music.play(MusicQueue.shuffled(shown.compactMap(\.track), source: Self.title)) } label: {
                        Label(L10n.text("Shuffle"), systemImage: "shuffle")
                    }
                    .controlButton()
                }
                .disabled(shown.isEmpty)
                Button(L10n.text("Clear")) { store.music.library.clearHistory() }
                    .controlButton()
            }
            .fixedSize()
            .tvFocusSection()
        }
        .padding(.bottom, 20)
        if all.isEmpty {
            EmptyResults(symbol: "clock", title: L10n.text("No Recently Played Songs"),
                         message: L10n.text("Play a song, and it waits here."))
        } else if shown.isEmpty {
            EmptyResults(symbol: "magnifyingglass", title: L10n.text("No Matching Songs"))
        }
        ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
            if let track = entry.track {
                MusicTrackRow(track: track, removeFromHistory: { store.music.library.remove(entry) }) {
                    store.music.play(MusicQueue(tracks: shown.compactMap(\.track), start: index, source: Self.title))
                }
            }
        }
    }

    @ViewBuilder private func collections(all: [MusicHistoryEntry], shown: [MusicHistoryEntry]) -> some View {
        Text(L10n.text("%lld playlists", shown.count))
            .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        if all.isEmpty {
            EmptyResults(symbol: "music.note.list", title: L10n.text("No Recently Played Playlists"),
                         message: L10n.text("Play an album or playlist, and it waits here."))
        } else if shown.isEmpty {
            EmptyResults(symbol: "magnifyingglass", title: L10n.text("No Matches"))
        }
        // Square covers, as everywhere an album or playlist is listed; the long-press menu
        // still takes one out of Recently Played.
        MusicSquareCoverGrid(items: shown) { entry, side in
            if let collection = entry.collection {
                MusicCollectionTile(collection: collection, size: side, removeFromHistory: { store.music.library.remove(entry) })
            }
        }
        .tvFocusSection()
    }
}

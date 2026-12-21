import SwiftUI
import TVCore

/// Songs saved for listening without a connection, and those still on their way. Apple TV keeps them
/// in Caches, as it does episodes, and tvOS may clear them when it runs low on space.
struct MusicDownloadsView: View {
    @Environment(Store.self) private var store
    /// Inside the Downloads page, which has its own title.
    var embedded = false
    @State private var confirmsDeleteAll = false
    /// Narrows the Songs page; Play, Shuffle and Add to Up Next then take what shows.
    @State private var filter = ""
    /// The chip chosen: saved songs, the ones on their way, or the albums and playlists.
    @State private var page = Page.songs
    private var library: MusicDownloadLibrary { .shared }

    /// The page's three parts, saved songs first.
    private enum Page: CaseIterable {
        case songs, caching, playlists
        var name: String {
            switch self {
            case .songs: L10n.text("Songs")
            case .caching: L10n.text("Caching")
            case .playlists: L10n.text("Playlists")
            }
        }
    }

    /// Most recently saved first.
    private var saved: [MusicDownload] { library.completed.sorted { ($0.finished ?? $0.created) > ($1.finished ?? $1.created) } }

    var body: some View {
        let tracks = saved.map(\.track)
        let shown = filter.isEmpty ? tracks : tracks.filter { $0.matches(filter) }
        let content = ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                chips.padding(.bottom, 12)
                switch page {
                case .songs: songs(all: tracks, shown: shown)
                case .caching: caching
                case .playlists: playlists
                }
            }
            .glassRowInsets()
            .pageContainer()
        }
        .screenBackdrop()
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
        .task { library.forgetMissing() }
        #if os(macOS)
        // Files may have been deleted or moved in Finder while the app was in the background.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in library.forgetMissing() }
        #endif
        .confirmationDialog(L10n.text("Delete all cached songs?"), isPresented: $confirmsDeleteAll, titleVisibility: .visible) {
            Button(L10n.text("Delete Cached Items"), role: .destructive) { library.remove(library.items.map(\.id)) }
        }
        #if DEBUG
        // `-qaPlayDownloaded 1` plays the newest saved song as soon as there is one.
        .task(id: tracks.first?.id) {
            if UserDefaults.standard.bool(forKey: "qaPlayDownloaded"), store.music.track == nil, !tracks.isEmpty {
                store.music.play(MusicQueue(tracks: tracks, start: 0, source: Self.title))
            }
        }
        #endif
        if embedded {
            content
        } else {
            content.screenTitle(Self.title)
                #if !os(tvOS)
                // Not on Apple TV: the system search there takes the top of the page for its keyboard row.
                .catalogSearchable(text: $filter, prompt: L10n.text("Search Cached Songs"), endsWhenIdle: true)
                #endif
                #if os(macOS)
                .toolbar(removing: .title)
                #endif
        }
    }

    private var chips: some View {
        ChipRow {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Page.allCases, id: \.self) { item in
                        Chip(title: item.name, selected: page == item) { page = item }
                    }
                }
            }.padding(.vertical, 4)
        }
        .tvFocusSection()
    }

    /// The saved songs, as the Recently Played page lists its own: Play, Shuffle and Add to Up Next over the rows.
    @ViewBuilder private func songs(all: [MusicTrack], shown: [MusicTrack]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(macOS)
            if !embedded { Text(Self.title).font(.largeTitle.weight(.bold)) }
            #endif
            Text([L10n.text("%lld songs", all.count), DownloadFormat.size(library.size)].joined(separator: " · "))
                .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Group {
                    Button { store.music.play(MusicQueue(tracks: shown, start: 0, source: Self.title)) } label: {
                        Label(L10n.text("Play"), systemImage: "play.fill")
                    }
                    .controlButton(prominent: true)
                    Button { store.music.play(MusicQueue.shuffled(shown, source: Self.title)) } label: {
                        Label(L10n.text("Shuffle"), systemImage: "shuffle")
                    }
                    .controlButton()
                    Button { store.music.addToUpNext(shown) } label: {
                        Label(L10n.text("Add to Up Next"), systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    .controlButton()
                }
                .disabled(shown.isEmpty)
                // In plain sight rather than in the toolbar: it also clears songs still on their way.
                if !library.items.isEmpty {
                    Button { confirmsDeleteAll = true } label: { Label(L10n.text("Delete Cached Items"), systemImage: "trash").labelStyle(.iconOnly) }
                        .controlButton()
                        .help(L10n.text("Delete Cached Items"))
                }
            }
            .fixedSize()
            .tvFocusSection()
        }
        .padding(.bottom, 20)
        if all.isEmpty {
            EmptyResults(symbol: "arrow.down.circle", title: L10n.text("No Cached Songs"),
                         message: L10n.text("Cache a song, album or playlist from its menu to listen without a connection."))
        } else if shown.isEmpty {
            EmptyResults(symbol: "magnifyingglass", title: L10n.text("No Matching Songs"))
        }
        ForEach(Array(shown.enumerated()), id: \.element.id) { index, track in
            MusicTrackRow(track: track) { store.music.play(MusicQueue(tracks: shown, start: index, source: Self.title)) }
        }
    }

    /// The songs on their way, with Pause All, Retry All and Cancel All.
    @ViewBuilder private var caching: some View {
        let pending = library.pending
        if pending.isEmpty {
            EmptyResults(symbol: "arrow.down.circle", title: L10n.text("No Songs Caching"),
                         message: L10n.text("Cache a song, and it waits here."))
        } else {
            VStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                MusicPendingActions(pending: pending).padding(.bottom, 8).tvFocusSection()
                ForEach(pending) { MusicPendingRow(item: $0) }
            }
        }
    }

    /// Albums and playlists downloaded from their pages; each opens its saved songs.
    @ViewBuilder private var playlists: some View {
        let lists = library.collections.filter { $0.collection.kind == .playlist }
        let albums = library.collections.filter { $0.collection.kind == .album }
        if lists.isEmpty && albums.isEmpty {
            EmptyResults(symbol: "music.note.list", title: L10n.text("No Cached Playlists"),
                         message: L10n.text("Cache an album or playlist from its page, and it waits here."))
        } else {
            shelf(L10n.text("Playlists"), lists)
            shelf(L10n.text("Albums"), albums)
        }
    }

    static var title: String { L10n.text("Cached Songs") }
    #if os(macOS)
    static let tile: CGFloat = 150, tileSpacing: CGFloat = 16
    #elseif os(tvOS)
    static let tile = MusicBrowseMetrics.cover, tileSpacing = MusicBrowseMetrics.tileSpacing
    #else
    static let tile: CGFloat = 132, tileSpacing: CGFloat = 16
    #endif

    /// Albums or playlists downloaded from their pages, as covers in a row; each opens its saved songs.
    @ViewBuilder private func shelf(_ title: String, _ collections: [MusicDownloadedCollection]) -> some View {
        if !collections.isEmpty {
            #if os(tvOS)
            // Watch Now's rail, out to the page's edge as on the Music page.
            WatchNowTVRail(title: title, gutter: Layout.gutter) {
                ForEach(collections) { MusicDownloadedTile(entry: $0, size: Self.tile) }
            }
            .padding(.horizontal, -Layout.gutter)
            .padding(.top, 24)
            #else
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: title)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Self.tileSpacing) {
                        ForEach(collections) { MusicDownloadedTile(entry: $0, size: Self.tile) }
                    }
                }
                .scrollClipDisabled()
            }
            .padding(.top, 24)
            #endif
        }
    }
}

/// An album or playlist downloaded from its page: its saved songs in its order with Play and Shuffle,
/// the songs still on their way, and Remove Download for all of it.
struct MusicDownloadedCollectionView: View {
    let id: String
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsRemove = false
    private var library: MusicDownloadLibrary { .shared }

    var body: some View {
        if let entry = library.collection(id: id) {
            let collection = entry.collection
            let items = library.items(in: entry)
            let tracks = items.filter { $0.status == .completed }.map(\.track)
            let pending = items.filter(\.isPending)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                    #if os(macOS)
                    MusicCollectionHeader(collection: collection, tracks: tracks).padding(.bottom, 28)
                    #else
                    header(collection, tracks).padding(.bottom, 24)
                    #endif
                    if !pending.isEmpty {
                        VStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                            ForEach(pending) { MusicPendingRow(item: $0) }
                        }
                        .padding(.bottom, 12)
                    }
                    #if os(macOS)
                    MusicSongTable(tracks: tracks, numbered: collection.kind == .album) {
                        store.music.play(MusicQueue(tracks: tracks, start: $0, collection: collection))
                    }
                    #else
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        MusicTrackRow(track: track, number: collection.kind == .album ? index + 1 : nil) {
                            store.music.play(MusicQueue(tracks: tracks, start: index, collection: collection))
                        }
                    }
                    #endif
                }
                .glassRowInsets()
                .pageContainer()
            }
            .screenBackdrop()
            .screenTitle(collection.title)
            #if os(macOS)
            .toolbar(removing: .title)
            #endif
            .musicPlayerInset()
            #if os(tvOS)
            .onPlayPauseCommand { store.music.toggle() }
            #elseif os(macOS)
            .toolbar {
                Button { confirmsRemove = true } label: { Image(systemName: "trash") }
                    .help(L10n.text("Remove from Cache")).accessibilityLabel(L10n.text("Remove from Cache"))
            }
            #endif
            .confirmationDialog(collection.title, isPresented: $confirmsRemove, titleVisibility: .visible) {
                Button(L10n.text("Remove from Cache"), role: .destructive) { library.remove(collection: id); dismiss() }
            }
        } else {
            EmptyResults(symbol: "arrow.down.circle", title: L10n.text("No Cached Songs"), fills: true).screenBackdrop()
        }
    }

    private func header(_ collection: MusicCollection, _ tracks: [MusicTrack]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: MusicLayout.gap * 1.4) {
                MusicArtwork(url: collection.artwork, size: MusicLayout.header, symbol: collection.kind == .album ? "square.stack" : "music.note.list", cornerRadius: MusicLayout.coverCorner)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text(collection.kind == .album ? "Album" : "Playlist")).font(.caption.weight(.semibold)).foregroundStyle(Brand.accent)
                    Text(collection.title).font(.title2.weight(.bold)).lineLimit(2)
                    Text([collection.subtitle, L10n.text("%lld songs", tracks.count)].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            HStack(spacing: 10) {
                Group {
                    Button { store.music.play(MusicQueue(tracks: tracks, collection: collection)) } label: {
                        Label(L10n.text("Play"), systemImage: "play.fill")
                    }
                    .controlButton(prominent: true)
                    Button { store.music.play(MusicQueue.shuffled(tracks, collection: collection)) } label: {
                        Label(L10n.text("Shuffle"), systemImage: "shuffle")
                    }
                    .controlButton()
                }
                .disabled(tracks.isEmpty)
                // Next to Play and Shuffle on iPhone and Apple TV: the bar's trash is off in a corner on one and
                // never rendered on the other, so the row the actions live in carries the removal (#295).
                Button(role: .destructive) { confirmsRemove = true } label: {
                    Label(L10n.text("Remove from Cache"), systemImage: "trash")
                }
                .controlButton()
            }
            .fixedSize()
            .tvFocusSection()
        }
    }
}

/// A saved album or playlist as its cover, title and song count; it opens the songs saved from it.
private struct MusicDownloadedTile: View {
    let entry: MusicDownloadedCollection
    let size: CGFloat
    @State private var hovering = false
    @State private var confirmsRemove = false

    var body: some View {
        let collection = entry.collection
        let saved = MusicDownloadLibrary.shared.items(in: entry).filter { $0.status == .completed }.count
        #if os(tvOS)
        RouteLink { MusicDownloadedCollectionView(id: entry.id) } label: {
            WatchNowTVCover(title: collection.title, detail: L10n.text("%lld songs", saved), poster: collection.artwork,
                            square: true, symbol: collection.kind == .album ? "square.stack" : "music.note.list",
                            titleLines: 2)
        }
        .cardButton(.roundedRectangle(radius: MusicLayout.coverCorner))
        .contextMenu { removeButton }
        .confirmationDialog(collection.title, isPresented: $confirmsRemove, titleVisibility: .visible) { confirmButton }
        #else
        let link = RouteLink { MusicDownloadedCollectionView(id: entry.id) } label: {
            VStack(alignment: .leading, spacing: 7) {
                MusicArtwork(url: collection.artwork, size: size, symbol: collection.kind == .album ? "square.stack" : "music.note.list", cornerRadius: MusicLayout.coverCorner)
                    .overlay { RoundedRectangle(cornerRadius: MusicLayout.coverCorner, style: .continuous).fill(.black.opacity(hovering ? 0.12 : 0)) }
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(collection.title).font(Self.titleFont).foregroundStyle(.primary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: Self.titleHeight, alignment: .topLeading)
                    Text(L10n.text("%lld songs", saved)).font(Self.subtitleFont).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(.rect)
        }
        link.buttonStyle(.plain)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.15), value: hovering)
            .contextMenu { removeButton }
            .confirmationDialog(collection.title, isPresented: $confirmsRemove, titleVisibility: .visible) { confirmButton }
        #endif
    }

    /// A long press (a right click) offers removing this list's cache alone, with a confirmation (#291).
    private var removeButton: some View {
        Button(role: .destructive) { confirmsRemove = true } label: { Label(L10n.text("Remove from Cache"), systemImage: "trash") }
    }

    private var confirmButton: some View {
        Button(L10n.text("Remove from Cache"), role: .destructive) { MusicDownloadLibrary.shared.remove(collection: entry.id) }
    }

    #if !os(tvOS)
    private static let titleFont = Font.subheadline.weight(.medium), subtitleFont = Font.caption
    private static let titleHeight: CGFloat = 40
    #endif
}

/// One Pause All (Resume All once paused) for every song on its way, and Cancel All.
private struct MusicPendingActions: View {
    let pending: [MusicDownload]

    var body: some View {
        let library = MusicDownloadLibrary.shared
        let paused = library.isPaused
        HStack(spacing: 8) {
            // Failed songs wait for Retry: with only those left there is nothing to pause.
            if pending.contains(where: { $0.status != .failed }) {
                Button { paused ? library.resumeAll() : library.pauseAll() } label: {
                    Label(L10n.text(paused ? "Resume All" : "Pause All"), systemImage: paused ? "play.fill" : "pause.fill")
                }
            }
            // Busy channels fail a run of songs at once; one press tries them all again.
            if pending.filter({ $0.status == .failed }).count > 1 {
                Button { library.retryFailed() } label: { Label(L10n.text("Retry All"), systemImage: "arrow.clockwise") }
            }
            Button(role: .destructive) { library.remove(pending.map(\.id)) } label: {
                Label(L10n.text("Cancel All"), systemImage: "xmark")
            }
        }
        .labelStyle(.titleAndIcon)
        #if os(tvOS)
        .controlButton()
        #else
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered).buttonBorderShape(.capsule).appControlSize(.small)
        #endif
        .fixedSize()
    }
}

/// A song on its way: how far it got, or why it stopped, with Retry and Cancel. On Apple TV the row
/// is one button that offers them: small buttons beside each other are hard to reach with a remote.
private struct MusicPendingRow: View {
    let item: MusicDownload
    @State private var choosing = false

    var body: some View {
        #if os(tvOS)
        Button { choosing = true } label: { row.contentShape(.rect) }
            .glassRow()
            .confirmationDialog(item.track.title, isPresented: $choosing, titleVisibility: .visible) {
                if item.status == .failed { Button(L10n.text("Retry")) { MusicDownloadLibrary.shared.retry(item.id) } }
                Button(L10n.text("Cancel Caching"), role: .destructive) { MusicDownloadLibrary.shared.remove([item.id]) }
            }
        #else
        row
        #endif
    }

    private var row: some View {
        HStack(spacing: MusicLayout.gap) {
            MusicArtwork(url: item.track.artwork, size: MusicLayout.art)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.track.title).font(.headline).lineLimit(1)
                Text(status).font(.subheadline).monospacedDigit().lineLimit(2)
                    .foregroundStyle(item.status == .failed ? AnyShapeStyle(Brand.rose) : AnyShapeStyle(.secondary))
            }
            Spacer(minLength: 8)
            #if os(tvOS)
            DownloadState(status: item.status, fraction: item.fraction)
            #else
            if item.status == .failed {
                Button { MusicDownloadLibrary.shared.retry(item.id) } label: {
                    Image(systemName: "arrow.clockwise").font(.body.weight(.semibold)).frame(width: 30, height: 30).contentShape(.rect)
                }
                .buttonStyle(.borderless).help(L10n.text("Retry")).accessibilityLabel(L10n.text("Retry"))
            } else {
                DownloadState(status: item.status, fraction: item.fraction)
            }
            Button { MusicDownloadLibrary.shared.remove([item.id]) } label: {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 30, height: 30).contentShape(.rect)
            }
            .buttonStyle(.borderless).help(L10n.text("Cancel Caching")).accessibilityLabel(L10n.text("Cancel Caching"))
            #endif
        }
        .padding(.vertical, 6)
    }

    private var status: String {
        switch item.status {
        case .queued: L10n.text("Waiting")
        case .paused: L10n.text("Paused")
        case .downloading:
            if let expected = item.expected, expected > 0 {
                L10n.text("%@ of %@", DownloadFormat.size(item.received), DownloadFormat.size(expected))
            } else {
                L10n.text("Caching")
            }
        case .finishing: L10n.text("Finishing…")
        case .failed: item.failure ?? L10n.text("Caching failed")
        case .completed: L10n.text("Cached")
        }
    }
}

/// The way to saved songs, at the top of the Music page and on the Downloads page.
struct MusicDownloadsLink: View {
    /// On the Downloads page it sits among cards, so it is one too.
    var card = false

    var body: some View {
        let library = MusicDownloadLibrary.shared
        RouteLink { MusicDownloadsView() } label: {
            HStack(spacing: MusicLayout.gap) {
                #if os(iOS)
                SectionGlyph(section: .downloads, size: MusicLayout.art)
                #else
                Image(systemName: AppSection.downloads.icon)
                    .font(.system(size: MusicLayout.art * 0.46, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: MusicLayout.art, height: MusicLayout.art)
                    .background(Brand.cyan.gradient, in: RoundedRectangle(cornerRadius: MusicLayout.art * 0.3, style: .continuous))
                    .accessibilityHidden(true)
                #endif
                VStack(alignment: .leading, spacing: 3) {
                    Text(MusicDownloadsView.title).font(.headline).lineLimit(1).foregroundStyle(.primary)
                    Text(details(library)).font(.subheadline).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, card ? 12 : 6)
            .padding(.horizontal, card ? 14 : 0)
            .background { if card { Color.clear.contentPanel(cornerRadius: 18) } }
            .contentShape(Rectangle())
        }
        .glassRow()
    }

    private func details(_ library: MusicDownloadLibrary) -> String {
        var parts = [L10n.text("%lld songs", library.completed.count)]
        // Failed songs wait for Retry on the page; only those on their way count here.
        let running = library.pending.filter { $0.status != .failed }.count
        if running > 0 { parts.append(L10n.text("%lld caching", running)) }
        if library.size > 0 { parts.append(DownloadFormat.size(library.size)) }
        return parts.joined(separator: " · ")
    }
}

/// Download, or Remove Download once every song is saved or on its way, for songs' menus.
struct MusicDownloadMenuItems: View {
    let tracks: [MusicTrack]

    var body: some View {
        let library = MusicDownloadLibrary.shared
        let saved = tracks.compactMap { library.item(for: $0) }
        if tracks.contains(where: { $0.source != nil }) {
            // A source's episode (#289) downloads from its video page.
            EmptyView()
        } else if !tracks.isEmpty, saved.count == tracks.count {
            Button(role: .destructive) { library.remove(saved.map(\.id)) } label: {
                Label(L10n.text(saved.allSatisfy { $0.status == .completed } ? "Remove from Cache" : "Cancel Caching"), systemImage: "trash")
            }
        } else {
            Button { library.download(tracks) } label: { Label(L10n.text("Cache"), systemImage: "arrow.down.circle") }
        }
    }
}

/// Downloads an album's or playlist's songs; a check once they are all saved.
struct MusicDownloadButton: View {
    let tracks: [MusicTrack]
    /// The album or playlist they belong to, kept with them for Downloaded Songs.
    var collection: MusicCollection?
    /// The Mac header's buttons have a fixed size.
    var side: CGFloat?

    var body: some View {
        let library = MusicDownloadLibrary.shared
        let items = tracks.compactMap { library.item(for: $0) }
        // Songs saved one by one before still leave the button on until the album or playlist is kept too.
        let kept = collection.map { library.collection(id: $0.id) != nil } ?? true
        let queued = kept && !tracks.isEmpty && items.count == tracks.count && !items.contains { $0.status == .failed }
        let done = queued && items.allSatisfy { $0.status == .completed }
        let label = L10n.text(done ? "Cached" : queued ? "Caching" : "Cache")
        Button { library.download(tracks, from: collection) } label: {
            Label(label, systemImage: done ? "checkmark.circle" : queued ? "arrow.down.circle.dotted" : "arrow.down.circle")
                #if !os(tvOS)
                .labelStyle(.iconOnly)
                #endif
                .frame(width: side, height: side)
        }
        .disabled(tracks.isEmpty || queued)
        .help(label).accessibilityLabel(label)
    }
}

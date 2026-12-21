import SwiftUI
import TVCore

// The listener's own playlists (#1568). A song's menu adds it to one, or to a new one; My Playlists on the Music
// page lists them. Names are asked for on these pages only, so no song row carries an alert.

/// "Add to Playlist" in a song's menu: New Playlist, which makes one holding the songs, then the playlists.
struct MusicPlaylistMenu: View {
    @Environment(Store.self) private var store
    let tracks: [MusicTrack]

    var body: some View {
        Menu {
            Button { store.playlists.create(name: "", fallback: L10n.text("Untitled Playlist"), tracks: tracks) } label: {
                Label(L10n.text("New Playlist"), systemImage: "plus")
            }
            ForEach(store.playlists.playlists) { playlist in
                Button { store.playlists.add(tracks, to: playlist.id) } label: { Label(playlist.name, systemImage: "music.note.list") }
            }
        } label: {
            Label(L10n.text("Add to Playlist"), systemImage: "text.badge.plus")
        }
    }
}

extension View {
    /// Asks for a playlist's name: `confirm` is the button that takes it (Create or Rename).
    func musicPlaylistNamePrompt(_ title: String, isPresented: Binding<Bool>, name: Binding<String>, confirm: String, action: @escaping () -> Void) -> some View {
        alert(title, isPresented: isPresented) {
            TextField(L10n.text("Playlist Name"), text: name)
            Button(confirm, action: action)
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
    }
}

/// The way to the listener's playlists, under the liked songs and albums on the Music page.
struct MusicPlaylistsLink: View {
    let count: Int

    var body: some View {
        RouteLink { MusicPlaylistsView() } label: {
            HStack(spacing: MusicLayout.gap) {
                Image(systemName: "music.note.list")
                    .font(.system(size: MusicLayout.art * 0.42, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: MusicLayout.art, height: MusicLayout.art)
                    .background(Brand.accent.gradient, in: RoundedRectangle(cornerRadius: MusicLayout.art * 0.3, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(MusicPlaylistsView.title).font(.headline).lineLimit(1).foregroundStyle(.primary)
                    Text(L10n.text("%lld playlists", count)).font(.subheadline).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .glassRow()
        .accessibilityIdentifier("music.playlists")
    }
}

/// The listener's playlists, newest first. Rename or delete one from its menu, or on its page.
struct MusicPlaylistsView: View {
    @Environment(Store.self) private var store
    @State private var creating = false
    @State private var renaming: MusicPlaylist?
    @State private var name = ""
    #if DEBUG
    /// `-qaOpenPlaylist 1` opens the long synthetic playlist, not necessarily the first local row.
    @State private var qaOpenFirst = UserDefaults.standard.bool(forKey: "qaOpenPlaylist")
    #endif

    static var title: String { L10n.text("My Playlists") }

    var body: some View {
        let playlists = store.playlists.playlists
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                #if os(tvOS)
                MusicNowPlayingButton()
                #endif
                VStack(alignment: .leading, spacing: 14) {
                    #if os(macOS)
                    Text(Self.title).font(.largeTitle.weight(.bold))
                    #endif
                    Button { name = ""; creating = true } label: { Label(L10n.text("New Playlist"), systemImage: "plus") }
                        .controlButton()
                        .tvFocusSection()
                }
                .padding(.bottom, 20)
                if playlists.isEmpty {
                    EmptyResults(symbol: "music.note.list", title: L10n.text("No Playlists"),
                                 message: L10n.text("Make a playlist here, or from a song's menu with Add to Playlist."))
                }
                // The Music home's square covers (user 12-12): six a row on the TV, three on a phone.
                MusicSquareCoverGrid(items: playlists) { playlist, side in
                    MusicMyPlaylistTile(playlist: playlist, side: side,
                                      canMoveUp: playlist.id != playlists.first?.id,
                                      canMoveDown: playlist.id != playlists.last?.id,
                                      rename: { name = playlist.name; renaming = playlist })
                }
                #if os(tvOS)
                .tvFocusSection()
                #endif
            }
            .glassRowInsets()
            .pageContainer()
        }
        .screenBackdrop()
        .screenTitle(Self.title)
        #if os(macOS)
        .toolbar(removing: .title)
        #endif
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
        #if DEBUG
        .navigationDestination(isPresented: $qaOpenFirst) {
            #if os(macOS)
            MusicPlaylistView(id: store.playlists.playlists.first { $0.source?.collectionID == "qa-imported" }?.id ?? "").musicBar()
            #else
            MusicPlaylistView(id: store.playlists.playlists.first { $0.source?.collectionID == "qa-imported" }?.id ?? "")
            #endif
        }
        #endif
        .musicPlaylistNamePrompt(L10n.text("New Playlist"), isPresented: $creating, name: $name, confirm: L10n.text("Create")) {
            store.playlists.create(name: name, fallback: L10n.text("Untitled Playlist"))
        }
        .musicPlaylistNamePrompt(L10n.text("Rename"), isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } },
                                 name: $name, confirm: L10n.text("Rename")) {
            if let renaming { store.playlists.rename(renaming.id, to: name) }
        }
    }
}

/// One of the listener's playlists as a square cover, as on the Music home (user 12-12). The menu keeps
/// the row's operations: Play, Rename, Move Up and Down, Delete.
private struct MusicMyPlaylistTile: View {
    @Environment(Store.self) private var store
    let playlist: MusicPlaylist
    let side: CGFloat
    let canMoveUp: Bool
    let canMoveDown: Bool
    /// Renaming is the page's alert: this hands it the playlist and its current name.
    let rename: () -> Void

    var body: some View {
        #if os(tvOS)
        RouteLink { MusicPlaylistView(id: playlist.id) } label: {
            WatchNowTVCover(title: playlist.name, detail: L10n.text("%lld songs", playlist.tracks.count),
                            poster: playlist.tracks.first?.artwork, square: true, side: side, symbol: "music.note.list",
                            titleLines: 2)
        }
        .cardButton(.roundedRectangle(radius: MusicLayout.coverCorner))
        .accessibilityIdentifier("music.myPlaylist.cover." + (playlist.source?.collectionID ?? playlist.id))
        .contextMenu { menu }
        #else
        RouteLink { MusicPlaylistView(id: playlist.id) } label: {
            VStack(alignment: .leading, spacing: 7) {
                MusicArtwork(url: playlist.tracks.first?.artwork, size: side, symbol: "music.note.list", cornerRadius: MusicLayout.coverCorner)
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name).font(Self.titleFont).foregroundStyle(.primary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: Self.titleHeight, alignment: .topLeading)
                    Text(L10n.text("%lld songs", playlist.tracks.count)).font(Self.subtitleFont).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: side, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("music.myPlaylist.cover." + (playlist.source?.collectionID ?? playlist.id))
        .contextMenu { menu }
        #endif
    }

    @ViewBuilder private var menu: some View {
        Button { store.music.play(MusicQueue(tracks: playlist.tracks, start: 0, source: playlist.name)) } label: {
            Label(L10n.text("Play"), systemImage: "play.fill")
        }
        .disabled(playlist.tracks.isEmpty)
        Button(action: rename) { Label(L10n.text("Rename"), systemImage: "pencil") }
        Divider()
        Button { store.playlists.moveUp(playlist.id) } label: { Label(L10n.text("Move Up"), systemImage: "arrow.up") }
            .disabled(!canMoveUp)
        Button { store.playlists.moveDown(playlist.id) } label: { Label(L10n.text("Move Down"), systemImage: "arrow.down") }
            .disabled(!canMoveDown)
        Divider()
        Button(role: .destructive) { store.playlists.delete(playlist.id) } label: { Label(L10n.text("Delete Playlist"), systemImage: "trash") }
    }

    #if os(iOS)
    private static let titleFont = Font.subheadline.weight(.medium), subtitleFont = Font.caption
    private static let titleHeight: CGFloat = 40
    #elseif os(macOS)
    private static let titleFont = Font.system(size: 12, weight: .medium), subtitleFont = Font.system(size: 11)
    private static let titleHeight: CGFloat = 30
    #endif
}

/// One playlist: its songs in the order they were added, played as one list. A song leaves from its menu.
struct MusicPlaylistView: View {
    let id: String
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var deleting = false
    @State private var name = ""
    /// An imported playlist pulls its source's new songs when it opens.
    @State private var refreshing = false
    @State private var refreshFailed = false
    #if os(tvOS)
    @Namespace private var rows
    @Environment(\.resetFocus) private var resetFocus
    #endif

    var body: some View {
        let playlist = store.playlists.playlist(id)
        let tracks = playlist?.tracks ?? []
        let title = playlist?.name ?? ""
        let playing = store.music.track.flatMap { current in tracks.firstIndex { $0.id == current.id } }
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MusicLayout.rowSpacing) {
                header(tracks, title: title, playing: playing) {
                    guard let playing else { return }
                    withAnimation { proxy.scrollTo(tracks[playing].id, anchor: .center) }
                    #if os(tvOS)
                    // The list moves first, then focus follows to the row that is playing.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { resetFocus(in: rows) }
                    #endif
                }.padding(.bottom, 20)
                if refreshFailed {
                    Text(L10n.text("Couldn't refresh the playlist. Its saved songs stay."))
                        .font(.subheadline).foregroundStyle(.secondary).padding(.bottom, 20)
                }
                if tracks.isEmpty {
                    if refreshing {
                        ProgressView().controlSize(.large).frame(maxWidth: .infinity).padding(.vertical, 40)
                    } else {
                        EmptyResults(symbol: "music.note.list", title: L10n.text("No Songs Yet"),
                                     message: L10n.text("Add a song from its menu with Add to Playlist."))
                    }
                }
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    let row = MusicTrackRow(track: track, removeFromPlaylist: { store.playlists.remove(track, from: id) }) {
                        store.music.play(MusicQueue(tracks: tracks, start: index, source: title))
                    }
                    #if os(tvOS)
                    row.prefersDefaultFocus(index == playing, in: rows)
                    #else
                    row
                    #endif
                }
            }
            #if os(tvOS)
            .focusScope(rows)
            #endif
            .glassRowInsets()
            .pageContainer()
        }
        }
        .screenBackdrop()
        .screenTitle(title)
        #if os(macOS)
        .toolbar(removing: .title)
        #endif
        .musicPlayerInset()
        #if os(tvOS)
        .onPlayPauseCommand { store.music.toggle() }
        #endif
        .task(id: playlist?.source?.id) {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "qaMusicCovers"), playlist?.source?.collectionID == "qa-imported" { return }
            #endif
            guard playlist?.source != nil, !refreshing else { return }
            refreshing = true
            refreshFailed = false
            defer { refreshing = false }
            do { _ = try await store.playlists.refresh(id, fetch: store.collectionTracks) }
            catch { refreshFailed = true }
        }
        .musicPlaylistNamePrompt(L10n.text("Rename"), isPresented: $renaming, name: $name, confirm: L10n.text("Rename")) {
            store.playlists.rename(id, to: name)
        }
        .confirmationDialog(L10n.text("Delete the playlist “%@”?", title), isPresented: $deleting, titleVisibility: .visible) {
            Button(L10n.text("Delete Playlist"), role: .destructive) {
                store.playlists.delete(id)
                dismiss()
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
    }

    private func header(_ tracks: [MusicTrack], title: String, playing: Int?, locate: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(tvOS)
            MusicNowPlayingButton()
            #endif
            #if os(macOS)
            Text(title).font(.largeTitle.weight(.bold))
            #endif
            Text(L10n.text("%lld songs", tracks.count))
                .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Group {
                    Button { store.music.play(MusicQueue(tracks: tracks, start: 0, source: title)) } label: {
                        Label(L10n.text("Play"), systemImage: "play.fill")
                    }
                    .controlButton(prominent: true)
                    Button { store.music.play(MusicQueue.shuffled(tracks, source: title)) } label: {
                        Label(L10n.text("Shuffle"), systemImage: "shuffle")
                    }
                    .controlButton()
                }
                .disabled(tracks.isEmpty)
                // Scrolls to the song that is playing, when this list has it; greyed out when it does not.
                Button(action: locate) {
                    Label(L10n.text("Show Playing Song"), systemImage: "scope").labelStyle(.iconOnly)
                }
                .controlButton()
                .disabled(playing == nil)
                .accessibilityIdentifier("playlist.locate")
                Menu {
                    Button { store.music.addToUpNext(tracks) } label: {
                        Label(L10n.text("Add to Up Next"), systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    .disabled(tracks.isEmpty)
                    Button { name = title; renaming = true } label: { Label(L10n.text("Rename"), systemImage: "pencil") }
                    Divider()
                    Button(role: .destructive) { deleting = true } label: { Label(L10n.text("Delete Playlist"), systemImage: "trash") }
                } label: {
                    Label(L10n.text("More"), systemImage: "ellipsis").labelStyle(.iconOnly)
                }
                .controlButton()
            }
            .fixedSize()
            .tvFocusSection()
        }
    }
}

extension Store {
    /// The current songs of an imported playlist's source, from the catalog it came from.
    func collectionTracks(_ collection: MusicCollection) async throws -> [MusicTrack] {
        switch collection.platform {
        case .netease: return try await NeteaseMusicCatalog().tracks(of: collection)
        case .qq: return try await QQMusicCatalog().tracks(of: collection)
        default: throw MusicProviderError.noMatch
        }
    }
}

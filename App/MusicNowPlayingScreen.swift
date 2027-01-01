#if os(iOS)
import AVKit
import MediaPlayer
import SwiftUI
import TVCore

/// Now Playing, laid out as Music lays it out: the cover large on a backdrop tinted by it, the
/// title, a thin scrubber, the transport, the system volume, then Lyrics, AirPlay and Up Next.
/// Lyrics and Up Next take the cover's place, which shrinks into the corner beside the title.
/// The cover is one view over the page that moves between the two places, as in Music (#857):
/// two copies cross-faded instead, so the cover went see-through in flight.
struct MusicNowPlayingScreen: View {
    enum Panel: Hashable { case lyrics, queue }
    @Environment(Store.self) private var store
    @State private var panel: Panel?
    @State private var tint = Color(white: 0.24)
    @State private var showsChannels = false
    @State private var showsSongInfo = false
    @State private var showsSkip = false
    @State private var mvPlayback: MusicMVPlayback?
    /// The artist or album page a tap on the artist name, or the menu's album, opens over this screen.
    @State private var page: MusicPagePick?
    @Namespace private var cover

    var body: some View {
        let music = store.music
        VStack(spacing: 0) {
            if let panel {
                header(music, compact: true)
                Group {
                    switch panel {
                    case .lyrics: MusicNowPlayingLyrics()
                    case .queue: MusicUpNext()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            } else {
                Spacer(minLength: 12)
                Color.clear.aspectRatio(1, contentMode: .fit)
                    .matchedGeometryEffect(id: "cover", in: cover)
                Spacer(minLength: 12)
                header(music, compact: false)
            }
            MusicScrubber().padding(.top, 16)
            quality(music)
            transport(music)
            MusicVolumeSlider().padding(.top, 4)
            bottomBar(music)
        }
        .overlay { artwork(music) }
        .padding(.horizontal, 28).padding(.top, 30).padding(.bottom, 6)
        .foregroundStyle(.white)
        .tint(.white)
        .overlay(alignment: .top) { if Self.coversScreen { grabber } }
        .background { backdrop.ignoresSafeArea() }
        .environment(\.colorScheme, .dark)
        // Full screen, the status bar is over this backdrop, so it is drawn light.
        .preferredColorScheme(Self.coversScreen ? .dark : nil)
        .presentationDragIndicator(.visible)
        .presentationBackground { backdrop }
        .task(id: music.track?.artwork) {
            guard let url = music.track?.artwork, let color = await PosterPalette.average(url) else { return }
            withAnimation(.easeInOut(duration: 0.6)) { tint = color }
            // The next song's cover, decoded ahead, is there the moment the song changes.
            if let queue = music.queue, queue.hasNext, let next = queue.tracks[queue.index + 1].artwork, next != url {
                _ = await PosterPalette.image(next)
            }
        }
        // Closed through what presents it, not `dismiss`: on iOS 17 the sheet's dismiss action came back changed on
        // every update, so this page was read again without end, frozen with its memory climbing until the system
        // stopped the app (#1813, #1215).
        .onChange(of: music.track == nil) { _, gone in if gone { music.presentsPlayer = false } }
        #if DEBUG
        .onAppear {
            switch UserDefaults.standard.string(forKey: "qaNowPlaying") {
            case "lyrics": panel = .lyrics
            case "queue": panel = .queue
            default: break
            }
        }
        #endif
        .sheet(isPresented: $showsChannels) { MusicChannelsView() }
        .fullScreenCover(item: $mvPlayback) { MusicMVCover(playback: $0) }
        .sheet(isPresented: $showsSongInfo) { MusicSongInfoView() }
        .sheet(item: $page) { MusicPageSheet(pick: $0).preferredColorScheme(.dark) }
        .sheet(isPresented: $showsSkip) { EpisodeSkipSettingsView(session: music, book: true).preferredColorScheme(.dark) }
    }

    private var backdrop: some View {
        LinearGradient(colors: [tint.blend(with: .black, by: 0.2), tint.blend(with: .black, by: 0.62)], startPoint: .top, endPoint: .bottom)
    }

    /// An iPhone on iOS 26 and later shows Now Playing over the whole screen, as Music does (`musicNowPlaying`).
    /// As a sheet there, the page behind showed around its corners: a light edge at the bottom ones (#797), and light
    /// wedges beside the top ones in the light appearance (#1153).
    static let coversScreen: Bool = {
        if #available(iOS 26, *) { UIDevice.current.userInterfaceIdiom == .phone } else { false }
    }()
    static let zoomSource = "music.nowPlaying"

    /// The sheet's drag indicator, drawn where the full-screen form has none: a swipe down still closes it.
    private var grabber: some View {
        Capsule().fill(.white.opacity(0.35)).frame(width: 36, height: 5).padding(.top, 8).accessibilityHidden(true)
    }

    /// The cover, drawn once over the page at the place laid out for it: large above the title, or small beside it
    /// while a panel is open. It stays opaque and keeps its image while it moves between them.
    private func artwork(_ music: MusicPlaybackSession) -> some View {
        let large = panel == nil
        return MusicArtwork(url: music.track?.artwork, cornerRadius: large ? 12 : 8, fades: true)
            .shadow(color: .black.opacity(large ? 0.35 : 0.3), radius: large ? 24 : 10, y: large ? 14 : 5)
            // As in Music, the large cover steps back while paused.
            .scaleEffect(!large || music.isPlaying || music.busy ? 1 : 0.84)
            .animation(.spring(response: 0.5, dampingFraction: 0.72), value: music.isPlaying)
            .matchedGeometryEffect(id: "cover", in: cover, isSource: false)
            .allowsHitTesting(false)
    }

    /// Title, artist and the menu; beside the small cover's place when a panel is open.
    private func header(_ music: MusicPlaybackSession, compact: Bool) -> some View {
        HStack(spacing: 14) {
            if compact {
                Color.clear.frame(width: 64, height: 64)
                    .matchedGeometryEffect(id: "cover", in: cover)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(music.track?.title ?? "").font(compact ? .headline : .title3.weight(.bold)).lineLimit(1)
                artistName(music.track, compact: compact)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The heart, cache and playlist beside the menu, one tap away; the menu keeps the rest.
            if let track = music.track {
                MusicNowPlayingHeart(track: track)
                MusicNowPlayingCache(track: track)
                MusicNowPlayingPlaylist(track: track)
            }
            Menu {
                if let track = music.track {
                    // The song's artist and album, each opening its page (the artist's songs and albums; the album's songs).
                    // One artist: a plain item. Several: one line with the first name that opens a submenu of them all,
                    // so six singers do not stretch the menu six lines (T489).
                    let artists = track.artists.filter { !$0.isEmpty }
                    if artists.count > 1, let first = artists.first {
                        Menu {
                            ForEach(artists, id: \.self) { artist in
                                Button { page = .artist(artist) } label: { Label(artist, systemImage: "music.mic") }
                            }
                        } label: { Label(first, systemImage: "music.mic") }
                    } else if let artist = artists.first {
                        Button { page = .artist(artist) } label: { Label(artist, systemImage: "music.mic") }
                    }
                    if let album = track.album, !album.isEmpty {
                        Button { page = .album(title: album, artist: track.artists.first) } label: { Label(album, systemImage: "square.stack") }
                    }
                    Divider()
                }
                if music.sourceStream != nil {
                    Button { music.openInVideoPlayer() } label: { Label(L10n.text("Open in Video Player"), systemImage: "play.rectangle") }
                } else {
                    Button { showsChannels = true } label: { Label(L10n.text("Channels"), systemImage: "antenna.radiowaves.left.and.right") }
                }
                // A book's intro and outro, for all its chapters (#1486); never a song's.
                if music.canSkip { SkipTimesMenuButton(session: music) { showsSkip = true } }
                SleepTimerMenu(item: music.sleepItem)
                // The song's audio specs and where it plays from, at the bottom of the menu as Yingxia shows it (T473).
                if music.track != nil {
                    Button { showsSongInfo = true } label: { Label(L10n.text("Song Info"), systemImage: "info.circle") }
                }
                Button(role: .destructive) { music.stop() } label: { Label(L10n.text("Stop"), systemImage: "xmark") }
            } label: {
                Image(systemName: "ellipsis").font(.body.weight(.bold))
                    .frame(width: 32, height: 32).background(.white.opacity(0.16), in: Circle())
            }
            .accessibilityLabel(L10n.text("More"))
        }
        .padding(.bottom, compact ? 14 : 0)
    }

    /// The artist under the title; a tap opens the artist's page, or a choice of them when several sing it.
    @ViewBuilder private func artistName(_ track: MusicTrack?, compact: Bool) -> some View {
        let artists = (track?.artists ?? []).filter { !$0.isEmpty }
        let label = Text(track?.artistLine ?? "").font(compact ? .subheadline : .title3).foregroundStyle(.secondary).lineLimit(1)
        if artists.count == 1, let artist = artists.first {
            Button { page = .artist(artist) } label: { label }.buttonStyle(.plain)
        } else if artists.count > 1 {
            Menu {
                ForEach(artists, id: \.self) { artist in Button(artist) { page = .artist(artist) } }
            } label: { label }
        } else {
            label
        }
    }

    /// What is actually playing, one line, the same height in every state; tapping lists channels.
    private func quality(_ music: MusicPlaybackSession) -> some View {
        HStack(spacing: 8) {
            qualityButton(music)
            SleepTimerBadge(item: music.sleepItem)
        }
        .animation(.smooth, value: SleepTimer.shared.isOn)
        .frame(height: 26)
        .padding(.top, 2)
    }

    private func qualityButton(_ music: MusicPlaybackSession) -> some View {
        Button { showsChannels = true } label: {
            Group {
                if let failure = music.failure {
                    Text(failure).foregroundStyle(Brand.amber)
                } else if music.phase == .resolving {
                    Text(L10n.text("Finding the best channel…"))
                } else if let selection = music.selection {
                    let format = selection.probe.format.codec == .unknown ? L10n.text("Quality to be confirmed") : selection.probe.format.label
                    Text(selection.degraded ? format + " · " + L10n.text("Lossy quality") : format)
                } else {
                    Text(" ")
                }
            }
            .font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.white.opacity(music.selection == nil ? 0 : 0.1), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func transport(_ music: MusicPlaybackSession) -> some View {
        HStack {
            Spacer()
            control("backward.fill", size: 30, label: "Previous") { music.previous() }
            Spacer()
            Group {
                if music.failure != nil {
                    control("arrow.clockwise", size: 36, label: "Retry") { music.retry() }
                } else if music.busy && !music.isPlaying {
                    ProgressView().appControlSize(.large).frame(width: 72, height: 72)
                } else {
                    control(music.isPlaying ? "pause.fill" : "play.fill", size: 44, label: music.isPlaying ? "Pause" : "Play") { music.toggle() }
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            Spacer()
            control("forward.fill", size: 30, label: "Next") { music.next() }.disabled(!music.canAdvance)
            Spacer()
        }
        .frame(height: 84)
    }

    private func control(_ symbol: String, size: CGFloat, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size)).frame(width: 72, height: 72).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text(label))
    }

    private func bottomBar(_ music: MusicPlaybackSession) -> some View {
        HStack {
            Spacer()
            toggle(.lyrics, symbol: "quote.bubble", label: "Lyrics")
            Spacer()
            playMode(music)
            Spacer()
            // Only for a song whose music video was found.
            if music.mv != nil {
                Button { Task { mvPlayback = await MusicMVPlayback.start(music) } } label: {
                    Image(systemName: "play.tv").font(.body.weight(.semibold)).foregroundStyle(.secondary).frame(width: 40, height: 40)
                }
                .buttonStyle(.plain).accessibilityLabel(L10n.text("Music Video"))
                Spacer()
            }
            MusicRoutePicker().frame(width: 40, height: 40)
            Spacer()
            toggle(.queue, symbol: "list.bullet", label: "Up Next")
            Spacer()
        }
        .frame(height: 50)
    }

    /// The play-mode button right after Lyrics (#296): one tap cycles Repeat One, Repeat All and
    /// Shuffle, drawn like the panel toggles and lit in every mode but Repeat Off.
    private func playMode(_ music: MusicPlaybackSession) -> some View {
        let mode = music.playMode
        return Button { music.cyclePlayMode() } label: {
            Image(systemName: mode.symbol).font(.body.weight(.semibold))
                .foregroundStyle(mode.on ? AnyShapeStyle(tint.blend(with: .black, by: 0.4)) : AnyShapeStyle(.secondary))
                .frame(width: 40, height: 40)
                .background(mode.on ? Color.white.opacity(0.9) : .clear, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.label)
        .accessibilityAddTraits(mode.on ? .isSelected : [])
    }

    private func toggle(_ target: Panel, symbol: String, label: String) -> some View {
        let on = panel == target
        return Button {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) { panel = on ? nil : target }
        } label: {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .foregroundStyle(on ? AnyShapeStyle(tint.blend(with: .black, by: 0.4)) : AnyShapeStyle(.secondary))
                .frame(width: 40, height: 40)
                .background(on ? Color.white.opacity(0.9) : .clear, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text(label))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The device volume, drawn like the scrubber: a thin bar between a quiet and a loud speaker that
/// thickens while dragged and follows the volume buttons. The system's own slider draws nothing in
/// the Simulator and looks unlike the rest; a hidden copy of it carries the changes, as players
/// do, and while it is on screen the system's volume overlay stays away.
struct MusicVolumeSlider: View {
    @State private var level = Double(AVAudioSession.sharedInstance().outputVolume)
    @State private var dragging = false
    @State private var system = SystemSlider()

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule().fill(.white.opacity(dragging ? 1 : 0.78)).frame(width: max(0, proxy.size.width * level))
                }
                .frame(height: dragging ? 12 : 7)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        dragging = true
                        level = min(1, max(0, value.location.x / proxy.size.width))
                        system.set(level)
                    }
                    .onEnded { _ in dragging = false })
                .animation(.easeOut(duration: 0.15), value: dragging)
            }
            .frame(height: 22)
            Image(systemName: "speaker.wave.3.fill")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(height: 40)
        .background { HiddenVolumeView(system: system).frame(width: 1, height: 1).opacity(0.01) }
        .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume)) { volume in
            if !dragging { withAnimation(.easeOut(duration: 0.15)) { level = Double(volume) } }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("Volume"))
        .accessibilityValue(Text(level, format: .percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            level = min(1, max(0, level + (direction == .increment ? 0.0625 : -0.0625)))
            system.set(level)
        }
    }

    /// The system slider inside the hidden volume view, once it exists.
    @MainActor final class SystemSlider {
        weak var slider: UISlider? {
            didSet { if let pending { apply(pending); self.pending = nil } }
        }
        /// R104: a value asked for before MPVolumeView has built its slider (it only mounts around a
        /// volume slide, and its slider appears on layout, not at creation) is kept and applied the
        /// moment the slider is found, instead of being silently dropped so the volume never moved.
        private var pending: Double?
        func set(_ value: Double) {
            if slider == nil { pending = value } else { apply(value) }
        }
        private func apply(_ value: Double) {
            slider?.setValue(Float(value), animated: false); slider?.sendActions(for: .valueChanged)
        }
        /// Find the slider wherever MPVolumeView put it, after forcing the layout that creates it.
        func capture(from view: MPVolumeView) {
            guard slider == nil else { return }
            view.layoutIfNeeded()
            func find(_ view: UIView) -> UISlider? {
                if let slider = view as? UISlider { return slider }
                for sub in view.subviews { if let found = find(sub) { return found } }
                return nil
            }
            slider = find(view)
        }
    }

    /// Also carries the player's slides up and down for the volume.
    struct HiddenVolumeView: UIViewRepresentable {
        let system: SystemSlider
        func makeUIView(context: Context) -> MPVolumeView {
            let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            system.capture(from: view)
            return view
        }
        func updateUIView(_ view: MPVolumeView, context: Context) {
            system.capture(from: view)
        }
    }
}

/// The system's AirPlay button.
struct MusicRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor.white.withAlphaComponent(0.6)
        view.activeTintColor = .white
        view.prioritizesVideoDevices = false
        return view
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

extension EnvironmentValues {
    /// Where Now Playing zooms out of and back into on an iPhone: the mini player (`musicNowPlaying`).
    @Entry var nowPlayingZoom: Namespace.ID? = nil
}

extension View {
    /// Now Playing over the app. An iPhone on iOS 26 and later shows it full screen, as Music does: it zooms out of the
    /// mini player and a swipe down puts it back. Elsewhere it is a sheet, which swiping down closes too.
    @ViewBuilder func musicNowPlaying(isPresented: Binding<Bool>, zoom: Namespace.ID) -> some View {
        if #available(iOS 26, *), MusicNowPlayingScreen.coversScreen {
            fullScreenCover(isPresented: isPresented) {
                MusicNowPlayingScreen().navigationTransition(.zoom(sourceID: MusicNowPlayingScreen.zoomSource, in: zoom))
            }
            .environment(\.nowPlayingZoom, zoom)
        } else {
            sheet(isPresented: isPresented) { MusicNowPlayingScreen() }
        }
    }
}

/// The heart beside the menu, so one tap saves the song.
private struct MusicNowPlayingHeart: View {
    @Environment(Store.self) private var store
    let track: MusicTrack
    var body: some View {
        let item = FavoriteItem.music(track)
        let on = store.favorites.contains(item)
        Button { store.favorites.toggle(item) } label: {
            Image(systemName: on ? "heart.fill" : "heart")
                .font(.body.weight(.bold))
                .foregroundStyle(on ? Brand.rose : .primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 32, height: 32).background(.white.opacity(0.16), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? L10n.text("Remove %@ from favorites", track.title) : L10n.text("Add %@ to favorites", track.title))
    }
}

/// The cache button beside the heart: one tap saves the song for listening without a connection,
/// and a saved song's tap removes it, as the menu's item did.
private struct MusicNowPlayingCache: View {
    let track: MusicTrack
    var body: some View {
        let library = MusicDownloadLibrary.shared
        let item = library.item(for: track)
        let done = item?.status == .completed
        // A source's episode (#289) downloads from its video page.
        if track.source == nil {
            Button {
                if let item { library.remove([item.id]) } else { library.download([track]) }
            } label: {
                Image(systemName: done ? "checkmark.circle.fill" : item != nil ? "arrow.down.circle.dotted" : "arrow.down.circle")
                    .font(.body.weight(.bold))
                    .foregroundStyle(done ? Brand.accent : .primary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 32, height: 32).background(.white.opacity(0.16), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text(done ? "Remove from Cache" : item != nil ? "Cancel Caching" : "Cache"))
        }
    }
}

/// The playlist button beside the cache: one tap lists the playlists, New Playlist first.
private struct MusicNowPlayingPlaylist: View {
    @Environment(Store.self) private var store
    let track: MusicTrack
    var body: some View {
        Menu {
            Button { store.playlists.create(name: "", fallback: L10n.text("Untitled Playlist"), tracks: [track]) } label: {
                Label(L10n.text("New Playlist"), systemImage: "plus")
            }
            ForEach(store.playlists.playlists) { playlist in
                Button { store.playlists.add([track], to: playlist.id) } label: { Label(playlist.name, systemImage: "music.note.list") }
            }
        } label: {
            Image(systemName: "text.badge.plus")
                .font(.body.weight(.bold))
                .frame(width: 32, height: 32).background(.white.opacity(0.16), in: Circle())
        }
        .accessibilityLabel(L10n.text("Add to Playlist"))
    }
}

/// Marks the mini player as the place Now Playing zooms from, where it is shown full screen.
struct NowPlayingZoomSource: ViewModifier {
    @Environment(\.nowPlayingZoom) private var zoom
    func body(content: Content) -> some View {
        if #available(iOS 18, *), let zoom {
            content.matchedTransitionSource(id: MusicNowPlayingScreen.zoomSource, in: zoom)
        } else {
            content
        }
    }
}
#endif

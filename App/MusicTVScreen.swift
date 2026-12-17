import AVKit
import SwiftUI
import TVCore

#if os(tvOS)
/// Now Playing on Apple TV through AVKit's own player, as the video player does: the remote
/// behaves as everywhere on Apple TV (click left or right for 10 seconds, swipe to scrub, hold to
/// fast-forward, Play/Pause), and the transport bar carries previous and next, lyrics, channels,
/// the queue and lyric timing. The song itself, its cover and its lyrics, fill the content overlay.
struct MusicPlayerScreen: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// Lyrics show by themselves when the song has them; the transport bar turns them off.
    @State private var showsLyrics = true
    /// The artist or album page the transport bar's menu opens over the player.
    @State private var page: MusicPagePick?
    /// The queue panel on the left, opened by Left while the bar is hidden.
    @State private var queueOpen = false
    @State private var mvPlayback: MusicMVPlayback?

    var body: some View {
        let music = store.music
        // Read here so the transport bar is rebuilt whenever what it lists changes.
        let revision = [String(music.queue?.index ?? -1), String(music.queue?.tracks.count ?? 0), String(music.attempts.count),
                        music.selection?.candidate.id ?? "", String(music.lyrics != nil), String(music.lyricsOffset), String(showsLyrics), String(music.mv != nil)]
            .joined(separator: "|")
        ZStack {
            MusicNativePlayer(store: store, showsLyrics: $showsLyrics, revision: revision, openPage: { page = $0 },
                              openMV: { Task { mvPlayback = await MusicMVPlayback.start(music) } },
                              queueOpen: queueOpen, openQueue: { if (music.queue?.tracks.count ?? 0) > 1 { queueOpen = true } })
                .ignoresSafeArea()
            if queueOpen {
                // Menu reaches the panel and the screen's own back in one press: closing a moment later leaves only the panel.
                MusicQueuePanel(close: { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { queueOpen = false } }).environment(store)
            }
        }
            .fullScreenCover(item: $page) { MusicPageSheet(pick: $0) }
            .fullScreenCover(item: $mvPlayback) { MusicMVCover(playback: $0) }
            .onChange(of: music.track == nil) { _, gone in if gone { dismiss() } }
    }
}

/// AVKit lays its bottom controls into the TV's overscan margin when told there is no safe area;
/// this keeps them title-safe while the overlay still fills the screen, as for videos.
private final class MusicPlayerController: AVPlayerViewController {
    private static let titleSafe = UIEdgeInsets(top: 60, left: 80, bottom: 60, right: 80)
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let given = view.safeAreaInsets, extra = additionalSafeAreaInsets
        let wanted = UIEdgeInsets(top: max(0, Self.titleSafe.top - (given.top - extra.top)), left: max(0, Self.titleSafe.left - (given.left - extra.left)),
                                  bottom: max(0, Self.titleSafe.bottom - (given.bottom - extra.bottom)), right: max(0, Self.titleSafe.right - (given.right - extra.right)))
        if wanted != extra { additionalSafeAreaInsets = wanted }
    }
    /// With the bar hidden, Up or Down is a focus move into the hidden bar, which AVKit takes before any gesture recognizer
    /// sees the press (the video player has the same behaviour). Refuse that move while the bar is hidden so the press reaches
    /// the recognizers; with the bar showing, focus moves along it as usual.
    var barVisible: () -> Bool = { true }
    /// Play/Pause on the bare screen (bar hidden), taken here too: AVKit ignores it while its controls are off, and the
    /// gesture recognizer for it alone did not stop the song on a real remote (T411). Shared with the recognizer and the
    /// system's remote command, which count one press once.
    var onPlayPause: () -> Void = {}
    /// Back with the bar showing hides the bar and stays on the screen; the next Back leaves (T608, the video
    /// player's T409). As a child controller AVKit swallows the press itself, so it is taken here before super.
    /// Hiding by showsPlaybackControls = false sends AVKit's delegate nothing: the owner is told here (T415).
    var barForcedHidden: (() -> Void)?
    private var backSwallowed = false
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        #if DEBUG
        for press in presses where press.type == .downArrow || press.type == .upArrow {
            qaPlayerPost("music press \(press.type == .downArrow ? "down" : "up") began enabled=\(MusicUpDownSongChange.enabled) barVisible=\(barVisible())")
        }
        #endif
        if presses.contains(where: { $0.type == .menu }), barVisible() {
            backSwallowed = true
            showsPlaybackControls = false
            barForcedHidden?()
            return
        }
        if presses.contains(where: { $0.type == .playPause }), !barVisible() { onPlayPause() }
        super.pressesBegan(presses, with: event)
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if backSwallowed, presses.contains(where: { $0.type == .menu }) { backSwallowed = false; return }
        super.pressesEnded(presses, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .menu }) { backSwallowed = false }
        super.pressesCancelled(presses, with: event)
    }
    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        #if DEBUG
        if context.focusHeading.contains(.down) || context.focusHeading.contains(.up) { qaPlayerPost("music focus move asked barVisible=\(barVisible())") }
        #endif
        if MusicUpDownSongChange.enabled, (context.focusHeading.contains(.down) || context.focusHeading.contains(.up)), !barVisible() {
            #if DEBUG
            qaPlayerPost("music focus refused (bar hidden)")
            #endif
            return false
        }
        return super.shouldUpdateFocus(in: context)
    }
}

/// Up/Down song change while the bar is hidden is ON by default (the previous song, the next song). `-musicUpDownSongChange NO`
/// (or that defaults key) switches it off, which the tests use as a negative control.
enum MusicUpDownSongChange {
    static var enabled: Bool {
        let d = UserDefaults.standard
        return d.object(forKey: "musicUpDownSongChange") == nil ? true : d.bool(forKey: "musicUpDownSongChange")
    }
}

private struct MusicNativePlayer: UIViewControllerRepresentable {
    let store: Store
    @Binding var showsLyrics: Bool
    let revision: String
    let openPage: (MusicPagePick) -> Void
    let openMV: () -> Void
    /// The queue panel is open: AVKit's controls give way to it, as the video player's do to its lists.
    let queueOpen: Bool
    let openQueue: () -> Void
    /// Up and Down on the remote change the song while the transport bar is hidden (Up: previous, Down: next), one song per click.
    /// With the bar showing, they move AVKit's focus along it as before, so the bar's own buttons stay reachable.
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, @preconcurrency AVPlayerViewControllerDelegate {
        var host: UIHostingController<AnyView>?
        // The bar is showing when a song starts; AVKit reports when it hides.
        // The screen opens on the bare cover and lyrics: no bar until the centre button (`controlsOn`).
        var barVisible = false
        var controlsOn = false
        var menuSignature = ""
        weak var store: Store?
        weak var controller: AVPlayerViewController?
        var openQueue: (() -> Void)?
        let up = UITapGestureRecognizer(), down = UITapGestureRecognizer()
        let left = UITapGestureRecognizer()
        /// Play/Pause on the bare screen: AVKit ignores it while its controls are off, so the song never stopped (T411).
        let playPause = UITapGestureRecognizer()
        /// Fires the moment the centre button goes down, to switch AVKit's controls on for that very press.
        let select = UILongPressGestureRecognizer()
        override init() {
            super.init()
            for (recognizer, type, action) in [(up, UIPress.PressType.upArrow, #selector(pressedUp)), (down, .downArrow, #selector(pressedDown))] {
                recognizer.allowedPressTypes = [NSNumber(value: type.rawValue)]
                recognizer.numberOfTapsRequired = 1
                recognizer.delegate = self
                recognizer.addTarget(self, action: action)
            }
            left.allowedPressTypes = [NSNumber(value: UIPress.PressType.leftArrow.rawValue)]
            left.cancelsTouchesInView = false
            left.delegate = self
            left.addTarget(self, action: #selector(pressedLeft))
            playPause.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            playPause.cancelsTouchesInView = false
            playPause.delegate = self
            playPause.addTarget(self, action: #selector(pressedPlayPause))
            select.allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
            select.minimumPressDuration = 0
            select.cancelsTouchesInView = false
            select.delegate = self
            select.addTarget(self, action: #selector(pressedSelect))
        }
        @objc private func pressedPlayPause() {
            guard !barVisible, let music = store?.music, music.claimPlayPause() else { return }
            music.toggle()
        }
        @objc private func pressedSelect() {
            guard select.state == .began, !controlsOn else { return }
            controlsOn = true
            controller?.showsPlaybackControls = true
        }
        /// Left, with the bar hidden, opens the queue on the left (with the bar showing it moves along the bar).
        @objc private func pressedLeft() {
            guard !barVisible else { return }
            openQueue?()
        }
        func playerViewController(_ controller: AVPlayerViewController, willTransitionToVisibilityOfTransportBar visible: Bool,
                                  with coordinator: AVPlayerViewControllerAnimationCoordinator) {
            barVisible = visible
            // Only the centre button brings the controls up: once the bar goes away they are off again, so a swipe
            // (or Up, Down, Left) on the bare screen never raises it.
            if !visible {
                controlsOn = false
                DispatchQueue.main.async { [weak controller] in controller?.showsPlaybackControls = false }
            }
            #if DEBUG
            qaPlayerPost("music bar visible=\(visible)")
            #endif
        }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            #if DEBUG
            qaPlayerPost("music recognizer asked begin=\(!barVisible)")
            #endif
            if gestureRecognizer === select { return true }
            return !barVisible
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
        @objc private func pressedUp() {
            guard !barVisible, let music = store?.music else { return }
            #if DEBUG
            qaPlayerPost("music key up")
            #endif
            music.previousTrack()
        }
        @objc private func pressedDown() {
            guard !barVisible, let music = store?.music else { return }
            #if DEBUG
            qaPlayerPost("music key down")
            #endif
            music.next()
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = MusicPlayerController()
        controller.player = store.music.player
        controller.delegate = context.coordinator
        controller.showsPlaybackControls = false
        if #available(tvOS 15.0, *) { controller.transportBarIncludesTitleView = false }
        // The system Info tab (简介 in Chinese) shows under the bar for any item with metadata; the music screen has no use for it (T410).
        controller.playbackControlsIncludeInfoViews = false
        context.coordinator.controller = controller
        context.coordinator.openQueue = openQueue
        controller.view.addGestureRecognizer(context.coordinator.left)
        controller.view.addGestureRecognizer(context.coordinator.select)
        controller.view.addGestureRecognizer(context.coordinator.playPause)
        context.coordinator.store = store
        controller.barVisible = { [weak coordinator = context.coordinator] in coordinator?.barVisible ?? true }
        // Back hid the bar by force (T608): the delegate reports nothing, so the screen's own state follows here —
        // controlsOn must go false too, or the next updateUIViewController turns the bar straight back on.
        controller.barForcedHidden = { [weak coordinator = context.coordinator] in
            coordinator?.barVisible = false
            coordinator?.controlsOn = false
        }
        controller.onPlayPause = { [weak store] in
            guard let music = store?.music, music.claimPlayPause() else { return }
            music.toggle()
        }
        if MusicUpDownSongChange.enabled {
            for recognizer in [context.coordinator.up, context.coordinator.down] {
                recognizer.cancelsTouchesInView = true
                controller.view.addGestureRecognizer(recognizer)
            }
        }
        let host = UIHostingController(rootView: overlay)
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.safeAreaRegions = []
        controller.loadViewIfNeeded()
        if let container = controller.contentOverlayView {
            controller.addChild(host)
            host.view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(host.view)
            NSLayoutConstraint.activate([host.view.leadingAnchor.constraint(equalTo: container.leadingAnchor), host.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                                         host.view.topAnchor.constraint(equalTo: container.topAnchor), host.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)])
            host.didMove(toParent: controller)
        }
        context.coordinator.host = host
        return controller
    }

    /// The singer button for a song with several singers: one microphone with a small down triangle after it, since AVKit's bar
    /// draws only an icon, and the triangle says that it opens a list (T502).
    private static func micWithChevron() -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold)
        guard let mic = UIImage(systemName: "music.mic", withConfiguration: config),
              let chevron = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .bold)) else {
            return UIImage(systemName: "music.mic")
        }
        let gap: CGFloat = 4
        let size = CGSize(width: mic.size.width + gap + chevron.size.width, height: max(mic.size.height, chevron.size.height))
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            mic.withTintColor(.white, renderingMode: .alwaysOriginal).draw(at: CGPoint(x: 0, y: (size.height - mic.size.height) / 2))
            chevron.withTintColor(.white, renderingMode: .alwaysOriginal).draw(at: CGPoint(x: mic.size.width + gap, y: (size.height - chevron.size.height) / 2))
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        let music = store.music
        if controller.player !== music.player { controller.player = music.player }
        context.coordinator.openQueue = openQueue
        let controls = context.coordinator.controlsOn && !queueOpen
        if controller.showsPlaybackControls != controls { controller.showsPlaybackControls = controls }
        context.coordinator.host?.rootView = overlay
        var items: [UIMenuElement] = []
        // The heart first, one press saves the song; on the phone it sits beside the menu.
        if let track = music.track {
            let item = FavoriteItem.music(track)
            let on = store.favorites.contains(item)
            items.append(UIAction(title: L10n.text(on ? "Unlike" : "Like"), image: UIImage(systemName: on ? "heart.fill" : "heart"),
                                  state: on ? .on : .off) { _ in store.favorites.toggle(item) })
        }
        // Cache and the playlists beside the heart, as on the phone.
        if let track = music.track, track.source == nil {
            let library = MusicDownloadLibrary.shared
            let item = library.item(for: track)
            let done = item?.status == .completed
            items.append(UIAction(title: L10n.text(done ? "Remove from Cache" : item != nil ? "Cancel Caching" : "Cache"),
                                  image: UIImage(systemName: done ? "checkmark.circle.fill" : item != nil ? "arrow.down.circle.dotted" : "arrow.down.circle"),
                                  state: done ? .on : .off) { _ in
                if let item { library.remove([item.id]) } else { library.download([track]) }
            })
        }
        if let track = music.track {
            var lists: [UIMenuElement] = [UIAction(title: L10n.text("New Playlist"), image: UIImage(systemName: "plus")) { _ in
                store.playlists.create(name: "", fallback: L10n.text("Untitled Playlist"), tracks: [track])
            }]
            for playlist in store.playlists.playlists {
                lists.append(UIAction(title: playlist.name, image: UIImage(systemName: "music.note.list")) { _ in store.playlists.add([track], to: playlist.id) })
            }
            items.append(UIMenu(title: L10n.text("Add to Playlist"), image: UIImage(systemName: "text.badge.plus"), children: lists))
        }
        // The song's artist and album: each opens its page over the player.
        if let track = music.track {
            // Several singers: one entry with the first name that opens a submenu of them all, not a line each (T489).
            let artists = track.artists.filter { !$0.isEmpty }
            let artistActions: [UIMenuElement] = artists.map { artist in
                UIAction(title: artist, image: UIImage(systemName: "music.mic")) { _ in openPage(.artist(artist)) }
            }
            if artists.count > 1, let first = artists.first {
                items.append(UIMenu(title: first, image: Self.micWithChevron(), children: artistActions))
            } else {
                items.append(contentsOf: artistActions)
            }
            // Beside the artist: the song's music video, only when one was found.
            if music.mv != nil {
                items.append(UIAction(title: L10n.text("Music Video"), image: UIImage(systemName: "play.tv")) { _ in openMV() })
            }
            if let album = track.album, !album.isEmpty {
                items.append(UIAction(title: album, image: UIImage(systemName: "square.stack")) { _ in openPage(.album(title: album, artist: track.artists.first)) })
            }
        }
        // No Previous or Next while Up and Down on the remote change the song (MusicUpDownSongChange); with that off they stay.
        if !MusicUpDownSongChange.enabled, let queue = music.queue, queue.tracks.count > 1 {
            let previous = queue.hasPrevious ? queue.tracks[queue.index - 1].title : nil
            // With the whole queue repeating, the last song is followed by the first.
            let next = queue.hasNext ? queue.tracks[queue.index + 1].title : music.canAdvance ? queue.tracks.first?.title : nil
            items.append(UIAction(title: L10n.text("Previous"), subtitle: previous, image: UIImage(systemName: "backward.end.fill")) { _ in music.previous() })
            items.append(UIAction(title: L10n.text("Next"), subtitle: next, image: UIImage(systemName: "forward.end.fill"),
                                  attributes: next == nil ? [.disabled] : []) { _ in music.next() })
        }
        if let queue = music.queue, !queue.tracks.isEmpty {
            // One button, three modes (#296): each press steps Repeat One, Repeat All, Shuffle, and back to Repeat One (Off
            // starts at Repeat One). AVKit's bar draws every button alike and ignores an action's on state, so the mode is
            // in the icon: a filled disc with a 1 (one song), a filled repeat disc (all), a filled shuffle disc (shuffle).
            let mode = music.playMode
            let modeSymbol = mode.shuffled ? "shuffle.circle.fill" : mode.repeating == .one ? "repeat.1.circle.fill" : mode.repeating == .all ? "repeat.circle.fill" : "repeat"
            items.append(UIAction(title: mode.label, image: UIImage(systemName: modeSymbol), state: mode.on ? .on : .off) { _ in music.cyclePlayMode() })
        }
        if let lyrics = music.lyrics, !lyrics.lines.isEmpty {
            let binding = $showsLyrics
            items.append(UIAction(title: L10n.text("Lyrics"), image: UIImage(systemName: showsLyrics ? "quote.bubble.fill" : "quote.bubble"),
                                  state: showsLyrics ? .on : .off) { _ in binding.wrappedValue.toggle() })
        }
        let channels = MusicChannelsView.rows(music).map { row in
            let current = row.candidate == music.selection?.candidate && music.failure == nil
            return UIAction(title: row.candidate.name, subtitle: row.detail, state: current ? .on : .off) { _ in
                if !current { music.choose(row.candidate) }
            } as UIMenuElement
        }
        if !channels.isEmpty {
            items.append(UIMenu(title: L10n.text("Channels"), image: UIImage(systemName: "antenna.radiowaves.left.and.right"), children: channels))
        }
        if let queue = music.queue, queue.tracks.count > 1 {
            let tracks = queue.tracks.enumerated().map { index, track in
                UIAction(title: track.title, subtitle: track.artistLine.isEmpty ? nil : track.artistLine, state: index == queue.index ? .on : .off) { _ in
                    if index != queue.index { music.jump(to: index) }
                } as UIMenuElement
            }
            items.append(UIMenu(title: L10n.text("Up Next"), image: UIImage(systemName: "list.bullet"), children: tracks))
        }
        if music.lyrics?.synced == true {
            var timing: [UIMenuElement] = [
                UIAction(title: L10n.text("Lyrics Earlier"), image: UIImage(systemName: "plus")) { _ in music.adjustLyrics(by: 0.5) },
                UIAction(title: L10n.text("Lyrics Later"), image: UIImage(systemName: "minus")) { _ in music.adjustLyrics(by: -0.5) },
            ]
            if music.lyricsOffset != 0 { timing.append(UIAction(title: L10n.text("Reset")) { _ in music.resetLyricsOffset() }) }
            let state = music.lyricsOffset == 0 ? L10n.text("Lyrics in sync") : String(format: "%+.1f s", music.lyricsOffset)
            items.append(UIMenu(title: state, image: UIImage(systemName: "timer"), children: timing))
        }
        // No intro and outro button on the music bar: it is for video.
        items.append(SleepTimer.shared.uiMenu(item: music.sleepItem))
        // Rebuilt on every SwiftUI update (each progress tick), the menu was replaced under an open popup and its rows were
        // laid out again while they scrolled. Only a real change of the rows is handed to AVKit.
        let signature = Self.signature(of: items)
        if context.coordinator.menuSignature != signature {
            context.coordinator.menuSignature = signature
            controller.transportBarCustomMenuItems = items
        }
    }

    private static func signature(of elements: [UIMenuElement]) -> String {
        elements.map { element -> String in
            if let menu = element as? UIMenu { return "M(\(menu.title)|\(menu.subtitle ?? "")|\(signature(of: menu.children)))" }
            if let action = element as? UIAction { return "A(\(action.title)|\(action.subtitle ?? "")|\(action.state.rawValue)|\(action.attributes.rawValue))" }
            return "?"
        }.joined(separator: ",")
    }

    private var overlay: AnyView {
        AnyView(MusicTVContent(showsLyrics: showsLyrics).environment(store))
    }
}

/// The queue in a narrow panel (a fifth of the width) on the left of Now Playing: Up and Down move along it, Select plays
/// the song, Menu or ten idle seconds close it.
private struct MusicQueuePanel: View {
    @Environment(Store.self) private var store
    let close: () -> Void
    @FocusState private var focus: Int?
    @State private var lastTouch = Date()

    var body: some View {
        let music = store.music
        let tracks = music.queue?.tracks ?? [], current = music.queue?.index ?? 0
        GeometryReader { screen in
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        // Flat rows, 84 high, no rounded corners: a thin darker line between them; the focused row is white.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                                Button {
                                    lastTouch = Date()
                                    if index != current { music.jump(to: index) }
                                    close()
                                } label: {
                                    QueueRow(track: track, playing: index == current)
                                }
                                .buttonStyle(QueueRowStyle())
                                .focused($focus, equals: index)
                                .id(index)
                                Rectangle().fill(Color(white: 0.23)).frame(height: 2)
                            }
                        }
                        .padding(.vertical, 60)
                    }
                    .onAppear {
                        proxy.scrollTo(current, anchor: .center)
                        focus = current
                    }
                }
                .frame(width: screen.size.width / 5)
                .background(Color(red: 0.345, green: 0.345, blue: 0.37).opacity(0.92))
                Spacer(minLength: 0)
            }
        }
        .ignoresSafeArea()
        .onMoveCommand { _ in lastTouch = Date() }
        .onExitCommand(perform: close)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Date().timeIntervalSince(lastTouch) >= 10 { close(); break }
            }
        }
        .accessibilityIdentifier("music.queue.panel")
    }
}

private struct QueueRow: View {
    let track: MusicTrack
    let playing: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if playing { Image(systemName: "play.fill").font(.system(size: 20)) }
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.system(size: 28)).lineLimit(1)
                if !track.artistLine.isEmpty { Text(track.artistLine).font(.system(size: 20)).opacity(0.7).lineLimit(1) }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 84, maxHeight: 84, alignment: .leading)
        .padding(.horizontal, 22)
        .foregroundStyle(focused ? Color.black : playing ? Color.accentColor : Color.white)
        .background(focused ? Color(white: 0.94) : .clear)
    }
}

private struct QueueRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// What fills the screen behind AVKit's controls: the cover's colours, the source at the top, and
/// the cover with the song, or beside its lyrics.
private struct MusicTVContent: View {
    @Environment(Store.self) private var store
    let showsLyrics: Bool

    var body: some View {
        let music = store.music
        ZStack {
            MusicTVBackdrop(artwork: music.track?.artwork)
            VStack(spacing: 0) {
                Text(music.queue?.source ?? music.track?.album ?? L10n.text("Music"))
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                    .padding(.top, 70)
                Spacer(minLength: 30)
                if showsLyrics, let lyrics = music.lyrics, !lyrics.lines.isEmpty {
                    HStack(alignment: .center, spacing: 100) {
                        MusicTVSong(music: music, art: 400, alignment: .leading)
                        MusicLyricLines(lyrics: lyrics, current: music.currentLyric, size: 44, translationSize: 26)
                            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18),
                                                         .init(color: .black, location: 0.82), .init(color: .clear, location: 1)],
                                                 startPoint: .top, endPoint: .bottom))
                            .frame(maxWidth: .infinity, maxHeight: 620)
                    }
                    .padding(.horizontal, 120)
                } else {
                    MusicTVSong(music: music, art: 500, alignment: .center)
                }
                Spacer(minLength: 170)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: showsLyrics)
    }
}

/// The cover with the song under it. It sinks a little while paused, as in Music.
private struct MusicTVSong: View {
    let music: MusicPlaybackSession
    let art: CGFloat
    let alignment: HorizontalAlignment

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            PosterImage(url: music.track?.artwork, symbol: "music.note")
                .frame(width: art, height: art)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 36, y: 20)
                .scaleEffect(music.phase == .paused ? 0.92 : 1)
                .animation(.spring(duration: 0.5), value: music.phase == .paused)
            VStack(alignment: alignment, spacing: 4) {
                Text(music.track?.title ?? "").font(.system(size: 29, weight: .semibold)).lineLimit(1)
                Text(music.track?.artistLine ?? "").font(.system(size: 27)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                if let notice = music.notice ?? music.failure {
                    Text(notice).font(.system(size: 22)).foregroundStyle(Brand.amber).lineLimit(2).padding(.top, 6)
                } else if music.phase == .resolving {
                    Text(L10n.text("Finding the best channel…")).font(.system(size: 22)).foregroundStyle(.white.opacity(0.6)).padding(.top, 6)
                }
            }
            .multilineTextAlignment(alignment == .center ? .center : .leading)
            .frame(width: art + 200, alignment: alignment == .center ? .center : .leading)
            .padding(.top, 26)
        }
        .foregroundStyle(.white)
    }
}

/// The cover's colours across the screen: the cover blurred far past recognition, still vivid.
private struct MusicTVBackdrop: View {
    let artwork: URL?
    var body: some View {
        ZStack {
            Color.black
            PosterImage(url: artwork, symbol: "music.note")
                .scaleEffect(1.8)
                .blur(radius: 140)
                .saturation(1.6)
            LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.35)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }
}
#endif

import SwiftUI
import AVKit
import VideoToolbox
import CoreImage
#if os(iOS)
import Photos
#endif
import TVCore

struct PlaybackView: View {
    let channel: Channel
    #if os(iOS)
    /// Set when the player is the top of an iPhone watch page rather than a screen of its own.
    var watch: WatchPlayback? = nil
    #endif
    @Environment(\.dismiss) private var dismiss
    @Environment(Store.self) private var store
    #if os(iOS)
    @State private var session: PlaybackSession
    @State private var pip: PictureInPicture

    /// A video still playing in Picture in Picture after its player closed comes back to the new player as it is.
    init(channel: Channel, watch: WatchPlayback? = nil) {
        self.channel = channel
        self.watch = watch
        let parked = FloatingPlayback.shared.parked(for: channel)
        _session = State(initialValue: parked?.session ?? PlaybackSession())
        _pip = State(initialValue: parked?.pip ?? PictureInPicture())
    }
    #else
    @State private var session = PlaybackSession()
    #endif
    @State private var showsChrome = true
    @State private var hideTask: Task<Void, Never>?
    #if os(iOS)
    /// A watch page starts playing by itself, so its controls wait for a tap (`-qaPlayerControls` keeps them up).
    @State private var quietStart = !UserDefaults.standard.bool(forKey: "qaPlayerControls")
    #endif
    #if os(iOS)
    /// This instance's token in the store's status-bar owners (see `Store.statusBarHidden`).
    @State private var statusBarOwner = UUID()
    /// Pending owner removal after `onDisappear`: a sheet over the player also
    /// fires it, and removing at once let the bar back mid-video (R35). The
    /// store latch is the invariant; this only keeps the owner set honest.
    @State private var statusBarOwnerRemoval: Task<Void, Never>?
    #endif
    @State private var showsEpisodes = false
    @State private var showsChannels = false
    /// A UIKit sheet over the player (subtitle search, T432) gives this view a second onAppear when it closes; the video must not start again.
    @State private var startedOnce = false
    #if os(tvOS)
    /// The controls' own info (the panel and the tags row, T429) follows the Show Video Tags switch in the "…" menu (T431); Show Video Info is the start badge's.
    @AppStorage(PlaybackTags.key) private var showsControlInfo = false
    @AppStorage(VideoEnhancement.hdrKey) private var convertsToHDR = false
    @State private var playbackSpeed: Float = 1
    @State private var fillsScreen = false
    @State private var transportBar = TransportBarVisibility()
    /// Live TV: the channel and category lists on the right, and the name shown for a moment after Up or Down changes channel.
    @State private var liveRail = false
    /// A Bilibili list video: the list's panel on the left, opened by a click of Left while the bar is hidden.
    @State private var bilibiliList = false
    /// The Telegram feed's list panel (T559), opened with a double press Left or the iOS edge swipe.
    @State private var telegramList = false
    /// tvOS Bilibili: the controls stay away from the start and after each step to another video, until Select.
    @State private var bilibiliWake = false
    /// A live-playlist channel (the playlist it was picked from is known). `PlaybackSession.isLive` is not used: this app
    /// opens every stream as non-live.
    /// Menu reaches both the rail and the player's back handler in one press: closing at once let the second one dismiss the
    /// player. Closing a moment later leaves that press with the rail still open, so only the rail goes.
    private func dismissPlayer() {
        #if DEBUG
        qaPlayerPost("player dismiss requested")
        #endif
        dismiss()
    }
    private func closeListSoon() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { bilibiliList = false } }
    private func closeTelegramListSoon() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { telegramList = false } }
    private func closeRailSoon() {
        #if DEBUG
        qaPlayerPost("rail close requested")
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { liveRail = false } }
    /// A video opened from the Bilibili page: Up and Down play the one before or after it in that list.
    /// On-demand video starts with the controls and progress bar hidden; the centre press brings them (a listed live channel keeps its own rules).
    private var quietVOD: Bool { bilibiliSteps || telegramSteps || swipeSteps || !liveListed || liveVOD }
    private var bilibiliSteps: Bool { channel.bilibiliPart != nil && channel.bilibiliPart == store.bilibiliFeed?.playingPart }
    /// A Telegram channel's video-feed post plays (T559): Up and Down move through the feed, and the picture opens bare.
    private var telegramSteps: Bool { channel.telegramPost != nil && channel.telegramPost == store.telegramFeed?.playingPost }
    /// A 刷视频 queue item plays: Up and Down step episodes, then list items, bare picture.
    private var swipeSteps: Bool { store.swipeActive(channel) }
    /// A live-list entry that is really an on-demand video (a finite timeline, not a broadcast): the centre press and
    /// the swipes keep their VOD meaning (the bar and its seeking), and the channel list opens on a held centre press (T403).
    private var liveVOD: Bool { liveListed && !session.isLive && session.hasTimeline }
    #endif
    /// A channel picked from the live list: when it fails, the next channel plays by itself instead of an error page.
    private var liveListed: Bool { channel.historyContext == nil && store.liveIDs.contains(channel.id) }
    /// The player stays on screen, with no failure page, when the stream cannot play: a live channel and a video of the
    /// Bilibili list both move on to the next one by themselves (T407).
    private var keepsPlayer: Bool {
        #if os(tvOS)
        liveListed || bilibiliSteps || telegramSteps || swipeSteps
        #else
        liveListed || store.swipeActive(channel)
        #endif
    }
    #if os(macOS)
    @State private var importsSubtitleFile = false
    @State private var asksSubtitleAddress = false
    @State private var searchesSubtitles = false
    #endif
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    private var chromeVisible: Bool {
        #if os(iOS)
        // R32: playback starts on the bare picture, loading included — a tap brings
        // the controls, and only a failure (or VoiceOver) forces them up. Loading
        // used to force them, so every start and every switch flashed the bar.
        if quietStart { return session.error != nil || UIAccessibility.isVoiceOverRunning }
        #endif
        return showsChrome || session.error != nil
    }

    var body: some View {
        // R46: an image source's play address is the picture itself; it opens
        // in the full-screen image viewer, never in AVPlayer.
        if ImageSource.isImage(channel.url) {
            ImageViewerView(channel: channel).environment(store)
        } else {
        ZStack {
            #if os(iOS)
            Color.black.playerBleed(playerLayout != .inline)
            #else
            Color.black.ignoresSafeArea()
            #endif
            #if os(tvOS)
            // Remove the native focus environment while recovery controls are shown.
            if session.error == nil || keepsPlayer {
                NativePlayerView(player: session.player,
                                 subtitles: session.subtitles, qualities: session.qualities, quality: session.quality, choose: { session.choose(quality: $0) },
                                 audio: session.audioChoices, audioChoice: session.audioChoice, chooseAudio: { session.chooseAudio($0) },
                                 live: session.isLive, previous: episodeAction(store.step(back: true, from: channel, session: session)),
                                 next: episodeAction(store.step(back: false, from: channel, session: session)), waiting: waitContent,
                                 enhancer: session.enhancer, hdr: $convertsToHDR, info: $showsControlInfo,
                                 speed: playbackSpeed, setSpeed: { playbackSpeed = $0; session.setSpeed($0) }, fills: $fillsScreen, fillsValue: fillsScreen,
                                 external: session.externalSubtitles, ownSubtitles: session.hasOwnSubtitles, chooseSubtitle: { session.chooseNativeSubtitle($0, in: $1) }, controlsChanged: { session.noteControls(visible: $0) }, skip: session.skipOffer, skipSource: { session.skipSourceSegment() },
                                 skipping: session.canSkip ? session.skipSettings : nil, setSkipping: { session.applySkipSettings($0) },
                                 markSkip: { session.markSkip(intro: $0) },
                                 chapters: [],
                                 exitWhileWaiting: bilibiliList ? { closeListSoon() } : telegramList ? { closeTelegramListSoon() } : liveRail && liveListed ? { closeRailSoon() } : session.showsPicture ? nil : { dismissPlayer() }, episodes: episodeChoices, channels: channelChoices,
                                 channelList: liveListed && !liveRail ? { liveRail = true } : nil,
                                 lines: session.lines.indices.map { L10n.text("Line %@", "\($0 + 1)") }, line: session.line,
                                 chooseLine: { session.choose(line: $0) },
                                 doubleDown: store.step(back: false, from: channel, session: session).map { step in { step.go() } },
                                 doubleRight: store.catalog(for: channel).map { _ in { [channel] in store.switchToNextLine(from: channel) } },
                                 doubleLeft: bilibiliSteps && !bilibiliList ? { bilibiliList = true } : telegramSteps && !telegramList ? { telegramList = true } : nil,
                                 liveStep: liveListed && !liveRail ? { store.stepLive($0) }
                                    : swipeSteps ? { [transportBar] delta in if !transportBar.visible { store.stepSwipe(delta) } }
                                    : bilibiliSteps && !bilibiliList ? { [transportBar] delta in if !transportBar.visible { store.stepBilibili(delta) } }
                                    : telegramSteps && !telegramList ? { [transportBar] delta in if !transportBar.visible { store.stepTelegram(delta) } } : nil,
                                 liveSelect: liveListed && !liveRail && !liveVOD ? { liveRail = true } : nil,
                                 liveLongSelect: liveListed && !liveRail && liveVOD ? { liveRail = true } : nil,
                                 liveLongLeft: liveListed && !liveRail ? { liveRail = true } : nil,
                                 hidesControls: (liveListed && !liveVOD) || bilibiliList || telegramList || (quietVOD && !bilibiliWake),
                                 backHidesBar: quietVOD, guardBilibiliSelect: channel.bilibiliPart != nil,
                                 quietSelect: quietVOD && !bilibiliWake && !bilibiliList && !telegramList ? { bilibiliWake = true } : nil,
                                 transportBar: transportBar,
                                 titleRow: AnyView(TVPlayerTitleRow(channel: channel, session: session, transportBar: transportBar).environment(store))).ignoresSafeArea()
                    .onAppear { playbackSpeed = session.player.defaultRate }
                if bilibiliList { BilibiliPlaylistPanel(close: { closeListSoon() }).environment(store) }
                if telegramList { TelegramFeedPanel(close: { closeTelegramListSoon() }).environment(store) }
                if liveRail, liveListed { LiveRail(close: { closeRailSoon() }, exit: { dismissPlayer() }).environment(store) }
                if let liveToast = store.liveToast, !liveRail {
                    // The title in the top left corner and the picture's size in the top right, both bare text (no
                    // backdrop); a soft shadow keeps them readable over a bright picture.
                    HStack(alignment: .firstTextBaseline, spacing: 24) {
                        Text(liveToast).font(.callout).lineLimit(1)
                        Spacer(minLength: 0)
                        if liveListed { LiveResolutionLine(session: session) }
                    }
                        .padding(.horizontal, 60).padding(.top, 24)
                        .shadow(color: .black.opacity(0.75), radius: 4, y: 1)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .accessibilityElement(children: .ignore).accessibilityLabel(liveToast).accessibilityIdentifier("live.toast")
                        .allowsHitTesting(false)
                }
            }
            // Until the picture starts, AVKit's player keeps the Back press to itself, so a stream that never
            // loads (a dead live channel) left no way out but quitting the app. This takes focus and closes instead.
            // While a live channel loads this layer holds the focus, so it must answer the remote itself:
            // Up/Down change channel and Right/Select open the channel list, exactly as once playing.
            // With the list open the layer steps aside entirely, or it would steal the list's focus.
            if (session.error == nil || keepsPlayer) && !session.showsPicture && !liveRail {
                Color.clear.loadingFocus(takeFocus: true) { dismiss() }
                    .accessibilityIdentifier("player.waiting")
                    .onMoveCommand { direction in
                        if swipeSteps {
                            switch direction {
                            case .up: store.stepSwipe(-1)
                            case .down: store.stepSwipe(1)
                            default: break
                            }
                            return
                        }
                        guard liveListed else { return }
                        switch direction {
                        case .up: store.stepLive(-1)
                        case .down: store.stepLive(1)
                        case .right: liveRail = true
                        default: break
                        }
                    }
                    .onTapGesture { if liveListed { liveRail = true } }
            }
            // In the title-safe corner, over the picture and clear of the transport bar; with the transport bar, so
            // the picture is the viewer's again when it goes (#1446).
            Group {
                if showsControlInfo && session.error == nil && session.showsPicture && transportBar.visible {
                    PlaybackInfoPanel(session: session)
                        #if os(tvOS)
                        .padding(.leading, 28).padding(.top, 12)
                        #endif
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: transportBar.visible)
            .onChange(of: transportBar.visible) { _, visible in if !visible { bilibiliWake = false } }
            // R32: any switch (auto next, queue advance, episode pick) starts bare;
            // only the centre press wakes the bar again.
            .onChange(of: channel) { _, _ in bilibiliWake = false }
            #elseif os(iOS)
            MobilePlayerView(channel: channel, session: session, pip: pip,
                             waiting: waitContent, chromeVisible: chromeVisible, toggleChrome: toggleChrome, poke: poke, hold: holdChrome,
                             close: exit, layout: playerLayout, toggleFullScreen: watch.map { _ in toggleFullScreen })
            #else
            NativePlayerView(player: session.player,
                             subtitles: session.subtitles).ignoresSafeArea()
            chrome.opacity(chromeVisible ? 1 : 0).allowsHitTesting(chromeVisible)
            #endif
            status
            #if !os(tvOS)
            SourceSkipButton(session: session)
            SkipNoticeView(session: session)
            #endif
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "qaPlaybackProbe") {
                VStack {
                    Text("Playback position").accessibilityIdentifier("player.qa.position")
                        .accessibilityValue("\(session.position)")
                    Text("Playback paused").accessibilityIdentifier("player.qa.paused")
                        .accessibilityValue(session.paused ? "true" : "false")
                    Text("Playback muted").accessibilityIdentifier("player.qa.muted")
                        .accessibilityValue(session.muted ? "true" : "false")
                }
                .font(.caption2).foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .allowsHitTesting(false)
            }
            #endif
        }
        #if os(iOS)
        // Registers the external-display accessory while the player is on screen (iOS 27): the system only
        // offers the display to apps that ask for it, and takes it back when the player closes.
        .background(ExternalDisplaySceneRegistrar().allowsHitTesting(false))
        // On a watch page the rest of the page keeps its own appearance.
        .modifier(PlayerScheme(ownsScreen: watch == nil))
        // The home indicator fades with the controls while the picture fills the screen (#650); a swipe up
        // brings it back first, as in other video apps. A watch page's player leaves it to the page.
        .persistentSystemOverlays(playerLayout != .inline && !chromeVisible ? .hidden : .automatic)
        // Full screen, the system status bar stays hidden, controls or not (its time and
        // silent-mode bell sat over the picture; with it came the Dynamic Island's Now
        // Playing activity each time the controls showed, #1149). The controls carry their
        // own time and battery (`statusBadge`, `titleStatus`, #901). Two answers agree:
        // this instance registers as an owner in the store, which the window-root
        // container reports for the watch page inside its TabView/NavigationStack
        // (where SwiftUI's preference is swallowed, R32/R33), and the modifier below
        // answers for a presented cover's own hosting controller (direct play, live,
        // TG feed, 刷视频, trailer). A watch page inline is neither and shows the bar.
        .statusBarHidden(playerLayout != .inline)
        .onChange(of: playerLayout != .inline, initial: true) { _, hidden in
            store.setStatusBarHidden(hidden, owner: statusBarOwner)
        }
        .onAppear {
            statusBarOwnerRemoval?.cancel(); statusBarOwnerRemoval = nil
            store.setStatusBarHidden(playerLayout != .inline, owner: statusBarOwner)
        }
        .onDisappear {
            // Delayed: a sheet/menu over the player disappears it too, and the
            // bar must not come back for that. A real exit clears the store
            // latch at once (`playing` nil / watch page leaves Full Screen),
            // so this delay never keeps the bar hidden on a list page.
            statusBarOwnerRemoval?.cancel()
            statusBarOwnerRemoval = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                store.setStatusBarHidden(false, owner: statusBarOwner)
            }
        }
        #else
        .preferredColorScheme(.dark)
        #endif
        #if !os(macOS)
        // The few seconds after playback starts: the picture's size, range, codec, bitrate and sound at the top left.
        .overlay(alignment: .topLeading) { if !liveListed { PlaybackStartBadge(session: session, channel: channel) } }
        #endif
        // Translated subtitles are translated here, where Translation can ask to download a language.
        .subtitleTranslation()
        #if os(macOS)
        .frame(minWidth: 880, minHeight: 540)
        #endif
        #if os(macOS)
        .onContinuousHover { _ in poke() }
        #endif
        #if os(iOS)
        // The controls stay up while paused and start their countdown again on play.
        .onChange(of: session.paused) { _, paused in if paused { hideTask?.cancel() } else if showsChrome { scheduleHide() } }
        #elseif os(macOS)
        .simultaneousGesture(TapGesture().onEnded { poke() })
        #endif
        .onAppear {
            #if os(iOS)
            if FloatingPlayback.shared.take(session) {
                // Back from Picture in Picture: the video plays on where it is.
                startCatalogPlayback(session, channel: channel, store: store, resuming: true)
            } else {
                FloatingPlayback.shared.end()
                startCatalogPlayback(session, channel: channel, store: store)
            }
            showOnStart()
            ExternalDisplay.shared.attach(session.player)
            #else
            guard !startedOnce else { return }
            startedOnce = true
            startCatalogPlayback(session, channel: channel, store: store); showOnStart()
            #endif
        }
        #if os(iOS)
        // Picture in Picture started: the player screen goes, and the video plays on in the window over the app.
        .onChange(of: pip.floating) { _, floating in
            guard floating, session.error == nil else { return }
            FloatingPlayback.shared.park(channel, session: session, pip: pip, store: store)
            if let watch { watch.leave() } else { dismiss() }
        }
        #endif
        #if DEBUG && os(iOS)
        // `-qaWatchFullScreen <seconds>`: a watch page's player goes full screen after that long, for screenshots.
        .task(id: watch != nil) {
            let delay = UserDefaults.standard.double(forKey: "qaWatchFullScreen")
            guard watch?.fullScreen == false, delay > 0 else { return }
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { toggleFullScreen() }
        }
        #endif
        .onChange(of: channel) { _, channel in
            startCatalogPlayback(session, channel: channel, store: store); showOnStart(opening: false)
            // R32: a switch shows only the new video's name, never the controls.
            store.showToast(channel.name)
        }
        #if !os(macOS)
        // A live channel that cannot play moves on to the next one (a few in a row at most); a channel that plays resets the count.
        .onChange(of: session.error != nil, initial: true) { _, failed in
            if failed && liveListed { store.liveChannelFailed(channel) }
            if failed && store.swipeActive(channel) { store.swipePlaybackFailed(channel) }
            #if os(tvOS)
            if failed && bilibiliSteps { store.bilibiliPlaybackFailed(channel) }
            if failed && telegramSteps { store.telegramPlaybackFailed(channel) }
            #endif
        }
        .onChange(of: session.showsPicture) { _, shown in if shown { store.liveFailures = 0; store.bilibiliFailures = 0; store.telegramFailures = 0; store.swipeFailures = 0 } }
        #endif
        #if os(iOS)
        .onChange(of: session.showsPicture || session.error != nil, initial: true) { _, started in watch?.started(started) }
        .onAppear { watch?.opened(session) }
        #endif
        .onDisappear {
            hideTask?.cancel(); store.cancelEpisodeSelection()
            #if os(iOS)
            if !FloatingPlayback.shared.holds(session) { session.stop() }
            #else
            session.stop()
            #endif
            #if os(iOS)
            ExternalDisplay.shared.detach(session.player)
            PlayerOrientation.release()
            #endif
        }
        #if os(iOS)
        // Opening iPhone Duo moves the app to the inner display, which ignores orientations: drop a
        // landscape lock so the outer display isn't left in landscape when it closes again.
        .onChange(of: horizontalSizeClass == .regular && verticalSizeClass == .regular) { _, large in
            if large { PlayerOrientation.release() }
        }
        #endif
        }
    }

    #if os(tvOS)
    private func episodeAction(_ step: PlayerStep?) -> EpisodeAction? {
        step.map { EpisodeAction(name: $0.name, busy: $0.busy, channel: $0.channel, play: $0.go) }
    }

    /// The video's lines and episodes for the player's Episodes menu and info-panel tab: nil for one episode.
    private var episodeChoices: EpisodeChoices? {
        guard let catalog = store.catalog(for: channel), catalog.video.episodes.count > 1 else { return nil }
        let episodes = catalog.video.episodes
        var seen = Set<String>()
        let flags = episodes.map(\.flag).filter { seen.insert($0).inserted }
        let store = store, channel = channel
        return EpisodeChoices(
            key: "\(catalog.video.id):\(episodes.count)",
            lines: flags.map { flag in (flag, episodes.filter { $0.flag == flag }) },
            labels: catalog.labels, current: channel.historyContext?.episode(in: episodes)?.id,
            busy: store.resolvingEpisode != nil,
            select: { store.selectEpisode($0, from: channel) },
            panel: { AnyView(TVPlayerEpisodesPanel(channel: channel).environment(store)) })
    }

    /// A live-list on-demand video keeps AVKit's bar and its seeking (T403): its channel list is a tab of the
    /// player's info panel, always in reach of the remote, beside the held centre press (T426).
    private var channelChoices: ChannelChoices? {
        guard liveListed, liveVOD else { return nil }
        let store = store
        return ChannelChoices(key: "live:\(store.liveSourceID):\(store.liveAll.count)") { AnyView(TVLiveChannelsPanel().environment(store)) }
    }
    #endif

    #if !os(tvOS)
    #if os(macOS)
    private var chrome: some View {
        // One row when it fits: a long title truncates, and only when the buttons leave no room for any do they get
        // a row of their own. (One copy of each view: ViewThatFits with a candidate per title width built every glass
        // button many times over and stalled the main thread past the watchdog.) The iPhone and iPad player draws its
        // own (MobilePlayerView).
        ChromeRow { chromeTitle; chromeButtons; chromeClose }
            .padding(16)
            .frame(maxHeight: .infinity, alignment: .top)
        .subtitleImport(files: $importsSubtitleFile, address: $asksSubtitleAddress, search: $searchesSubtitles, subtitles: session.externalSubtitles)
        .playerEpisodesSheet(isPresented: $showsEpisodes, channel: channel)
        .playerChannelsSheet(isPresented: $showsChannels, channel: channel, session: session)
    }

    private var chromeTitle: some View {
        Text(channel.name).font(.headline).lineLimit(1)
            .padding(.horizontal, 18).padding(.vertical, 11)
            .glassSurface(.regular, in: Capsule())
    }

    private var chromeButtons: some View {
        HStack(spacing: 2) {
            if let previous = store.step(back: true, from: channel, session: session) {
                Button { previous.go() } label: {
                    Image(systemName: "backward.end.fill").font(.headline).frame(width: 22, height: 22)
                }
                .chromeButton()
                .disabled(previous.busy)
                .accessibilityLabel(previous.title(back: true)).help(previous.name)
            }
            if let next = store.step(back: false, from: channel, session: session) {
                Button { next.go() } label: {
                    Image(systemName: "forward.end.fill").font(.headline).frame(width: 22, height: 22)
                }
                .chromeButton()
                .disabled(next.busy)
                .accessibilityLabel(next.title(back: false)).help(next.name)
            }
            PlayerEpisodesButton(channel: channel, isPresented: $showsEpisodes) {
                Image(systemName: PlayerEpisodesSheet.symbol).font(.headline).frame(width: 22, height: 22)
            }
            .chromeButton()
            PlayerChannelsButton(channel: channel, session: session, isPresented: $showsChannels) {
                Image(systemName: PlayerChannelsSheet.symbol).font(.headline).frame(width: 22, height: 22)
            }
            .chromeButton()
            CatalogPlaybackActions(channel: channel, session: session, offersSkip: true)
            if session.qualities.count > 1 {
                Menu {
                    QualityPicker(session: session)
                } label: {
                    Image(systemName: "sparkles.tv").font(.headline).frame(width: 22, height: 22)
                }
                .chromeButton()
                .accessibilityLabel(L10n.text("Quality"))
            }
            // A file whose sound tracks AVKit's own menu can't offer (#428).
            if session.audioChoices.count > 1 {
                Menu {
                    Picker(L10n.text("Audio"), selection: Binding(get: { session.audioChoice }, set: { if let id = $0 { session.chooseAudio(id) } })) {
                        ForEach(session.audioChoices) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: "speaker.wave.2").font(.headline).frame(width: 22, height: 22)
                }
                .chromeButton()
                .accessibilityLabel(L10n.text("Audio"))
            }
            // Subtitle files beside the video, or added now (#576); the item's own are in AVKit's menu.
            Menu {
                MacSubtitleFiles(subtitles: session.externalSubtitles, addFile: { importsSubtitleFile = true }, addAddress: { asksSubtitleAddress = true },
                                 searchOnline: { searchesSubtitles = true })
            } label: {
                Image(systemName: session.externalSubtitles.selected == nil ? "captions.bubble" : "captions.bubble.fill").font(.headline).frame(width: 22, height: 22)
            }
            .chromeButton()
            .accessibilityLabel(L10n.text("Subtitle Files"))
        }
        .chromeGroup(inset: 3)
    }

    private var chromeClose: some View {
        Button { dismiss() } label: { Image(systemName: "xmark").font(.headline).frame(width: 22, height: 22) }
            .chromeButton()
            .accessibilityLabel(L10n.text("Close"))
            .accessibilityIdentifier("player.close")
            .keyboardShortcut(.cancelAction)
    }
    #endif

    private func poke() {
        #if os(iOS)
        quietStart = false
        #endif
        showsChrome = true
        scheduleHide()
    }

    /// R32: every start and every switch opens on the bare picture (刷视频 included);
    /// the controls come only from a tap on the screen. This replaces #875's
    /// keep-as-they-were, which carried the bar onto the next video.
    private func showOnStart(opening: Bool = true) {
        #if os(iOS)
        if !UserDefaults.standard.bool(forKey: "qaPlayerControls") {
            hideTask?.cancel(); quietStart = true; showsChrome = false
            return
        }
        #endif
        if opening { poke() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        #if DEBUG
        // Keep screenshot/interaction QA stable while XCTest waits for AVKit to idle.
        if UserDefaults.standard.bool(forKey: "qaPlayerControls") { return }
        #endif
        #if os(iOS)
        // The controls stay while paused, and while VoiceOver runs, which can't reach controls that have faded out;
        // otherwise they leave about three seconds into playback.
        guard !session.paused, !UIAccessibility.isVoiceOverRunning else { return }
        let delay = 3.0
        #else
        let delay = 3.5
        #endif
        hideTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            #if os(iOS)
            // Not from under a menu opened from them (#1500): it hung over a bare picture, the glass button it grows
            // out of and back into faded beneath it. They go a few seconds after it closes.
            if OpenMenu.showing { return scheduleHide() }
            #endif
            withAnimation(.smooth(duration: 0.3)) { showsChrome = false }
        }
    }

    #if os(iOS)
    private var playerLayout: MobilePlayerLayout {
        guard let watch else { return .screen }
        return watch.fullScreen ? .pageFullScreen : .inline
    }

    /// Back: closes the player; on a watch page, leaves Full Screen, or the page.
    private func exit() {
        // R109 离线文件全屏直接点箭头返回后离线页旋转90度: the arrow dismissed
        // straight away and orientation release only ran on disappear, by which
        // time its condition could already read portrait; the dismissal itself
        // then left the page in landscape geometry with nothing to correct it.
        // Restore upright before dismissing, on every arrow/back path.
        PlayerOrientation.release()
        guard let watch else { return dismiss() }
        if watch.fullScreen { toggleFullScreen() } else { watch.leave() }
    }

    /// Full Screen turns the phone for a picture wider than tall; a portrait video fills the screen upright.
    private func toggleFullScreen() {
        let size = session.player.currentItem?.presentationSize ?? .zero
        watch?.toggleFullScreen(size.height == 0 || size.width >= size.height)
        // R41: Full Screen is an explicit tap: controls show, then fade
        // on the usual timer. R32 hid them at once and, with the tap
        // layer's frame stale after rotation, nothing could bring them
        // back (R40: full screen all black, no picture, no controls).
        poke()
    }

    /// A tap on the picture shows the controls, or hides them at once.
    private func toggleChrome() {
        #if DEBUG
        // UI tests tap the picture to reach the controls, which `-qaPlayerControls` keeps up.
        if UserDefaults.standard.bool(forKey: "qaPlayerControls") { return poke() }
        #endif
        guard showsChrome, !quietStart else { return poke() }
        hideTask?.cancel()
        withAnimation(.smooth(duration: 0.25)) { showsChrome = false }
    }

    /// The seek bar is held: the controls stay until it is let go, then count down again.
    private func holdChrome(_ holding: Bool) {
        if holding { showsChrome = true; hideTask?.cancel() } else { scheduleHide() }
    }
    #endif
    #else
    private func poke() {}
    private func showOnStart(opening: Bool = true) {}
    #endif

    /// The next episode or channel of the list it plays from, on the failure screen (#3687).
    private var nextAction: (title: String, symbol: String, perform: () -> Void)? {
        store.step(back: false, from: channel, session: session).map { next in (next.title(back: false), "forward.end.fill", { next.go() }) }
    }

    @ViewBuilder private var status: some View {
        if session.error != nil, keepsPlayer {
            // Live TV never shows the failure page: the next channel is already starting (or, when none plays, a light line).
            #if os(iOS)
            Text(L10n.text("Channel can't play, trying the next one")).font(.callout).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.5), in: Capsule())
                .allowsHitTesting(false)
            #else
            EmptyView()
            #endif
        } else if let error = session.error {
            #if os(tvOS)
            TVPlaybackFailureView(channelName: channel.name, details: error, symbol: session.errorSymbol, backdrop: waitContent,
                                  retry: { store.alternateHooks?.resetFailed?(); startCatalogPlayback(session, channel: channel, store: store) },
                                  search: channel.historyContext.map { context in { store.searchVideos(context.videoName); dismiss() } },
                                  next: store.step(back: false, from: channel, session: session), goBack: { dismiss() })
            #elseif os(iOS)
            if playerLayout == .inline {
                // At the top of a watch page: the same words, small, and Try Again; the page has Back.
                VStack(spacing: 8) {
                    Label(L10n.text("Can't play this right now"), systemImage: session.errorSymbol).font(.headline)
                    Text(error).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(2)
                        .multilineTextAlignment(.center)
                    if let title = channel.historyContext?.videoName {
                        // A catalog title: search every source for it (the viewer asked for the magnifier here).
                        Button { store.searchVideos(title) } label: {
                            Label(L10n.text("Search"), systemImage: "magnifyingglass")
                        }
                        .controlButton(prominent: true).tint(Brand.accent).appControlSize(.small).padding(.top, 2)
                        .accessibilityIdentifier("player.failure.search")
                    } else {
                        Button { startCatalogPlayback(session, channel: channel, store: store) } label: {
                            Label(L10n.text("Try Again"), systemImage: "arrow.clockwise")
                        }
                        .controlButton(prominent: true).tint(Brand.accent).appControlSize(.small).padding(.top, 2)
                    }
                }
                .foregroundStyle(.white).padding(.horizontal, 24).padding(.top, 36)
                .environment(\.colorScheme, .dark)
            } else {
                // A pause, not an alarm: the artwork stays behind (see waitContent), the words are kind, and the next step is clear.
                VStack(spacing: 0) {
                    Image(systemName: session.errorSymbol)
                        .font(.system(size: 58, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.white)
                        .breathingSymbol()
                        .shadow(color: .white.opacity(0.22), radius: 26)
                        .frame(height: 70)
                        .accessibilityHidden(true)
                    Text(L10n.text("Can't play this right now")).font(.title2.weight(.semibold)).padding(.top, 24)
                    Text(error).font(.callout).foregroundStyle(.white.opacity(0.7)).lineSpacing(2)
                        .multilineTextAlignment(.center).frame(maxWidth: 330).padding(.top, 10)
                    GlassGroup(spacing: 12) {
                        HStack(spacing: 12) {
                            if let title = channel.historyContext?.videoName {
                                Button { store.searchVideos(title); exit() } label: {
                                    Label(L10n.text("Search"), systemImage: "magnifyingglass")
                                }
                                .controlButton(prominent: true).tint(Brand.accent)
                                .accessibilityIdentifier("player.failure.search")
                            } else {
                                Button { startCatalogPlayback(session, channel: channel, store: store) } label: {
                                    Label(L10n.text("Try Again"), systemImage: "arrow.clockwise")
                                }
                                .controlButton(prominent: true).tint(Brand.accent)
                            }
                            // A room or episode that won't connect needn't end the run through the list (#3687).
                            if let next = store.step(back: false, from: channel, session: session) {
                                Button { next.go() } label: { Label(next.title(back: false), systemImage: "forward.end.fill") }
                                    .controlButton().disabled(next.busy)
                            }
                            Button { exit() } label: { Label(L10n.text("Close"), systemImage: "xmark") }.controlButton()
                        }
                    }
                    .appControlSize(.large).padding(.top, 30)
                }
                .foregroundStyle(.white)
                .padding(32)
                .environment(\.colorScheme, .dark)
            }
            #else
            ErrorState(title: L10n.text("Can't play this right now"), message: error, details: "", symbol: session.errorSymbol,
                       retry: channel.historyContext.map { context in { store.searchVideos(context.videoName); dismiss() } }
                           ?? { store.alternateHooks?.resetFailed?(); startCatalogPlayback(session, channel: channel, store: store) },
                       retryTitle: channel.historyContext != nil ? L10n.text("Search") : L10n.text("Retry"),
                       retrySymbol: channel.historyContext != nil ? "magnifyingglass" : "arrow.clockwise",
                       next: nextAction, goBack: { dismiss() }, backTitle: L10n.text("Close"))
                .padding(30).frame(maxWidth: 480)
                .glassSurface(.regular, in: RoundedRectangle(cornerRadius: 30, style: .continuous)).padding(30)
            #endif
        } else if session.loading || session.buffering {
            #if os(macOS)
            // Top of the frame, clear of the transport bar. Seeks stall briefly; only longer waits show.
            LoadingCard(appearAfter: session.loading ? 0 : 1.5, maxWidth: LoadingCard.compact) { session.loadingProgress }
                .padding(.horizontal, 24).padding(.top, 48)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
            #endif
        }
    }

    private var waitContent: PlaybackWaitContent? {
        #if os(tvOS)
        .make(session, channel: channel, store: store, linesHint: false)
        #else
        .make(session, channel: channel, store: store, linesHint: true)
        #endif
    }
}


extension PlaybackWaitContent {
    /// The wait drawn under a player's controls: the artwork while the episode first loads (and behind
    /// an error), the words alone when playback stalls. `linesHint` where the player has the ⋯ menu.
    static func make(_ session: PlaybackSession, channel: Channel, store: Store, linesHint: Bool) -> PlaybackWaitContent? {
        // Once the picture is up the cover is gone for good: a stuck `loading`
        // (a resume seek that never lands) must not put the blurred artwork
        // back over a playing video. A real stall after that shows only the
        // words pill over the frame, never the full cover.
        let starting = session.error != nil || !session.showsPicture
        guard starting || session.buffering else { return nil }
        let catalog = store.catalog(for: channel)
        let artwork = PlaybackArtwork(poster: catalog?.video.poster ?? channel.historyContext?.poster,
                                      headers: catalog?.video.posterHeaders ?? channel.historyContext?.posterHeaders ?? [:])
        let resume = channel.resumePosition, hint = linesHint && catalog != nil
        // Until the first frame, the wait runs from the episode's start, so a wait view made again (the Mac's player view is
        // remade as the video gets ready) carries on where it was rather than starting over.
        let since = starting && !session.showsPicture ? session.openedAt : nil
        return PlaybackWaitContent(artwork: artwork, starting: starting, showsWords: session.error == nil, appearAfter: starting ? 0.6 : 1.5,
                                   since: since) { [session] elapsed in
            session.wait(elapsed: elapsed, resume: resume, linesHint: hint)
        }
    }
}

#if !os(tvOS)
/// The player's title bar: the title, the buttons and Close share one row, the title truncating to leave the others
/// their width; when that would leave the title less than `minimumTitle`, the buttons and Close take a row of their
/// own, right-aligned.
private struct ChromeRow: SwiftUI.Layout {
    var spacing: CGFloat = 12
    var rowSpacing: CGFloat = 10
    /// Between the buttons and Close, as between the buttons themselves.
    var buttonSpacing: CGFloat = 10
    var minimumTitle: CGFloat = 110

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let buttons = subviews[1].sizeThatFits(.unspecified), close = subviews[2].sizeThatFits(.unspecified)
        let tail = tailSize(buttons, close)
        let width = proposal.width ?? subviews[0].sizeThatFits(.unspecified).width + spacing + tail.width
        if let room = titleRoom(width, tail: tail) {
            let title = subviews[0].sizeThatFits(ProposedViewSize(width: room, height: nil))
            return CGSize(width: width, height: max(title.height, tail.height))
        }
        let title = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width, height: title.height + rowSpacing + tail.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let buttons = subviews[1].sizeThatFits(.unspecified), close = subviews[2].sizeThatFits(.unspecified)
        let tail = tailSize(buttons, close)
        if let room = titleRoom(bounds.width, tail: tail) {
            let title = subviews[0].sizeThatFits(ProposedViewSize(width: room, height: nil))
            let row = max(title.height, tail.height)
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + (row - title.height) / 2), proposal: ProposedViewSize(width: room, height: title.height))
            placeTail(buttons, close, right: bounds.maxX, middle: bounds.minY + row / 2, subviews)
            return
        }
        let title = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: title.height))
        placeTail(buttons, close, right: bounds.maxX, middle: bounds.minY + title.height + rowSpacing + tail.height / 2, subviews)
    }

    /// The buttons and Close side by side.
    private func tailSize(_ buttons: CGSize, _ close: CGSize) -> CGSize {
        CGSize(width: buttons.width + (buttons.width > 0 ? buttonSpacing : 0) + close.width, height: max(buttons.height, close.height))
    }

    private func placeTail(_ buttons: CGSize, _ close: CGSize, right: CGFloat, middle: CGFloat, _ subviews: LayoutSubviews) {
        subviews[2].place(at: CGPoint(x: right - close.width, y: middle - close.height / 2), proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: right - close.width - buttonSpacing - buttons.width, y: middle - buttons.height / 2), proposal: .unspecified)
    }

    private func titleRoom(_ width: CGFloat, tail: CGSize) -> CGFloat? {
        let room = width - tail.width - spacing
        return room >= minimumTitle ? room : nil
    }
}
#endif

#if os(tvOS)
private struct TVPlaybackFailureView: View {
    let channelName: String
    let details: String
    var symbol = "play.slash.fill"
    /// The episode's colours behind the message, as on iPhone; the plain background when there is no artwork.
    var backdrop: PlaybackWaitContent? = nil
    let retry: () -> Void
    /// A catalog title's way on: search every source for it (the centre button, in place of Try Again). Nil for live
    /// TV and files, which keep Try Again.
    var search: (() -> Void)? = nil
    /// The player's next episode or channel, as on iOS (#3687).
    var next: PlayerStep? = nil
    let goBack: () -> Void
    @State private var showsDetails = false
    @FocusState private var retryFocused: Bool

    var body: some View {
        ZStack {
            if let backdrop { backdrop.view } else { TVStyle.background.ignoresSafeArea() }
            VStack(spacing: 0) {
                Image(systemName: symbol)
                    .font(.system(size: 96, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .breathingSymbol()
                    .shadow(color: .white.opacity(0.2), radius: 40)
                    .frame(height: 120)
                    .accessibilityHidden(true)
                    .padding(.bottom, 40)
                Text(L10n.text("Can't play this right now"))
                    .font(.system(size: 56, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 18)
                Text(channelName)
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color(white: 0.85)).lineLimit(2)
                    .padding(.bottom, 16)
                Text(L10n.text(search != nil ? "Search for this title, or go back and choose another video." : "Try again, or go back and choose another video."))
                    .font(.system(size: 27)).foregroundStyle(Color(white: 0.65))
                    .fixedSize(horizontal: false, vertical: true)
                // Liquid Glass, as every other control on Apple TV: clear at rest, white on focus.
                GlassGroup(spacing: 20) {
                    HStack(spacing: 20) {
                        if let search {
                            Button(action: search) { Label(L10n.text("Search"), systemImage: "magnifyingglass") }
                                .focused($retryFocused).accessibilityIdentifier("player.failure.search")
                        } else {
                            Button(action: retry) { Label(L10n.text("Try Again"), systemImage: "arrow.clockwise") }.focused($retryFocused)
                        }
                        if let next { Button { next.go() } label: { Label(next.title(back: false), systemImage: "forward.end.fill") } }
                        Button(action: goBack) { Label(L10n.text("Go back"), systemImage: "chevron.backward") }
                        Button { showsDetails.toggle() } label: { Label(L10n.text(showsDetails ? "Hide details" : "Show details"), systemImage: "info.circle") }
                    }
                    .controlButton()
                }
                .padding(.top, 48)
                if showsDetails {
                    ScrollView {
                        Text(details)
                            .font(.system(size: 23))
                            .foregroundStyle(Color(white: 0.65))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxHeight: 150)
                    .padding(.top, 32)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 1120)
            .padding(64)
        }
        .onAppear { retryFocused = true }
        .onExitCommand(perform: goBack)
    }
}
#endif

#if os(macOS)
private struct NativePlayerView: View {
    let player: AVPlayer
    var subtitles: SubtitleCues? = nil
    var body: some View {
        ZStack {
            PlayerSurface(player: player)
            if let subtitles { SubtitleOverlay(cues: subtitles).ignoresSafeArea() }
        }
    }
}
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}
#elseif os(iOS)
/// The iPhone player's rotate button. While it holds landscape the app allows landscape only, so the phone
/// held upright (or Portrait Orientation Lock) doesn't turn it back; the button or closing the player does.
@MainActor enum PlayerOrientation {
    static private(set) var mask: UIInterfaceOrientationMask = .allButUpsideDown
    static var available: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    /// An iPhone watch page is on screen: it stays upright, and only its Full Screen turns the phone.
    static private var holdsPortrait = false
    /// R103 横屏全屏退出后界面被压在屏幕中段、上下黑边、标签栏悬浮遮标题: the retry below
    /// carried no generation, so a stale landscape retry (scheduled when entering Full Screen)
    /// could fire after the exit's portrait request and put the mask back to landscape-only
    /// while the interface had already turned portrait — the window then kept its landscape
    /// geometry letterboxed in the portrait screen. And a portrait request refused during
    /// the dismissal animation was retried only once, leaving the same stuck geometry.
    /// Every request now bumps the generation; retries and geometry checks act only while
    /// theirs is still the latest, and they keep checking the scene's actual orientation
    /// (bounded) instead of trusting the error callback alone.
    static private var generation = 0

    /// R110 缓存视频全屏返回还是横屏 (R109 实测仍坏): the stuck screenshot is a
    /// portrait canvas with a portrait status bar and the page rotated 90° inside
    /// it — window bounds and interfaceOrientation already read portrait, only the
    /// root view still carries landscape geometry/traits. R109's watchdog checked
    /// window bounds + interfaceOrientation only, so it judged the stuck state
    /// upright and never corrected. Snapshot every link: window, root view bounds,
    /// root traits, transform, device, mask.
    private struct Snapshot {
        var window: CGRect; var root: CGRect; var interface: UIInterfaceOrientation
        var device: UIDeviceOrientation; var verticalCompact: Bool; var rotated: Bool; var maskRaw: UInt
        var stuckGeometry: Bool { root.width > root.height || verticalCompact || rotated }
        var text: String {
            "win=\(Int(window.width))x\(Int(window.height)) root=\(Int(root.width))x\(Int(root.height)) iface=\(interface.rawValue) dev=\(device.rawValue) vCompact=\(verticalCompact) rotated=\(rotated) mask=\(maskRaw)"
        }
    }
    private static func snapshot(_ scene: UIWindowScene) -> Snapshot {
        let window = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
        let root = window?.rootViewController
        let view = root?.viewIfLoaded
        let t = view?.transform ?? .identity
        return Snapshot(window: window?.bounds ?? .zero, root: view?.bounds ?? .zero,
                        interface: scene.interfaceOrientation, device: UIDevice.current.orientation,
                        verticalCompact: root?.traitCollection.verticalSizeClass == .compact,
                        rotated: abs(t.b) > 0.01 || abs(t.c) > 0.01, maskRaw: mask.rawValue)
    }

    static func set(landscape: Bool) {
        generation += 1
        apply(landscape: landscape, generation: generation, attempt: 0)
    }

    private static func apply(landscape: Bool, generation: Int, attempt: Int) {
        guard generation == self.generation, let scene = UIApplication.shared.appWindowScene else { return }
        // R108 播缓存文件退出后现在观看页整体旋转90度: returning upright used to relax the
        // mask straight back to allButUpsideDown, so a refused/ignored portrait geometry
        // request left the interface lying in landscape (tab bar down the left side) with
        // nothing forcing it back. Hold portrait-only until the scene is verified upright,
        // then relax (below).
        mask = landscape ? .landscape : .portrait
        // R92 旋转按钮失灵: diagnostics carry 25 "Rotation refused"
        // (BSActionErrorDomain 1) since 2026-12-18. The update was
        // announced only to the top presented controller reached
        // through `scene.keyWindow`, which SwiftUI scenes do not
        // guarantee; when it is nil nothing is told the mask
        // changed and the geometry request is refused. Announce to
        // the root and every presented controller of the scene's
        // own window, and ask for one concrete orientation.
        let window = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
        var controller = window?.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
        let wanted: UIInterfaceOrientationMask = landscape
            ? (scene.interfaceOrientation == .landscapeLeft ? .landscapeLeft : .landscapeRight)
            : .portrait
        // UIKit calls the error handler on a background queue. @Sendable keeps it off the main actor;
        // without it Swift 6 checks the closure's main-actor isolation at entry and traps (issue #247).
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: wanted)) { @Sendable error in
            Task { @MainActor in
                guard generation == self.generation else { return }
                if attempt >= 20 {
                    Diagnostics.shared.record(.warning, "player", "Rotation refused: \(error.localizedDescription)")
                }
            }
        }
        // The error handler says nothing on success, and a refused request during a
        // presentation/dismissal animation may never be retried by the system: verify the
        // scene actually turned, and re-ask (bounded) while this request is still latest.
        guard attempt < 20 else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 350 : 700))
            guard generation == self.generation, let scene = UIApplication.shared.appWindowScene else { return }
            // Geometry too, not only the reported orientation: the stuck state is a landscape
            // window letterboxed in a portrait screen, which can report portrait already.
            let snap = snapshot(scene)
            let turned = landscape ? scene.interfaceOrientation.isLandscape && snap.window.width >= snap.window.height
                                   : scene.interfaceOrientation.isPortrait && snap.window.height >= snap.window.width && !snap.stuckGeometry
            if turned {
                // Upright verified: relax the temporary portrait-only mask (unless a watch
                // page is holding portrait), so browsing can turn again as before.
                if !landscape, !holdsPortrait, mask == .portrait {
                    mask = .allButUpsideDown
                    let window = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
                    var controller = window?.rootViewController
                    while let current = controller {
                        current.setNeedsUpdateOfSupportedInterfaceOrientations()
                        controller = current.presentedViewController
                    }
                    Diagnostics.shared.record(.info, "player", "orientation upright verified, mask relaxed \(snap.text)")
                }
            } else { apply(landscape: landscape, generation: generation, attempt: attempt + 1) }
        }
    }

    /// Back to portrait when the player closes. Unconditional: even when the mask no longer
    /// says landscape (a watch page's hold, a stale retry), a scene still lying in landscape
    /// geometry must be asked upright again, or the page under it stays letterboxed.
    static func release() {
        if let scene = UIApplication.shared.appWindowScene {
            let snap = snapshot(scene)
            Diagnostics.shared.record(.info, "player", "orientation release \(snap.text)")
            if mask == .landscape || snap.interface.isLandscape || snap.window.width > snap.window.height || snap.stuckGeometry {
                set(landscape: false)
            }
        }
        // R110: watchdog judges root geometry/traits, not window alone (see Snapshot).
        // Stuck geometry inside a portrait window is corrected regardless of how the
        // phone is held; a genuinely landscape interface while held landscape is left.
        // 1.8.49 diagnostics (09a52e51): the stuck state is win=874x402 root=874x402
        // iface=1 (portrait) dev=1 vCompact=true mask=2 — geometry landscape while
        // interface/device already portrait. R110's two conditions both missed it
        // (window not portrait; interface not landscape), so the watchdog never
        // re-asserted and the page lay sideways ~11s until the apply retry landed.
        // Geometry-vs-device mismatch is stuck, whatever interfaceOrientation says.
        // Checks are absolute offsets (0.5/1/2/4/8s), not cumulative sleeps.
        let released = generation
        Task { @MainActor in
            var elapsed = 0.0
            for delay in [0.5, 1.0, 2.0, 4.0, 8.0] {
                try? await Task.sleep(for: .seconds(delay - elapsed))
                elapsed = delay
                guard generation == released, let scene = UIApplication.shared.appWindowScene else { return }
                let snap = snapshot(scene)
                Diagnostics.shared.record(.info, "player", "orientation watchdog \(snap.text)")
                let portraitWindowStuck = snap.window.height >= snap.window.width && snap.stuckGeometry
                let landscapeHeldUpright = snap.interface.isLandscape && !snap.device.isLandscape
                let geometryLandscapeDeviceUpright = snap.window.width > snap.window.height && !snap.device.isLandscape
                if portraitWindowStuck || landscapeHeldUpright || geometryLandscapeDeviceUpright {
                    Diagnostics.shared.record(.warning, "player", "orientation stuck after release, re-asserting portrait \(snap.text)")
                    // Force the root to re-layout under the portrait mask; geometry
                    // request alone was refused/ignored in this state in R106-R109.
                    let window = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
                    window?.rootViewController?.viewIfLoaded?.setNeedsLayout()
                    window?.setNeedsLayout(); window?.layoutIfNeeded()
                    set(landscape: false)
                    return
                }
            }
        }
    }

    /// While a watch page shows, the app stays upright (the page turns to landscape for Full Screen only).
    static func holdPortrait(_ hold: Bool) {
        guard holdsPortrait != hold else { return }
        holdsPortrait = hold
        if mask != .landscape { set(landscape: false) }
    }
}
#else
#if DEBUG
/// QA only: sends a line to the QA server named by the `qaPlayerReport` launch argument.
func qaPlayerPost(_ text: String) {
    guard let address = UserDefaults.standard.string(forKey: "qaPlayerReport"), var parts = URLComponents(string: address) else { return }
    parts.path = "/qa-report"; parts.queryItems = [URLQueryItem(name: "text", value: text)]
    if let url = parts.url { Task.detached { _ = try? await URLSession.shared.data(from: url) } }
}
#endif
/// Full screen inside a SwiftUI view that ignores the safe area, the controller is told it has none,
/// and AVKit then lays its bottom controls into the TV's overscan margin, where focus effects are cut
/// off. This restores the title-safe area for the controls; the video and its overlays still fill the screen.
/// The music video full screen uses it too (T607).
final class TitleSafePlayerController: AVPlayerViewController {
    private static let titleSafe = UIEdgeInsets(top: 60, left: 80, bottom: 60, right: 80)
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let given = view.safeAreaInsets, extra = additionalSafeAreaInsets
        let wanted = UIEdgeInsets(top: max(0, Self.titleSafe.top - (given.top - extra.top)), left: max(0, Self.titleSafe.left - (given.left - extra.left)),
                                  bottom: max(0, Self.titleSafe.bottom - (given.bottom - extra.bottom)), right: max(0, Self.titleSafe.right - (given.right - extra.right)))
        if wanted != extra { additionalSafeAreaInsets = wanted }
    }
    /// With the controls hidden, a Down press is a focus move into the hidden bar, which AVKit takes before any gesture
    /// recognizer sees the press (QA: no recognizer fired). The move is
    /// refused while the bar is hidden and the press goes on to the recognizers; with the bar showing it moves focus as usual.
    var barVisible: () -> Bool = { true }
    /// A live channel list is known: with the bar hidden, Up and Down belong to the channel step too.
    var stepsChannels: () -> Bool = { false }
    var blocksChannelStepping: Bool { quietSelectInProgress || barVisible() }
    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        if quietSelectInProgress, context.focusHeading.contains(.up) || context.focusHeading.contains(.down) { return false }
        if context.focusHeading.contains(.up), stepsChannels() {
            #if DEBUG
            qaPlayerPost("focus up refused (live, bar hidden)")
            #endif
            return false
        }
        if context.focusHeading.contains(.down), stepsChannels() || !barVisible() {
            #if DEBUG
            qaPlayerPost("focus down refused (bar hidden)")
            #endif
            return false
        }
        return super.shouldUpdateFocus(in: context)
    }
    /// A live channel list is known: the centre click opens it. Taken here, on the controller, because the tap
    /// recognizer never saw the press in QA (the channel list did not open); the press is not passed on.
    var onLiveSelect: (@MainActor () -> Void)?
    /// Bilibili with the controls held back: the centre press brings them (set before AVKit handles the press).
    var onQuietSelect: (@MainActor () -> Void)?
    /// A live-list on-demand video (T403): holding the centre press opens the channel list. A timer sees the hold:
    /// AVKit takes a select press before any gesture recognizer does (QA), so a recognizer would never fire.
    var onLiveLongSelect: (@MainActor () -> Void)?
    /// R80: holding Left opens the channel list. A cached X/S live
    /// channel keeps AVKit's bar on the centre press, so the list
    /// needs a press of its own that works with the bar up or hidden;
    /// a short Left keeps its usual meaning (focus/seek).
    var onLiveLongLeft: (@MainActor () -> Void)?
    var backHidesBar = false
    var guardBilibiliSelect = false
    private var quietSelectInProgress = false
    /// Hiding the controls by showsPlaybackControls = false sends AVKit's delegate nothing: the owner is told here (T415).
    var barForcedHidden: (() -> Void)?
    private var backSwallowed = false
    /// The select press being timed: its release (or the list opening) ends the hold.
    private var heldSelectAt: Date?
    private var heldSelectOpened = false
    private var heldLeftAt: Date?
    private var heldLeftOpened = false
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if backHidesBar, presses.contains(where: { $0.type == .menu }), barVisible() {
            backSwallowed = true
            showsPlaybackControls = false
            barForcedHidden?()
            return
        }
        if quietSelectInProgress, !presses.contains(where: { $0.type == .select }) { return }
        // Open the native bar on Select from the bare Bilibili picture. Keep direction focus/steps
        // from treating this same click as navigation while AVKit receives the Select.
        if guardBilibiliSelect, let wake = onQuietSelect, presses.contains(where: { $0.type == .select }) {
            quietSelectInProgress = true
            showsPlaybackControls = true
            wake()
            super.pressesBegan(presses.filter { $0.type == .select }, with: event)
            return
        }
        // The back press took the controls away with showsPlaybackControls = false; AVKit ignores the centre press
        // while it is false, so the bar never came back (T415). Any press but back gives them back first.
        // R32: only the centre/play-pause press wakes the bar; up/down switch
        // episodes or channels without flashing it.
        if backHidesBar, !guardBilibiliSelect, !showsPlaybackControls,
           presses.contains(where: { $0.type == .select || $0.type == .playPause }) { showsPlaybackControls = true }
        #if DEBUG
        for press in presses where press.type == .downArrow || press.type == .rightArrow || press.type == .upArrow || press.type == .select { qaPlayerPost("press \(press.type == .downArrow ? "down" : press.type == .upArrow ? "up" : press.type == .select ? "select" : "right") began") }
        #endif
        if let open = onLiveSelect, presses.contains(where: { $0.type == .select }) {
            #if DEBUG
            qaPlayerPost("gesture live select handler=true (controller)")
            #endif
            open()
            return
        }
        if let wake = onQuietSelect, presses.contains(where: { $0.type == .select }) {
            showsPlaybackControls = true
            wake()
        }
        if onLiveLongSelect != nil, presses.contains(where: { $0.type == .select }) {
            // Only from a hidden bar does a held centre mean the channel list: with it showing, the press (however
            // long) belongs to the bar's own focused control. The press itself wakes AVKit's bar, so whether the
            // bar was hidden is read now, not when the timer fires (T426: the woken bar failed the old check).
            let wasHidden = !barVisible()
            heldSelectAt = Date(); heldSelectOpened = false
            let held = heldSelectAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self, self.heldSelectAt == held, !self.heldSelectOpened, wasHidden else { return }
                self.heldSelectOpened = true
                self.onLiveLongSelect?()
            }
        }
        if onLiveLongLeft != nil, presses.contains(where: { $0.type == .leftArrow }) {
            // Only with no controls showing (full-screen picture): with
            // the bar up, its first control is the channel list button,
            // and Left belongs to the bar.
            let wasHidden = !barVisible()
            heldLeftAt = Date(); heldLeftOpened = false
            let held = heldLeftAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self, self.heldLeftAt == held, !self.heldLeftOpened, wasHidden else { return }
                self.heldLeftOpened = true
                self.onLiveLongLeft?()
            }
        }
        super.pressesBegan(presses, with: event)
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if backSwallowed, presses.contains(where: { $0.type == .menu }) { backSwallowed = false; return }
        if onLiveSelect != nil, presses.contains(where: { $0.type == .select }) { return }
        if presses.contains(where: { $0.type == .select }) {
            let opened = heldSelectOpened
            heldSelectAt = nil; heldSelectOpened = false
            // The hold already opened the list: the release is not AVKit's click (it would pop the bar under the list).
            if opened { return }
        }
        if presses.contains(where: { $0.type == .leftArrow }) {
            let opened = heldLeftOpened
            heldLeftAt = nil; heldLeftOpened = false
            if opened { return }
        }
        if quietSelectInProgress {
            let select = presses.filter { $0.type == .select }
            if !select.isEmpty {
                defer { quietSelectInProgress = false }
                super.pressesEnded(select, with: event)
            }
            return
        }
        super.pressesEnded(presses, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .select }) { heldSelectAt = nil; heldSelectOpened = false }
        if presses.contains(where: { $0.type == .leftArrow }) { heldLeftAt = nil; heldLeftOpened = false }
        if quietSelectInProgress {
            let select = presses.filter { $0.type == .select }
            if !select.isEmpty {
                defer { quietSelectInProgress = false }
                super.pressesCancelled(select, with: event)
            }
            return
        }
        super.pressesCancelled(presses, with: event)
    }
}

struct EpisodeAction {
    let name: String
    let busy: Bool
    /// A live channel of the list it was picked from (#1010).
    var channel = false
    let play: @MainActor () -> Void
}

/// A catalog video's episodes by line, for the transport bar's Episodes menu and the info panel's Episodes tab.
struct EpisodeChoices {
    /// Changes when the video or its episodes do: the info panel's tab is made again then.
    let key: String
    let lines: [(flag: String, episodes: [Episode])]
    let labels: [Episode.ID: String]
    let current: Episode.ID?
    let busy: Bool
    let select: @MainActor (Episode) -> Void
    let panel: @MainActor () -> AnyView
}

/// The list a live channel was picked from, as the info panel's Channel List tab (#1010). `key` changes when the
/// tab is made again.
struct ChannelChoices {
    let key: String
    let panel: @MainActor () -> AnyView
}

/// AVPlayerViewController itself, for its transport-bar menu, where a remote can reach the subtitles and audio.
private struct NativePlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    var subtitles: SubtitleCues? = nil
    var qualities: [StreamQuality] = []
    var quality: Int? = nil
    var choose: @MainActor (Int?) -> Void = { _ in }
    /// The sound tracks AVKit's own Audio menu can't offer (`PlaybackSession.audioChoices`), and the one playing.
    var audio: [UngroupedAudio.Choice] = []
    var audioChoice: CMPersistentTrackID? = nil
    var chooseAudio: @MainActor (CMPersistentTrackID) -> Void = { _ in }
    var live = false
    /// The neighbouring episodes of a catalog video, as transport-bar buttons beside the menus.
    var previous: EpisodeAction? = nil
    var next: EpisodeAction? = nil
    var waiting: PlaybackWaitContent? = nil
    /// SDR to HDR (T270c): the session's converter, and the switch for the Picture menu.
    var enhancer: VideoEnhancer? = nil
    var hdr: Binding<Bool> = .constant(false)
    var info: Binding<Bool> = .constant(false)
    /// The speed picked in the Playback Speed menu, which `setSpeed` makes the player's default rate.
    var speed: Float = 1
    var setSpeed: @MainActor (Float) -> Void = { _ in }
    /// Fill Screen: the picture is cropped to the whole screen rather than fitted inside it, as on iPhone.
    var fills: Binding<Bool> = .constant(false)
    /// The same, as a value: the parent must read it for a toggle from the transport bar to
    /// re-render this view and reach `updateUIViewController` (binding alone never invalidates).
    var fillsValue = false
    /// Subtitle files beside the video (#576); the item's own are in AVKit's Subtitles menu.
    var external: ExternalSubtitles? = nil
    /// The item has subtitle tracks of its own: Subtitle Files says where they are (#1524).
    var ownSubtitles = false
    /// The viewer picked a track (or Off) in AVKit's own Subtitles menu: an external file stops and the choice is remembered.
    var chooseSubtitle: ((AVMediaSelectionOption?, AVMediaSelectionGroup) -> Void)?
    /// AVKit's transport bar appeared or went away (summoning the controls must not close subtitles).
    var controlsChanged: ((Bool) -> Void)?
    /// The source's opening or ending credits playing now, offered as AVKit's Skip button (#256).
    var skip: PlaybackSkip? = nil
    var skipSource: @MainActor () -> Void = {}
    /// The video's own intro and outro times, where it keeps any (#808): set from the menu at the place playing.
    var skipping: EpisodeSkipSettings? = nil
    var setSkipping: @MainActor (EpisodeSkipSettings) -> Void = { _ in }
    var markSkip: @MainActor (_ intro: Bool) -> Void = { _ in }
    /// The part's chapters (Bilibili's 分段章节): a Chapters tab in the info panel.
    var chapters: [PlaybackChapter] = []
    private static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4]
    private static func speedLabel(_ speed: Float) -> String {
        Double(speed).formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
    /// Closes the player on Back until the picture starts. The overlay that takes focus for that loses it
    /// once the transport bar shows (an episode button takes it), and AVKit then keeps the press to itself.
    var exitWhileWaiting: (() -> Void)? = nil
    var episodes: EpisodeChoices? = nil
    var channels: ChannelChoices? = nil
    /// R76: a live-list channel's playlist, as the transport bar's first
    /// control. A looping live-list video keeps AVKit's bar on the centre
    /// press (its seeking), and the channel list was only a held press
    /// and an info-panel tab — neither found. The list button leads the
    /// bar, so the centre press that brings the controls up has it first.
    var channelList: (@MainActor () -> Void)? = nil
    /// A live channel's lines, for the Lines menu (#679), and the one playing.
    var lines: [String] = []
    var line = 0
    var chooseLine: @MainActor (Int) -> Void = { _ in }
    /// Double-click Down and Right on the remote: the next episode, and the video's next line.
    var doubleDown: (@MainActor () -> Void)? = nil
    var doubleRight: (@MainActor () -> Void)? = nil
    /// A Bilibili video's list panel: a click of Left with the bar hidden (the swipes still seek 15 s).
    var doubleLeft: (@MainActor () -> Void)? = nil
    /// Live TV: Up (-1) and Down (+1) with the bar hidden change channel; nil when there is no list to step through.
    var liveStep: (@MainActor (Int) -> Void)? = nil
    /// Live TV: a centre click with the lists closed opens them. AVKit showing its bar on its own does not.
    var liveSelect: (@MainActor () -> Void)? = nil
    /// A live-list on-demand video (T403): the centre click stays AVKit's (the bar and its progress bar, the swipes
    /// seek); holding the centre opens the channel list, the only press that still does.
    var liveLongSelect: (@MainActor () -> Void)? = nil
    /// R80: holding Left opens the channel list (cached X/S live channels).
    var liveLongLeft: (@MainActor () -> Void)? = nil
    /// Live TV from a known playlist: AVKit's own bar and menus stay away. With the bar on, its hidden
    /// show-on-Select handling and its focused controls take the centre press before any gesture recognizer sees it
    /// (QA: Select never reached `selectTap`), so a live channel list could not open; with it off, Select, Up, Down and
    /// the swipes all belong to the player's own recognizers (`liveSelect`, `liveStep`).
    var hidesControls = false
    /// On-demand video: Back with the bar showing hides the bar and stays in the player (T409).
    var backHidesBar = false
    var guardBilibiliSelect = false
    var quietSelect: (@MainActor () -> Void)? = nil
    /// Told when AVKit shows or hides the transport bar, for `titleRow`.
    var transportBar: TransportBarVisibility? = nil
    /// The title's logo and the video's tags, over the transport bar while it shows (#758).
    var titleRow: AnyView? = nil
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, @preconcurrency AVPlayerViewControllerDelegate {
        var host: UIHostingController<AnyView>?; var listed = ""
        var exit: (() -> Void)?
        var subtitles: SubtitleCues?
        var chooseSubtitle: ((AVMediaSelectionOption?, AVMediaSelectionGroup) -> Void)?
        var controlsChanged: ((Bool) -> Void)?
        var transportBar: TransportBarVisibility?
        weak var controller: TitleSafePlayerController?
        #if os(tvOS)
        func playerViewController(_ playerViewController: AVPlayerViewController, didSelect mediaSelectionOption: AVMediaSelectionOption?,
                                  in mediaSelectionGroup: AVMediaSelectionGroup) {
            chooseSubtitle?(mediaSelectionOption, mediaSelectionGroup)
        }
        #endif
        func playerViewController(_ controller: AVPlayerViewController, willTransitionToVisibilityOfTransportBar visible: Bool,
                                  with coordinator: AVPlayerViewControllerAnimationCoordinator) {
            transportBar?.visible = visible
            controlsChanged?(visible)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "qaBilibiliTransport") { qaPlayerPost("bilibili bar visible=\(visible)") }
            #endif
        }
        // Picture in Picture shows only the player's own picture, so AVPlayer draws the subtitles there.
        func playerViewControllerWillStartPictureInPicture(_ controller: AVPlayerViewController) { subtitles?.native = true }
        func playerViewControllerDidStopPictureInPicture(_ controller: AVPlayerViewController) { subtitles?.native = false }
        let back = UITapGestureRecognizer()
        let down = UITapGestureRecognizer(), right = UITapGestureRecognizer(), left = UITapGestureRecognizer()
        var onDoubleDown: (@MainActor () -> Void)?, onDoubleRight: (@MainActor () -> Void)?, onDoubleLeft: (@MainActor () -> Void)?
        var onLiveStep: (@MainActor (Int) -> Void)?
        var onLiveSelect: (@MainActor () -> Void)?
        let selectTap = UITapGestureRecognizer()
        /// Play/Pause while AVKit's controls are off (live, B站 and on-demand video in their bare mode): AVKit ignores the
        /// button then, so it is handled here (T411).
        let playPauseTap = UITapGestureRecognizer()
        @objc private func pressedPlayPause() {
            guard transportBar?.visible != true, let player else { return }
            if player.rate == 0 { player.play() } else { player.pause() }
        }
        @objc private func pressedSelect() {
            #if DEBUG
            qaPlayerPost("gesture live select handler=\(onLiveSelect != nil)")
            #endif
            onLiveSelect?()
        }
        let stepUp = UITapGestureRecognizer(), stepDown = UITapGestureRecognizer()
        @objc private func pressedStepUp() { liveStepped(-1) }
        @objc private func pressedStepDown() { liveStepped(1) }
        private func liveStepped(_ delta: Int) {
            let hidden = transportBar?.visible != true
            #if DEBUG
            qaPlayerPost("gesture live step \(delta) handler=\(onLiveStep != nil) barHidden=\(hidden)")
            #endif
            guard controller?.blocksChannelStepping != true else { return }
            onLiveStep?(delta)
        }
        @objc private func pressedDoubleDown() {
            #if DEBUG
            qaPlayerPost("gesture down2 handler=\(onDoubleDown != nil)")
            #endif
            onDoubleDown?()
        }
        @objc private func pressedDoubleRight() { onDoubleRight?() }
        @objc private func pressedLeft() {
            guard transportBar?.visible != true else { return }
            onDoubleLeft?()
        }
        /// A light swipe on the remote's touch surface jumps 15 s: right forward, left back. Not for a live stream.
        /// Notes whether the transport bar was hidden when the finger touched down: with the bar showing, AVKit's own
        /// scrubbing takes the swipe, and a 15 s jump on top of it would move the picture twice.
        final class TouchSwipe: UISwipeGestureRecognizer {
            var onTouch: (() -> Void)?
            override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { onTouch?(); super.touchesBegan(touches, with: event) }
        }
        let swipeRight = TouchSwipe(), swipeLeft = TouchSwipe()
        var barHiddenAtTouch = true
        weak var player: AVPlayer?
        @objc private func swiped(_ recognizer: UISwipeGestureRecognizer) {
            // A live channel with a list: a swipe right opens the list (and never the player's own menu or a seek).
            if recognizer.direction == .right, let open = onLiveSelect { open(); return }
            guard barHiddenAtTouch else { return }
            seek(by: recognizer.direction == .right ? 15 : -15)
        }
        func seek(by seconds: Double) {
            guard let player, let item = player.currentItem, !item.duration.isIndefinite, item.duration.isNumeric else { return }
            let now = player.currentTime().seconds
            guard now.isFinite else { return }
            let end = item.duration.seconds
            let target = min(max(now + seconds, 0), max(end - 1, 0))
            #if DEBUG
            qaPlayerPost("swipe seek \(Int(now)) -> \(Int(target))")
            #endif
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        #if DEBUG
        /// QA only: reports the playback position every 10 s and any jump of it (a seek) to the QA server.
        final class QAWatch: @unchecked Sendable { var last: (AVPlayerItem?, Double)?; var decade = -1; var token: Any? }
        let qaWatch = QAWatch()
        func watchPosition(_ player: AVPlayer) {
            guard let address = UserDefaults.standard.string(forKey: "qaPlayerReport"), qaWatch.token == nil else { return }
            func post(_ text: String) {
                guard var parts = URLComponents(string: address) else { return }
                parts.path = "/qa-report"; parts.queryItems = [URLQueryItem(name: "text", value: text)]
                if let url = parts.url { Task.detached { _ = try? await URLSession.shared.data(from: url) } }
            }
            nonisolated(unsafe) let watched = player
            let watch = qaWatch
            watch.token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { time in
                let seconds = time.seconds, item = watched.currentItem
                if let last = watch.last, last.0 === item, abs(seconds - last.1) > 3 { post("seekjump \(Int(last.1)) -> \(Int(seconds))") }
                if watch.last?.0 !== item {
                    watch.decade = -1
                    post("item start \(Int(seconds))")
                    // Which stream this is: the fixture's own play id, carried in its address as `ep` (QA streams only).
                    let ep = ((item?.asset as? AVURLAsset)?.url).flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ep" }?.value } ?? "-"
                    post("item ep \(ep)")
                    if ep == "-" { post("item asset \(((item?.asset as? AVURLAsset)?.url.path ?? "none").suffix(40)) \(item?.asset.isKind(of: AVURLAsset.self) == true ? "url" : String(describing: type(of: item?.asset as Any)))") }
                    if let last = watch.last { post("item switch \(Int(last.1)) -> \(Int(seconds))") }
                }
                watch.last = (item, seconds)
                let decade = Int(seconds / 10)
                if decade != watch.decade { watch.decade = decade; post("pos \(decade * 10)") }
            }
        }
        #endif
        override init() {
            super.init()
            for (recognizer, type, action) in [(down, UIPress.PressType.downArrow, #selector(pressedDoubleDown)), (right, .rightArrow, #selector(pressedDoubleRight))] {
                recognizer.allowedPressTypes = [NSNumber(value: type.rawValue)]
                recognizer.numberOfTapsRequired = 2
                // The first click waits out the double-click window, and is dropped when the second one comes: it must not
                // also open the info panel or skip ahead. A single click is delivered after the window, as before.
                recognizer.delaysTouchesBegan = true
                recognizer.cancelsTouchesInView = true
                recognizer.delegate = self
                recognizer.addTarget(self, action: action)
            }
            // A Bilibili video's list: a click of Left, while the bar is hidden (with it showing, Left moves along the bar).
            left.allowedPressTypes = [NSNumber(value: UIPress.PressType.leftArrow.rawValue)]
            // The click is the list's alone: AVKit's own 10 s skip back must not run with it (T364).
            left.cancelsTouchesInView = true
            left.delaysTouchesBegan = true
            left.delegate = self
            left.addTarget(self, action: #selector(pressedLeft))
            for (recognizer, type, action) in [(stepUp, UIPress.PressType.upArrow, #selector(pressedStepUp)), (stepDown, .downArrow, #selector(pressedStepDown))] {
                recognizer.allowedPressTypes = [NSNumber(value: type.rawValue)]
                recognizer.delegate = self
                recognizer.addTarget(self, action: action)
            }
            selectTap.allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
            selectTap.cancelsTouchesInView = false
            selectTap.delegate = self
            selectTap.addTarget(self, action: #selector(pressedSelect))
            playPauseTap.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            playPauseTap.cancelsTouchesInView = false
            playPauseTap.delegate = self
            playPauseTap.addTarget(self, action: #selector(pressedPlayPause))
            swipeRight.direction = .right; swipeLeft.direction = .left
            for swipe in [swipeRight, swipeLeft] {
                swipe.delegate = self; swipe.addTarget(self, action: #selector(swiped))
                swipe.onTouch = { [weak self] in self?.barHiddenAtTouch = self?.transportBar?.visible != true }
            }
            back.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
            back.delegate = self
            back.addTarget(self, action: #selector(pressedBack))
        }
        @objc private func pressedBack() {
            #if DEBUG
            qaPlayerPost("back pressed handler=\(exit != nil)")
            #endif
            exit?()
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
        /// With the bar showing, Left belongs to AVKit (it moves along the bar); the list takes it only when the bar is
        /// hidden. The channel step (Up, Down) too: a live-list video shows its bar like any other video (T403).
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === stepUp || gestureRecognizer === stepDown { return controller?.blocksChannelStepping != true }
            return gestureRecognizer === left || gestureRecognizer === playPauseTap ? transportBar?.visible != true : true
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = TitleSafePlayerController()
        context.coordinator.controller = controller
        controller.player = player
        controller.delegate = context.coordinator
        // SDR to HDR (T270c): while frames are converted, the TV is asked for the converted stream's HLG mode;
        // AVKit keeps applying its own criteria the rest of the time.
        if VideoEnhancement.supportsHDRConversion, let enhancer {
            enhancer.onDisplayChange = {
                Task { @MainActor in
                    if let request = enhancer.displayRequest { HDRDisplay.switchToConverted(rate: request.rate, format: request.format) }
                    else { HDRDisplay.resetConverted() }
                }
            }
        }
        // User 21:34: hide Picture in Picture. The documented switch turns the feature off, not only its button.
        controller.allowsPictureInPicturePlayback = false
        (controller as? TitleSafePlayerController)?.barForcedHidden = { [weak coordinator = context.coordinator] in coordinator?.transportBar?.visible = false }
        controller.barVisible = { [weak coordinator = context.coordinator] in coordinator?.transportBar?.visible ?? true }
        context.coordinator.subtitles = subtitles
        context.coordinator.transportBar = transportBar
        let host = UIHostingController(rootView: overlay)
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        // The overlay uses the whole picture, not the TV's title-safe area.
        host.safeAreaRegions = []
        // The content overlay exists only once the controller's view has loaded.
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
        controller.view.addGestureRecognizer(context.coordinator.back)
        controller.view.addGestureRecognizer(context.coordinator.down)
        controller.view.addGestureRecognizer(context.coordinator.right)
        controller.view.addGestureRecognizer(context.coordinator.left)
        controller.view.addGestureRecognizer(context.coordinator.stepUp)
        controller.view.addGestureRecognizer(context.coordinator.stepDown)
        controller.view.addGestureRecognizer(context.coordinator.selectTap)
        controller.view.addGestureRecognizer(context.coordinator.playPauseTap)
        controller.view.addGestureRecognizer(context.coordinator.swipeRight)
        controller.view.addGestureRecognizer(context.coordinator.swipeLeft)
        #if DEBUG
        context.coordinator.watchPosition(player)
        #endif
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        // Live has no timeline worth scrubbing: keep it at the live edge.
        if controller.requiresLinearPlayback != live { controller.requiresLinearPlayback = live }
        let gravity: AVLayerVideoGravity = fillsValue ? .resizeAspectFill : .resizeAspect
        if controller.videoGravity != gravity { controller.videoGravity = gravity }
        context.coordinator.host?.rootView = overlay
        context.coordinator.exit = exitWhileWaiting
        context.coordinator.chooseSubtitle = chooseSubtitle
        context.coordinator.controlsChanged = controlsChanged
        context.coordinator.player = player
        context.coordinator.swipeRight.isEnabled = !live || liveSelect != nil; context.coordinator.swipeLeft.isEnabled = !live
        if controller.showsPlaybackControls == hidesControls {
            controller.showsPlaybackControls = !hidesControls
            // AVKit does not tell its delegate when the bar is removed this way: the panel and tags follow it (T415).
            if hidesControls { context.coordinator.transportBar?.visible = false }
        }
        context.coordinator.onDoubleDown = doubleDown; context.coordinator.onDoubleRight = doubleRight; context.coordinator.onDoubleLeft = doubleLeft
        context.coordinator.down.isEnabled = false; context.coordinator.right.isEnabled = doubleRight != nil; context.coordinator.left.isEnabled = doubleLeft != nil
        context.coordinator.onLiveStep = liveStep
        context.coordinator.onLiveSelect = liveSelect
        context.coordinator.selectTap.isEnabled = liveSelect != nil
        context.coordinator.stepUp.isEnabled = liveStep != nil; context.coordinator.stepDown.isEnabled = liveStep != nil
        (controller as? TitleSafePlayerController)?.stepsChannels = { [weak coordinator = context.coordinator] in liveStep != nil && coordinator?.transportBar?.visible != true }
        (controller as? TitleSafePlayerController)?.onLiveSelect = liveSelect
        (controller as? TitleSafePlayerController)?.onLiveLongSelect = liveLongSelect
        (controller as? TitleSafePlayerController)?.onLiveLongLeft = liveLongLeft
        (controller as? TitleSafePlayerController)?.backHidesBar = backHidesBar
        (controller as? TitleSafePlayerController)?.guardBilibiliSelect = guardBilibiliSelect
        (controller as? TitleSafePlayerController)?.onQuietSelect = quietSelect
        context.coordinator.back.isEnabled = exitWhileWaiting != nil
        // The episodes and the chapters are tabs in the info panel (swipe down), beside the video's own info.
        let listed = "\(chapters.map(\.start)):\(episodes?.key ?? ""):\(channels?.key ?? "")"
        if context.coordinator.listed != listed {
            context.coordinator.listed = listed
            var tabs: [UIViewController] = []
            if let channels {
                let panel = UIHostingController(rootView: channels.panel())
                panel.title = L10n.text("Channel List")
                panel.sizingOptions = .preferredContentSize
                panel.safeAreaRegions = []
                tabs.append(panel)
            }
            if let episodes {
                let panel = UIHostingController(rootView: episodes.panel())
                panel.title = L10n.text("Episodes")
                // As tall as its content (one row of tiles, with or without the lines beside the title): a set height left
                // a band of empty panel under them.
                panel.sizingOptions = .preferredContentSize
                // No safe-area inset of its own: on an Apple TV the TV's inset pushed the strip down, leaving a gap
                // under the tabs and cutting off the episode titles at its foot.
                panel.safeAreaRegions = []
                tabs.append(panel)
            }
            // Chapters that are AVKit's own markers (PlaybackSession.mark) already have AVKit's Chapters tab; a second
            // one of ours listed them twice.
            if !chapters.isEmpty, player.currentItem?.navigationMarkerGroups.isEmpty ?? true {
                let list = UIHostingController(rootView: PlayerChaptersView(player: player, chapters: chapters))
                list.title = L10n.text("Chapters")
                list.preferredContentSize = CGSize(width: 0, height: 330)
                tabs.append(list)
            }
            controller.customInfoViewControllers = tabs
        }
        var items: [UIMenuElement] = []   // the "…" second level
        var channelListItem: [UIMenuElement] = [], episodeItem: [UIMenuElement] = [], speedItem: [UIMenuElement] = [], pictureItem: [UIMenuElement] = [], subtitleItem: [UIMenuElement] = []
        if let channelList {
            channelListItem.append(UIAction(title: L10n.text("Channel List"), image: UIImage(systemName: "list.bullet")) { _ in channelList() })
        }
        if qualities.count > 1 {
            let choose = choose
            let current = qualities.first { $0.id == quality }?.label ?? L10n.text("Auto")
            let options = [UIAction(title: L10n.text("Auto"), state: quality == nil ? .on : .off) { _ in choose(nil) }]
                + qualities.map { option in UIAction(title: option.label, state: quality == option.id ? .on : .off) { _ in choose(option.id) } }
            items.append(UIMenu(title: L10n.text("Quality") + " · " + current, image: UIImage(systemName: "sparkles.tv"), children: options))
        }
        if audio.count > 1 {
            let chooseAudio = chooseAudio
            let options = audio.map { option in UIAction(title: option.name, state: option.id == audioChoice ? .on : .off) { _ in chooseAudio(option.id) } }
            items.append(UIMenu(title: L10n.text("Audio"), image: UIImage(systemName: "speaker.wave.2"), children: options))
        }
        // Always there (but for live): adding a file by its address starts here (#576).
        if let external, !live { subtitleItem.append(Self.subtitleFilesMenu(external, ownSubtitles: ownSubtitles, presenter: controller)) }
        let skipSource = skipSource
        let skips = skip.map { [UIAction(title: $0.kind == .intro ? L10n.text("Skip Intro") : L10n.text("Skip Outro"), image: UIImage(systemName: "forward.fill")) { _ in skipSource() }] } ?? []
        if controller.contextualActions.map(\.title) != skips.map(\.title) { controller.contextualActions = skips }
        if let skipping, !live { items.append(SkipTimesMenu.make(skipping, set: setSkipping, mark: markSkip)) }
        if !live {
            let setSpeed = setSpeed, speed = speed
            let options = Self.speeds.map { rate in UIAction(title: Self.speedLabel(rate), state: rate == speed ? .on : .off) { _ in setSpeed(rate) } }
            speedItem.append(UIMenu(title: L10n.text("Playback Speed") + " · " + Self.speedLabel(speed), image: UIImage(systemName: "gauge.with.dots.needle.67percent"), children: options))
        }
        if lines.count > 1 {
            let choose = chooseLine, line = line
            items.append(UIMenu(title: L10n.text("Lines"), image: UIImage(systemName: "point.3.connected.trianglepath.dotted"),
                                children: lines.enumerated().map { index, title in
                                    UIAction(title: title, state: index == line ? .on : .off) { _ in choose(index) }
                                }))
        }
        if let previous {
            items.insert(UIAction(title: previous.channel ? L10n.text("Previous Channel") : L10n.text("Previous Episode"), subtitle: previous.name, image: UIImage(systemName: "backward.end.fill"),
                                  attributes: previous.busy ? [.disabled] : []) { _ in previous.play() }, at: 0)
        }
        if let next {
            items.insert(UIAction(title: next.channel ? L10n.text("Next Channel") : L10n.text("Next Episode"), subtitle: next.name, image: UIImage(systemName: "forward.end.fill"),
                                  attributes: next.busy ? [.disabled] : []) { _ in next.play() }, at: previous == nil ? 0 : 1)
        }
        if let episodes {
            // 选集 from the transport bar: line › episode, or the episodes alone when there is one line.
            let select = episodes.select
            func actions(_ list: [Episode]) -> [UIMenuElement] {
                list.map { episode in
                    UIAction(title: episodes.labels[episode.id] ?? EpisodeRow.title(episode.name),
                             attributes: episodes.busy ? [.disabled] : [],
                             state: episode.id == episodes.current ? .on : .off) { _ in
                        if episode.id != episodes.current { select(episode) }
                    }
                }
            }
            let children: [UIMenuElement] = episodes.lines.count == 1 ? actions(episodes.lines[0].episodes)
                : episodes.lines.map { line in
                    let playing = line.episodes.contains { $0.id == episodes.current }
                    return UIMenu(title: line.flag.isEmpty ? L10n.text("Play") : line.flag, subtitle: "\(line.episodes.count)",
                                  image: playing ? UIImage(systemName: "speaker.wave.2.fill") : nil, children: actions(line.episodes))
                }
            let at = (previous == nil ? 0 : 1) + (next == nil ? 0 : 1)
            _ = at
            episodeItem.append(UIMenu(title: L10n.text("Episodes"), image: UIImage(systemName: "rectangle.stack"), children: children))
        }
        do {
            let fills = fills
            // One button between Fit and Fill, showing the one in use (T355): no menu and no on-screen name.
            pictureItem.append(UIAction(title: L10n.text("Picture Size"),
                                        image: UIImage(systemName: fills.wrappedValue ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")) { _ in
                fills.wrappedValue.toggle()
            })
            // SDR to HDR (T270c): Off and the strengths, read when the menu opens.
            if VideoEnhancement.canConvertHDR {
                pictureItem.append(UIMenu(title: L10n.text("Picture"), image: UIImage(systemName: "wand.and.sparkles"),
                                          children: [UIDeferredMenuElement.uncached { $0([PlayerHDR.menuElement()]) }]))
            }
        }
        items.append(SleepTimer.shared.uiMenu(item: .episode, offersEnd: !live))
        let info = info
        items.append(UIAction(title: L10n.text("Show Video Tags"), image: UIImage(systemName: "tag"),
                              state: info.wrappedValue ? .on : .off) { _ in info.wrappedValue.toggle() })
        // First layer: episodes, speed, aspect ratio, subtitles, then "…" with everything else (nothing removed).
        // The subtitle bubble beside "…" is AVKit's own; our Subtitle Files document button goes inside "…" (user 19:16).
        // User 19:19: 选集, 画面比例, (字幕气泡), 调速, "…". AVKit draws its own subtitle bubble after all custom items, so ours run 选集, 画面比例, 调速, "…".
        // User 16:06: the subtitle files are their own icon on the bar, after the speed, no longer inside "…" (T455).
        let first = channelListItem + episodeItem + pictureItem + speedItem + subtitleItem
        let more = items
        items = first + (more.isEmpty ? [] : [UIMenu(title: L10n.text("More"), image: UIImage(systemName: "ellipsis"), children: more)])
        controller.transportBarCustomMenuItems = items
    }

    /// Off and the files, then the chosen one's timing, frame rate and encoding. A file comes from the source (a drive's
    /// folder), a subtitle source, or an address typed with the remote or an iPhone's keyboard; there is no file panel here.
    private static func subtitleFilesMenu(_ external: ExternalSubtitles, ownSubtitles: Bool, presenter: UIViewController) -> UIMenu {
        var files: [UIMenuElement] = [UIAction(title: L10n.text("Off"), state: external.selected == nil ? .on : .off) { _ in external.select(nil) }]
        for entry in external.entries {
            switch entry.state {
            case .ready:
                files.append(UIAction(title: entry.title, state: external.selected == entry.id ? .on : .off) { _ in external.select(entry.id) })
            case .loading:
                files.append(UIAction(title: L10n.text("%@ (loading)", entry.title), attributes: [.disabled]) { _ in })
            case .failed(let reason):
                files.append(UIAction(title: L10n.text("%@: Try Again", entry.title), subtitle: reason) { _ in external.retry(entry.id) })
            }
        }
        // The video's own subtitles are in AVKit's Subtitles menu, not here: looking here, people took them for missing (#1524).
        var children: [UIMenuElement] = [UIMenu(title: ownSubtitles ? L10n.text(Self.ownSubtitlesNote) : "", options: .displayInline, children: files)]
        if !ownSubtitles { children.append(UIAction(title: L10n.text(Self.noOwnSubtitlesNote), attributes: [.disabled]) { _ in }) }
        // Subtitle Settings ahead of Search Online (user 16:06).
        children.append(Self.subtitleSettingsMenu())
        children.append(UIAction(title: L10n.text("Search Online…"), image: UIImage(systemName: "magnifyingglass")) { [weak presenter] _ in
            guard let presenter else { return }
            let host = UIHostingController(rootView: TVSubtitleSearchView(subtitles: external))
            // Over the player, not instead of it: a full-screen modal took the player out of the window and the page
            // under it showed through the dimming (T440). The video stays behind, dimmed.
            host.modalPresentationStyle = .overFullScreen
            host.view.backgroundColor = .clear
            present(host, over: presenter)
        })
        children.append(UIAction(title: L10n.text("Add Subtitles from Address…"), image: UIImage(systemName: "link")) { [weak presenter] _ in
            if let presenter { askAddress(external, from: presenter) }
        })
        if let document = external.document {
            let timing = external.timing
            let shift = { (seconds: Double) in external.setTiming(SubtitleTiming(delay: timing.delay + seconds, scale: timing.scale)) }
            var delay: [UIMenuElement] = [
                UIAction(title: String(format: "%+.1f s", -SubtitleTiming.step), attributes: timing.delay <= SubtitleTiming.delays.lowerBound ? [.disabled] : []) { _ in shift(-SubtitleTiming.step) },
                UIAction(title: String(format: "%+.1f s", SubtitleTiming.step), attributes: timing.delay >= SubtitleTiming.delays.upperBound ? [.disabled] : []) { _ in shift(SubtitleTiming.step) },
            ]
            if !timing.isIdentity { delay.append(UIAction(title: L10n.text("Reset")) { _ in external.setTiming(SubtitleTiming()) }) }
            children.append(UIMenu(title: L10n.text("Subtitle Delay") + " · " + timing.title, image: UIImage(systemName: "clock.arrow.2.circlepath"), children: delay))
            let rates = [UIAction(title: L10n.text("As Made"), state: timing.rate == nil ? .on : .off) { _ in external.setTiming(SubtitleTiming(delay: timing.delay)) }]
                + SubtitleTiming.rates.map { rate in
                    UIAction(title: L10n.text("%@ fps", rate.title), state: timing.rate == rate ? .on : .off) { _ in external.setTiming(SubtitleTiming(delay: timing.delay, scale: rate.scale)) }
                }
            children.append(UIMenu(title: L10n.text("Frame Rate"), image: UIImage(systemName: "film"), children: rates))
            let encodings = SubtitleEncoding.allCases.map { encoding in
                UIAction(title: encoding.title, state: document.encoding == encoding ? .on : .off) { _ in external.read(as: encoding) }
            }
            children.append(UIMenu(title: L10n.text("Text Encoding"), image: UIImage(systemName: "textformat"), children: encodings))
            if document.format.isStyled && !ASSRenderer.isAvailable {
                children.append(UIAction(title: L10n.text("ASS styling and effects show as plain text."), attributes: [.disabled]) { _ in })
            }
        }
        // A file icon, not a speech bubble: AVKit's own Subtitles and Audio button at the end of the bar is a bubble,
        // and two alike sent people into this one looking for the audio tracks.
        return UIMenu(title: L10n.text("Subtitle Files"), image: UIImage(systemName: external.selected == nil ? "doc.text" : "doc.text.fill"), children: children)
    }

    /// Subtitles › Subtitle Settings › size, position, colour, bold, shadow and background, as the same Subtitle Style the
    /// Settings page edits (T452). A change plays at once. Eager, inline sections: tvOS never resolved the deferred
    /// element and showed one empty capsule instead (user 23:06, T457), and inline keeps the sections in this panel.
    private static func subtitleSettingsMenu() -> UIMenu {
        func change(_ edit: @escaping (inout SubtitleStyle) -> Void) { var style = SubtitleStyle.load(); edit(&style); style.save() }
        do {
            let style = SubtitleStyle.load()
            let standard = SubtitleStyle().size
            let sizes = Array(stride(from: SubtitleStyle.sizes.lowerBound.rounded(.up), through: SubtitleStyle.sizes.upperBound, by: 1.0)).map { size in
                UIAction(title: (size / standard).formatted(.percent.precision(.fractionLength(0))), state: abs(style.size - size) < 0.01 ? .on : .off) { _ in change { $0.size = size } }
            }
            let spots = SubtitleSpot.allCases.map { spot in
                UIAction(title: spot.title, state: SubtitleSpot.of(style) == spot ? .on : .off) { _ in change { $0.x = 0.5; $0.y = spot.y } }
            }
            let colors = SubtitleStyle.TextColor.allCases.map { color in
                UIAction(title: color.title, state: style.color == color ? .on : .off) { _ in change { $0.color = color } }
            }
            let edges = SubtitleStyle.Edge.allCases.map { edge in
                UIAction(title: edge.title, state: style.edge == edge ? .on : .off) { _ in change { $0.edge = edge } }
            }
            let backs = SubtitleStyle.Backdrop.allCases.map { back in
                UIAction(title: back.title, state: style.backdrop == back ? .on : .off) { _ in change { $0.backdrop = back } }
            }
            return UIMenu(title: L10n.text("Subtitle Settings"), image: UIImage(systemName: "textformat"), children: [
                UIMenu(title: L10n.text("Size"), options: .displayInline, children: sizes),
                UIMenu(title: L10n.text("Position"), options: .displayInline, children: spots),
                UIMenu(title: L10n.text("Color"), options: .displayInline, children: colors),
                UIAction(title: L10n.text("Bold"), image: UIImage(systemName: "bold"), state: style.bold ? .on : .off) { _ in change { $0.bold.toggle() } },
                UIMenu(title: L10n.text("Shadow"), options: .displayInline, children: edges),
                UIMenu(title: L10n.text("Background"), options: .displayInline, children: backs),
            ])
        }
    }

    static let noOwnSubtitlesNote = "The player found no subtitle tracks inside this video."
    static let ownSubtitlesNote = "The video's own subtitles are under the speech bubble button."

    /// Asks for a subtitle file's address (an SRT, WebVTT or ASS file, or a ZIP archive). The text field takes the
    /// remote's keyboard, dictation, or a nearby iPhone's keyboard, which the system offers by itself.
    private static func askAddress(_ external: ExternalSubtitles, from controller: UIViewController) {
        let alert = UIAlertController(title: L10n.text("Add Subtitles from Address"),
                                      message: L10n.text("An SRT, WebVTT or ASS file, or a ZIP archive of them, up to 8 MB."), preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "https://…"
            field.keyboardType = .URL
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.accessibilityIdentifier = "subtitles.address"
        }
        alert.addAction(UIAlertAction(title: L10n.text("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: L10n.text("Add"), style: .default) { [weak alert, weak controller] _ in
            external.add(address: alert?.textFields?.first?.text ?? "")
            // An address that isn't one is said at once; a download that fails says why in the menu.
            guard let failure = external.importFailure, let controller else { return }
            external.importFailure = nil
            let notice = UIAlertController(title: L10n.text("Subtitles Not Added"), message: failure, preferredStyle: .alert)
            notice.addAction(UIAlertAction(title: L10n.text("OK"), style: .cancel))
            present(notice, over: controller)
        })
        present(alert, over: controller)
    }

    /// Presents `alert` over the player once nothing else is on top of it. A transport-bar menu is still presented
    /// while the action chosen in it runs (and an alert while its button's handler runs), and UIKit refuses a second
    /// presentation then ("already presenting"), so this waits for it to go, up to three seconds.
    private static func present(_ alert: UIViewController, over controller: UIViewController, tries: Int = 12) {
        var top = controller.view.window?.rootViewController ?? controller
        while let next = top.presentedViewController { top = next }
        if controller.view.isDescendant(of: top.view) || tries == 0 {
            top.present(alert, animated: true)
            return
        }
        Task { @MainActor [weak controller] in
            try? await Task.sleep(for: .milliseconds(250))
            if let controller { present(alert, over: controller, tries: tries - 1) }
        }
    }

    private var overlay: AnyView {
        AnyView(ZStack {
            if let enhancer { EnhancedVideoSurface(enhancer: enhancer, fills: fillsValue) }
            if let subtitles { SubtitleOverlay(cues: subtitles, fills: fillsValue) }
            if let titleRow { titleRow }
            if let waiting { waiting.view.transition(PlaybackWaitContent.transition) }
        }
        // In with a fade; out at once, so the first frame replaces the wait with no pause or crossfade.
        .animation(waiting == nil ? nil : .easeInOut(duration: 0.7), value: waiting == nil))
    }
}
#endif

#if os(macOS)
/// The size a new playback window takes for its first picture, like IINA's window-size choices. Keep Last Size (the
/// default) is the window's remembered size, given the picture's shape; the next episode and Fill Window turned off keep
/// the size the viewer has whatever this says.
enum MacPlayerWindowSize: String, CaseIterable, Sendable {
    case keep
    case fitScreen
    case half
    case one
    case oneAndHalf
    case double

    static let key = "macPlayerWindowSize"

    var title: String {
        switch self {
        case .keep: L10n.text("Keep Last Size")
        case .fitScreen: L10n.text("Fit Screen")
        case .half: "0.5×"
        case .one: "1×"
        case .oneAndHalf: "1.5×"
        case .double: "2×"
        }
    }

    /// A multiple of the video's pixel size; nil for Keep Last Size and Fit Screen.
    var scale: CGFloat? {
        switch self {
        case .keep, .fitScreen: nil
        case .half: 0.5
        case .one: 1
        case .oneAndHalf: 1.5
        case .double: 2
        }
    }
}

/// A real document-style window: playback remains independent of library navigation.
@MainActor final class PlayerWindowController: NSObject, NSWindowDelegate {
    /// One for the app: the player window outlives the library window that opened it.
    static let shared = PlayerWindowController()
    private var window: PlaybackWindow?
    private let session = PlaybackSession()
    private var onClose: (() -> Void)?
    private weak var store: Store?
    /// The channel the window was given last, so the store setting the same one again doesn't start it over.
    private var presented: Channel?

    /// Opens, changes and closes the window as `store.playing` changes, for as long as the app runs. The library
    /// window did this, so once it was closed while a video played, the episode the queue moved on to never reached
    /// the player window: its Next and episode list did nothing, and auto-play stopped an episode later (#2107).
    func follow(_ store: Store) {
        guard self.store !== store else { return }
        self.store = store
        track()
    }

    private func track() {
        guard let store else { return }
        let channel = withObservationTracking { store.playing } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
        guard channel != presented else { return }
        if let channel { present(channel, store: store) { [weak store] in store?.playing = nil } } else { close() }
    }

    private func present(_ channel: Channel, store: Store, onClose: @escaping () -> Void) {
        self.onClose = onClose
        presented = channel
        let target: PlaybackWindow
        if let window { target = window }
        else {
            target = PlaybackWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                    backing: .buffered, defer: false)
            target.isReleasedWhenClosed = false
            target.delegate = self
            target.contentMinSize = NSSize(width: 480, height: 320)
            target.collectionBehavior = [.fullScreenPrimary]
            target.backgroundColor = .black
            target.titlebarAppearsTransparent = true
            target.titleVisibility = .hidden
            target.isMovableByWindowBackground = true
            target.center()
            target.setFrameAutosaveName("PlaybackWindow")
            target.session = session
            // A new window: its first picture takes the Default Window Size; later ones keep what the viewer has.
            target.sizesFirstPicture = true
            window = target
        }
        target.title = channel.name
        // The next episode updates the view in place: a new one would rebuild the player view, a flash between episodes.
        let root = DesktopPlaybackRoot(channel: channel, session: session, window: target, store: store)
        if let host = target.contentView as? NSHostingView<DesktopPlaybackRoot> { host.rootView = root }
        else { target.contentView = NSHostingView(rootView: root) }
        startCatalogPlayback(session, channel: channel, store: store)
        target.makeKeyAndOrderFront(nil)
    }

    private func close() { window?.close() }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        (sender as? PlaybackWindow)?.resized(to: frameSize) ?? frameSize
    }

    func windowWillStartLiveResize(_ notification: Notification) { window?.startsDrag() }

    func windowWillClose(_ notification: Notification) {
        presented = nil
        session.stop()
        window?.contentView = nil
        window = nil
        let callback = onClose
        onClose = nil
        callback?()
    }
}

@MainActor final class PlaybackWindow: NSWindow {
    weak var session: PlaybackSession?

    private var scroll = ScrollAxisLock()
    /// The second click of a double-click went to full screen: its mouse-up is not passed on either.
    private var takesMouseUp = false
    /// A single click on the picture toggles playback. The first click of a double-click does too, so the second click
    /// undoes it before the full-screen toggle: a double-click leaves playback as it found it.
    private var clickToggled = false
    private var clickReset: Task<Void, Never>?
    /// The click brought the window forward (from another app or window): it only does that, as in IINA.
    private var clickActivates = false
    /// When the window last became key; the click that made it key can arrive a moment later.
    private var keyAt = ContinuousClock.now

    override func becomeKey() {
        keyAt = .now
        super.becomeKey()
    }

    /// The wheel over the picture sets the volume, as in other players; AVKit's own handling scrubbed the video.
    /// A sideways swipe is still AVKit's, to scrub with (#874). Over the episode list and other panels it still
    /// scrolls them.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp, event.keyCode == 124, arrow.isDown { arrowReleased(skips: true) }
        // A double-click on the picture goes full screen and back, as in QuickTime Player and IINA (#838). Only the second
        // click is taken, down and up. A single click on the picture plays or pauses instead of toggling AVKit's controls.
        if event.type == .leftMouseUp, takesMouseUp { takesMouseUp = false; return }
        if event.type == .leftMouseDown {
            pressedAt = convertPoint(toScreen: event.locationInWindow)
            clickActivates = event.clickCount == 1 && (!isKeyWindow || !NSApp.isActive || keyAt.duration(to: .now) < .milliseconds(300))
            let bare = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
                && isPictureClick(at: event.locationInWindow)
            clickReset?.cancel(); clickReset = nil
            if !bare || event.clickCount > 2 { clickToggled = false }
            if event.clickCount >= 2, bare, clickToggled {
                // The first click of this pair paused or played; put it back before going full screen.
                session?.togglePlayback()
                clickToggled = false
            }
            takesMouseUp = event.clickCount == 2 && bare
            if takesMouseUp { toggleFullScreen(nil); return }
        }
        if event.type == .leftMouseUp, event.clickCount == 1, !clickActivates, let session,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           isPictureClick(at: event.locationInWindow), let pressedAt {
            let up = convertPoint(toScreen: event.locationInWindow)
            // A drag of the window ends in a mouse-up too; only a click in place plays or pauses.
            if hypot(up.x - pressedAt.x, up.y - pressedAt.y) < 4 {
                session.togglePlayback()
                clickToggled = true
                clickReset = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                    self?.clickToggled = false
                }
                return
            }
        }
        if event.type == .scrollWheel, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let session, let hit = contentView?.hitTest(event.locationInWindow), Self.isPicture(hit),
           scroll.axis(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, starts: !event.phase.isDisjoint(with: [.began, .mayBegin]),
                       tracked: !event.phase.isEmpty || !event.momentumPhase.isEmpty) == .vertical {
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.003 : 0.02)
            if delta != 0 {
                session.player.isMuted = false
                session.player.volume = min(1, max(0, session.player.volume + Float(event.isDirectionInvertedFromDevice ? -delta : delta)))
            }
            return
        }
        super.sendEvent(event)
    }

    /// The right arrow: a tap skips ahead, held it plays at the hold speed until it is let go (`KeyHold`, #871).
    private var arrow = KeyHold()
    private var arrowWait: Task<Void, Never>?

    private func arrowPressed(repeated: Bool) {
        // A new press while one is still open: its key-up was lost, so the hold it may have started ends first.
        if !repeated, arrow.isDown { arrowReleased(skips: false) }
        guard arrow.press(repeated: repeated) else { return }
        arrowWait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(KeyHold.delay))
            guard !Task.isCancelled, let self, self.arrow.wait() else { return }
            // The touch-and-hold speed; its Off (#1149) is for the picture, and the key still plays at the standard one.
            let chosen = (UserDefaults.standard.object(forKey: SpeedBoost.key) as? Double).flatMap { SpeedBoost.isOn($0) ? $0 : nil }
            self.session?.setBoost(Float(SpeedBoost(rate: chosen ?? SpeedBoost.standard).rate))
        }
    }

    private func arrowReleased(skips: Bool) {
        arrowWait?.cancel(); arrowWait = nil
        switch arrow.release() {
        case .tap: if skips { session?.skip(10) }
        case .held: session?.setBoost(nil)
        case .stray: break
        }
    }

    /// The key-up goes to whichever window is key by then, so a hold ends here.
    override func resignKey() {
        arrowReleased(skips: false)
        super.resignKey()
    }

    private static func isPicture(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current { if v is AVPlayerView { return true }; current = v.superview }
        return false
    }

    /// The picture and not AVKit's controls over it: their buttons and sliders are controls, on glass platters.
    private static func isBarePicture(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current {
            if v is AVPlayerView { return true }
            if v is NSControl || v is NSVisualEffectView { return false }
            if #available(macOS 26, *), v is NSGlassEffectView { return false }
            current = v.superview
        }
        return false
    }

    /// A click in the picture, not in the title bar: `fullSizeContentView` lays the content under the traffic lights,
    /// so hit-testing alone still finds the picture above `contentLayoutRect`.
    private func isPictureClick(at point: NSPoint) -> Bool {
        guard point.y <= contentLayoutRect.maxY else { return false }
        return contentView?.hitTest(point).map(Self.isBarePicture) == true
    }

    /// The picture's size, once known.
    private var videoSize: NSSize?
    /// The window is new and its first picture takes the Default Window Size (`MacPlayerWindowSize`).
    var sizesFirstPicture = false
    /// Fill Window (#978): the picture fills whatever shape the window has, so the window resizes freely, to any
    /// shape, as in VLC. Turning it off gives the window the picture's shape again and locks it.
    var fillsFrame = false {
        didSet {
            guard fillsFrame != oldValue else { return }
            if !fillsFrame, let videoSize { fit(toVideo: videoSize) }
        }
    }

    /// Where a drag of the window's edge or corner started, and which edges it moves.
    private var drag: (frame: NSRect, mouse: NSPoint, edges: (left: Bool, right: Bool, bottom: Bool, top: Bool))?

    /// Where the last click went down: AppKit starts a drag only after its first step, by when the pointer has moved.
    private var pressedAt: NSPoint?

    func startsDrag() {
        let mouse = pressedAt ?? NSEvent.mouseLocation, margin: CGFloat = 12
        drag = (frame, mouse, (mouse.x <= frame.minX + margin, mouse.x >= frame.maxX - margin,
                               mouse.y <= frame.minY + margin, mouse.y >= frame.maxY - margin))
    }

    /// The size a drag of the window's edge or corner gives it (`windowWillResize`): the picture's shape (#689), so there
    /// are no black bars to drag away, unless Shift is held, which resizes it freely, to any shape, as in IINA. Shift is
    /// checked on every step, so it can be pressed or let go midway. The window keeps the shape itself, not with
    /// `contentAspectRatio`: AppKit reads that once, when a drag starts.
    func resized(to proposed: NSSize) -> NSSize {
        guard inLiveResize, !styleMask.contains(.fullScreen) else { return proposed }
        let flags = (NSApp.currentEvent?.modifierFlags ?? []).union(NSEvent.modifierFlags)
        if flags.contains(.shift) {
            // AppKit's own Shift-drag keeps the window's shape, so the size comes from the pointer instead.
            guard let drag else { return proposed }
            let mouse = NSEvent.mouseLocation, minimum = frameRect(forContentRect: NSRect(origin: .zero, size: contentMinSize)).size
            var size = drag.frame.size
            if drag.edges.right { size.width += mouse.x - drag.mouse.x } else if drag.edges.left { size.width -= mouse.x - drag.mouse.x }
            if drag.edges.top { size.height += mouse.y - drag.mouse.y } else if drag.edges.bottom { size.height -= mouse.y - drag.mouse.y }
            return NSSize(width: max(minimum.width, size.width.rounded()), height: max(minimum.height, size.height.rounded()))
        }
        guard !fillsFrame, let videoSize, videoSize.width > 0, videoSize.height > 0 else { return proposed }
        let ratio = videoSize.width / videoSize.height
        // Compare against the frame at drag start rather than the current snapped `frame`: AppKit computes `proposed`
        // from the pointer's travel since drag start, so comparing against `frame` oscillated between width-led and
        // height-led on every tick of a corner drag.
        let reference = contentRect(forFrameRect: drag?.frame ?? frame).size
        var size = contentRect(forFrameRect: NSRect(origin: .zero, size: proposed)).size
        guard reference.width > 0, reference.height > 0, size.width > 0, size.height > 0 else { return proposed }
        // The side the drag moves more leads and the other follows: an edge moves one side, a corner both.
        if abs(size.width - reference.width) / reference.width >= abs(size.height - reference.height) / reference.height { size.height = size.width / ratio }
        else { size.width = size.height * ratio }
        let minimum = contentMinSize
        if size.width < minimum.width || size.height < minimum.height {
            let up = max(minimum.width / size.width, minimum.height / size.height)
            size.width *= up; size.height *= up
        }
        return frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: size.width.rounded(), height: size.height.rounded()))).size
    }

    /// Sizes the window to the picture, which `resized(to:)` then keeps while it is resized (#689), so there are no black bars to
    /// drag away. A new window's first picture takes the Default Window Size; otherwise a video of the shape the window
    /// already has leaves the size the viewer chose alone. Full screen and a zoomed window are left as they are, and so
    /// is a window the picture fills (#978).
    func fit(toVideo video: NSSize) {
        guard video.width > 0, video.height > 0, video.width.isFinite, video.height.isFinite else { return }
        videoSize = video
        let sizing = sizesFirstPicture
            ? MacPlayerWindowSize(rawValue: UserDefaults.standard.string(forKey: MacPlayerWindowSize.key) ?? "") ?? .keep
            : .keep
        sizesFirstPicture = false
        guard !fillsFrame else { return }
        guard !styleMask.contains(.fullScreen), !isZoomed, let contentView else { return }
        let current = contentView.bounds.size
        guard current.width > 0, current.height > 0 else { return }
        let ratio = video.width / video.height
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? frame
        let chrome = max(0, frame.height - current.height)
        let room = NSSize(width: visible.width, height: max(0, visible.height - chrome))
        guard room.width > 0, room.height > 0 else { return }
        var width: CGFloat, height: CGFloat
        if sizing == .keep {
            // Keep the width the viewer has, as far as the screen allows, and give it the picture's height.
            if abs(current.width / current.height - ratio) / ratio < 0.01 { return }
            width = min(current.width, visible.width * 0.9)
            height = width / ratio
            let fits = visible.height * 0.9 - chrome
            if height > fits { height = fits; width = height * ratio }
        } else if let scale = sizing.scale {
            // A multiple of the video's own pixel size, as in IINA; shrink it to fit the screen when needed.
            width = video.width * scale
            height = video.height * scale
            if width > room.width || height > room.height {
                let down = min(room.width / width, room.height / height)
                width *= down; height *= down
            }
        } else {
            // Fit Screen: the largest size that keeps the video's shape inside the visible frame.
            width = room.width
            height = width / ratio
            if height > room.height { height = room.height; width = height * ratio }
        }
        let minimum = contentMinSize
        if width < minimum.width || height < minimum.height {
            let up = max(minimum.width / width, minimum.height / height)
            width *= up; height *= up
        }
        var target = frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: width.rounded(), height: height.rounded())))
        if abs(target.width - frame.width) < 1, abs(target.height - frame.height) < 1 { return }
        target.origin = NSPoint(x: frame.midX - target.width / 2, y: frame.midY - target.height / 2)
        target.origin.x = min(max(visible.minX, target.origin.x), max(visible.minX, visible.maxX - target.width))
        target.origin.y = min(max(visible.minY, target.origin.y), max(visible.minY, visible.maxY - target.height))
        setFrame(target, display: true, animate: true)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Preserve system commands and text/slider editing inside native controls.
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              !(firstResponder is NSTextView), !(firstResponder is NSSlider) else { return super.performKeyEquivalent(with: event) }
        switch event.keyCode {
        case 49: session?.togglePlayback()
        case 123: session?.skip(event.modifierFlags.contains(.shift) ? -60 : -10)
        case 124:
            if event.modifierFlags.contains(.shift) { session?.skip(60) } else { arrowPressed(repeated: event.isARepeat) }
        case 126: if let player = session?.player { player.volume = min(1, player.volume + 0.05) }
        case 125: if let player = session?.player { player.volume = max(0, player.volume - 0.05) }
        case 53:
            if styleMask.contains(.fullScreen) { toggleFullScreen(nil) }
            else { return super.performKeyEquivalent(with: event) }
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f": toggleFullScreen(nil)
            case "m": session?.player.isMuted.toggle()
            default: return super.performKeyEquivalent(with: event)
            }
        }
        return true
    }
}

/// Auto-hiding chrome driven by real pointer movement and key presses (not hover
/// phases, which AVPlayerView's own overlay and layout passes keep re-firing).
@MainActor @Observable private final class ChromeIdle {
    var visible = true
    private var task: Task<Void, Never>?
    private var monitor: Any?
    private weak var window: NSWindow?

    func attach(_ window: NSWindow) {
        detach()
        self.window = window
        window.acceptsMouseMovedEvents = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return }
                // Ignore synthetic mouse events that carry no movement.
                if event.type == .mouseMoved, abs(event.deltaX) + abs(event.deltaY) < 1 { return }
                self.poke()
            }
            return event
        }
        poke()
    }

    func detach() {
        task?.cancel(); task = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func poke() {
        if !visible { withAnimation(.smooth(duration: 0.25)) { visible = true } }
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.smooth(duration: 0.4)) { self.visible = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
}

/// The faster speed while the right arrow is held, at the top as on iPhone. A view of its own, so a hold redraws
/// only this.
private struct DesktopBoostLabel: View {
    let session: PlaybackSession

    var body: some View {
        if let rate = session.boost {
            HStack(spacing: 6) {
                Text(Self.label(rate))
                // Held lower than asked: the connection can't keep up with the faster speed.
                if let wanted = session.boostWanted { Text(Self.label(wanted)).strikethrough().opacity(0.55) }
                Image(systemName: "forward.fill")
            }
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassSurface(.regular, in: Capsule())
            .padding(.top, 56)
            .frame(maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
            .accessibilityIdentifier("player.boost")
        }
    }

    private static func label(_ speed: Float) -> String {
        Double(speed).formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}

private struct DesktopPlaybackRoot: View {
    let channel: Channel
    let session: PlaybackSession
    let window: PlaybackWindow
    let store: Store
    var body: some View { DesktopPlaybackView(channel: channel, session: session, window: window).environment(store) }
}

private struct DesktopPlaybackView: View {
    @Environment(Store.self) private var store
    let channel: Channel
    @Bindable var session: PlaybackSession
    let window: PlaybackWindow
    @State private var fillsFrame = false
    @State private var floats = false
    @State private var idle = ChromeIdle()
    /// Save Frame in the options (#1342).
    @State private var frames = FrameSaver()
    @State private var showsSkip = false
    @State private var showsEpisodes = false
    @State private var showsChannels = false
    @AppStorage(PlaybackInfo.key) private var showsPlaybackInfo = true
    /// Devices with Yingxia open, for the Play On button; and the one the video was sent to.
    @State private var tvBrowser = PlayOnBrowser()
    @State private var playingOn: String?

    /// Stops the TV and carries on here from where it reached (#749).
    private func playHereFromTV() {
        Task {
            let reached = await CastController.shared.stop()
            playingOn = nil
            if let reached, reached > 0, !session.isLive { await session.player.seek(to: CMTime(seconds: reached, preferredTimescale: 600)) }
            if session.paused { session.togglePlayback() }
        }
    }
    @State private var importsSubtitleFile = false
    @State private var asksSubtitleAddress = false
    @State private var searchesSubtitles = false

    private var showsChrome: Bool { idle.visible || session.error != nil }
    private var waitContent: PlaybackWaitContent? { .make(session, channel: channel, store: store, linesHint: true) }

    var body: some View {
        ZStack(alignment: .top) {
            ZStack {
                Color.black
                let bare = session.isLive || !session.hasTimeline
                // A new player view whenever the controls come or go (see DesktopNativePlayer).
                DesktopNativePlayer(player: session.player, fillsFrame: fillsFrame, live: bare, waiting: waitContent,
                                    subtitles: session.subtitles, allowsPictureInPicture: !session.dolbyVisionFELActive)
                    .id(bare)
                // The SDR to HDR picture covers AVKit's own, under the overlays (T270c).
                EnhancedVideoSurface(enhancer: session.enhancer, fills: fillsFrame)
                SubtitleOverlay(cues: session.subtitles, fills: fillsFrame).ignoresSafeArea()
                SourceSkipButton(session: session)
                DesktopBoostLabel(session: session)
                FrameSaverNotice(saver: frames, top: 60)
                // Under the title bar's buttons and AVKit's row of controls below them (macOS 26), and with them: it
                // goes when they do, so the picture is the viewer's again (#1446).
                Group {
                    if showsPlaybackInfo && session.error == nil && session.showsPicture && playingOn == nil && showsChrome {
                        PlaybackInfoPanel(session: session)
                            .padding(.leading, 16).padding(.top, 96)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: showsChrome)
                if let error = session.error {
                    ErrorState(title: L10n.text("Can't play this right now"), message: error, details: "", symbol: session.errorSymbol,
                               retry: { store.alternateHooks?.resetFailed?(); startCatalogPlayback(session, channel: channel, store: store) },
                               next: store.step(back: false, from: channel, session: session).map { next in (next.title(back: false), "forward.end.fill", { next.go() }) })
                        .padding(28).frame(maxWidth: 460)
                        .glassSurface(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous)).padding()
                        .environment(\.colorScheme, .dark)
                }
                if let playingOn {
                    Color.black
                    if CastController.shared.device?.name == playingOn {
                        CastPanel { playHereFromTV() }
                    } else {
                        PlayOnPlaceholder(receiver: playingOn) {
                            self.playingOn = nil
                            if session.paused { session.togglePlayback() }
                        }
                    }
                }
            }
            topBar
                .opacity(showsChrome ? 1 : 0)
                .allowsHitTesting(showsChrome)
        }
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
        .onChange(of: floats) { _, value in window.level = value ? .floating : .normal }
        .onChange(of: fillsFrame, initial: true) { _, value in window.fillsFrame = value }
        // Each picture that appears (the next episode too) shapes the window; the size arrives a moment after it.
        .task(id: session.showsPicture) {
            guard session.showsPicture else { return }
            for _ in 0..<30 {
                if let size = session.player.currentItem?.presentationSize, size.width > 0, size.height > 0 {
                    window.fit(toVideo: size)
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
            }
        }
        .onChange(of: showsChrome) { _, value in setTrafficLights(visible: value) }
        .onAppear { floats = window.level == .floating; idle.attach(window); tvBrowser.start(); CastController.shared.refresh() }
        // Played here again (Space, say): the other device no longer has it to itself.
        .onChange(of: session.paused) { _, paused in
            guard !paused else { return }
            playingOn = nil
            if CastController.shared.device != nil { Task { await CastController.shared.stop() } }
        }
        .playerEpisodesSheet(isPresented: $showsEpisodes, channel: channel)
        .playerChannelsSheet(isPresented: $showsChannels, channel: channel, session: session)
        .sheet(isPresented: $showsSkip) { EpisodeSkipSettingsView(session: session).environment(store) }
        .onDisappear { idle.detach(); tvBrowser.stop(); CastController.shared.detach() }
        .subtitleImport(files: $importsSubtitleFile, address: $asksSubtitleAddress, search: $searchesSubtitles, subtitles: session.externalSubtitles)
        // A subtitle file dropped on the video shows on it (#576).
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(ExternalSubtitles.handles)
            files.forEach { session.externalSubtitles.add(file: $0) }
            return !files.isEmpty
        }
    }

    /// Title on the left (beside the traffic lights), actions on the right, over a soft scrim.
    private var topBar: some View {
        HStack(spacing: 10) {
            Text(channel.name).font(.headline).lineLimit(1)
                .shadow(color: .black.opacity(0.6), radius: 4)
                .padding(.leading, 86)
            Spacer(minLength: 12)
            // One glass capsule holds the buttons, like a toolbar group: a glass circle each read as loose bubbles.
            HStack(spacing: 2) {
                if session.isLive || !session.hasTimeline {
                    // AVKit's controls are hidden without a timeline (see DesktopNativePlayer), so play, mute and volume live here.
                    barButton(session.paused ? "play.fill" : "pause.fill", L10n.text("Play / Pause (Space)")) { session.togglePlayback() }
                    barButton(session.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", L10n.text("Mute (M)")) { session.player.isMuted.toggle() }
                    // The same player.volume the wheel and arrow keys change; dragging it also unmutes.
                    Slider(value: Binding(
                        get: { session.volume },
                        set: { level in
                            session.player.isMuted = false
                            session.player.volume = level
                        }
                    ), in: 0...1)
                    .frame(width: 72)
                    .help(L10n.text("Volume"))
                    .accessibilityLabel(L10n.text("Volume"))
                } else {
                    barButton("gobackward.10", L10n.text("Back 10 seconds (←)")) { session.skip(-10) }
                    barButton("goforward.10", L10n.text("Forward 10 seconds (→)")) { session.skip(10) }
                }
                if let previous = store.step(back: true, from: channel, session: session) {
                    barButton("backward.end.fill", previous.title(back: true), help: previous.name) { previous.go() }
                        .disabled(previous.busy)
                }
                if let next = store.step(back: false, from: channel, session: session) {
                    barButton("forward.end.fill", next.title(back: false), help: next.name) { next.go() }
                        .disabled(next.busy)
                }
                PlayerEpisodesButton(channel: channel, isPresented: $showsEpisodes) {
                    Image(systemName: PlayerEpisodesSheet.symbol).font(.system(size: 14, weight: .medium))
                        .frame(width: 34, height: 34)
                        .playerBarButton()
                }
                .buttonStyle(.plain)
                PlayerChannelsButton(channel: channel, session: session, isPresented: $showsChannels) {
                    Image(systemName: PlayerChannelsSheet.symbol).font(.system(size: 14, weight: .medium))
                        .frame(width: 34, height: 34)
                        .playerBarButton()
                }
                .buttonStyle(.plain)
                if !tvBrowser.receivers.isEmpty || !CastController.shared.devices.isEmpty {
                    PlayOnButton(channel: channel, session: session, browser: tvBrowser) { receiver in
                        session.player.pause()
                        playingOn = receiver
                    }
                }
                CatalogPlaybackActions(channel: channel, session: session)
                optionsMenu
                barButton("arrow.up.left.and.arrow.down.right", L10n.text("Enter / Exit Full Screen")) { window.toggleFullScreen(nil) }
            }
            .chromeGroup(inset: 2)
        }
        // 6 pt from the side, like AVKit's PiP and volume pills under it, so the right edges line up.
        .padding(.top, 10).padding(.trailing, 6).padding(.bottom, 36)
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        }
    }

    private func barButton(_ symbol: String, _ label: String, help: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 14, weight: .medium)) }
            .buttonStyle(.plain)
            .frame(width: 34, height: 34)
            .playerBarButton()
            .help(help ?? label)
            .accessibilityLabel(label)
    }

    private var optionsMenu: some View {
        DesktopOptionsMenu(channel: channel, session: session, window: window, frames: frames, fillsFrame: $fillsFrame, floats: $floats,
                           showsSkip: $showsSkip,
                           importsSubtitleFile: $importsSubtitleFile, asksSubtitleAddress: $asksSubtitleAddress, searchesSubtitles: $searchesSubtitles)
            .equatable()
    }

    private func setTrafficLights(visible: Bool) {
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.animator().alphaValue = visible ? 1 : 0
        }
    }
}

/// The Mac player's options menu, as a view of its own that is equal to itself while nothing it shows changes. In a
/// live room every chat message evaluates the player's body again; built again with it, an open menu shut the submenu
/// under the pointer, so Quality, Text Size and the others flickered and couldn't be picked (#846).
private struct DesktopOptionsMenu: View, Equatable {
    @Environment(Store.self) private var store
    let channel: Channel
    let session: PlaybackSession
    let window: PlaybackWindow
    let frames: FrameSaver
    @Binding var fillsFrame: Bool
    @Binding var floats: Bool
    @Binding var showsSkip: Bool
    @Binding var importsSubtitleFile: Bool
    @Binding var asksSubtitleAddress: Bool
    @Binding var searchesSubtitles: Bool
    @AppStorage(PlaybackInfo.key) private var showsPlaybackInfo = true

    /// The bindings and settings reach the menu by themselves; only these decide what it is built from.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.session === b.session && a.window === b.window && a.frames === b.frames && a.channel == b.channel
    }

    var body: some View {
        @Bindable var session = session
        Menu {
            Toggle(L10n.text("Loop Playback"), isOn: $session.looping)
            // A series' intro and outro (#1488), with the player's other settings.
            if session.canSkip, !session.isLive { SkipTimesMenuButton(session: session) { showsSkip = true } }
            SleepTimerMenu(item: .episode, offersEnd: !session.isLive)
            Toggle(L10n.text("Fill Window"), isOn: $fillsFrame)
            Toggle(L10n.text("Float on Top"), isOn: $floats)
            Toggle(L10n.text("Show Video Info"), isOn: $showsPlaybackInfo)
            if session.qualities.count > 1 {
                Menu(L10n.text("Quality")) { QualityPicker(session: session) }
            }
            // SDR to HDR (T270c).
            if VideoEnhancement.canConvertHDR { PlayerHDRMenu() }
            Menu(L10n.text("Subtitle Files")) {
                MacSubtitleFiles(subtitles: session.externalSubtitles, addFile: { importsSubtitleFile = true }, addAddress: { asksSubtitleAddress = true },
                                 searchOnline: { searchesSubtitles = true })
            }
            // The frame on screen, to the Pictures folder at the video's own size (#1342).
            Button(L10n.text("Save Frame")) { frames.save(session.player, title: channel.name) }
                .accessibilityIdentifier("player.saveFrame")
            Divider()
            Button(L10n.text("Enter / Exit Full Screen")) { window.toggleFullScreen(nil) }
            Button(L10n.text("Retry")) { startCatalogPlayback(session, channel: channel, store: store) }
            Divider()
            Text(L10n.text("Space: Play / Pause"))
            Text(L10n.text("← / →: Seek 10s · Shift: 60s"))
            Text(L10n.text("↑ / ↓: Volume · M: Mute · F: Full Screen"))
        } label: {
            Image(systemName: "slider.horizontal.3").font(.system(size: 14, weight: .medium))
                .frame(width: 34, height: 34).contentShape(Circle())
        }
            // A borderless menu drew its icon at the leading edge of the circle; a plain one keeps it centred.
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .fixedSize()
            .playerBarButton()
            .help(L10n.text("Playback Options"))
            .accessibilityLabel(L10n.text("Playback Options"))
    }
}

/// The Mac's subtitle-file menu: AVKit's own menu has the item's subtitles, so this one has Off and the files.
private struct MacSubtitleFiles: View {
    let subtitles: ExternalSubtitles
    let addFile: () -> Void
    let addAddress: () -> Void
    let searchOnline: () -> Void
    var body: some View {
        if subtitles.selected != nil { Button(L10n.text("Off")) { subtitles.select(nil) } }
        ExternalSubtitleMenu(subtitles: subtitles, addFile: addFile, addAddress: addAddress, searchOnline: searchOnline)
    }
}

/// AVPlayerView without its controls for live streams. Its controls build a scrubber from the
/// item's duration and seekable range; a live item has an indefinite duration and, at first, no
/// seekable range, and AVKit traps on that range (macOS 27). An IPTV channel is a plain address, so it
/// is only known to be live once its item is ready: the controls wait for a ready item with a finite
/// duration. tvOS avoids it with linear playback.
/// `live` is fixed for a view's life: set to `.none` on a view that has shown its controls,
/// AVKit takes the buttons away but leaves their empty glass platter, which still fades in under the
/// mouse (macOS 27). A view made without controls has no platter.
private struct DesktopNativePlayer: NSViewRepresentable {
    let player: AVPlayer
    let fillsFrame: Bool
    var live = false
    var waiting: PlaybackWaitContent? = nil
    var subtitles: SubtitleCues? = nil
    /// Off while a picture composed from both FEL layers plays: it is made on this device, for this display.
    var allowsPictureInPicture = true
    @MainActor final class Coordinator: NSObject, @preconcurrency AVPlayerViewPictureInPictureDelegate {
        var host: PassthroughHostingView<AnyView>?
        var subtitles: SubtitleCues?
        // Picture in Picture shows only the player's own picture, so AVPlayer draws the subtitles there.
        func playerViewWillStartPicture(inPicture playerView: AVPlayerView) { subtitles?.native = true }
        func playerViewDidStopPicture(inPicture playerView: AVPlayerView) { subtitles?.native = false }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> AVPlayerView {
        let view = DesktopAVPlayerView()
        // The wait lives in the content overlay, under the controls, and lets the mouse through to them.
        // It follows the overlay's frame and sets no size of its own: with NSHostingView's default sizing
        // constraints, its SwiftUI content's size pushed back through the overlay and the whole player was laid
        // out at that size (16 × 130 pt once loading ended, the video a 16 × 9 box).
        if let container = view.contentOverlayView {
            let host = PassthroughHostingView(rootView: overlay)
            host.sizingOptions = []
            host.frame = container.bounds
            host.autoresizingMask = [.width, .height]
            container.addSubview(host)
            context.coordinator.host = host
        }
        // The controls along the foot of the picture, the scrubber as wide as they are, as in QuickTime Player. The
        // floating panel sat over the middle of the picture with a short scrubber; on a wide film it covered faces (#932).
        view.controlsStyle = live ? .none : .inline
        view.player = player
        // No full-screen button of AVKit's own: it took only this view full screen, in a window of AVKit's, without
        // the subtitles drawn over it, the controls above it or the arrow keys' 10 s seek (#750). The
        // window's full screen (the bar's button, F, the green button) keeps them all.
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = allowsPictureInPicture
        context.coordinator.subtitles = subtitles
        view.pictureInPictureDelegate = context.coordinator
        view.showsSharingServiceButton = false
        // Setting `speeds` puts the player back to normal speed, and this view is new whenever the controls come or go,
        // as they do while each next episode loads: pick the speed it played at again (#1015).
        let speed = player.defaultRate
        view.speeds = [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4].map { AVPlaybackSpeed(rate: Float($0), localizedName: "\($0)×") }
        if let picked = view.speeds.first(where: { $0.rate == speed }) { view.selectSpeed(picked) }
        else {
            player.defaultRate = speed
            if player.rate != 0 { player.rate = speed }
        }
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        view.player = player
        view.allowsPictureInPicturePlayback = allowsPictureInPicture
        view.videoGravity = fillsFrame ? .resizeAspectFill : .resizeAspect
        context.coordinator.host?.rootView = overlay
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) { view.player = nil }
    private var overlay: AnyView {
        AnyView(ZStack {
            if let waiting { waiting.view.transition(PlaybackWaitContent.transition) }
        // In with a fade; out at once, so the first frame replaces the wait with no pause or crossfade.
        }.animation(waiting == nil ? nil : .easeInOut(duration: 0.7), value: waiting == nil))
    }
}

/// The Mac player's AVPlayerView. Its controls' top row (Picture in Picture and AirPlay on the left, the volume on the
/// right; macOS 26 and later) goes at the top of the view's safe area, which is only the title bar, or nothing in full
/// screen: it sat behind the player's own row of buttons there. This moves the safe area's top below that row.
private final class DesktopAVPlayerView: AVPlayerView {
    /// The foot of `DesktopPlaybackView`'s top bar (10 pt down, 34 pt buttons), and a gap.
    private static let topBar: CGFloat = 46

    override func layout() {
        if #available(macOS 26, *) {
            let extra = max(0, Self.topBar - (safeAreaInsets.top - additionalSafeAreaInsets.top))
            if additionalSafeAreaInsets.top != extra { additionalSafeAreaInsets.top = extra }
        }
        super.layout()
    }
}

/// A hosting view that draws but never takes the mouse, so AVPlayerView's controls above it keep working.
private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif

#if !os(tvOS)
/// Automatic, or one of the stream's qualities, best first.
struct QualityPicker: View {
    let session: PlaybackSession
    var body: some View {
        Picker(L10n.text("Quality"), selection: Binding(get: { session.quality ?? 0 }, set: { session.choose(quality: $0 == 0 ? nil : $0) })) {
            Text(L10n.text("Auto")).tag(0)
            ForEach(session.qualities) { Text($0.label).tag($0.id) }
        }
        .pickerStyle(.inline)
    }
}
#endif

/// What the player's Previous and Next buttons do: an episode of the video playing, or the file
/// beside the playing one in its Cloud Files folder. Next plays from the queue once it waits there.
struct PlayerStep {
    let name: String
    let busy: Bool
    /// A live channel of the list it was picked from, not an episode or a file (#1010).
    var channel = false
    let go: @MainActor () -> Void

    func title(back: Bool) -> String {
        switch (channel, back) {
        case (true, true): L10n.text("Previous Channel")
        case (true, false): L10n.text("Next Channel")
        case (false, true): L10n.text("Previous Episode")
        case (false, false): L10n.text("Next Episode")
        }
    }
}

extension Store {
    func step(back: Bool, from channel: Channel, session: PlaybackSession) -> PlayerStep? {
        #if os(iOS)
        // Live, iOS only (T468 — TV has its own rail): the neighbours in the playlist the channel was picked from.
        // Not gated on session.isLive (T484): that flag is only set for platform rooms, so an IPTV channel playing from the
        // list had the Channel List button but no Previous / Next beside it.
        if liveIDs.contains(channel.id), liveList.count > 1 {
            let delta = back ? -1 : 1
            let index = liveList.firstIndex { $0.id == channel.id } ?? 0
            let neighbor = liveList[(index + delta + liveList.count) % liveList.count]
            return PlayerStep(name: neighbor.name, busy: false, channel: true) { [weak self] in self?.stepLive(delta) }
        }
        #endif
        if let episode = back ? previousEpisode(before: channel) : nextEpisode(after: channel) {
            return PlayerStep(name: episode.name, busy: resolvingEpisode != nil) { [weak self] in
                if back || !session.playUpcoming() { self?.selectEpisode(episode, from: channel) }
            }
        }
        if swipeActive(channel), let feed = swipeFeed {
            let target = feed.index + (back ? -1 : 1)
            if feed.items.indices.contains(target) {
                return PlayerStep(name: feed.items[target].video.name, busy: feed.busy) { [weak self] in
                    self?.stepSwipe(back ? -1 : 1)
                }
            }
            return nil
        }
        if let file = back ? previousFile(before: channel) : nextFile(after: channel) {
            return PlayerStep(name: file.name, busy: false) { [weak self] in
                if back || !session.playUpcoming() { self?.playing = file }
            }
        }
        return nil
    }
}

/// Shared setup leaves the native AVKit controls and Bilibili resolution intact.
/// `resuming`: the session already plays the channel (back from Picture in Picture), and only its links to the store are
/// made again.
@MainActor private func startCatalogPlayback(_ session: PlaybackSession, channel: Channel, store: Store, resuming: Bool = false) {
    session.recordCachedPlayback = { [weak store] channel, position, duration in
        store?.recordCachedPlayback(channel, position: position, duration: duration)
    }
    session.history = store.playbackHistory
    // The video page's TMDB match names the video for subtitle sources (#576 M2).
    session.externalSubtitles.tmdbKey = { [weak store] channel in
        store?.catalog(for: channel).map { TMDBMatchStore.key(source: $0.client.site.key, video: $0.video.id) }
    }
    session.skipDefaults = store.playbackDefaults
    // R47: before `start`, so the first open already resolves a live
    // spider's proxy line through its `playerContent`.
    session.resolveLiveLine = { [weak store] channel in await store?.resolvedLiveChannel(channel) }
    // R67: a live-list channel carries its source and that source's
    // remembered route into the session, before the first open.
    if channel.historyContext == nil, store.liveIDs.contains(channel.id), !store.liveSourceID.isEmpty {
        session.liveSourceKey = store.liveSourceID
        session.rememberedLine = store.rememberedLiveLine(source: store.liveSourceID)
        session.startTimeout = TimeInterval(store.liveTimeout(source: store.liveSourceID))
    } else {
        session.liveSourceKey = nil
        session.rememberedLine = 0
    }
    session.onLinePlayed = { [weak store] source, line in store?.rememberLiveLine(source: source, line: line) }
    if !resuming { session.start(channel) }
    session.onPlaybackEnded = { [weak store] in
        guard let store, store.autoPlayNext else { return }
        if store.bilibiliEnded(channel) { return }
        if store.telegramEnded(channel) { return }
        if store.swipeEnded(channel) { return }
        if let file = store.nextFile(after: channel) { store.playing = file }
        else if let next = store.nextEpisode(after: channel) { store.selectEpisode(next, from: channel) }
    }
    // Near the end the next episode is resolved and queued, so it plays on without stopping to load.
    session.playsOn = { [weak store] in store?.autoPlayNext == true }
    // A short episode's next one is resolved while it plays (#1021), once its own start is out of the way and its
    // length is known.
    Task { [weak store, weak session] in
        for _ in 0..<6 {
            try? await Task.sleep(for: .seconds(5))
            guard let store, let session, store.playing == channel else { return }
            if session.duration > 0 { return store.resolveNextAhead(after: channel, duration: session.duration) }
        }
    }
    session.upcomingEpisode = { [weak store] in await store?.upcomingEpisode(after: channel) }
    session.onAdvance = { [weak store] next in store?.advance(to: next, from: channel) }
    session.onUnplayableFile = { [weak store, weak session] in
        guard let store, let other = store.transcodedLine(for: channel) else { return nil }
        store.selectEpisode(other, from: channel) { session?.lineSwitchFailed($0) }
        return other.flag
    }
    session.onSourceExhausted = { [weak store, weak session] in
        guard let store else { return false }
        return store.failoverFromPlayer(channel) { session?.lineSwitchFailed($0) }
    }
    // A signed link the server refuses mid-episode (B站's ~20-minute expiry) is asked of the source again, once (T472).
    session.renewLink = { [weak store] playing in await store?.renewedChannel(for: playing) }
}

/// The info panel in a corner of the picture (Settings → Show Video Info, off by default): the video and audio
/// format, the picture's size and frame rate, and the stream's bitrate beside what arrives. It exists only while
/// the switch is on, and reads the playing item once a second, as the session's own sampling does.
struct PlaybackInfoPanel: View {
    let session: PlaybackSession
    @State private var info = PlaybackInfo()
    @State private var sampler = PlaybackInfoSampler()

    private struct Row: Identifiable { let id: String; let text: String }

    var body: some View {
        let rows = [Row(id: "film", text: info.video ?? ""), Row(id: "waveform", text: info.audio ?? ""),
                    Row(id: "speedometer", text: info.network() ?? "")].filter { !$0.text.isEmpty }
        VStack(alignment: .leading, spacing: Metrics.spacing) {
            ForEach(rows) { row in
                HStack(spacing: Metrics.spacing * 2.5) {
                    Image(systemName: row.id).foregroundStyle(.white.opacity(0.55)).frame(width: Metrics.icon)
                    Text(row.text).lineLimit(1)
                }
            }
        }
        .font(.system(size: Metrics.font, weight: .medium)).monospacedDigit()
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, Metrics.padding * 1.3).padding(.vertical, Metrics.padding)
        // The same clear glass card as the start badge (T407), tucked toward the corner.
        #if os(macOS)
        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous))
        #else
        .modifier(ClearGlass(shape: RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous)))
        #endif
        .overlay { RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous).strokeBorder(.white.opacity(0.3), lineWidth: 1) }
        .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
        .opacity(rows.isEmpty ? 0 : 1)
        .animation(.smooth(duration: 0.25), value: rows.map(\.id))
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("player.info")
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func refresh() async {
        guard let next = await sampler.sample(session) else { return }
        if next != info { info = next }
    }

    private enum Metrics {
        #if os(tvOS)
        static let font: CGFloat = 16, spacing: CGFloat = 4, padding: CGFloat = 9, corner: CGFloat = 14, icon: CGFloat = 20
        #else
        static let font: CGFloat = 11.5, spacing: CGFloat = 3, padding: CGFloat = 8, corner: CGFloat = 10, icon: CGFloat = 15
        #endif
    }
}

#if !os(macOS)
/// The video's tags over the seek bar, as MiraPlay shows them: "H265  HDR10  4K  24FPS  ↓2.4MB/s" (#520, #519). Plain
/// white type on the controls' scrim, read once a second while the controls show. On iPhone a tap shows the full info
/// panel (the bitrate, the sound and the download speed) or hides it; on Apple TV they only show (#758).
struct PlaybackBadges: View {
    let session: PlaybackSession
    /// The controls show: only then is the playing item read.
    let active: Bool
    /// R105: cap the row to this width, keeping its right end (the speed
    /// tag) visible; nil is the old fixed-size row (landscape/TV).
    var maxWidth: CGFloat? = nil
    var action: (() -> Void)? = nil
    @State private var sampler = PlaybackInfoSampler()
    @State private var badges: [String] = []

    var body: some View {
        content
            .frame(maxWidth: maxWidth, alignment: .trailing)
            .clipped()
            .opacity(badges.isEmpty ? 0 : 1)
            .animation(.smooth(duration: 0.25), value: badges)
            .task(id: active) {
                while active && !Task.isCancelled {
                    if let info = await sampler.sample(session), info.badges != badges { badges = info.badges }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }

    @ViewBuilder private var content: some View {
        if let action {
            Button(action: action) {
                tags.padding(.vertical, 6).padding(.leading, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Show Video Info"))
            .accessibilityValue(badges.joined(separator: " "))
            .accessibilityIdentifier("player.badges")
        } else {
            tags.allowsHitTesting(false)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("player.badges")
        }
    }

    private var tags: some View {
        HStack(spacing: Metrics.spacing) {
            ForEach(Array(badges.enumerated()), id: \.offset) { _, tag in PlaybackBadge(tag: tag, height: Metrics.height, font: Metrics.font) }
        }
        .fixedSize()
    }

    private enum Metrics {
        #if os(tvOS)
        static let font: CGFloat = 22, spacing: CGFloat = 10, height: CGFloat = 40
        #else
        static let font: CGFloat = 12, spacing: CGFloat = 6, height: CGFloat = 22
        #endif
    }
}

/// One tag in a rounded frame of a fixed height: the user's badge picture (badges-mono.json) when the tag's name
/// matches one, else the tag as text in the same frame, so a row of both looks alike.
struct PlaybackBadge: View {
    let tag: String
    let height: CGFloat
    let font: CGFloat
    @State private var image: UIImage?

    var body: some View {
        let id = PlaybackInfo.badgeImageID(tag)
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(height: height * 0.52)
            } else {
                let label = Text(tag).font(.system(size: font, weight: .semibold)).monospacedDigit().lineLimit(1)
                if tag.hasPrefix("↓") {
                    // The network speed: one fixed width, the widest it reads ("↓888KB/s" or "↓88MB/s"), centred, so the frame
                    // does not grow or shrink as the number or the unit changes and the row beside it does not jump (user 19:17).
                    ZStack {
                        ForEach(["↓888KB/s", "↓88MB/s"], id: \.self) { sizer in
                            Text(sizer).font(.system(size: font, weight: .semibold)).monospacedDigit().lineLimit(1).hidden()
                        }
                        label.multilineTextAlignment(.center)
                    }
                } else { label }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, height * 0.3)
        .frame(height: height)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: height * 0.28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: height * 0.28, style: .continuous).strokeBorder(.white.opacity(0.85), lineWidth: max(1, height / 28)))
        .shadow(color: .black.opacity(0.5), radius: 3)
        .accessibilityElement(children: .ignore).accessibilityLabel(tag)
        .task(id: id) { image = nil; if let id { image = await BadgeImages.shared.image(id) } }
    }
}

/// The badge set's pictures, white glyphs on transparency, fetched one by one from the set's own host on first use and
/// kept in the caches folder. Only the fixed picture address is requested: no title, file name or stream address
/// leaves the device, and a failed fetch leaves the text badge.
actor BadgeImages {
    static let shared = BadgeImages()
    private var memory: [String: UIImage] = [:]
    private var failed: Set<String> = []
    private static let host = "https://streambridge-studio-markers.vercel.app/badges/tint19m/"

    func image(_ id: String) async -> UIImage? {
        guard id.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil else { return nil }
        if let known = memory[id] { return known }
        guard !failed.contains(id) else { return nil }
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("badges-\(id).png")
        if let data = try? Data(contentsOf: file), let picture = UIImage(data: data) { memory[id] = picture; return picture }
        guard let url = URL(string: Self.host + id + ".png") else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 300_000, let picture = UIImage(data: data) else { failed.insert(id); return nil }
            try? data.write(to: file, options: .atomic)
            memory[id] = picture
            return picture
        } catch { failed.insert(id); return nil }
    }
}

/// The title's logo at the bottom left of the picture, as MiraPlay and Apple TV's player show it (#520, #758): TMDB's,
/// when the video's page found the title there. Only what this device already knows; nothing shows otherwise, since the
/// title is in the top row too.
struct PlayerTitleLogo: View {
    let channel: Channel
    /// A phone held upright: a smaller logo.
    var compact = false
    /// R105: a narrower box than the compact/regular one, when the row
    /// shares its width with the badges on a portrait phone.
    var boxWidth: CGFloat? = nil
    @Environment(Store.self) private var store
    @State private var tmdb = TMDBLookup()
    @State private var aspect: CGFloat?

    var body: some View {
        #if os(tvOS)
        let box = CGSize(width: 440, height: 120)
        #else
        let box = compact ? CGSize(width: boxWidth ?? 150, height: 40)
            : CGSize(width: boxWidth ?? 220, height: 56)
        #endif
        // A view even before there is a logo, so the lookup below runs.
        ZStack(alignment: .bottomLeading) {
            Color.clear.frame(width: 0, height: 0)
            if let logo = tmdb.details?.logo {
                let size = Self.fit(aspect ?? 3, in: box)
                TMDBArtwork(url: logo, maxPixels: 800, fill: false, aspect: $aspect)
                    .frame(width: size.width, height: size.height, alignment: .bottomLeading)
                    .shadow(color: .black.opacity(0.45), radius: 6)
                    .opacity(aspect == nil ? 0 : 1)
                    .animation(.smooth(duration: 0.3), value: aspect == nil)
                    .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(false)
        .task(id: store.catalog(for: channel)?.video.id) {
            guard let catalog = store.catalog(for: channel), TMDBLookup.applies(to: catalog.client.site) else { return }
            _ = await tmdb.prepare(key: TMDBMatchStore.key(source: catalog.client.site.key, video: catalog.video.id))
        }
    }

    /// Wide logos fill the width, tall ones the height.
    static func fit(_ aspect: CGFloat, in box: CGSize) -> CGSize {
        let aspect = max(aspect, 0.5)
        return aspect >= box.width / box.height ? CGSize(width: box.width, height: box.width / aspect)
            : CGSize(width: box.height * aspect, height: box.height)
    }
}
#endif

#if os(tvOS)
/// The picture's size under the channel name in the live toast: what the player really holds (the presentation size,
/// or the video track's own size when that reads zero), read once a second, never the size a playlist declares.
/// Empty until the player has a picture.
struct LiveResolutionLine: View {
    let session: PlaybackSession
    @State private var text = ""
    @State private var sampler = PlaybackInfoSampler()

    var body: some View {
        Text(text).font(.callout).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
            .opacity(text.isEmpty ? 0 : 1)
            .accessibilityIdentifier("live.toast.resolution")
            .task {
                while !Task.isCancelled {
                    if let info = await sampler.sample(session), info.width > 0, info.height > 0 {
                        let next = "\(info.width)×\(info.height)"
                        if next != text { text = next }
                    } else if !text.isEmpty { text = "" }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

/// Whether AVKit's transport bar shows, as its delegate is told: the title row over it shows only then.
@MainActor @Observable final class TransportBarVisibility {
    var visible = false
}

/// Over the transport bar while it shows, as on iPhone (#758, #520): the title's logo on the left, beside the scrubber's
/// buttons, and the video's tags on the right, over those buttons. It draws in the content overlay, under AVKit's
/// controls and menus, and takes no focus.
struct TVPlayerTitleRow: View {
    let channel: Channel
    let session: PlaybackSession
    let transportBar: TransportBarVisibility
    /// Show Video Tags rules the tags (T415, T429): off, no tags; on, they come and go with the bar.
    @AppStorage(PlaybackTags.key) private var showsPlaybackInfo = false

    var body: some View {
        let shows = transportBar.visible && session.showsPicture && session.error == nil
        ZStack {
            PlayerTitleLogo(channel: channel)
                .padding(.bottom, Metrics.logoBottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            PlaybackBadges(session: session, active: shows && showsPlaybackInfo)
                .opacity(showsPlaybackInfo ? 1 : 0)
                .padding(.bottom, Metrics.tagsBottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 80)
        .opacity(shows ? 1 : 0)
        .animation(.easeInOut(duration: 0.3), value: shows)
        .allowsHitTesting(false)
    }

    /// From the screen's foot (the overlay ignores the safe area): AVKit's button row over the scrubber spans about
    /// 215 to 280 points up, inside the 80-point title-safe sides.
    private enum Metrics {
        static let logoBottom: CGFloat = 230, tagsBottom: CGFloat = 296
    }
}
#endif

/// Reads what `PlaybackInfo` holds from the playing item: the info panel and the tags over the seek bar each keep one
/// and ask it once a second while they show.
@MainActor final class PlaybackInfoSampler {
    private let formats = PlaybackFormats()

    /// Nil while the item changes under the read; an empty info without an item.
    func sample(_ session: PlaybackSession) async -> PlaybackInfo? {
        guard let item = session.player.currentItem else { return PlaybackInfo() }
        let tracks = item.tracks.filter(\.isEnabled)
        let video = tracks.first { $0.assetTrack?.mediaType == .video }
        let audio = tracks.first { $0.assetTrack?.mediaType == .audio }
        let picture = await formats.describe(video?.assetTrack)
        let sound = await formats.describe(audio?.assetTrack)
        guard !Task.isCancelled, session.player.currentItem === item else { return nil }
        var next = PlaybackInfo()
        let size = item.presentationSize
        next.width = Int(size.width.rounded()); next.height = Int(size.height.rounded())
        if next.width == 0 || next.height == 0 { next.width = picture?.width ?? 0; next.height = picture?.height ?? 0 }
        next.videoCodec = picture?.codec
        next.bitDepth = picture?.bitDepth
        next.transferFunction = picture?.transferFunction
        next.hardwareDecoding = picture?.codec.map(Self.decodesInHardware)
        next.dolbyVisionProfile = picture?.dolbyVisionProfile
        if let asset = item.asset as? AVURLAsset {
            next.droppedDolbyVisionProfile = Remux.droppedDolbyVision(asset.url)
            next.dolbyVisionFELRoute = Remux.dolbyVisionFELRoute(asset.url)
        }
        // The track's own rate; the measured one (a stream that declares none) wanders around it. A streamed MP4 can
        // declare about 1 fps (a 4K drama showed "1FPS"): no video plays that slowly, so then the measured one.
        let measured = Double(video?.currentVideoFrameRate ?? 0)
        let declaredRate = picture?.frameRate.flatMap { $0 >= 5 ? $0 : nil }
        next.frameRate = declaredRate ?? (measured > 0 ? measured : nil)
        next.audioCodec = sound?.codec
        next.sampleRate = sound?.sampleRate
        next.channels = sound?.channels
        // The session's measured rate (the variant's, or the decoded media's), else what the file's tracks declare.
        let declared = (picture?.dataRate ?? 0) + (sound?.dataRate ?? 0)
        next.bitrate = session.transfer.required.map { $0 * 8 } ?? (declared > 0 ? declared : nil)
        next.download = session.transfer.bytesPerSecond
        return next
    }

    private static var hardware: [UInt32: Bool] = [:]

    /// Whether VideoToolbox has a hardware decoder for the format here: HEVC and H.264 on every device, AV1 from the
    /// A17 Pro and M3 on. Dolby Vision asks for its base layer's codec.
    static func decodesInHardware(_ code: UInt32) -> Bool {
        if let known = hardware[code] { return known }
        let base: CMVideoCodecType = switch code {
        case 0x6476_6831, 0x6476_6865, 0x6865_7631: kCMVideoCodecType_HEVC   // dvh1, dvhe, hev1
        case 0x6476_6131, 0x6476_6176, 0x6176_6333: kCMVideoCodecType_H264   // dva1, dvav, avc3
        case 0x6461_7631: 0x6176_3031                                        // dav1: AV1 (av01)
        default: code
        }
        let supported = VTIsHardwareDecodeSupported(base)
        hardware[code] = supported
        return supported
    }
}

/// The formats of the tracks playing, loaded once per track: a stream's tracks change only when its variant does.
@MainActor private final class PlaybackFormats {
    struct Format {
        var codec: UInt32?
        var transferFunction: String?
        /// From the sample description's dvcC/dvvC/dvwC box: profile 8 rides on an hvc1 entry.
        var dolbyVisionProfile: Int?
        var width = 0, height = 0
        var frameRate: Double?
        var sampleRate: Double?
        var channels: Int?
        var bitDepth: Int?
        /// Bits per second the track declares.
        var dataRate: Double?
    }
    private var known: [(track: AVAssetTrack, format: Format)] = []

    func describe(_ track: AVAssetTrack?) async -> Format? {
        guard let track else { return nil }
        if let hit = known.first(where: { $0.track === track }) { return hit.format }
        guard let (descriptions, frameRate, dataRate) = try? await track.load(.formatDescriptions, .nominalFrameRate, .estimatedDataRate) else { return nil }
        var format = Format()
        if let description = descriptions.first {
            format.codec = CMFormatDescriptionGetMediaSubType(description)
            format.transferFunction = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            if let atoms = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
                let box = ["dvcC", "dvvC", "dvwC"].lazy.compactMap { atoms[$0] }.first
                let config = box as? Data ?? (box as? [Data])?.first
                format.dolbyVisionProfile = config.flatMap(PlaybackInfo.dolbyVisionProfile(config:))
            }
            if CMFormatDescriptionGetMediaType(description) == kCMMediaType_Video {
                let dimensions = CMVideoFormatDescriptionGetDimensions(description)
                format.width = Int(dimensions.width); format.height = Int(dimensions.height)
                format.bitDepth = (CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber)?.intValue
            }
            if let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                format.sampleRate = stream.mSampleRate > 0 ? stream.mSampleRate : nil
                format.channels = stream.mChannelsPerFrame > 0 ? Int(stream.mChannelsPerFrame) : nil
            }
        }
        format.frameRate = frameRate > 0 ? Double(frameRate) : nil
        format.dataRate = dataRate > 0 ? Double(dataRate) : nil
        // The video and audio tracks playing now, and the ones before a variant switch.
        known = Array(([(track, format)] + known).prefix(4))
        return format
    }
}

#if os(tvOS)
/// Apple TV's Chapters tab in the player's info panel (swipe down): the part's chapters as a row of frames with their
/// start and title, as Bilibili's TV clients list parts; the one playing is marked. Choosing one plays from its start.
struct PlayerChaptersView: View {
    let player: AVPlayer
    let chapters: [PlaybackChapter]
    @State private var now: Double = 0
    @FocusState private var focused: Int?

    private var playing: Int? { chapters.lastIndex { $0.start <= now + 0.5 } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 36) {
                    ForEach(Array(chapters.enumerated()), id: \.offset) { index, chapter in
                        Button {
                            player.seek(to: CMTime(seconds: chapter.start, preferredTimescale: 600))
                            player.play()
                        } label: { tile(chapter, number: index + 1, current: index == playing) }
                            .buttonStyle(.borderless)
                            .focused($focused, equals: index)
                            .id(index)
                            .accessibilityIdentifier("player.chapter")
                    }
                }
                .padding(.horizontal, 80).padding(.vertical, 28)
            }
            .scrollClipDisabled()
            .defaultFocus($focused, playing ?? 0)
            .task {
                now = player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0
                if let playing { proxy.scrollTo(playing, anchor: .center) }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    let time = player.currentTime().seconds
                    if time.isFinite { now = time }
                }
            }
        }
    }

    private func tile(_ chapter: PlaybackChapter, number: Int, current: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Color.white.opacity(0.08).aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    if let image = chapter.image {
                        PosterImage(url: image, headers: Bilibili.imageHeaders)
                    } else {
                        Text("\(number)").font(.system(size: 54, weight: .bold)).foregroundStyle(.white.opacity(0.35))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    Text(EpisodeSkipSettings.formatTime(chapter.start)).font(.system(size: 20, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous)).padding(8)
                }
                .hoverEffect(.highlight)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if current { Image(systemName: "play.fill").font(.system(size: 18)).foregroundStyle(BilibiliMark.pink) }
                Text(chapter.title.isEmpty ? L10n.text("Chapter %lld", number) : chapter.title)
                    .font(.system(size: 24, weight: current ? .semibold : .regular)).lineLimit(2)
                    .foregroundStyle(current ? BilibiliMark.pink : .white)
            }
        }
        .frame(width: 320)
    }
}
#endif

#if !os(tvOS)
/// Save Frame in the player's options (#1342, #1332): the frame on screen at the video's own size, to Photos on iPhone and
/// iPad and to the Pictures folder on the Mac, for a wallpaper, say. It is taken from the decoded picture, not the
/// screen, so the controls and subtitles stay out of it, and an HDR frame is saved as HDR.
@MainActor @Observable final class FrameSaver {
    enum Outcome: Equatable {
        case saved(String)
        case failed(String)
    }
    private(set) var busy = false
    /// Said over the picture for a moment.
    private(set) var outcome: Outcome?
    @ObservationIgnored private var clearTask: Task<Void, Never>?

    func save(_ player: AVPlayer, title: String) {
        guard !busy, let item = player.currentItem else { return }
        busy = true
        let position = item.currentTime().seconds
        Task {
            var result = Outcome.failed(L10n.text("Couldn't save this frame"))
            if let frame = await Self.frame(of: item, paused: player.rate == 0) {
                nonisolated(unsafe) let pixels = frame
                let encoded = await Task.detached(priority: .userInitiated) { Self.encode(pixels) }.value
                if let encoded { result = await Self.keep(encoded.data, named: Self.fileName(title, at: position, type: encoded.type)) }
            }
            busy = false
            show(result)
        }
    }

    private func show(_ result: Outcome) {
        withAnimation(.easeOut(duration: 0.2)) { outcome = result }
        clearTask?.cancel()
        clearTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { outcome = nil }
        }
    }

    /// The frame showing now, from an output added for this one ask and taken off again. A paused video decodes nothing
    /// new for it, so the same moment is asked for once more.
    private static func frame(of item: AVPlayerItem, paused: Bool) async -> CVPixelBuffer? {
        let output = AVPlayerItemVideoOutput(outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            // The source's own colors and range (HDR too), not a conversion to HD video's.
            AVVideoAllowWideColorKey: true,
        ])
        item.add(output)
        defer { item.remove(output) }
        for attempt in 0..<20 {
            if let buffer = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil) { return buffer }
            if attempt == 2, paused { await item.seek(to: item.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// HEIF in the frame's own color space: 10 bits for HDR (PQ or HLG), else 8. JPEG where HEIF can't be written.
    nonisolated private static func encode(_ buffer: CVPixelBuffer) -> (data: Data, type: String)? {
        let image = CIImage(cvPixelBuffer: buffer)
        let context = CIContext()
        let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
        let hdr: CFString? = transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String ? CGColorSpace.itur_2100_PQ
            : transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String ? CGColorSpace.itur_2100_HLG : nil
        if let hdr, let space = CGColorSpace(name: hdr), let data = try? context.heif10Representation(of: image, colorSpace: space, options: [:]) {
            return (data, "heic")
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let quality = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95]
        if let data = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space, options: quality) { return (data, "heic") }
        return context.jpegRepresentation(of: image, colorSpace: space, options: quality).map { ($0, "jpg") }
    }

    /// `Title 12.34.heic`: the video's name and where in it the frame is.
    private static func fileName(_ title: String, at seconds: Double, type: String) -> String {
        let name = title.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard seconds.isFinite, seconds >= 0 else { return "\(name.isEmpty ? "XiMPlayer" : name).\(type)" }
        let whole = Int(seconds)
        let time = whole >= 3600 ? String(format: "%d.%02d.%02d", whole / 3600, whole / 60 % 60, whole % 60) : String(format: "%d.%02d", whole / 60, whole % 60)
        return "\(name.isEmpty ? "XiMPlayer" : name) \(time).\(type)"
    }

    #if os(iOS)
    private static func keep(_ data: Data, named name: String) async -> Outcome {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { return .failed(L10n.text("Allow Yingxia to add photos in Settings, then try again.")) }
        do {
            try await addToPhotos(data, named: name)
            return .saved(L10n.text("Saved to Photos"))
        } catch {
            return .failed(L10n.text("Couldn't save this frame"))
        }
    }

    /// Photos runs the change on its own queue: the closure must not belong to the main actor.
    nonisolated private static func addToPhotos(_ data: Data, named name: String) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
        }
    }
    #else
    private static func keep(_ data: Data, named name: String) async -> Outcome {
        guard let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first else {
            return .failed(L10n.text("Couldn't save this frame"))
        }
        var url = folder.appending(path: name)
        let stem = url.deletingPathExtension().lastPathComponent, type = url.pathExtension
        var copy = 2
        while FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            url = folder.appending(path: "\(stem) \(copy).\(type)"); copy += 1
        }
        do {
            try data.write(to: url, options: .atomic)
            return .saved(L10n.text("Saved to Pictures"))
        } catch {
            return .failed(L10n.text("Couldn't save this frame"))
        }
    }
    #endif
}

/// What Save Frame did, over the picture for a moment.
struct FrameSaverNotice: View {
    let saver: FrameSaver
    var top: CGFloat = 24

    var body: some View {
        Group {
            if let outcome = saver.outcome {
                let (text, symbol) = switch outcome {
                case .saved(let text): (text, "checkmark.circle.fill")
                case .failed(let text): (text, "exclamationmark.triangle.fill")
                }
                Label(text, systemImage: symbol)
                    .font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassSurface(.regular, in: Capsule())
                    .environment(\.colorScheme, .dark)
                    .padding(.horizontal, 24)
                    .padding(.top, top)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("player.frameSaved")
            }
        }
        #if os(iOS)
        .sensoryFeedback(trigger: saver.outcome) { _, new in
            switch new {
            case .saved?: .success
            case .failed?: .error
            case nil: nil
            }
        }
        #endif
    }
}
#endif


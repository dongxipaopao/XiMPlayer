import SwiftUI
import AVKit
import TVCore
import VideoToolbox
#if os(macOS)
import IOKit.pwr_mgt
#endif

@MainActor @Observable final class PlaybackSession: SkipTimesEditing {
    /// A queue, so the next episode can wait behind this one and play straight on.
    let player: AVQueuePlayer
    /// SDR to HDR: converts frames on the GPU and draws them over AVKit's picture while the switch is on (T270c).
    let enhancer: VideoEnhancer
    /// The video player's volume, remembered across launches. Every change goes through the KVO observer below:
    /// AVKit's own slider, the Mac wheel and arrow keys, and the Sleep Timer's fade (which restores its starting level).
    private static func storedVolume() -> Float {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "playerVolume") != nil else { return 1 }
        return Float(min(1, max(0, defaults.double(forKey: "playerVolume"))))
    }

    #if os(macOS)
    /// Keeps the Mac from dimming, starting the screen saver and locking while a video plays (#565).
    private let displayAwake = DisplayAwake()
    #endif
    var history = PlaybackHistory.shared
    var skipDefaults = UserDefaults.standard
    @ObservationIgnored var recordCachedPlayback: ((Channel, Double, Double) -> Void)?
    private var historyContext: PlaybackHistoryContext?
    /// This player's last saved position, independent of history imported from another device. A paused player
    /// must not write its old episode back just because iCloud replaced the shared history entry meanwhile.
    @ObservationIgnored private var lastHistoryPosition: Double?
    private var pendingResume: Double?
    /// Where the item was asked to open (`seekAhead`), until it is ready.
    @ObservationIgnored private var soughtAhead: Double?
    private var restoringPosition = false
    private(set) var restoredPosition: Double?
    private(set) var requestedResumePosition: Double?
    private(set) var skipSettings = EpisodeSkipSettings()
    private(set) var position: Double = 0
    /// Whether the picture playing is composed from both layers of a Dolby Vision FEL title. While it is,
    /// picture in picture and AirPlay are unavailable (`MobilePlayerView` hides them, external playback is off).
    private(set) var dolbyVisionFELActive = false
    private(set) var duration: Double = 0
    private var skipScope: String?
    /// The title whose speed the player keeps: another title starts at the speed set in Settings › Playback.
    @ObservationIgnored private var speedScope: String?
    private var skipPass = EpisodeSkipPass()
    private var editingSkip = false
    private var resumeAfterEditing = false
    private var seekingSegment = false
    /// The source's opening and ending credits for this episode (the play result's `skips`), and the one playing now,
    /// which the player offers to skip.
    private(set) var sourceSkips: [PlaybackSkip] = []
    private(set) var skipOffer: PlaybackSkip?
    private var skippedSource = Set<PlaybackSkip>()
    /// What the player says about the viewer's intro and outro times (#1003): the intro it just skipped, which Undo
    /// plays after all, or the seconds left before it skips the outro, which Cancel keeps.
    enum SkipNotice: Equatable {
        case introSkipped(from: Double)
        case outroIn(seconds: Int)
    }
    private(set) var skipNotice: SkipNotice?
    private var introNoticeUntil: Date?
    /// How long the intro's notice stays.
    private static let introNoticeLength: TimeInterval = 6
    /// The episode's chapters (Bilibili's 分段章节), for the player's Chapters menu and Apple TV's chapter markers.
    private(set) var chapters: [PlaybackChapter] = []
    /// The Bilibili part playing, whose progress goes back to the signed-in account.
    private var bilibiliPart: BilibiliAPI.Part?

    /// Skips the source's credits playing now: to their end, or for ending credits that run out the video, to the end.
    func skipSourceSegment() {
        guard let skip = skipOffer, let item, item.status == .readyToPlay else { return }
        skippedSource.insert(skip)
        skipOffer = nil
        let length = item.duration.seconds
        let target = length.isFinite && skip.end >= length - 1 ? max(0, length - 0.05) : skip.end
        Diagnostics.shared.record(.info, "player", "skip source \(skip.kind.rawValue) to=\(Int(target))")
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Plays the intro after all, from where it was skipped.
    func undoIntroSkip() {
        guard case .introSkipped(let from) = skipNotice else { return }
        skipNotice = nil; introNoticeUntil = nil
        Diagnostics.shared.record(.info, "player", "skip intro undone")
        jump(to: from)
    }

    /// Plays this episode's outro rather than skipping it.
    func keepOutro() {
        skipPass.keepOutro()
        skipNotice = nil
        Diagnostics.shared.record(.info, "player", "skip outro kept")
    }

    private func showIntroSkipped(from time: Double) {
        skipNotice = .introSkipped(from: time)
        introNoticeUntil = Date().addingTimeInterval(Self.introNoticeLength)
    }

    /// The intro's notice until it times out, else the outro's countdown; assigned only when it changes.
    private func updateSkipNotice(time: Double, duration: Double) {
        var notice = skipNotice
        if case .introSkipped = notice, (introNoticeUntil ?? .distantPast) <= Date() { notice = nil; introNoticeUntil = nil }
        if case .introSkipped = notice {} else {
            notice = skipPass.outroCountdown(time: time, duration: duration, settings: skipSettings)
                .map { .outroIn(seconds: max(1, Int($0.rounded(.up)))) }
        }
        if notice != skipNotice { skipNotice = notice }
    }

    /// Plays from `seconds`, as a chapter in the Chapters menu does.
    func jump(to seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// The source's credits: skipped by themselves when the viewer has intros and outros skipped and set no times of
    /// their own for this video; otherwise offered while they play.
    private func updateSourceSkip(time: Double) {
        let current = PlaybackSkip.current(sourceSkips, at: time).flatMap { skippedSource.contains($0) ? nil : $0 }
        if current != skipOffer { skipOffer = current }
        guard current != nil, player.rate > 0, skipSettings.enabled, skipSettings.introEnd == 0, skipSettings.outroLength == 0 else { return }
        skipSourceSegment()
    }

    /// A Bilibili part's chapters and subtitle files, asked for once its picture is on its way so its start never waits.
    private func loadPartExtras(_ channel: Channel, generation activeGeneration: UUID) {
        guard let part = channel.bilibiliPart else { return }
        Task { [weak self] in
            guard let info = try? await BilibiliAPI.playerInfo(part), let self, self.generation == activeGeneration else { return }
            self.chapters = info.chapters
            // No chapter markers on the item for Apple TV: AVKit's Chapters tab opened on Down and took it from the
            // Up/Down steps between Bilibili videos. The chapters stay for the Chapters menu on the other platforms.
            if !info.subtitles.isEmpty { self.externalSubtitles.offer(info.subtitles, automatic: info.uploaded) }
        }
    }

    #if os(tvOS)
    /// Chapters as AVKit's own chapter markers, which the Apple TV's scrubber shows and steps through.
    private static func mark(_ chapters: [PlaybackChapter], on item: AVPlayerItem) {
        guard !chapters.isEmpty else { return }
        let markers = chapters.map { chapter in
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = chapter.title as NSString
            title.extendedLanguageTag = "und"
            return AVTimedMetadataGroup(items: [title], timeRange: CMTimeRange(start: CMTime(seconds: chapter.start, preferredTimescale: 600),
                                                                                  end: CMTime(seconds: chapter.end, preferredTimescale: 600)))
        }
        item.navigationMarkerGroups = [AVNavigationMarkersGroup(title: nil, timedNavigationMarkers: markers)]
    }
    #endif

    func beginEditingSkip() {
        editingSkip = true
        resumeAfterEditing = player.rate > 0
        player.pause()
    }

    func endEditingSkip() {
        editingSkip = false
        if resumeAfterEditing { player.play() }
        resumeAfterEditing = false
    }

    func applySkipSettings(_ settings: EpisodeSkipSettings) {
        guard let skipScope else { return }
        settings.save(scope: skipScope, defaults: skipDefaults)
        skipSettings = settings
        skipPass = EpisodeSkipPass()
    }

    /// Whether this video keeps skip times: one from a source, not a live channel or a lone address.
    var canSkip: Bool { skipScope != nil }
    var skipPosition: Double { position }
    var skipDuration: Double { duration }

    /// The intro ends, or the outro starts, where the picture is now (#808): Apple TV has no keyboard for a time.
    /// A place the rules refuse (an intro past five minutes, say) changes nothing.
    /// Where the saved skip times fall on the video, in seconds: the intro's end and the outro's start. The scrubber
    /// shows them as marks, so the times set for a title can be seen on the bar.
    var skipMarks: [Double] {
        guard canSkip, skipSettings.enabled, duration > 0 else { return [] }
        var marks: [Double] = []
        if skipSettings.introEnd > 0, skipSettings.introEnd < duration { marks.append(skipSettings.introEnd) }
        if skipSettings.outroLength > 0, duration - skipSettings.outroLength > 0 { marks.append(duration - skipSettings.outroLength) }
        return marks
    }

    #if os(tvOS)
    /// The Apple TV's scrubber shows AVKit's own markers, so the skip times become two markers on it. Not used when the
    /// video has chapters of its own, which are markers already.
    @ObservationIgnored private var skipMarkKey = ""
    private func refreshSkipMarkers(_ item: AVPlayerItem) {
        guard chapters.isEmpty else { return }
        let marks = skipMarks
        let key = marks.map { String(Int($0)) }.joined(separator: ",")
        guard key != skipMarkKey else { return }
        skipMarkKey = key
        let titles = [L10n.text("Intro Ends Here"), L10n.text("Outro Starts Here")]
        let groups: [AVTimedMetadataGroup] = marks.enumerated().map { index, time in
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = (marks.count == 2 || skipSettings.introEnd > 0 ? titles[index] : titles[1]) as NSString
            title.extendedLanguageTag = "und"
            let start = CMTime(seconds: time, preferredTimescale: 600)
            return AVTimedMetadataGroup(items: [title], timeRange: CMTimeRange(start: start, duration: CMTime(seconds: 1, preferredTimescale: 600)))
        }
        item.navigationMarkerGroups = groups.isEmpty ? [] : [AVNavigationMarkersGroup(title: nil, timedNavigationMarkers: groups)]
    }
    #endif

    func markSkip(intro: Bool) {
        guard let item = player.currentItem,
              let settings = skipSettings.marking(intro: intro, at: player.currentTime().seconds, duration: item.duration.seconds) else { return }
        applySkipSettings(settings)
    }

    private func updateSkipping(_ item: AVPlayerItem) {
        let time = player.currentTime().seconds
        position = time.isFinite ? max(0, time) : 0
        let length = item.duration.seconds
        duration = length.isFinite ? max(0, length) : 0
        #if os(tvOS)
        refreshSkipMarkers(item)
        #endif
        guard skipScope != nil, !editingSkip, !seekingSegment, pendingResume == nil, !restoringPosition,
              item.status == .readyToPlay else { return }
        updateSourceSkip(time: time)
        updateSkipNotice(time: time, duration: length)
        var pass = skipPass
        guard let target = pass.target(time: time, duration: length, playing: player.rate > 0, settings: skipSettings) else {
            skipPass = pass
            return
        }
        guard item.seekableTimeRanges.contains(where: { CMTimeRangeContainsTime($0.timeRangeValue, time: CMTime(seconds: target, preferredTimescale: 600)) }) else { return }
        skipPass = pass
        // The intro skipped says so, with Undo, rather than jump without a word; the outro had its countdown.
        if time < skipSettings.introEnd, target == skipSettings.introEnd { showIntroSkipped(from: time) } else { skipNotice = nil }
        seekingSegment = true
        let activeGeneration = generation
        Diagnostics.shared.record(.info, "player", "skip segment from=\(Int(time)) to=\(Int(target))")
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.seekingSegment = false
            }
        }
    }

    var error: String?
    var loading = true
    var looping = false { didSet { if looping { discardUpcoming() } } }
    var buffering = false
    /// Whether the picture has started moving: the waiting screen stays until then, so no black frame shows between.
    private(set) var showsPicture = false
    /// The player layer reports a frame ready to display (`AVPlayerLayer.isReadyForDisplay`, fed by the
    /// iOS player view). A first-frame signal of its own: the track's frame rate reads 0 while Picture
    /// in Picture draws the picture and the main layer sits covered, which left the blurred cover and
    /// the buffering words up over sound that was already playing with its progress moving.
    var pictureLayerReady = false
    /// When this episode (or line) began to open: the waiting screen counts from here until the first frame.
    private(set) var openedAt = Date()
    /// The SF Symbol that names the latest failure for the error screen.
    private(set) var errorSymbol = "play.slash.fill"
    var onPlaybackEnded: (() -> Void)?
    /// Plays another line of the same episode when this file can't play here (an MKV original);
    /// returns that line's name, or nil when there is none.
    var onUnplayableFile: (() -> String?)?
    /// A fresh link to the episode playing, from its source: a signed address that expired mid-episode plays on from
    /// where it was instead of ending in an error. Nil where nothing can re-resolve the episode (T472, #B站断播).
    var renewLink: (@MainActor (Channel) async -> Channel?)?
    /// R47: a live spider's proxy line, resolved through its `playerContent`
    /// before it opens (`Store.resolvedLiveChannel`); nil plays the line as
    /// it is. Set before `start`, kept across line switches by `open`.
    var resolveLiveLine: (@MainActor (Channel) async -> Channel?)?
    /// R94: the Stalker channel as listed (its stalker-play address),
    /// kept so a reconnect asks the portal for a fresh create_link
    /// instead of reopening the spent link — apl-tv player.js
    /// reconnect does exactly this ("its link's token was spent or
    /// ran out, and reopening it gave start timeout five times").
    private var unresolvedStalker: Channel?
    /// Every line failed or never started: switch to the title's other sources (`Store.failoverFromPlayer`); true when it began.
    var onSourceExhausted: (() -> Bool)?
    private var sourceSwitched = false
    /// The episode after this one, resolved for the queue; nil when there is none.
    var upcomingEpisode: (@MainActor () async -> Channel?)?
    /// Whether playback runs on into the next episode (auto-play can be switched off meanwhile).
    var playsOn: @MainActor () -> Bool = { false }
    /// The queued episode started playing by itself: it is now the episode on screen.
    var onAdvance: (@MainActor (Channel) -> Void)?
    /// The next episode, prepared near the end of this one and queued behind it, so playback runs
    /// straight on instead of stopping to load it.
    private struct Upcoming {
        let channel: Channel
        let item: AVPlayerItem
        let prepared: Prepared
    }
    private var upcoming: Upcoming?
    private var upcomingTask: Task<Void, Never>?
    private var upcomingObservation: NSKeyValueObservation?
    /// Whether this episode has already tried to queue the next one (once each, even when that failed).
    private var upcomingAttempted = false
    /// The queued episode was moved past its intro before it played: it says so once it does.
    private var upcomingSkippedIntro = false
    /// The queue moves past this episode because the next one was asked for, not because it ended.
    private var skipsToUpcoming = false
    /// The episode the queue moved on to, which `start` then finds already playing.
    private var advanced: Channel?
    /// The item of the episode on screen; during a move the queue's current item is already the next one.
    private var item: AVPlayerItem?
    private var queueObservation: NSKeyValueObservation?
    /// How long before an episode's end (or its skipped outro) the next one starts loading.
    static let upcomingLead: Double = 30
    /// Why the player is switching lines, shown while the other line loads.
    private var switchNotice: String?
    /// Qualities the stream can switch between (Bilibili), and the one chosen; nil is automatic.
    private(set) var qualities: [StreamQuality] = []
    /// A live channel's lines (#679), the one playing, and those tried since the channel or the line was chosen. Empty
    /// for a channel of one address.
    private(set) var lines: [Channel] = []
    private(set) var line = 0
    private var triedLines: Set<Int> = []
    /// R67: the live source this channel was picked from and the route
    /// (line) that last played for that source, set before `start`. The
    /// next channel of the same source starts on that route; when a route
    /// fails and the next one plays, that becomes the remembered route.
    /// Nil/0 for anything that is not a live-list channel. This app opens
    /// every stream as non-live (`isLive` stays false, the live-list VOD
    /// rules depend on it), so live-only playback fixes key off this.
    var liveSourceKey: String?
    var rememberedLine = 0
    /// R84: this live source's loading timeout (seconds with no bytes
    /// before the line is skipped), set from the source's long-press
    /// menu; 20 by default.
    var startTimeout: TimeInterval = 20
    /// R74: whether this channel is an Xtream/Stalker movie or episode,
    /// which opens once on the account's one connection (`IPTVVODPlayback`)
    /// instead of being pre-read, probed, repackaged on six connections
    /// and preloaded behind the previous episode.
    private func isPanelVOD(_ channel: Channel) -> Bool {
        IPTVVODPlayback.isPanelVOD(sourceKey: channel.historyContext?.sourceKey, url: channel.url)
    }
    /// R90: an Xtream/Stalker panel channel or title, by its address
    /// or its MAG headers — the opens that share the account's one
    /// connection and ask under one name (`PanelHLS`).
    private func isPanelChannel(_ channel: Channel) -> Bool {
        IPTVVODPlayback.isPanelLive(url: channel.url) || isPanelVOD(channel)
            || channel.headers.contains { $0.key.lowercased() == "x-user-agent"
                && $0.value.contains("MAG") }
    }
    /// R94: this open is an Xtream or Stalker live channel (the two
    /// one-line chains, `PanelLive`), not a panel title or an
    /// ordinary line.
    private func isPanelLive(_ channel: Channel) -> Bool {
        liveSourceKey != nil
            && PanelLive.isPanel(kind: PanelLive.kind(url: channel.url, headers: channel.headers))
    }
    var onLinePlayed: ((String, Int) -> Void)?
    /// R75: how often the panel line now opening was refused with the
    /// panel's intermittent 403 sharing page and asked again as it
    /// stands (`IPTVVODPlayback.refusedRetry`); reset for a new channel
    /// or a line the viewer chose, never by a line switch or a retry.
    private var panelRefusedRetries = 0
    private var panelRetryPending = false
    /// R89: live reconnects for the channel on screen (`LiveReconnect`):
    /// how many spaced reopenings it has had, when it first opened (the
    /// loading-timeout budget they are bounded by), and whether one is
    /// already planned — a failure said two or three times by the player
    /// counts once, as in alp-tv. Reset for a new channel or a line the
    /// viewer chose, never by a line switch or a reconnect itself.
    private var liveReconnects = 0
    private var liveOpenedAt: ContinuousClock.Instant?
    private var liveReconnectPending = false
    private var liveReconnectTask: Task<Void, Never>?
    /// A pictured live channel's clock: where it last moved and when, for
    /// the stall watch in `sample` (a first frame, then speed 0 for good
    /// was R88's third symptom — nothing watched a pictured live channel).
    private var liveProgressPosition: Double?
    private var liveProgressAt: ContinuousClock.Instant?
    /// Bytes received when the pictured clock last moved (R90): a
    /// frozen clock with bytes still arriving is buffering, not the
    /// dead stream the stall watch reopens (`LiveReconnect.stallIsDead`).
    private var liveProgressReceived: Int64 = 0
    /// R97: automatic pause/play nudges spent on this pictured panel
    /// live channel since its clock last moved, and when the last one
    /// ran — the first-frame freeze rescue (`PanelLive.FirstFrameWatch`
    /// at the start, the pictured stall watch in `sample` after it).
    /// Reset when the clock moves and on a reconnect.
    private var liveFreezeNudges = 0
    private var liveFreezeNudgeAt: ContinuousClock.Instant?
    private var liveGoodSince: ContinuousClock.Instant?
    /// The viewer (or the Sleep Timer) paused: a frozen clock is then
    /// theirs, not a stall to reconnect over.
    private var viewerPaused = false
    private static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
    /// When the line playing became ready. One that isn't ready in time gives way to the next, as one that
    /// fails does: a dead IPTV address can keep AVPlayer waiting a minute before it says so. How long that
    /// is — and how long a line may stay silent inside it — is `LocalAccelProxy.startWait` and
    /// `startSilentCheck`: tightened where another line can play the episode, the full wait through a
    /// loopback accelerator, whose first bytes are slow without being dead.
    private var lineReadyAt: ContinuousClock.Instant?
    private var lineWatch: Task<Void, Never>?
    /// The sound tracks of a file that groups none of them (`UngroupedAudio`), for the player's Audio choice, and the
    /// one playing. Empty when AVFoundation offers the choice itself, or there is none.
    private(set) var audioChoices: [UngroupedAudio.Choice] = []
    private(set) var audioChoice: CMPersistentTrackID?
    /// The item has subtitle tracks of its own (shown in AVKit's Subtitles menu, not with the subtitle files).
    private(set) var hasOwnSubtitles = false
    /// A live stream: played at the live edge, without scrubbing.
    private(set) var isLive = false
    /// The item is ready and has a finite duration, so there is a timeline to scrub. A live stream that
    /// isn't a platform room (an IPTV channel, say) only shows itself here, as an indefinite duration.
    private(set) var hasTimeline = false
    /// Mirrors the player, for play, mute and volume controls drawn outside AVKit's controls.
    private(set) var paused = false
    private(set) var muted = false
    private(set) var volume: Float = 1
    private(set) var quality: Int?
    private var playing: Channel?
    /// What plays now, its live room or plugin address already resolved: what a TV is sent (#749).
    var castChannel: Channel? { playing }
    /// The episode plays from a download on this device, which no server or connection holds up.
    private var savedDownload = false
    private var automatic: URL?
    /// The drive plays its transcoded copy, which has none of the file's subtitles (#1343).
    var playsDriveCopy: Bool { automatic.map(CloudStreams.isDriveCopy) ?? false }
    /// The few seconds at the start of a transcoded copy in which the player says so; the original never does.
    private(set) var driveCopyNotice = false
    private var driveCopyNoticeTask: Task<Void, Never>?
    static let driveCopyNoticeLength: TimeInterval = 5
    /// What the notice and the wait's caption say while a drive's transcoded copy plays.
    static var driveCopyNoticeText: String { L10n.text("Playing the drive's transcoded copy") }
    private func showDriveCopyNoticeIfNeeded() {
        driveCopyNoticeTask?.cancel(); driveCopyNoticeTask = nil
        guard playsDriveCopy else { driveCopyNotice = false; return }
        driveCopyNotice = true
        driveCopyNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.driveCopyNoticeLength))
            guard !Task.isCancelled else { return }
            self?.driveCopyNotice = false
        }
    }
    private func clearDriveCopyNotice() {
        driveCopyNoticeTask?.cancel(); driveCopyNoticeTask = nil; driveCopyNotice = false
    }
    /// When the stream last became ready.
    private var liveReadyAt: ContinuousClock.Instant?
    /// The episode was already asked for again after its server ignored AVPlayer's byte range.
    private var rangeRetried = false
    /// An Apple TV playlist AVPlayer refused to open at all gets one retry through the local HLS adapter.
    private var proxyRetried = false
    /// A video file AVPlayer could not open gets one retry repackaged (R63).
    private var fileRemuxRetried = false
    /// An HLS stream AVPlayer refused gets one retry repackaged (R65).
    private var liveRemuxRetried = false
    /// When the episode last asked its source for a fresh link after the server refused the one playing (`renewRefusedLink`).
    private var refusalRenewedAt: ContinuousClock.Instant?
    /// When the loopback server behind the episode last listened again (`recoverLoopback`).
    private var loopbackRecovered: ContinuousClock.Instant?
    /// How often the episode opened again after its connection dropped (`resumeAfterDrop`), and whether it did yet.
    private var dropRecovery = PlaybackDropRecovery()
    private var reopenedAfterDrop = false
    /// How long a drive file has waited with no bytes coming (`reopenIfSilent`, #2109).
    @ObservationIgnored private var silentStall = SilentStall()
    /// How long playback has sat at one position with no error (`reopenIfFrozen`, T490).
    @ObservationIgnored private var progressStall = ProgressStall()
    /// Whether AVPlayer shows the picture of the file it just opened is being checked; the saved position waits.
    private var checkingPicture = false
    /// The item whose HLS stream is being watched for sound without a picture (`checkSegmentedPicture`).
    private var checkingSegments: ObjectIdentifier?
    /// Download state while connecting or buffering, sampled once a second from AVFoundation's logs.
    struct Transfer {
        var received: Int64 = 0
        /// Over the last few seconds; nil until two samples exist.
        var bytesPerSecond: Double?
        /// What the playing variant needs to play without stalling.
        var required: Double?
        var host: String?
        /// The latest failure while loading media: an HTTP status, or a network error description.
        var failure: String?
        var httpStatus: Int?
    }
    private(set) var transfer = Transfer()
    /// What the player did for this episode so far, newest last: the wait's small print.
    private(set) var steps: [String] = []
    /// Adds a step to the wait's small print; once the picture shows there is no wait to tell about.
    private func note(_ step: String) {
        guard loading || !showsPicture, steps.last != step else { return }
        steps.append(step)
        if steps.count > 4 { steps.removeFirst() }
        noteKind = nil
    }
    /// A step that counts up: each count replaces the last one of the same `kind`.
    private func note(_ step: String, replacing kind: String) {
        guard loading || !showsPicture else { return }
        if noteKind == kind, !steps.isEmpty { steps[steps.count - 1] = step; return }
        note(step)
        noteKind = kind
    }
    private var noteKind: String?
    private var sampler: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var timeObservation: NSKeyValueObservation?
    private var muteObservation: NSKeyValueObservation?
    private var volumeObservation: NSKeyValueObservation?

    func togglePlayback() {
        if player.timeControlStatus == .paused {
            if let item = player.currentItem, item.duration.seconds.isFinite,
               player.currentTime().seconds >= item.duration.seconds - 0.1 {
                // Stopped at the end by the Sleep Timer with the next episode queued: Play goes on to it.
                if upcoming != nil, player.items().count > 1 { player.advanceToNextItem() } else { player.seek(to: .zero) }
            }
            player.play()
        } else { player.pause() }
        // The button follows the tap at once; the player's status (observed below) confirms it a moment later.
        paused = player.rate == 0
        viewerPaused = paused
    }

    func skip(_ seconds: Double) {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        let ranges = item.seekableTimeRanges.map(\.timeRangeValue)
        guard let range = ranges.first(where: { CMTimeRangeContainsTime($0, time: player.currentTime()) }) ?? ranges.last else { return }
        let target = min(max(current + seconds, range.start.seconds), range.end.seconds)
        guard target.isFinite else { return }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    /// Plays the sound track `id` of a file whose tracks AVFoundation offers no choice between (`audioChoices`).
    func chooseAudio(_ id: CMPersistentTrackID) {
        guard let item else { return }
        UngroupedAudio.play(id, in: item)
        audioChoice = UngroupedAudio.playing(item)
    }

    /// Plays the stream at `quality` (nil: automatic) from where it is now.
    func choose(quality: Int?) {
        guard let channel = playing, quality != self.quality,
              let url = quality.flatMap({ id in qualities.first { $0.id == id }?.url }) ?? automatic else { return }
        let time = player.currentTime(), paused = player.rate == 0
        detachItem()
        self.quality = quality
        configure(Channel(name: channel.name, group: channel.group, url: url, logo: channel.logo, headers: channel.headers), url: url, generation: generation)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        if paused { player.pause() }
    }

    /// Stops listening to the current item, before another replaces it in the same playback.
    private func detachItem() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil; failureObserver = nil
        sampler?.cancel(); sampler = nil
    }

    /// A server that answers the first request for a file with the whole file, ignoring the two bytes
    /// AVPlayer asked for (CoreMedia -12939), can answer properly the next time: 立播's v.vimsec.app does
    /// this for every episode nobody has opened lately. One more try, at once, does what Retry would.
    private func retryRange(after failure: Error?, channel: Channel, url: URL, generation active: UUID) -> Bool {
        guard !rangeRetried, Self.ignoredRange(failure) else { return false }
        rangeRetried = true
        detachItem(); observation = nil
        Diagnostics.shared.record(.warning, "player", "range retry host=\(url.host() ?? "-") \(failure.map(Self.describe) ?? "-")")
        configure(channel, url: url, generation: active)
        return true
    }

    #if os(tvOS)
    /// A VOD playlist an Apple TV refuses to open at all (CoreMedia -12718 at startup): fetch the playlist and
    /// resolve its redirects and segment addresses through the local HLS adapter, then open that instead, as the
    /// Mac always does. Once per open; the adapter stops with the episode. (Yingxia 1.7.7's tvOS retry, T472.)
    private func retryViaProxy(after failure: Error?, channel: Channel, url: URL, generation active: UUID) -> Bool {
        guard !proxyRetried, !isLive, url.pathExtension.lowercased() == "m3u8", ["http", "https"].contains(url.scheme),
              channel.url.scheme != DownloadLibrary.scheme,
              !Remux.isRemuxed(url), !EmbeddedJarHost.isPluginProxy(url), !LocalMediaServer.shared.serves(url),
              !["127.0.0.1", "localhost"].contains(url.host() ?? ""),
              Self.coreMediaFailure(failure, code: -12718) else { return false }
        proxyRetried = true
        detachItem(); observation = nil; loading = true
        Diagnostics.shared.record(.warning, "player", "tvOS playlist refused at startup; through the local adapter host=\(url.host() ?? "-") \(failure.map(Self.describe) ?? "-")")
        preparation = Task { [weak self] in
            let adapter = HLSProxy(headers: channel.headers.merging(CloudStreams.playlistHeaders(for: url) ?? [:]) { $1 })
            var proxied: URL?
            do { proxied = try await adapter.start(url: url) }
            catch {
                let failure = error
                Task { await adapter.stop() }
                if !Task.isCancelled { Diagnostics.shared.record(.error, "player", "proxy failed host=\(channel.url.host() ?? "-") \(Self.describe(failure))") }
                guard let self, self.generation == active, !Task.isCancelled else { return }
                if self.tryNextLine(after: failure) { return }
                self.loading = false
                self.error = failure.localizedDescription
                return
            }
            guard let self, self.generation == active, !Task.isCancelled, let proxied else {
                Task { await adapter.stop() }
                return
            }
            self.proxy = adapter
            self.configure(channel, url: proxied, generation: active)
        }
        return true
    }

    /// The Core Media code behind a failure, through its underlying errors.
    nonisolated static func coreMediaFailure(_ error: Error?, code: Int) -> Bool {
        var current = error as NSError?
        while let error = current {
            if error.domain == "CoreMediaErrorDomain", error.code == code { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
    #endif

    /// iOS and tvOS take back a suspended app's listening sockets: after a pause in the background, AVPlayer finds
    /// the loopback server behind a repackaged file, a plugin's proxy or a saved download refusing (-1004) and gives
    /// up 30 s later.
    /// The server listens again, on a new port, and the episode opens there where it was. At most once a minute, so
    /// a server that stays down shows its error.
    private func recoverLoopback(_ code: Int?, channel: Channel, url: URL, generation active: UUID) -> Bool {
        guard let code, [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost].contains(code),
              Remux.isRemuxed(url) || EmbeddedJarHost.isPluginProxy(url) || LocalMediaServer.shared.serves(url),
              loopbackRecovered.map({ $0.duration(to: .now) > .seconds(60) }) ?? true else { return false }
        loopbackRecovered = .now
        let position = player.currentTime().seconds
        detachItem(); observation = nil; loading = true
        Diagnostics.shared.record(.warning, "player", "loopback refused code=\(code) at=\(position.isFinite ? Int(position) : -1)s; listening again")
        preparation = Task { [weak self] in
            var fresh: URL?, failure: Error?
            do {
                fresh = Remux.isRemuxed(url) ? try await Remux.relisten(url)
                    : LocalMediaServer.shared.serves(url) ? try await LocalMediaServer.shared.relisten(url)
                    : try await EmbeddedJarHost.shared.recoverProxy(url)
            }
            catch { failure = error }
            guard let self, self.generation == active, !Task.isCancelled else { return }
            guard let fresh else {
                if let failure { Diagnostics.shared.failure("player", "loopback relisten", failure) }
                self.error = failure?.localizedDescription ?? L10n.text("Playback was interrupted."); self.loading = false; return
            }
            if position.isFinite, position > 0 { self.pendingResume = position }
            if self.automatic == url { self.automatic = fresh }
            self.configure(channel, url: fresh, generation: active)
        }
        return true
    }

    /// An on-demand episode whose connection dropped or stalled (NSURL -1005, or Core Media -15628 after "No response
    /// for media file") stops there: AVPlayer doesn't ask again by itself. It opens again where it was, a few times and
    /// a little later each time (`PlaybackDropRecovery`), and so does a reopening that can't connect yet. Live streams
    /// and saved downloads don't, and the error shows once the attempts are used up.
    private func resumeAfterDrop(_ failure: Error?, channel: Channel, url: URL, generation active: UUID) -> Bool {
        guard !isLive, !savedDownload, !url.isFileURL, hasTimeline || reopenedAfterDrop else { return false }
        // R90: a panel title that played seconds and dropped is the
        // panel stopping feeding its one connection; reopening the
        // same address a second later, as an ordinary drop does, is
        // refused again. It takes the live channel's spaced
        // reconnect instead — connection let go, growing waits, same
        // address, from where it froze (`scheduleLiveReconnect`).
        if isPanelChannel(channel), scheduleLiveReconnect(channel, failure: failure, rotate: false) {
            return true
        }
        let current = player.currentTime().seconds
        let position = pendingResume ?? (current.isFinite ? current : 0)
        guard let delay = dropRecovery.delay(after: failure, position: position) else { return false }
        reopenedAfterDrop = true
        detachItem(); observation = nil; loading = true
        Diagnostics.shared.record(.warning, "player", "dropped host=\(transfer.host ?? url.host() ?? "-") at=\(Int(position))s attempt=\(dropRecovery.attempts) \(failure.map(Self.describe) ?? "-"); reopening")
        note(L10n.text("The connection dropped. Reconnecting"))
        preparation = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.generation == active, !Task.isCancelled else { return }
            if position > 1 { self.pendingResume = position }
            self.configure(channel, url: url, generation: active)
        }
        return true
    }

    /// A drive file AVPlayer waits on while its stream brings in nothing and nothing fails (`SilentStall`, #2109): the
    /// stream lets go of the downloads it waited on and the episode opens again where it was, as after a dropped
    /// connection (`resumeAfterDrop`) and counted with those. Closing the player and opening the episode again was the
    /// only way on before. A catalog episode with more than one line is watched the same way: a line that stalls
    /// with no error never reaches the error path that switches lines, so once the reopenings are used up the next
    /// line is tried instead (#2803). Single-line streams are untouched.
    private func reopenIfSilent(_ item: AVPlayerItem, received: Int64, channel: Channel, url: URL, generation active: UUID) -> Bool {
        // Every on-demand stream is watched, catalog lines included: a 夸克高速 line that stalls mid-episode
        // with no error used to sit buffering for ever, because only drive files and multi-address channels
        // were watched. With another line or source to fall back on the wait is shorter — except through a
        // loopback accelerator (`LocalAccelProxy`), whose slow stretches are its own threads working and
        // which keeps the full 25 s; the episode's own address names it after repackaging hid it.
        guard !isLive, !savedDownload, hasTimeline else { return false }
        let limit = LocalAccelProxy.silentLimit(hasFallback: lines.count > 1 || onSourceExhausted != nil,
                                                localProxy: LocalAccelProxy.isProxy(anyOf: channel.url, url))
        let waiting = item.status == .readyToPlay && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            && player.reasonForWaitingToPlay == .toMinimizeStalls && pendingResume == nil && !restoringPosition && !seekingSegment
        guard silentStall.update(waiting: waiting, received: received, now: ProcessInfo.processInfo.systemUptime, limit: limit) else { return false }
        let current = player.currentTime().seconds
        return reopenAfterStall(at: current, channel: channel, url: url, generation: active,
                                reason: "next to no bytes for \(Int(limit))s")
    }

    /// The same rescue from the picture's side instead of the bytes' (T490): a stream can keep the bytes coming,
    /// so the byte watch never trips, while the position never moves — AVPlayer then waits and retries on its own
    /// forever. After `ProgressStallLimit` seconds at one position the episode opens again where it was, counted
    /// with the dropped-connection reopenings; once those are used up the next line or source is tried.
    private func reopenIfFrozen(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID) -> Bool {
        guard !isLive, !savedDownload, hasTimeline else { return false }
        let chosen = ProgressStallLimit.seconds(UserDefaults.standard.double(forKey: ProgressStallLimit.key))
        // Tightened where another line or source can play it, the chosen wait through a loopback
        // accelerator (`LocalAccelProxy`), as with the byte watch above.
        let limit = LocalAccelProxy.progressLimit(chosen: chosen,
                                                  hasFallback: lines.count > 1 || onSourceExhausted != nil,
                                                  localProxy: LocalAccelProxy.isProxy(anyOf: channel.url, url))
        let waiting = item.status == .readyToPlay && player.timeControlStatus != .paused && !loading
            && pendingResume == nil && !restoringPosition && !seekingSegment
        let current = player.currentTime().seconds
        guard progressStall.update(active: waiting, position: current, limit: limit, now: ProcessInfo.processInfo.systemUptime) else { return false }
        return reopenAfterStall(at: current, channel: channel, url: url, generation: active,
                                reason: "at one position for \(Int(limit))s")
    }

    /// Opens the episode again where a stall left it, or moves on once the reopenings are used up: the next line,
    /// then the title's other sources, and the error only when nothing is left.
    private func reopenAfterStall(at current: Double, channel: Channel, url: URL, generation active: UUID, reason: String) -> Bool {
        // R90: as a dropped panel title (`resumeAfterDrop`): spaced
        // reconnect of the same address from the frozen position,
        // not a one-second reopen beside the held connection.
        if isPanelChannel(channel), scheduleLiveReconnect(channel, failure: nil, rotate: false) {
            return true
        }
        let host = transfer.host ?? "-"
        // One reopening of the same line is enough when another line or source can play the episode:
        // a second stall at about the same place goes straight there instead of reopening twice more.
        if lines.count > 1 || onSourceExhausted != nil, dropRecovery.attempts >= 1,
           let reopenedAt = dropRecovery.reopenedAt, abs(current - reopenedAt) < PlaybackDropRecovery.recovered {
            Diagnostics.shared.record(.warning, "player", "stalled again host=\(host) at=\(Int(current))s \(reason); trying the next line")
            if tryNextLine(after: nil) { return true }
        }
        guard current.isFinite, let delay = dropRecovery.delayAfterStall(position: current) else {
            Diagnostics.shared.record(.warning, "player", "stalled host=\(host) \(reason); reopened \(dropRecovery.attempts) times already")
            // The reopenings are used up: if another line exists, try it rather than sitting on the slow one.
            // Only after the reopenings are exhausted, never on the first stall.
            if tryNextLine(after: nil) { return true }
            return false
        }
        reopenedAfterDrop = true
        detachItem(); observation = nil; loading = true
        note(L10n.text("The connection dropped. Reconnecting"))
        let attempt = dropRecovery.attempts
        preparation = Task { [weak self] in
            let report = await CloudStreams.restart(url) ?? "-"
            Diagnostics.shared.record(.warning, "player", "stalled host=\(host) at=\(Int(current))s \(reason) attempt=\(attempt) \(report); reopening")
            try? await Task.sleep(for: delay)
            guard let self, self.generation == active, !Task.isCancelled else { return }
            if current > 1 { self.pendingResume = current }
            self.configure(channel, url: url, generation: active)
        }
        return true
    }

    /// The URL error code behind a failure, through its underlying errors.
    nonisolated static func urlErrorCode(_ error: Error?) -> Int? {
        var current = error as NSError?
        while let error = current {
            if error.domain == NSURLErrorDomain { return error.code }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    #if os(tvOS)
    /// Whether Match Dynamic Range was on when AVPlayer refused HDR (`Remux.refusesHDR`).
    private static var refusedMatching = false
    #endif

    /// An Apple TV can report HDR playback and still refuse a repackaged HDR10 file (-11868 with Core Media
    /// -17223, "cannot be played on this device"). The file opens again with its picture converted to SDR,
    /// and so do the files opened after it. A mirrored or recorded screen refuses HDR the same way, but only
    /// while it lasts: then this file alone converts. Dolby Vision 5 converts too (`tvm_compose`); a refusal of it
    /// leaves HDR10 files as they are, since a TV can show HDR10 without Dolby Vision.
    /// A live room's stream is the repackaged one just stopped, so the room is asked for its stream again (#941).
    private func retryHDR(after failure: Error?, channel: Channel, url: URL, generation active: UUID) -> Bool {
        // A repackaged HLS stream's HDR variant is refused before any segment loads: -1002 or -12927 (#345).
        let refused = Self.refusedContent(failure) || Remux.isSegmented(url) && Self.refusedVariant(failure)
        // A full Dolby Vision (FEL) title degrades one route at a time, never to a black picture: composition
        // refused or failed opens again as profile 8.1, that refused as the HDR10 base alone, that as SDR.
        let route = Remux.dolbyVisionFELRoute(url)
        guard Remux.isHDR(url), refused || Remux.dolbyVisionFELFailed(url) else { return false }
        let captured = Self.screenCaptured, vision = Remux.isDolbyVision(url)
        if captured {
            guard !Remux.screenCaptured else { return false }
            Remux.screenCaptured = true
        } else if route == .composed {
            guard !Remux.refusesDolbyVisionFEL else { return false }
            Remux.refusesDolbyVisionFEL = true
        } else if route == .profile81 {
            guard !Remux.refusesDolbyVision else { return false }
            Remux.refusesDolbyVision = true
        } else if route == .hdr10 {
            guard !Remux.refusesHDR else { return false }
            Remux.refusesHDR = true
        } else if vision {
            guard !Remux.refusesDolbyVision else { return false }
            Remux.refusesDolbyVision = true
        } else {
            guard !Remux.refusesHDR else { return false }
            Remux.refusesHDR = true
        }
        // A composition that failed mid-title reopens where it was, not at the start.
        let at = player.currentTime().seconds
        if at.isFinite, at > 1 { pendingResume = at }
        #if os(tvOS)
        Self.refusedMatching = HDRDisplay.matching
        // Back to the mode chosen in Settings: the SDR picture needs no switch.
        HDRDisplay.reset()
        #endif
        detachItem(); observation = nil
        Diagnostics.shared.record(.warning, "player", "hdr refused captured=\(captured) dv=\(vision) fel=\(route?.label ?? "-"); degrading \(failure.map(Self.describe) ?? "-")")
        Remux.stop(url)
        preparation = Task { [weak self] in
            guard let self else { return }
            var channel = channel
            let prepared: Prepared
            do {
                prepared = try await self.prepare(channel)
            }
            catch {
                guard self.generation == active, !Task.isCancelled else { return }
                self.error = error.localizedDescription; self.loading = false; return
            }
            guard self.generation == active, !Task.isCancelled, !prepared.matroska else { return Self.stopAdapter(prepared) }
            self.configure(channel, url: prepared.url, generation: active)
            self.automatic = prepared.url
        }
        return true
    }

    /// MPEG-TS HLS whose sound AVPlayer can't decode, the MPEG-1 Layer II of many IPTV channels, fails at once with
    /// 'fmt?'. It opens again repackaged (`HLSRemux`): the picture copied, the sound converted to AAC. When that doesn't
    /// work either, the channel's next line, or the error.
    private func retryConvertingAudio(after failure: Error?, channel: Channel, url: URL, generation active: UUID) -> Bool {
        // R65: a live HLS channel AVPlayer cannot open at all, refuses, or
        // stalls on with no picture (failure nil, from `noPicture`) gets the
        // same repackaged retry as the MP2 'fmt?' refusal: the repackager
        // fetches the playlist and segments itself and serves them from
        // loopback, past whatever stopped AVPlayer reaching them directly
        // (ilook's http channels with bare-IP segments and MP2 sound).
        let liveHLS = liveSourceKey != nil && url.pathExtension.lowercased() == "m3u8"
            && (failure == nil || Self.cannotOpen(failure) || Self.refusedContent(failure)
                || Self.networkFailure(failure))
        // R95: a cached HLS film (loopback .m3u8 from the download
        // library) AVPlayer cannot open gets the same repackaged
        // retry. It was excluded by the live-only condition, so a
        // film that downloaded complete (1.07 GB, 2026-12-28) then
        // failed to play from cache at all.
        let cachedHLS = savedDownload && url.pathExtension.lowercased() == "m3u8"
            && (failure == nil || Self.cannotOpen(failure) || Self.refusedContent(failure)
                || Self.unsupportedFormat(failure))
        // R89: never for a refusal (401/403/404/410). The repackager
        // fetching the same credentialed address cannot talk a panel
        // out of refusing it; it only spent the account's one
        // connection again beside the failed item and delayed the
        // spaced reconnect that can. A format refusal ('fmt?'), a
        // cannot-open with no refusal behind it, and no picture keep
        // the repackaged retry as before.
        guard !liveRemuxRetried, Self.unsupportedFormat(failure) || liveHLS || cachedHLS,
              !Self.refusedLink(failure, log: item?.errorLog()),
              !Remux.isRemuxed(url), ["http", "https"].contains(url.scheme) else { return false }
        liveRemuxRetried = true
        detachItem(); observation = nil
        // R89: on a one-connection account the failed item still holds
        // the connection the repackager is about to ask for; let it go
        // first, as `repackageSegments` already did.
        if liveSourceKey != nil || isPanelVOD(channel) {
            player.pause(); player.replaceCurrentItem(with: nil)
        }
        Diagnostics.shared.record(.warning, "player", "format refused; repackaging host=\(url.host() ?? "-") \(failure.map(Self.describe) ?? "no picture")")
        note(L10n.text("Repackaging the video for this device"))
        loading = true
        preparation = Task { [weak self] in
            var remuxed: URL?
            do { remuxed = try await HLSRemux.open(url, headers: channel.headers,
                                                   singleConnection: self?.isPanelChannel(channel) ?? false) }
            catch { if !Task.isCancelled { Diagnostics.shared.record(.info, "player", "hls not repackaged \(Self.describe(error))") } }
            guard let self, self.generation == active, !Task.isCancelled else {
                if let remuxed { Remux.stop(remuxed) }
                return
            }
            guard let remuxed else {
                if self.tryNextLine(after: failure) { return }
                self.loading = false
                self.errorSymbol = "play.slash.fill"
                self.error = failure?.localizedDescription ?? L10n.text("This media cannot be played. Try another channel or source.")
                return
            }
            self.configure(channel, url: remuxed, generation: active)
            self.externalSubtitles.playing(remuxed)
            self.automatic = remuxed
        }
        return true
    }

    /// A video file AVPlayer could not open at all ("Cannot Open", a refused
    /// container or codec — an Xtream/Stalker movie file is often one) opens
    /// again repackaged, as an MKV link does from the start. Once; when
    /// repackaging fails too, the next line or the error, as before.
    private func retryRepackagingFile(after failure: Error?, channel: Channel, url: URL, generation active: UUID) -> Bool {
        // R89: as with live, never for a refusal — the repackager
        // fetching the same refused movie address beside the failed
        // item only spent the panel's one connection again.
        // R95: a cached file (file://) is included — it was the
        // one address this fallback refused, so a downloaded film
        // whose container/codec AVPlayer cannot open failed from
        // cache while the same film online would be repackaged.
        guard !fileRemuxRetried, !isLive, !Remux.isRemuxed(url),
              ["http", "https", "file"].contains(url.scheme ?? ""),
              url.pathExtension.lowercased() != "m3u8",
              !Self.refusedLink(failure, log: item?.errorLog()),
              Self.unsupportedFormat(failure) || Self.refusedContent(failure)
                || Self.cannotOpen(failure) else { return false }
        fileRemuxRetried = true
        detachItem(); observation = nil
        if isPanelVOD(channel) { player.pause(); player.replaceCurrentItem(with: nil) }
        Diagnostics.shared.record(.warning, "player", "file refused; repackaging host=\(url.host() ?? "-") \(failure.map(Self.describe) ?? "-")")
        note(L10n.text("Repackaging the video for this device"))
        loading = true
        preparation = Task { [weak self] in
            var remuxed: URL?
            do {
                let source = url.isFileURL ? try Remux.fileSource(url)
                    : try await Remux.httpSource(url, headers: channel.headers,
                                                 singleConnection: self?.isPanelVOD(channel) ?? false)
                remuxed = try await Self.remux(source, channel: channel)
            } catch {
                if !Task.isCancelled { Diagnostics.shared.record(.info, "player", "file not repackaged \(Self.describe(error))") }
            }
            guard let self, self.generation == active, !Task.isCancelled else {
                if let remuxed { Remux.stop(remuxed) }
                return
            }
            guard let remuxed else {
                if self.tryNextLine(after: failure) { return }
                self.loading = false
                self.errorSymbol = "play.slash.fill"
                self.error = failure?.localizedDescription ?? L10n.text("This media cannot be played. Try another channel or source.")
                return
            }
            self.configure(channel, url: remuxed, generation: active)
            self.externalSubtitles.playing(remuxed)
            self.automatic = remuxed
        }
        return true
    }

    /// Where playback is now: a source switch picks up here, not where the dead source started. Nil under a second in.
    var livePosition: Double? {
        let seconds = player.currentTime().seconds
        return seconds.isFinite && seconds > 1 ? seconds : nil
    }

    /// The other line could not be resolved either: show why instead of loading forever.
    func lineSwitchFailed(_ message: String) {
        guard switchNotice != nil else { return }
        switchNotice = nil; error = message; loading = false
    }

    func setSpeed(_ speed: Float) {
        clearBoost()
        player.defaultRate = speed
        if player.rate != 0 { player.rate = speed }
    }

    /// Another rate while the picture is held (`SpeedBoost`); nil plays at the chosen speed again. It never becomes
    /// the chosen speed, so the speed menu and a later play keep the one picked there. Pausing ends it.
    /// Up to 4× even where the item says it can't fast-forward: an HLS stream without I-frame playlists says so, yet
    /// plays at 3× and 4× in full, as the menu's speeds do. A connection too slow for it holds it lower
    /// (`SpeedBoost.Throttle`, issue #364); `boostWanted` is then the rate the hold asked for.
    private(set) var boost: Float?
    private(set) var boostWanted: Float?
    @ObservationIgnored private var throttle: SpeedBoost.Throttle?
    func setBoost(_ rate: Float?) {
        guard rate == nil || !paused else { return }
        throttle = rate.map { SpeedBoost.Throttle(wanted: Double($0), after: throttle) }
        applyBoost()
    }
    private func applyBoost() {
        boost = throttle.map { Float($0.rate) }
        boostWanted = throttle.flatMap { $0.limited ? Float($0.wanted) : nil }
        guard player.rate != 0 else { return }
        let rate = boost ?? player.defaultRate
        // With video buffered ahead, straight on at the new speed (#1457): a plain `rate` lets AVPlayer first wait
        // to judge whether the download keeps up at it, which would hold the picture and sound as a hold begins
        // or ends. A buffer that runs out still stops to buffer, and the throttle then steps the speed down.
        if player.timeControlStatus == .playing, bufferedAhead() >= 1 { player.playImmediately(atRate: rate) }
        else { player.rate = rate }
    }
    /// Seconds of video loaded past the playhead.
    private func bufferedAhead() -> Double {
        guard let item = player.currentItem else { return 0 }
        let now = player.currentTime()
        let buffered = item.loadedTimeRanges.lazy.map(\.timeRangeValue).first { CMTimeRangeContainsTime($0, time: now) }
        return buffered.map { CMTimeRangeGetEnd($0).seconds - now.seconds } ?? 0
    }
    private func clearBoost() { throttle = nil; boost = nil; boostWanted = nil }
    /// Once a second while a hold plays faster than normal: slower before the buffered video runs out, and faster
    /// again while the download keeps up.
    private func throttleBoost(_ item: AVPlayerItem) {
        guard var throttle, throttle.wanted > 1, player.rate != 0, item.status == .readyToPlay else { return }
        let ahead = bufferedAhead()
        // Only a buffer that ran out counts: AVPlayer also waits a moment to judge a new speed (#796).
        let stalled = player.timeControlStatus == .waitingToPlayAtSpecifiedRate && player.reasonForWaitingToPlay == .toMinimizeStalls
        throttle.update(ahead: ahead, waiting: stalled)
        let changed = throttle.rate != self.throttle?.rate
        self.throttle = throttle
        guard changed else { return }
        Diagnostics.shared.record(.info, "player", "hold speed \(throttle.rate)x of \(throttle.wanted)x ahead=\(Int(ahead))s")
        applyBoost()
    }
    private var generation = UUID()
    init() {
        let player = AVQueuePlayer()
        player.volume = PlaybackSession.storedVolume()
        volume = player.volume
        // An episode ends paused on its last frame; only a queued next episode makes the queue move on.
        player.actionAtItemEnd = .pause
        #if DEBUG
        // `-qaMute 1`: QA runs on a shared Mac play silently.
        if UserDefaults.standard.bool(forKey: "qaMute") { player.isMuted = true }
        #if os(iOS) || os(tvOS)
        // `-qaPauseInBackground 1`: pause when the app leaves the screen and play when it is back, as a viewer
        // who pauses and locks the phone does; a paused app is suspended and loses its listening sockets.
        if UserDefaults.standard.bool(forKey: "qaPauseInBackground") {
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                Diagnostics.shared.record(.info, "player", "qa background pause at=\(Int(player.currentTime().seconds))s")
                player.pause()
            }
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                Diagnostics.shared.record(.info, "player", "qa active play at=\(Int(player.currentTime().seconds))s")
                player.play()
            }
        }
        #endif
        // `-qaSubtitleStyle <JSON>` saves that subtitle style, as Settings › Subtitle Style does.
        if let json = UserDefaults.standard.string(forKey: "qaSubtitleStyle"),
           let style = try? JSONDecoder().decode(SubtitleStyle.self, from: Data(json.utf8)) { style.save() }
        #endif
        self.player = player
        enhancer = VideoEnhancer(player: player)
        queueObservation = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // A new item starts its own clock: its start is no jump.
                self.clockMark = nil
                self.subtitles.follow(self.player.currentItem)
                self.queueMoved()
            }
        }
        // A style chosen while a video plays (the Mac shows Settings beside the player) also reaches AVPlayer's own
        // subtitles, drawn in Picture in Picture.
        styleObserver = NotificationCenter.default.addObserver(forName: SubtitleStyle.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let rules = Self.subtitleRules()
                for item in self.player.items() { item.textStyleRules = rules }
            }
        }
        delayObserver = NotificationCenter.default.addObserver(forName: SubtitleDelay.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.followSubtitleDelay() }
        }
        // The Sleep Timer (#1198): the sound fades and the video pauses; End of Episode holds the next episode back.
        sleepObservers = [
            NotificationCenter.default.addObserver(forName: SleepTimer.fired, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sleepTimerFired() }
            },
            NotificationCenter.default.addObserver(forName: SleepTimer.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.followSleepTimer() }
            },
        ]
        // Any jump, from our controls or from AVKit's own scrubber on the Mac and Apple TV (`resumeAfterJump`).
        jumpObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: nil, queue: .main) { [weak self] note in
            let jumped = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let jumped, let item = self.player.currentItem, ObjectIdentifier(item) == jumped else { return }
                let seconds = self.player.currentTime().seconds
                if self.clockMark?.jumped(to: seconds, at: ProcessInfo.processInfo.systemUptime) == true { self.resumeAfterJump() }
                self.reassertSubtitle()
                self.markClock()
            }
        }
        #if !os(macOS)
        // Leaving the app pauses the video, and soon after the system suspends the app, which closes its connections and
        // the loopback servers some videos play through: coming back, the video loaded all over again (#1388). The app
        // stays awake for the half minute the system allows, so a quick look at another app comes back to it as it was.
        backgroundObservers = [
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.player.currentItem != nil else { return }
                    self.backgroundGrace.hold()
                }
            },
            NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.backgroundGrace.release() }
            },
        ]
        #endif
        // How warm the device gets while something plays, in the log, so a report of heat says what was on (#1428).
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordThermalState() }
        }
        externalSubtitles.cues = subtitles
        externalSubtitles.player = player
        externalSubtitles.changed = { [weak self] in self?.followSubtitleDelay() }
        externalSubtitles.fileChosen = { [weak self] in self?.subtitleChoice = nil; self?.desiredSubtitle = nil }
        subtitles.nativeChosen = { [weak self] in self?.externalSubtitles.nativePickedAutomatically() }
        subtitles.clockChanged = { [weak self] in self?.followSubtitleDelay() }
        followSubtitleDelay()
    }
    private var styleObserver: NSObjectProtocol?
    private var sleepObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var backgroundObservers: [NSObjectProtocol] = []
    @ObservationIgnored private let backgroundGrace = BackgroundGrace(name: "Video")
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    private func recordThermalState() {
        guard player.currentItem != nil else { return }
        let state = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        let seconds = player.currentTime().seconds
        Diagnostics.shared.record(.info, "player", "thermal=\(state) at=\(seconds.isFinite ? Int(seconds) : -1)s playing=\(player.timeControlStatus == .playing)")
    }
    @ObservationIgnored private var jumpObserver: NSObjectProtocol?
    @ObservationIgnored private var jumpResume: Task<Void, Never>?
    /// Where the clock was at the last jump notice or once-a-second sample: none before the first sample, so the
    /// seek that restores a saved place (which has its own start, `restorePositionIfNeeded`) isn't taken for one.
    @ObservationIgnored private var clockMark: SeekResume.Clock?
    private func markClock() {
        let seconds = player.currentTime().seconds
        clockMark = seconds.isFinite
            ? SeekResume.Clock(seconds: seconds, at: ProcessInfo.processInfo.systemUptime,
                               rate: player.timeControlStatus == .playing ? Double(player.rate) : 0)
            : nil
    }
    /// For a while after a jump (a seek: `SeekResume.Clock` tells a rate change apart), plays as soon as a few seconds
    /// are in, rather than waiting for AVPlayer to predict the download will keep up (`SeekResume`, #1213). It looks
    /// five times a second, only until the player is paused or the time is up; live streams keep to their edge.
    private func resumeAfterJump() {
        jumpResume?.cancel()
        let active = generation
        jumpResume = Task { @MainActor [weak self] in
            let end = Date().addingTimeInterval(SeekResume.window)
            while Date() < end {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self, self.generation == active, let item = self.player.currentItem,
                      self.player.timeControlStatus != .paused else { return }
                let reason = self.player.reasonForWaitingToPlay
                guard self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate, item.status == .readyToPlay,
                      !item.duration.isIndefinite, reason == .toMinimizeStalls || reason == .evaluatingBufferingRate else { continue }
                let now = self.player.currentTime()
                let loaded = item.loadedTimeRanges.lazy.map(\.timeRangeValue).first { CMTimeRangeContainsTime($0, time: now) }
                let ahead = loaded.map { CMTimeRangeGetEnd($0).seconds - now.seconds } ?? 0
                guard SeekResume.shouldPlay(ahead: ahead, remaining: item.duration.seconds - now.seconds) else { continue }
                Diagnostics.shared.record(.info, "player", "jump resume ahead=\(String(format: "%.1f", ahead))s")
                self.player.playImmediately(atRate: self.player.rate)
            }
        }
    }
    @ObservationIgnored private var delayObserver: NSObjectProtocol?
    /// Shows delayed subtitle lines at the player's clock (`SubtitleCues.advance`), only while a delay is set.
    @ObservationIgnored private var subtitleTimeObserver: Any?
    /// Delayed subtitles (#599) reach the screen on a quarter-second clock rather than on the once-a-second sample.
    /// A subtitle file the app shows itself (#576) has a twentieth-of-a-second one, so its lines are on time to a
    /// frame or so. Otherwise the lines go up as AVPlayer hands them over, so no clock runs: it would only wake the
    /// main thread.
    private func followSubtitleDelay() {
        let interval: Double? = subtitles.needsClock ? 0.05 : SubtitleDelay.load() > 0 ? 0.25 : nil
        guard interval != subtitleClockInterval else { return }
        if let observer = subtitleTimeObserver { player.removeTimeObserver(observer); subtitleTimeObserver = nil }
        subtitleClockInterval = interval
        guard let interval else { return }
        subtitleTimeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: interval, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.subtitles.advance(to: time.seconds) }
        }
    }
    @ObservationIgnored private var subtitleClockInterval: Double?
    /// The subtitle track picked in the player's menu, for the next episodes of the same title (#779) and, kept across
    /// launches, for other videos in its language (#1174).
    @ObservationIgnored private var subtitleChoice = SubtitleChoice.saved()
    /// The title the playing item belongs to (`Channel.skipScope`).
    @ObservationIgnored private var subtitleScope: String?

    /// The viewer picked one of the item's own subtitle tracks, or Off (nil), in the player's menu.
    func choseSubtitle(_ option: AVMediaSelectionOption?) {
        // Explicit Off is saved as an empty name, so it is told apart from "no choice yet":
        // with no choice, an embedded track comes on by default (Chinese first).
        subtitleChoice = option.map { SubtitleChoice(scope: subtitleScope ?? "", name: $0.displayName, language: $0.extendedLanguageTag) }
            ?? SubtitleChoice(scope: subtitleScope ?? "", name: "", language: nil)
        desiredSubtitle = option
        desiredSubtitleItem = player.currentItem
        SubtitleChoice.save(subtitleChoice)
        if option == nil {
            // R28: Off means off, at once and on every path: the external file steps aside and the
            // lines already on screen go, instead of waiting for a selection-change notice that the
            // re-assert could beat. The saved empty name keeps it off on the next episode too.
            externalSubtitles.nativeChosen()
            subtitles.clearLines()
        } else {
            // Picked again after Off: a fresh legible output, or the cue flow can stay silent.
            subtitles.refreshOutput()
        }
    }
    /// The embedded track that should stay selected on the current item, re-asserted after seeks and
    /// pauses: AVKit/system media-selection could otherwise reset it to Off mid-playback.
    @ObservationIgnored private var desiredSubtitle: AVMediaSelectionOption?
    @ObservationIgnored private var desiredSubtitleItem: AVPlayerItem?
    /// When AVKit's transport bar last appeared. Summoning the controls made AVKit report a
    /// subtitle "Off" pick of its own (its menu syncing), which closed the embedded subtitles
    /// and saved Off; an Off reported right after the bar appears is that sync, not the viewer.
    @ObservationIgnored private var controlsShownAt: Date?
    /// Whether this showing of the controls already produced the sync "Off" described below.
    @ObservationIgnored private var controlsSyncOffSeen = false
    func noteControls(visible: Bool) {
        if visible { controlsShownAt = Date(); controlsSyncOffSeen = false }
        reassertSubtitle()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.reassertSubtitle()
        }
    }
    private func reassertSubtitle() {
        guard let item = player.currentItem, item === desiredSubtitleItem, let wanted = desiredSubtitle else { return }
        Task { @MainActor [weak self] in
            guard let self, self.player.currentItem === item, self.desiredSubtitle === wanted,
                  let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  group.options.contains(wanted),
                  item.currentMediaSelection.selectedMediaOption(in: group) != wanted else { return }
            item.select(wanted, in: group)
            self.subtitles.refreshOutput()
        }
    }

    /// AVKit's own Subtitles menu (tvOS) reported a pick: a subtitle track or Off is remembered and an external file steps aside;
    /// the Audio group's picks come through the same call and are left alone.
    func chooseNativeSubtitle(_ option: AVMediaSelectionOption?, in group: AVMediaSelectionGroup) {
        guard group.options.contains(where: { $0.mediaType == .subtitle || $0.mediaType == .closedCaption }) else { return }
        // AVKit reports an "Off" of its own as its transport bar appears (its menu syncing, also after
        // `nativeOff` steps the track aside for a downloaded file): that one is not a pick. R28: it was
        // told apart by a 2.5 s window after the bar appeared, which also swallowed the viewer's real
        // Off — reaching the subtitle menu and choosing Off is exactly what happens in those seconds,
        // and the menu then showed Off checked while the subtitles stayed. The sync lands with the bar
        // itself, so only the first Off within a blink of the bar appearing is the sync; every later
        // Off is the viewer, and it turns native and external subtitles off and is remembered.
        if option == nil, !controlsSyncOffSeen,
           let shown = controlsShownAt, Date().timeIntervalSince(shown) < 0.7,
           desiredSubtitle != nil || (externalSubtitles.pinned && ExternalSubtitles.priority) {
            controlsSyncOffSeen = true
            Diagnostics.shared.record(.warning, "player", "subtitle Off reported as controls appeared; keeping the track")
            reassertSubtitle()
            return
        }
        choseSubtitle(option)
        externalSubtitles.nativeChosen()
    }

    /// Picks the remembered track in an item that is ready, once the system has made its own choice.
    /// Returns whether it found the track there.
    @discardableResult
    private func restoreSubtitleChoice(_ item: AVPlayerItem, channel: Channel) async -> Bool {
        // A downloaded subtitle the viewer chose outranks the track remembered from an earlier episode.
        guard !(externalSubtitles.pinned && ExternalSubtitles.priority),
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return false }
        let options = group.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        guard !options.isEmpty else { return false }
        let choice = subtitleChoice
        // Explicit Off (empty name) stays off.
        if let choice, choice.name.isEmpty { desiredSubtitle = nil; desiredSubtitleItem = item; return true }
        var index: Int?
        if let choice, choice.scope == channel.skipScope || choice.language != nil {
            index = choice.index(among: options.map { ($0.displayName, $0.extendedLanguageTag) }, in: channel.skipScope)
        }
        // No (matching) saved choice: embedded subtitles default ON, Chinese first, then the
        // system-selected track, then the first track.
        if index == nil {
            let chinese = ["zh-hans", "zh-cn", "zh", "chi", "zho", "zh-hant", "zh-tw"]
            index = options.firstIndex { option in
                let tag = (option.extendedLanguageTag ?? "").lowercased()
                return chinese.contains(tag) || tag.hasPrefix("zh")
            } ?? options.firstIndex { $0.displayName.contains("中文") || $0.displayName.contains("简体") || $0.displayName.contains("繁体") }
            ?? item.currentMediaSelection.selectedMediaOption(in: group).flatMap { options.firstIndex(of: $0) }
            ?? 0
        }
        guard let index else { return false }
        desiredSubtitle = options[index]; desiredSubtitleItem = item
        if item.currentMediaSelection.selectedMediaOption(in: group) != options[index] { item.select(options[index], in: group) }
        return true
    }

    /// Subtitle files beside the video, or added while it plays, that the app shows itself (#576).
    let externalSubtitles = ExternalSubtitles()
    /// The subtitle lines the player's overlay draws (`SubtitleOverlay`).
    let subtitles = SubtitleCues()
    /// The saved subtitle style as the rule AVPlayer lays over every subtitle cue it draws itself.
    private static func subtitleRules() -> [AVTextStyleRule] {
        AVTextStyleRule(textMarkupAttributes: SubtitleStyle.load().attributes).map { [$0] } ?? []
    }
    private var observation: NSKeyValueObservation?
    private var failureObserver: NSObjectProtocol?
    private var preparation: Task<Void, Never>?
    /// The loopback HLS adapter behind this open (the Mac always, a
    /// panel playlist on iPhone/Apple TV since R90), stopped with it.
    private var proxy: HLSProxy?
    /// The session on screen, which casts from the Bilibili app control.
    static weak var current: PlaybackSession?
    func start(_ channel: Channel) {
        Self.current = self
        // The queue has already moved on to this episode by itself.
        if let advanced, advanced == channel { self.advanced = nil; return }
        lines = channel.alternates.isEmpty ? [] : channel.lines
        // R67: start on the route that last played for this live source,
        // not always route one; failure still walks to the next route
        // (wrapping), and the route that plays is remembered in turn.
        line = lines.isEmpty ? 0 : min(max(rememberedLine, 0), lines.count - 1)
        triedLines = [line]
        panelRefusedRetries = 0; panelRetryPending = false
        liveReconnects = 0; liveOpenedAt = .now; viewerPaused = false
        liveProgressPosition = nil; liveProgressAt = nil; liveGoodSince = nil
        // A new channel is another source's try: it earns its own lines and, when they fail, its own source switch.
        sourceSwitched = false
        unresolvedStalker = nil
        open(lines.isEmpty ? channel : lines[line])
    }

    /// Plays line `index` of the live channel, as the viewer chose: the others are there to fall back on again.
    func choose(line index: Int) {
        guard lines.indices.contains(index), index != line else { return }
        Diagnostics.shared.record(.info, "player", "line \(index + 1)/\(lines.count) chosen")
        line = index; triedLines = [index]
        panelRefusedRetries = 0; panelRetryPending = false
        liveReconnects = 0; liveOpenedAt = .now; viewerPaused = false
        liveProgressPosition = nil; liveProgressAt = nil; liveGoodSince = nil
        unresolvedStalker = nil
        open(lines[index], keepingHooks: true)
    }

    /// The channel's next line not tried since it was chosen, when this one failed or hasn't started (#679); false when
    /// there is none left. A line that played a while before it dropped leaves every line to try again.
    private func tryNextLine(after failure: Error?, reopening: Channel? = nil) -> Bool {
        // R75: a panel live/VOD line refused before it ever played, with
        // the panel's intermittent 403 sharing page, is asked again as it
        // stands after a short pause — the same ask seconds later is
        // answered with the stream (spacextv.live, tested 2026-12-27).
        // Walking straight to the next line burned every line of the
        // same account in one burst and the channel/title failed.
        // R89: a live-list channel is covered by the spaced reconnect
        // below instead (it also covers 401 and a held connection, which
        // this 403-only re-ask never did); a panel title keeps this.
        if panelRetryPending || liveReconnectPending { return true }
        let current = lines.indices.contains(line) ? lines[line] : (reopening ?? playing)
        if liveSourceKey == nil, let current,
           IPTVVODPlayback.refusedRetry(
               panel: isPanelVOD(current) || IPTVVODPlayback.isPanelLive(url: current.url),
               httpStatus: effectiveHTTPStatus, ready: lineReadyAt != nil,
               retries: panelRefusedRetries,
               untriedAlternate: lines.count > 1 && (1..<lines.count).contains {
                   !triedLines.contains((line + $0) % lines.count) }) {
            panelRefusedRetries += 1
            panelRetryPending = true
            loading = true; error = nil
            let activeGeneration = generation
            Diagnostics.shared.record(.warning, "player",
                "panel line refused HTTP 403 host=\(current.url.host() ?? "-"); asking again (\(panelRefusedRetries))")
            note(L10n.text("Trouble with %@ (%@), trying again",
                           Self.server(current.url.host()), "HTTP 403"))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2.5))
                guard let self, self.generation == activeGeneration else { return }
                self.panelRetryPending = false
                self.open(current, keepingHooks: true)
            }
            return true
        }
        if let readyAt = lineReadyAt, readyAt.duration(to: .now) > .seconds(60) { triedLines = [line] }
        // R89: a live channel that pictured and then dropped or froze is
        // reopened on the same line, spaced, before any other line is
        // asked — the other ask is the same account's one connection,
        // still counted against the stream that just stopped.
        // R89: a panel title (Xtream/Stalker movie or episode) shares
        // the live channel's one-connection path and its first-frame
        // freeze, so it shares the spaced reconnect too.
        if (liveSourceKey != nil || current.map(isPanelVOD) == true), showsPicture, let current,
           scheduleLiveReconnect(current, failure: failure, rotate: false) { return true }
        // R91: a panel ask refused (401/403…) does not burn the
        // alternate ask at once — that burst is what kept the
        // account's one connection counted and every ask refused
        // (alb4k HTTP 401, R90). The alternate is asked after the
        // spaced reconnect wait, as every later ask already was.
        if (liveSourceKey != nil || current.map(isPanelVOD) == true), let current,
           isPanelChannel(current), LiveReconnect.isRefusedStatus(effectiveHTTPStatus),
           scheduleLiveReconnect(current, failure: failure, rotate: lines.count > 1) { return true }
        guard lines.count > 1,
              let next = (1..<lines.count).map({ (line + $0) % lines.count }).first(where: { !triedLines.contains($0) }) else {
            // R89: every line asked once and refused at once is not yet a
            // dead channel — it is a panel still counting the connection
            // just closed. The same address is asked again after growing
            // waits, bounded by the source's loading timeout, before the
            // error that steps the list to the next channel. This is the
            // one place every live failure passes (instant refusal, no
            // picture, start timeout, a portal that gave no address), so
            // no failure path can skip a channel in seconds any more.
            if (liveSourceKey != nil || current.map(isPanelVOD) == true), let current,
               scheduleLiveReconnect(current, failure: failure, rotate: lines.count > 1) { return true }
            // No line left: the title's other sources, one after another until one plays or they run out. A link
            // that became ready and then died (expired signed segments) fails over the same way; a mid-watch drop
            // already had its reopenings (`resumeAfterDrop`).
            guard !sourceSwitched, let switchSource = onSourceExhausted else { return false }
            sourceSwitched = true
            guard switchSource() else { return false }
            Diagnostics.shared.record(.warning, "player", "no line played; trying another source")
            switchNotice = L10n.text("Trying another source")
            return true
        }
        Diagnostics.shared.record(.warning, "player", "line \(line + 1)/\(lines.count) \(failure.map(Self.describe) ?? "not ready"); trying line \(next + 1)")
        let failed = line
        line = next; triedLines.insert(next)
        open(lines[next], keepingHooks: true)
        note(L10n.text("Line %@ didn't play. Trying line %@.", "\(failed + 1)", "\(next + 1)"))
        return true
    }

    /// The HTTP status behind the failure now, read from the item's error
    /// log directly: the sampler fills `transfer.httpStatus` once a
    /// second, and an instant refusal was judged before it ever ran, so
    /// the spaced re-ask that needed the status never fired (R89).
    private var effectiveHTTPStatus: Int? {
        if let status = transfer.httpStatus { return status }
        guard let code = item?.errorLog()?.events.last?.errorStatusCode,
              (400..<600).contains(code) else { return nil }
        return code
    }

    /// R89: opens the live channel again after a growing wait
    /// (`LiveReconnect`), releasing the failed item first so the panel
    /// lets go of the account's one connection during the wait — the
    /// wait is the point. `rotate` alternates the asks (the same .m3u8
    /// address under VLC's name, then the native name) spaced, never in
    /// a burst. False when the channel is judged instead: the loading
    /// timeout has run out, or the reconnects are used up.
    private func scheduleLiveReconnect(_ channel: Channel, failure: Error?, rotate: Bool) -> Bool {
        guard !liveReconnectPending else { return true }
        // R92: a picture layer ready at 0.5s with zero bytes behind
        // a 401 counted as played, reset the loading budget every
        // reconnect, and the channel looped for ever (2026-12-28
        // log: picture after=0.53s, received=0, played=true).
        let played = (showsPicture && transfer.received > 0)
            || (isPanelVOD(channel) && transfer.received > 0)
            // R100: a panel title that was loading with speed and
            // then errored (有速度加载一会就报错, 2026-12-30) had
            // received bytes but no picture yet, and a slow start
            // past the twenty-second budget judged it instead of
            // reconnecting. Bytes arriving prove the panel was
            // feeding it: it takes the spaced reconnect (bounded
            // by the attempt cap), not the start budget.
        let elapsed = liveOpenedAt.map { Self.seconds($0.duration(to: .now)) } ?? 0
        let status = effectiveHTTPStatus
        let refused = LiveReconnect.isRefusedStatus(status)
            || Self.refusedLink(failure, log: item?.errorLog())
            || Self.networkFailure(failure)
        guard let delay = LiveReconnect.delay(attempt: liveReconnects, refused: refused,
                                              elapsed: elapsed,
                                              timeout: liveSourceKey != nil ? startTimeout : 20,
                                              played: played) else { return false }
        // A pictured title reopens where it froze, not at its start.
        let resumeAt = hasTimeline
            ? (pendingResume ?? player.currentTime().seconds) : nil
        var reopening: Channel
        if let resumeAt, resumeAt.isFinite, resumeAt > 1 {
            reopening = Channel(name: channel.name, group: channel.group, url: channel.url,
                                logo: channel.logo, headers: channel.headers,
                                skipScope: channel.skipScope, historyContext: channel.historyContext,
                                resumePosition: resumeAt,
                                subtitles: channel.subtitles, skips: channel.skips,
                                bilibiliPart: channel.bilibiliPart)
            reopening.guideID = channel.guideID
        } else { reopening = channel }
        liveReconnects += 1
        liveReconnectPending = true
        liveGoodSince = nil
        if played { liveOpenedAt = .now }
        loading = true; error = nil; showsPicture = false
        liveProgressPosition = nil; liveProgressAt = nil
        liveFreezeNudges = 0; liveFreezeNudgeAt = nil
        Diagnostics.shared.record(.warning, "player",
            "live reconnect host=\(channel.url.host() ?? "-") attempt=\(liveReconnects) in=\(Int(delay))s refused=\(refused) status=\(status.map(String.init) ?? "-") elapsed=\(Int(elapsed))s played=\(played) \(failure.map(Self.describe) ?? "no picture/stall")")
        // R90: one named line, not a stack — R89 showed "waiting for
        // the host / connecting / connection dropped, reconnecting"
        // at once, three states for one wait.
        if let status, LiveReconnect.isRefusedStatus(status) {
            steps = [L10n.text("Trouble with %@ (%@), trying again",
                               Self.server(channel.url.host()), "HTTP \(status)")]
        } else if played {
            steps = [L10n.text("The connection dropped. Reconnecting")]
        } else {
            steps = [L10n.text("The server hasn't answered yet. Still trying…")]
        }
        noteKind = nil
        // Let go of the connection now, not when the wait ends: the
        // item, and the loopback adapter's upstream fetch behind it.
        detachItem(); observation = nil
        player.pause(); player.replaceCurrentItem(with: nil)
        if let proxy { Task { await proxy.stop() }; self.proxy = nil }
        let activeGeneration = generation
        liveReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.generation == activeGeneration else { return }
            self.liveReconnectPending = false
            if self.lines.count > 1, resumeAt == nil {
                if rotate { self.line = (self.line + 1) % self.lines.count }
                // Every line counts as tried, so the next failure is the
                // next spaced reconnect, not an instant burst of asks.
                self.triedLines = Set(self.lines.indices)
                self.open(self.lines[self.line], keepingHooks: true)
            } else {
                if self.lines.count > 1 { self.triedLines = Set(self.lines.indices) }
                // R94: a Stalker live reconnect re-asks create_link
                // (above); Xtream reopens its one .m3u8 address.
                self.open(resumeAt == nil ? (self.unresolvedStalker ?? reopening) : reopening,
                          keepingHooks: true)
            }
        }
        return true
    }

    /// Plays `renewed`, a fresh link to the episode `channel` from its source, from `position`. True once it is handled
    /// (playing, an MKV the device can't play, or a playback that moved on meanwhile); false when it can't be prepared,
    /// logged under `context`, for the caller's fallback.
    private func reopen(_ channel: Channel, renewed: Channel, at position: Double, generation active: UUID, context: String) async -> Bool {
        let reopened = Channel(name: channel.name, group: channel.group, url: renewed.url, logo: channel.logo,
                               headers: renewed.headers, skipScope: channel.skipScope, historyContext: channel.historyContext,
                               resumePosition: position > 0 ? position : channel.resumePosition,
                               subtitles: renewed.subtitles.isEmpty ? channel.subtitles : renewed.subtitles,
                               skips: renewed.skips.isEmpty ? channel.skips : renewed.skips,
                               bilibiliPart: channel.bilibiliPart)
        do {
            let prepared = try await prepare(reopened)
            guard generation == active, !Task.isCancelled else { Self.stopAdapter(prepared); return true }
            if prepared.matroska {
                Self.stopAdapter(prepared)
                if let line = onUnplayableFile?() {
                    Diagnostics.shared.record(.warning, "player", "mkv original; switching to line=\(line)")
                    switchNotice = L10n.text("The original file is MKV, which Apple devices can't play, so the %@ line is playing instead.", line)
                } else {
                    Diagnostics.shared.record(.warning, "player", "mkv original; no transcoded line")
                    error = L10n.text("This video is an MKV file, which Apple devices can't play."); loading = false
                }
                return true
            }
            if position > 0 { pendingResume = position }
            // A renewed source can add or replace native markers for this same episode.
            sourceSkips = reopened.skips; skipOffer = nil
            playing = reopened; automatic = prepared.url
            configure(reopened, url: prepared.url, generation: active)
            return true
        } catch {
            guard generation == active, !Task.isCancelled else { return true }
            Diagnostics.shared.failure("player", context, error)
            return false
        }
    }

    /// A link its server refused (HTTP 401, 403, 404 or 410), before it played or while it played. For a catalog episode
    /// that is usually a signed link that expired: an "interrupted" 403 is one that played first. The source is asked for
    /// a fresh link, which plays from where this one was, at most once a minute, so a source whose links are refused at
    /// once still ends in its error. When the source gives no link, the same one, or one that can't be prepared,
    /// `otherwise` goes on as the failure would have. (Yingxia 1.7.7's refused-link renewal; fixes the B站 ~20-minute
    /// stop, whose signed link expires mid-episode, T472.)
    private func renewRefusedLink(after failure: Error?, refused: Bool, channel: Channel, generation active: UUID,
                                  otherwise: @escaping @MainActor () -> Void) -> Bool {
        guard refused || [401, 403, 404, 410].contains(transfer.httpStatus ?? 0),
              !isLive, renewLink != nil, channel.historyContext != nil,
              refusalRenewedAt.map({ $0.duration(to: .now) > .seconds(60) }) ?? true else { return false }
        refusalRenewedAt = .now
        let current = player.currentTime().seconds
        let position = current.isFinite && current > 1 ? current : (pendingResume ?? 0)
        detachItem(); observation = nil; loading = true
        Diagnostics.shared.record(.warning, "player", "link refused at=\(Int(position))s \(failure.map(Self.describe) ?? "-"); asking the source for a fresh one")
        preparation = Task { [weak self] in
            guard let self else { return }
            let renewed = await self.renewLink?(channel)
            guard self.generation == active, !Task.isCancelled else { return }
            if let renewed, renewed.url != channel.url {
                if await self.reopen(channel, renewed: renewed, at: position, generation: active, context: "refused renew prepare") { return }
            } else {
                Diagnostics.shared.record(.warning, "player", "refused link not renewed: the source gave \(renewed == nil ? "no link" : "the same link")")
            }
            guard self.generation == active, !Task.isCancelled else { return }
            otherwise()
        }
        return true
    }

    /// `keepingHooks`: another line of the same channel. `stop` clears the store's callbacks, and nothing re-installs
    /// them while the channel is unchanged, so a line switch used to lose source failover, link renewal and
    /// auto-play-next for the rest of the episode: the next stall ended in an error instead of switching source.
    private func open(_ channel: Channel, keepingHooks: Bool = false) {
        savedDownload = channel.url.scheme == DownloadLibrary.scheme
        let hooks = keepingHooks ? (onPlaybackEnded, onUnplayableFile, onSourceExhausted, renewLink, upcomingEpisode, playsOn, onAdvance) : nil
        let resolver = resolveLiveLine
        stop()
        resolveLiveLine = resolver
        if let hooks {
            (onPlaybackEnded, onUnplayableFile, onSourceExhausted, renewLink, upcomingEpisode, playsOn, onAdvance) = hooks
        }
        error = nil; errorSymbol = "play.slash.fill"; loading = true; showsPicture = false; pictureLayerReady = false; openedAt = .now; qualities = []; quality = nil; switchNotice = nil
        clearDriveCopyNotice()
        // The previous stream's cache bar must not show for this one (a source that isn't read through the cache has none).
        StreamCacheProgress.active = nil
        let live = false
        begin(channel, live: live)
        isLive = live
        rangeRetried = false
        proxyRetried = false; fileRemuxRetried = false; liveRemuxRetried = false; refusalRenewedAt = nil
        loopbackRecovered = nil; dropRecovery = PlaybackDropRecovery(); reopenedAfterDrop = false; silentStall.reset(); progressStall.reset()
        ErrorReports.shared.playing(live: isLive, format: channel.url.pathExtension, source: channel.historyContext?.sourceKey)
        let activeGeneration = generation
        lineReadyAt = nil
        if !savedDownload {
            // A loopback accelerator gets the full wait and no silent check inside it: its first
            // bytes wait on its own download threads, and 12 s of nothing from it is a slow start,
            // not the dead host the check exists for (`LocalAccelProxy`).
            let localProxy = LocalAccelProxy.isProxy(channel.url)
            let multipleLines = lines.count > 1
            let liveSource = liveSourceKey != nil
            let panelVOD = isPanelVOD(channel)
            // R89: a reconnect reopening gets what is left of the
            // channel's loading timeout, not a fresh full wait each
            // time — five silent reopenings at 20 s apiece was the
            // loading card for minutes. Five seconds at least, so the
            // last spaced ask still gets its chance to answer.
            let elapsed = liveOpenedAt.map { Self.seconds($0.duration(to: .now)) } ?? 0
            let timeout = liveSource && liveReconnects > 0
                ? max(5, min(startTimeout, startTimeout - elapsed)) : startTimeout
            let wait = Duration.seconds(liveSource ? timeout + 5 : max(panelVOD
                ? IPTVVODPlayback.startWait(panelVOD: true, hasMultipleLines: multipleLines, localProxy: localProxy)
                : LivePlayback.startWait(live: liveSource, hasMultipleLines: multipleLines, localProxy: localProxy), 0))
            lineWatch = Task { [weak self] in
                // A source that never sends a byte (the host doesn't answer) gives way at the silent check; one that has
                // started sending gets the full wait. With no next line and no other source either, the wait ends in
                // an error the viewer can retry or leave from, never in "still connecting" forever (tvbox 玩偶).
                let first = Duration.seconds(liveSource && !localProxy ? timeout
                    : panelVOD
                    ? IPTVVODPlayback.startSilentCheck(panelVOD: true, hasMultipleLines: multipleLines, localProxy: localProxy)
                    : LivePlayback.startSilentCheck(live: liveSource, hasMultipleLines: multipleLines, localProxy: localProxy))
                try? await Task.sleep(for: first)
                guard let self, !Task.isCancelled, self.generation == activeGeneration, self.lineReadyAt == nil, self.error == nil else { return }
                if self.transfer.received > 0 {
                    // R78: bytes are arriving, however slowly — the start
                    // is not cut at the fixed wait while they keep coming
                    // (有速度，加载慢，就直接给断了？). Each round that
                    // received more earns another; a line that stopped
                    // sending, or trickles past the cap, gives way as
                    // before. A silent line never enters here.
                    var progress = StartProgress(received: 0)
                    var remaining = wait - first
                    // R88: with a fallback ask waiting, a trickling start
                    // earns one extension round, not eight — R78's eight
                    // rounds held the loading screen for minutes on a
                    // line that answered but never pictured, and the
                    // channel was skipped before the fallback was tried.
                    // A single ask keeps the full patience.
                    let maxRounds = multipleLines || liveSource || panelVOD ? 1 : StartProgress.maxExtensions
                    while progress.extensions < maxRounds,
                          progress.shouldExtend(received: self.transfer.received) {
                        if remaining > .zero { try? await Task.sleep(for: remaining) }
                        guard !Task.isCancelled, self.generation == activeGeneration, self.lineReadyAt == nil, self.error == nil else { return }
                        remaining = .seconds(15)
                        Diagnostics.shared.record(.info, "player", "start still receiving host=\(self.transfer.host ?? channel.url.host() ?? "-") received=\(self.transfer.received) round=\(progress.extensions)")
                    }
                }
                if !self.tryNextLine(after: nil), self.generation == activeGeneration, self.lineReadyAt == nil, self.error == nil {
                    Diagnostics.shared.record(.warning, "player", "start timed out host=\(self.transfer.host ?? channel.url.host() ?? "-") received=\(self.transfer.received)")
                    self.preparation?.cancel(); self.preparation = nil
                    self.detachItem(); self.observation = nil
                    self.error = L10n.text("The server didn't answer in time, so this line stopped loading. Try again, choose another line or source, or go back.")
                    self.loading = false
                }
            }
        }
        Diagnostics.shared.record(.info, "player", "start name=\(channel.name) group=\(channel.group) host=\(channel.url.host() ?? "-") ext=\(channel.url.pathExtension) live=\(liveSourceKey != nil) headers=\(channel.headers.keys.sorted().joined(separator: ","))")
        preparation = Task { [weak self] in
            guard let self else { return }
            var channel = channel
            // R47: a live spider's proxy line resolves through its
            // `playerContent` first (the on-demand route); the raw line is
            // the fallback when the spider answers with itself or fails.
            if channel.url.scheme?.lowercased() == "stalker-play" { self.unresolvedStalker = channel }
            if let resolver = self.resolveLiveLine, let resolved = await resolver(channel) {
                guard self.generation == activeGeneration, !Task.isCancelled else { return }
                channel = resolved
                // R60: a resolved Stalker channel can carry its other form as
                // a second line (HLS first, the portal's TS line behind it);
                // the lines were read from the unresolved channel, which had
                // none, so take them from the resolved one.
                if !resolved.alternates.isEmpty {
                    self.lines = resolved.lines
                    self.line = min(max(self.rememberedLine, 0), self.lines.count - 1)
                    self.triedLines = [self.line]
                    channel = self.lines[self.line]
                }
            }
            // R60: a Stalker channel whose create_link failed is still its
            // stalker-play address here. Playing that address waited forever
            // on a black screen; say so instead, and the live list moves on
            // to the next channel as it does for any channel that can't play.
            if channel.url.scheme?.lowercased() == "stalker-play" {
                guard self.generation == activeGeneration, !Task.isCancelled else { return }
                Diagnostics.shared.record(.warning, "player", "stalker channel unresolved name=\(channel.name)")
                // R89: asked again spaced (a fresh create_link) before
                // the channel is judged and the list steps on.
                if self.tryNextLine(after: nil, reopening: channel) { return }
                self.error = L10n.text("The portal gave no playable address for this channel.")
                self.loading = false
                return
            }
            let prepared: Prepared
            do { prepared = try await self.prepare(channel) }
            catch {
                guard self.generation == activeGeneration, !Task.isCancelled else { return }
                if self.tryNextLine(after: error, reopening: channel) { return }
                self.error = error.localizedDescription; self.loading = false; return
            }
            guard self.generation == activeGeneration, !Task.isCancelled else { return Self.stopAdapter(prepared) }
            self.proxy = prepared.adapter
            // Drives keep originals as uploaded. One that couldn't be repackaged for AVPlayer: say so now, or
            // switch to the drive's transcoded line, instead of letting AVPlayer fail with a vague error.
            if prepared.matroska {
                if let line = self.onUnplayableFile?() {
                    Diagnostics.shared.record(.warning, "player", "mkv original; switching to line=\(line)")
                    self.switchNotice = L10n.text("The original file is MKV, which Apple devices can't play, so the %@ line is playing instead.", line)
                    return
                }
                Diagnostics.shared.record(.warning, "player", "mkv original; no transcoded line")
                self.error = L10n.text("This video is an MKV file, which Apple devices can't play."); self.loading = false; return
            }
            let address = prepared.url
            // HLS whose MPEG-TS segments carry HEVC: AVPlayer plays the sound and drops the picture, and finding that out by
            // listening took six seconds and then a restart. A stream not yet looked at is looked at before it plays (its
            // playlist and first segment, as the repackaging does anyway); the answer is kept, so the next play of it
            // starts straight away, repackaged or as it is.
            // Not through a loopback accelerator: its extensionless address is a file, and the
            // look below would fetch that file whole, as a playlist, ahead of the first frame.
            // A playlist behind one that really needs repackaging is still caught while it plays
            // (`checkSegmentedPicture`).
            // R90: a panel channel's verdict is kept by its own
            // address — the loopback adapter's address is new every
            // open — and its name alone never preprobes (`PanelHLS`):
            // the F1 UHD channel's look-ahead burst was refused on
            // the one connection, then the direct open behind it was.
            let panel = self.isPanelChannel(channel)
            let verdictURL = panel ? channel.url : address
            if Self.mayBeSegmentedHLS(address),
               (liveSourceKey != nil
                   ? LivePlayback.preprobesHEVC(live: true, verdict: HEVCTransportMemory.verdict(verdictURL),
                                                nameHintsHEVC: LivePlayback.nameHintsHEVC(channel.name, group: channel.group),
                                                panel: panel)
                   : IPTVVODPlayback.preprobesHEVC(panelVOD: isPanelVOD(channel),
                                                  verdict: HEVCTransportMemory.verdict(verdictURL))),
               !Remux.isRemuxed(address), !LocalAccelProxy.isProxy(address) {
                if HEVCTransportMemory.verdict(verdictURL) == nil { self.note(L10n.text("Connecting to %@", Self.server(channel.url.host()))) }
                var remuxed: URL?
                var openError: Error?
                do { remuxed = try await HLSRemux.open(address, headers: channel.headers, hevcOnly: true,
                                                       singleConnection: panel) }
                catch { openError = error }
                // R76: a panel that intermittently refuses with its 403
                // sharing page (R75) is asked once more, spaced, before
                // falling back to a direct open that would play a 4K
                // channel as sound alone.
                if remuxed == nil, let firstError = openError, IPTVVODPlayback.isPanelLive(url: address),
                   Self.httpStatus(firstError) == 403 {
                    try? await Task.sleep(for: .seconds(2.5))
                    guard self.generation == activeGeneration, !Task.isCancelled else { return }
                    do { remuxed = try await HLSRemux.open(address, headers: channel.headers, hevcOnly: true,
                                                           singleConnection: panel); openError = nil }
                    catch { openError = error }
                }
                // A 4K-named channel that turns out to carry no HEVC to
                // repackage is remembered, so it opens directly from
                // then on instead of paying the repackaged open first
                // every time. A refusal or a network failure says
                // nothing about the picture and is not remembered.
                if remuxed == nil, liveSourceKey != nil, let openError, Self.nothingToRepackage(openError) {
                    HEVCTransportMemory.remember(verdictURL, hevc: false)
                }
                guard self.generation == activeGeneration, !Task.isCancelled else { if let remuxed { Remux.stop(remuxed) }; return }
                // A known-HEVC live channel whose repackager could not open
                // this time keeps its verdict; the direct open below and the
                // no-picture repackager still get their chance.
                if liveSourceKey == nil || remuxed != nil { HEVCTransportMemory.remember(verdictURL, hevc: remuxed != nil) }
                if let remuxed {
                    Diagnostics.shared.record(.info, "player", "hls hevc in ts; repackaged at start host=\(address.host() ?? "-")")
                    self.note(L10n.text("Repackaging the video for this device"))
                    self.configure(channel, url: remuxed, generation: activeGeneration)
                    self.playing = channel; self.automatic = remuxed
                    self.externalSubtitles.begin(channel, playing: remuxed)
                    self.loadPartExtras(channel, generation: activeGeneration)
                    self.qualities = DashStreams.qualities(for: remuxed)
                    self.quality = nil
                    return
                }
            }
            self.configure(channel, url: address, generation: activeGeneration)
            self.playing = channel; self.automatic = address
            self.externalSubtitles.begin(channel, playing: address)
            self.loadPartExtras(channel, generation: activeGeneration)
            self.qualities = DashStreams.qualities(for: address)
            self.quality = nil
        }
    }
    /// Whether an address may be HLS with MPEG-TS segments: a playlist, or an address with no file extension (a redirect to one).
    private static func mayBeSegmentedHLS(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme), !url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        return ext == "m3u8" || ext.isEmpty || ext.allSatisfy(\.isNumber)
    }

    private func configure(_ channel: Channel, url: URL, generation activeGeneration: UUID) {
        clockMark = nil
        #if !os(macOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { Diagnostics.shared.failure("player", "audio session", error); self.error = error.localizedDescription }
        #endif
        if !url.isFileURL {
            note(L10n.text("Connecting to %@", Self.server(CloudStreams.transfer(for: url)?.host ?? Remux.transfer(for: url)?.host ?? url.host())))
        }
        #if os(tvOS)
        // In SDR mode AVPlayer refuses a repackaged HDR stream before it loads, so before AVKit could ask for HDR.
        if let picture = Remux.hdrPicture(url), HDRDisplay.needsSwitch(to: picture) {
            Task { [weak self] in
                await HDRDisplay.switchTo(picture)
                guard let self, self.generation == activeGeneration, !Task.isCancelled else { return }
                self.attach(channel, url: url, generation: activeGeneration)
            }
            return
        }
        #endif
        attach(channel, url: url, generation: activeGeneration)
    }

    private func attach(_ channel: Channel, url: URL, generation activeGeneration: UUID) {
        let item = makeItem(channel, url: url)
        watch(item, channel: channel, url: url, generation: activeGeneration)
        // A repackaged file is served on this device's loopback, which an AirPlay receiver can't reach. A
        // picture composed from both FEL layers is made on this device, for this display: no AirPlay either.
        dolbyVisionFELActive = Remux.isComposingDolbyVisionFEL(url)
        // A loopback address (repackaged, or a panel playlist through
        // the adapter since R90) is unreachable from an AirPlay receiver.
        player.allowsExternalPlayback = !Remux.isRemuxed(url) && !dolbyVisionFELActive
            && !["127.0.0.1", "localhost"].contains(url.host() ?? "")
        player.preventsDisplaySleepDuringVideoPlayback = true
        // R76: a live-list channel starts as soon as it can; AVPlayer's
        // stall-minimising wait held the first picture back on every
        // channel change. On-demand keeps the system's wait.
        player.automaticallyWaitsToMinimizeStalling =
            LivePlayback.waitsToMinimizeStalling(live: liveSourceKey != nil)
            && IPTVVODPlayback.waitsToMinimizeStalling(panelVOD: isPanelVOD(channel))
        player.replaceCurrentItem(with: item)
        #if DEBUG
        // `-qaSpeed <rate>` plays at that speed, as picking it in the speed menu does.
        let qaSpeed = UserDefaults.standard.float(forKey: "qaSpeed")
        if qaSpeed > 0 { player.defaultRate = qaSpeed }
        #endif
        if pendingResume == nil { player.play() } else { seekAhead() }
        #if DEBUG
        // `-qaSeek <seconds>` starts playback there, for screenshots.
        let qaSeek = UserDefaults.standard.double(forKey: "qaSeek")
        if qaSeek > 0 { player.seek(to: CMTime(seconds: qaSeek, preferredTimescale: 600)) }
        #endif
    }

    /// Request headers for an asset. iPhone, iPad and Apple TV ignore a `User-Agent` among the header
    /// fields and send their own, which hosts that expect a browser refuse (HTTP 403); the user-agent key
    /// is honoured everywhere.
    /// AVPlayer's own name, in the full form it sends itself, for
    /// the adapter's native ask (R91): a bare "AppleCoreMedia/1.0.0"
    /// matches no real player and panels refuse it.
    static var nativePlayerName: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = "\(v.majorVersion)_\(v.minorVersion)"
        #if os(tvOS)
        return "AppleCoreMedia/1.0.0.22K557 (Apple TV; U; CPU OS \(os) like Mac OS X; en_us)"
        #elseif os(macOS)
        return "AppleCoreMedia/1.0.0.22K557 (Macintosh; U; Intel Mac OS X \(os); en_us)"
        #else
        return "AppleCoreMedia/1.0.0.22K557 (iPhone; U; CPU OS \(os) like Mac OS X; en_us)"
        #endif
    }

    static func assetOptions(headers: [String: String]) -> [String: Any] {
        var options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": headers]
        if let agent = headers.first(where: { $0.key.lowercased() == "user-agent" })?.value, !agent.isEmpty { options[AVURLAssetHTTPUserAgentKey] = agent }
        return options
    }

    /// The item for a prepared stream, with the request headers and buffer its source needs.
    private func makeItem(_ channel: Channel, url: URL) -> AVPlayerItem {
        // Some providers require request headers. AVURLAsset's HTTP-header option is
        // best-effort and is not a guarantee for every redirected HLS segment.
        // A subscription `hosts` redirect names where the stream really comes from.
        let asset = CloudStreams.asset(for: url) ?? CENCStreams.asset(for: url) ?? DashStreams.asset(for: url) ?? LiveRepair.asset(for: url)
            ?? AVURLAsset(url: HostRedirects.shared.rewrite(url), options: Self.assetOptions(headers: channel.headers))
        // We choose embedded subtitles ourselves (default on); the system's automatic
        // media-selection criteria must not reset them to Off on seek/pause/reload.
        player.appliesMediaSelectionCriteriaAutomatically = false
        let item = AVPlayerItem(asset: asset)
        if url.scheme == CloudStreams.scheme {
            // The duration sets how far ahead the file is read, on this device and for this bitrate (#702).
            Task { if let seconds = try? await asset.load(.duration).seconds { CloudStreams.setDuration(seconds, for: url) } }
        }
        if url.scheme == CENCStreams.scheme { item.preferredForwardBufferDuration = CENCStreams.forwardBufferDuration }
        // Through a loopback accelerator AVPlayer keeps its own buffer: asking it to hold 20 s
        // ahead makes it fetch against the accelerator's threads before the first frame, which
        // is the prefetch that starved the start. The episode's address names the proxy after
        // repackaging or the cloud stream hid it.
        else if let forward = PanelLive.forwardBuffer(panelLive: isPanelLive(channel))
                    ?? IPTVVODPlayback.startForwardBuffer(panelVOD: isPanelVOD(channel))
                    ?? LivePlayback.forwardBufferDuration(live: liveSourceKey != nil || isLive,
                                                          localProxy: LocalAccelProxy.isProxy(anyOf: channel.url, url)) {
            item.preferredForwardBufferDuration = forward
        }
        item.textStyleRules = Self.subtitleRules()
        subtitles.attach(item)
        #if DEBUG
        // `-qaSubtitle <n>` turns on the item's nth subtitle track, for screenshots of how subtitles look.
        if let index = UserDefaults.standard.string(forKey: "qaSubtitle").flatMap(Int.init) {
            // Or the system's own choice (subtitles off) replaces it once the item loads.
            player.appliesMediaSelectionCriteriaAutomatically = false
            Task { @MainActor in
                if let group = try? await asset.loadMediaSelectionGroup(for: .legible), group.options.indices.contains(index) {
                    item.select(group.options[index], in: group)
                }
            }
        }
        #endif
        return item
    }

    /// The video's codec and size, for reports of sound without a picture (a codec the decoder
    /// refuses, such as HEVC tagged `hev1` in MP4, plays its audio only). Returns the codecs of a picture
    /// AVPlayer can't decode; none when it decodes one, or there is none.
    private static func recordVideoFormat(_ item: AVPlayerItem) async -> [String] {
        guard let tracks = try? await item.asset.loadTracks(withMediaType: .video) else { return [] }
        if tracks.isEmpty { Diagnostics.shared.record(.info, "player", "video none"); return [] }
        var refused: [String] = [], decodes = false
        for track in tracks {
            let formats = (try? await track.load(.formatDescriptions)) ?? []
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let playable = (try? await track.load(.isPlayable)) ?? false
            let codecs = formats.map { format -> String in
                let code = CMFormatDescriptionGetMediaSubType(format)
                return String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, as: UTF8.self)
            }
            Diagnostics.shared.record(.info, "player", "video codec=\(codecs.joined(separator: ",")) size=\(Int(size.width))x\(Int(size.height)) playable=\(playable)")
            if playable { decodes = true } else { refused += codecs }
        }
        return decodes ? [] : refused
    }

    /// A file AVPlayer reads by itself and `Remux` can read too: not HLS, and not already repackaged.
    private static func repackagable(_ url: URL) -> Bool {
        !Remux.isRemuxed(url) && url.pathExtension.lowercased() != "m3u8"
            && ["http", "https", "file", CloudStreams.scheme, CENCStreams.scheme].contains(url.scheme)
    }

    /// A file whose picture AVPlayer can't decode plays its sound alone: HEVC that an MP4 tags `hev1`, VP9 (#215), or
    /// Hongguo's ByteVC2 (#957, read clear through its decrypting stream). It opens again repackaged as HLS (`Remux.showsPicture`) and resumes where it was asked to. When it
    /// can't be repackaged, the sound plays on as before.
    private func repackage(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID) {
        player.pause(); loading = true
        // R89: on a one-connection panel the paused item still held the
        // connection the repackager was about to fetch the same title
        // on — the fetch stalled or was refused behind the frozen first
        // frame, speed 0. Let it go first; put it back if repackaging
        // cannot open, so the title plays on as it was.
        let releaseFirst = liveSourceKey != nil || isPanelVOD(channel)
        let releasedPosition = item.currentTime().seconds
        if releaseFirst { player.replaceCurrentItem(with: nil) }
        note(L10n.text("Repackaging the video for this device"))
        Diagnostics.shared.record(.warning, "player", "no picture; repackaging host=\(url.host() ?? "-")")
        preparation = Task { [weak self] in
            let source: RemuxSource?
            if url.scheme == CloudStreams.scheme { source = await CloudStreams.remuxSource(for: url) }
            else if url.scheme == CENCStreams.scheme { source = await CENCStreams.remuxSource(for: url) }
            else if url.isFileURL { source = try? Remux.fileSource(url) }
            else {
                do { source = try await Remux.httpSource(url, headers: channel.headers,
                                                         singleConnection: self?.isPanelVOD(channel) ?? false) }
                catch {
                    if !Task.isCancelled { Diagnostics.shared.failure("player", "remux link host=\(url.host() ?? "-")", error) }
                    source = nil
                }
            }
            var remuxed: URL?
            if let source { remuxed = try? await Self.remux(source, channel: channel) }
            guard let self, self.generation == active, !Task.isCancelled, self.item === item else {
                if let remuxed { Remux.stop(remuxed) }
                return
            }
            guard let remuxed else {
                self.checkingPicture = false
                if releaseFirst, self.player.currentItem == nil {
                    self.player.replaceCurrentItem(with: item)
                    if item.duration.isNumeric, releasedPosition.isFinite, releasedPosition > 1 {
                        self.player.seek(to: CMTime(seconds: releasedPosition, preferredTimescale: 600),
                                         toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
                    }
                }
                self.restorePositionIfNeeded(item)
                self.loading = self.pendingResume != nil || self.restoringPosition
                if self.pendingResume == nil { self.player.play() }
                return
            }
            // Where it was, as the other repackagings do: an intro already skipped (a queued next episode skips it the
            // moment it starts, before its picture is found missing) otherwise played again from 0 (#2921).
            let position = item.currentTime().seconds
            if self.pendingResume == nil, item.duration.isNumeric, position.isFinite, position > 1 {
                self.pendingResume = position
            }
            self.detachItem(); self.observation = nil
            self.configure(channel, url: remuxed, generation: active)
            self.externalSubtitles.playing(remuxed)
            self.automatic = remuxed
        }
    }

    /// HLS whose MPEG-TS segments carry HEVC plays its sound alone: AVPlayer drops that picture without an error (#292).
    /// An item that plays sound without a picture opens again repackaged (`HLSRemux`) where it was; a stream that can't
    /// be repackaged plays on as it is. A presentation size doesn't count as a picture (1280x720 for a 4K channel whose
    /// master names its resolution, #394), and neither does a video track that decodes no frames: an iOS that lists the
    /// HEVC track but doesn't show it, and a 4K stream that takes longer than eight seconds to start, both play sound
    /// alone otherwise (#585). Only frames count, watched for a minute so a slow 4K stream isn't given up on.
    private func checkSegmentedPicture(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID) {
        guard checkingSegments != ObjectIdentifier(item), !Remux.isRemuxed(url), ["http", "https"].contains(url.scheme) else { return }
        checkingSegments = ObjectIdentifier(item)
        Task { [weak self] in
            var watch = SegmentedPictureWatch()
            var knownHEVC: Bool?
            var nudged = false
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.generation == active, self.item === item, item.status == .readyToPlay,
                      !self.liveReconnectPending else { return }
                let video = item.tracks.filter { $0.assetTrack?.mediaType == .video }
                // R93: the codec is answered before "drawn" is judged.
                // A known-HEVC picture whose layer is ready but which
                // draws no frame is the black screen itself (HEVC in
                // MPEG-TS, F1 UHD 2026-12-28: listed, full bitrate,
                // black); counting the layer accepted it for good.
                var playsAsListed = false
                var listedHEVC = knownHEVC
                let frameRate = video.filter(\.isEnabled).map(\.currentVideoFrameRate).max() ?? 0
                if frameRate == 0, !video.isEmpty, listedHEVC == nil {
                    // The codec does not change while the watch runs;
                    // asking AVFoundation for the format descriptions
                    // twice a second for a minute was pure heat (R78).
                    listedHEVC = await Self.listedHEVC(video)
                    knownHEVC = listedHEVC
                }
                // R88: only a picture KNOWN to be HEVC is repackaged.
                // An unknown codec (formats not loaded yet, a frame rate
                // the covered layer does not report on the phone) was
                // read as "not playing as listed" and a normal start was
                // torn down into the repackager after six seconds —
                // black, then skipped. Unknown keeps watching; the codec
                // answer lands and only then decides.
                let panelLive = self.isPanelLive(channel)
                let drawn = panelLive
                    ? PanelLive.frameDrawn(frameRate: Double(frameRate),
                                           layerReady: self.pictureLayerReady, panelLive: true)
                    : SegmentedPictureWatch.frameDrawn(frameRate: Double(frameRate),
                                                       layerReady: self.pictureLayerReady,
                                                       listedHEVC: listedHEVC)
                if !drawn { playsAsListed = PanelLive.playsAsListed(listedHEVC: listedHEVC,
                                                                    panelLive: panelLive) }
                guard self.generation == active, self.item === item else { return }
                // The first frames of a 4K stream land seconds after its sound starts; only a long wait with sound
                // and no frame is no picture (`SegmentedPictureWatch`). A picture known to be HEVC gets the
                // shorter wait (R76): in MPEG-TS it never draws, and six seconds of sound alone came first.
                switch watch.check(playing: self.player.timeControlStatus == .playing, frameDrawn: drawn, playsAsListed: playsAsListed,
                                   limit: listedHEVC == true ? SegmentedPictureWatch.hevcPlayChecks
                                                             : SegmentedPictureWatch.playChecks) {
                case .accepted: return
                case .waiting: continue
                case .repackage: break
                }
                // Only a playlist can be repackaged; a plain file mustn't be read whole to find that out.
                let playback = item.accessLog()?.events.last?.playbackType ?? ""
                guard ["VOD", "LIVE"].contains(playback) || url.absoluteString.lowercased().contains("m3u8") else { continue }
                // R93: the F1 UHD picture did come after the viewer
                // paused and played again (2026-12-28) — the stream
                // draws, its presentation was stuck. Do that nudge
                // once, at four seconds, before paying a repackage;
                // still no frame after another wait, repackage.
                // R94: the nudge is for any panel live picture with no
                // drawn frame, not only known HEVC with a ready layer —
                // BBC 1 HD (H.264) never reached it and sat black.
                if !nudged, panelLive || (listedHEVC == true && self.pictureLayerReady) {
                    nudged = true
                    Diagnostics.shared.record(.warning, "player", "panel live no drawn frame; pause/play nudge host=\(url.host() ?? "-")")
                    self.player.pause()
                    try? await Task.sleep(for: .milliseconds(350))
                    guard self.generation == active, self.item === item, !self.viewerPaused else { return }
                    self.player.play()
                    watch = SegmentedPictureWatch()
                    continue
                }
                Diagnostics.shared.record(.warning, "player", "panel live no drawn frame (layerReady=\(self.pictureLayerReady) hevc=\(listedHEVC.map(String.init) ?? "?")); repackaging host=\(url.host() ?? "-")")
                self.repackageSegments(item, channel: channel, url: url, generation: active, listedHEVC: listedHEVC == true)
                return
            }
        }
    }

    /// Whether a listed picture is HEVC, or its codec is not known yet.
    private static func mayBeHEVC(_ tracks: [AVPlayerItemTrack]) async -> Bool {
        await listedHEVC(tracks) != false
    }

    /// A listed picture's codec, told apart (R76): true when a track is
    /// HEVC, false when every track's codec is known and none is, nil
    /// while a codec is not known yet.
    private static func listedHEVC(_ tracks: [AVPlayerItemTrack]) async -> Bool? {
        var known = false
        for track in tracks {
            guard let asset = track.assetTrack, let formats = try? await asset.load(.formatDescriptions), !formats.isEmpty else { return nil }
            let codecs = formats.map { format -> String in
                let code = CMFormatDescriptionGetMediaSubType(format)
                return String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, as: UTF8.self)
            }
            if codecs.contains(where: { ["hvc1", "hev1", "dvh1", "dvhe"].contains($0) }) { return true }
            known = true
        }
        return known ? false : nil
    }

    /// The HTTP status a repackaged open was refused with, if it was (R76).
    private static func httpStatus(_ error: Error) -> Int? {
        if case TVError.http(let code) = error { return code }
        return nil
    }

    /// Whether a repackaged open found no HEVC picture to repackage, as
    /// opposed to being refused or failing on the network (R76).
    private static func nothingToRepackage(_ error: Error) -> Bool {
        if case TVError.unsupported(let reason) = error {
            return reason.contains("nothing to repackage") || reason.contains("playlist not repackaged")
        }
        return false
    }

    /// Sound alone has no frame to wait for: keep the short timed reveal, so music and radio never hang on a
    /// picture check. An item with a picture is watched from `readyToPlay` by `watchPicture` instead.
    @MainActor private func revealPictureAfterFirstFrame(generation active: UUID) async {
        let enabledVideo = item?.tracks.filter { $0.assetTrack?.mediaType == .video && $0.isEnabled } ?? []
        guard enabledVideo.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(350))
        guard generation == active, player.timeControlStatus == .playing, !showsPicture else { return }
        revealPicture()
    }

    /// Watches a ready item until its picture shows. The artwork comes down for a frame that is really being
    /// drawn (the play-time frame rate, the same signal the segmented check uses), not for the clock. Six seconds
    /// of sound with no drawn frame (a listed-but-undrawn HEVC track excepted, #585) or twenty seconds of
    /// buffering without a picture fail by name and try the next line, so neither a black player nor an endless
    /// buffer waits forever. A viewer's pause spends neither budget. A new episode, line or repackage ends the
    /// watch through the generation check.
    private func watchPicture(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID) {
        Task { [weak self] in
            var budget = PictureWaitBudget()
            var lastReceived: Int64 = 0
            var tickCount = 0
            var lastBytesTick = -100
            var pausedTicks = 0
            var soundOnlyTicks = 0
            var earlyNudged = false
            var startPosition: Double?
            var codecTrusted: Bool?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.generation == active, !self.showsPicture, self.error == nil, self.item === item,
                      !self.liveReconnectPending else { return }
                tickCount += 1
                let state = self.player.timeControlStatus
                let video = item.tracks.filter { $0.assetTrack?.mediaType == .video && $0.isEnabled }
                if video.isEmpty {
                    // No enabled video track yet (it can arrive after readyToPlay, and the timed
                    // sound-only reveal may already have passed): keep watching instead of giving
                    // up, and reveal a truly sound-only item once it is playing.
                    if state == .playing {
                        soundOnlyTicks += 1
                        if soundOnlyTicks >= 4 { self.revealPicture(); return }
                    }
                    continue
                }
                soundOnlyTicks = 0
                let position = item.currentTime().seconds
                if startPosition == nil, position.isFinite { startPosition = position }
                // A frame is really being drawn: the track's frame rate, or the layer's own
                // ready-for-display, or — for a codec known not to be the listed-but-undrawn
                // HEVC kind — the clock advancing well past where the watch began with a real
                // presentation size. The last two cover Picture in Picture drawing the picture
                // while the covered main layer reports no frame rate: sound and progress moved,
                // the small window showed the video, and the cover never came down.
                // R94: a panel live picture is drawn only on a real
                // frame rate. R93 taught that to the segmented watch
                // for known HEVC only; this watch still revealed on
                // the ready layer for every codec, so BBC 1 HD
                // (H.264) revealed black, the status never showed,
                // and no budget ever judged it.
                let panelLive = self.isPanelLive(channel)
                var drawn = PanelLive.frameDrawn(
                    frameRate: Double(video.map(\.currentVideoFrameRate).max() ?? 0),
                    layerReady: self.pictureLayerReady, panelLive: panelLive)
                if !drawn, !panelLive, state == .playing, let startPosition, position.isFinite,
                   position - startPosition >= 1.5, item.presentationSize != .zero {
                    if codecTrusted == nil { codecTrusted = await !Self.mayBeHEVC(video) }
                    drawn = codecTrusted == true
                }
                // The HEVC check is async; answer it only when the play budget can trip this tick. HEVC can list
                // without drawing on some devices (#585): trust it, as the segmented check does, rather than fail
                // a picture that is actually there.
                var trusted = false
                // Our own repackaged stream is not trusted: it is the second try, and HEVC that draws nothing after it
                // is a black picture. It gets ten seconds of play (not six) for a slow start.
                let repackaged = Remux.isRemuxed(url)
                if state == .playing, !drawn, !repackaged, !panelLive, budget.played + 1 >= PictureWaitBudget.playTicks { trusted = await Self.mayBeHEVC(video) }
                // Buffering without a picture: tightened to 12 s where another line or source can
                // play it, the full 20 s through a loopback accelerator (`LocalAccelProxy`).
                let stallTicks = LivePlayback.pictureStallTicks(live: self.liveSourceKey != nil,
                                                                hasFallback: self.lines.count > 1 || self.onSourceExhausted != nil,
                                                                localProxy: LocalAccelProxy.isProxy(anyOf: channel.url, url))
                // R78: bytes arriving while buffering is a slow stream,
                // not a stalled one — it is not cut at the stall limit.
                // R89: counted by time, not by sampler updates. The
                // transfer is sampled once a second, so "bytes since the
                // last tick" was true one tick in four: the receiving
                // budget (160 ticks, meant as 40 s) took ~160 s of
                // trickle to spend, and the stall clock reset every
                // second — the loading card for minutes. Bytes within
                // the last 1.5 s count as receiving on every tick.
                // R95 起播慢: bytes are arriving, the item is ready,
                // and two seconds on no frame is drawn — do the
                // viewer's manual pause/play automatically, once,
                // whatever the time-control state. Waiting for
                // 4-6 s of playing state (the old nudge) never fired
                // on a start stuck waiting/paused, so the picture
                // moved only when the viewer paused and played.
                if panelLive, !earlyNudged, !drawn, !self.viewerPaused,
                   tickCount >= PanelLive.earlyNudgeTicks,
                   self.transfer.received > 0,
                   state == .playing || state == .waitingToPlayAtSpecifiedRate {
                    earlyNudged = true
                    Diagnostics.shared.record(.warning, "player",
                        "panel live early pause/play nudge host=\(url.host() ?? "-")")
                    self.player.pause()
                    try? await Task.sleep(for: .milliseconds(350))
                    guard self.generation == active, self.item === item,
                          !self.viewerPaused, !self.showsPicture else { return }
                    self.player.play()
                }
                if self.transfer.received > lastReceived {
                    lastReceived = self.transfer.received
                    lastBytesTick = tickCount
                }
                let receivingBytes = tickCount - lastBytesTick <= 6
                // R89: a live channel ready but paused by the system (not
                // the viewer), drawing nothing, spent no budget at all
                // and loaded for good. Nudge it once, then judge it at
                // the loading timeout like any other silent start.
                if (self.liveSourceKey != nil || self.isPanelVOD(channel)), state == .paused, !self.viewerPaused, !self.editingSkip,
                   self.player.currentItem === item {
                    pausedTicks += 1
                    if pausedTicks == 16 { self.player.play() }
                    if pausedTicks > max(80, Int(self.startTimeout) * 4) {
                        self.noPicture(channel: channel, url: url, item: item, generation: active, why: "paused with no picture at start")
                        return
                    }
                } else { pausedTicks = 0 }
                switch budget.tick(playing: state == .playing, waiting: state == .waitingToPlayAtSpecifiedRate, frameDrawn: drawn, trustedWithoutFrames: trusted, stallTicks: stallTicks, receivingBytes: receivingBytes, receivingLimit: panelLive ? PanelLive.receivingTicks(timeout: self.startTimeout)
                        : self.liveSourceKey != nil || self.lines.count > 1 || self.isPanelVOD(channel) ? 160 : PictureWaitBudget.receivingTicks) {
                case .waiting: continue
                case .reveal:
                    self.revealPicture()
                    // R97: a drawn first frame ends this watch, but it
                    // is not proof the picture moves — a panel live
                    // start can freeze on that frame, and R95's early
                    // nudge (no drawn frame) can never fire then.
                    // Keep watching the clock itself for the start
                    // window and do the viewer's manual pause/play
                    // automatically if it stays frozen.
                    return
                case .failNoDrawnFrame where repackaged && budget.played < 40: continue
                case .failNoDrawnFrame:
                    self.noPicture(channel: channel, url: url, item: item, generation: active, why: "no drawn frame after 6s of playback")
                    return
                case .failStalled:
                    self.noPicture(channel: channel, url: url, item: item, generation: active, why: "no picture after \(budget.stalled / 4)s of buffering")
                    return
                }
            }
        }
    }

    /// R97: after a panel live picture reveals, watch its clock
    /// until it has really advanced (`PanelLive.FirstFrameWatch`):
    /// frozen 2.5 s while playing or waiting, do the pause/play the
    /// viewer used to do by hand (起播第一帧卡住，手动暂停再播放才
    /// 正常, 2026-12-29), at most twice. Only once the clock moves
    /// is the forward buffer raised to twenty seconds — raising it
    /// on the first frame itself (R95) asked AVPlayer to build a
    /// twenty-second buffer at the exact moment the first frame
    /// landed, one more reason for the presentation to hold still.
    private func watchFirstFrameMoving(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID, raiseBuffer: Bool) {
        Task { [weak self] in
            var watch = PanelLive.FirstFrameWatch()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.generation == active, self.item === item, self.error == nil,
                      !self.liveReconnectPending else { return }
                let state = self.player.timeControlStatus
                let clockActive = !self.viewerPaused && !self.editingSkip
                    && (state == .playing || state == .waitingToPlayAtSpecifiedRate)
                switch watch.tick(position: item.currentTime().seconds, active: clockActive) {
                case .waiting: continue
                case .moving, .expired:
                    // R100: the twenty-second buffer is asked only
                    // once the clock moved (or the start window ran
                    // out playing), never on the first frame itself.
                    if raiseBuffer, item.preferredForwardBufferDuration < 20 {
                        item.preferredForwardBufferDuration = 20
                    }
                    return
                case .nudge:
                    self.liveFreezeNudges += 1
                    self.liveFreezeNudgeAt = .now
                    Diagnostics.shared.record(.warning, "player",
                        "first frame frozen; pause/play nudge \(self.liveFreezeNudges) host=\(url.host() ?? "-")")
                    self.player.pause()
                    try? await Task.sleep(for: .milliseconds(350))
                    guard self.generation == active, self.item === item, !self.viewerPaused else { return }
                    self.player.play()
                }
            }
        }
    }

    /// R29: picture playing, no sound — the Baidu/UC original lines. Their files carry sound
    /// AVPlayer cannot decode in place (DTS and the like in an MP4/MKV-shaped file), so the
    /// video plays silent and no failure ever fires for `retryConvertingAudio` to catch; a
    /// transcoded playlist can also arrive with its audio rendition unselected. Select an
    /// unselected audio rendition first; still silent after a few seconds of drawn picture,
    /// repackage the file, whose plan transcodes undecodable sound to AAC. A file with no
    /// sound track at all is left alone — repackaging cannot invent one, and silent clips exist.
    private func watchSound(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID) {
        guard !Remux.isRemuxed(url), !isLive else { return }
        Task { [weak self] in
            var silentTicks = 0
            var selectedRendition = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.generation == active, self.item === item, self.error == nil,
                      !self.liveReconnectPending else { return }
                guard self.player.timeControlStatus == .playing else { continue }
                let video = item.tracks.filter { $0.assetTrack?.mediaType == .video && $0.isEnabled }
                guard video.contains(where: { $0.currentVideoFrameRate > 0 }) || self.pictureLayerReady else { continue }
                let audio = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
                if audio.contains(where: \.isEnabled) {
                    // Enabled but undecodable (DTS in an MP4): the track lists, nothing sounds.
                    var codecs: [String] = []
                    for track in audio where track.isEnabled {
                        if let formats = try? await track.assetTrack?.load(.formatDescriptions) {
                            codecs += formats.map { format in
                                let code = CMFormatDescriptionGetMediaSubType(format)
                                return String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, as: UTF8.self)
                            }
                        }
                    }
                    let undecodable: Set<String> = ["dtsc", "dtsh", "dtsl", "dtse", "Opus", "opus", "fLaC"]
                    guard !codecs.isEmpty, codecs.allSatisfy({ undecodable.contains($0) }) else { return }
                    silentTicks += 1
                    guard silentTicks >= 6 else { continue }
                    Diagnostics.shared.record(.warning, "player", "silent picture; audio codec=\(codecs.joined(separator: ",")) repackaging host=\(url.host() ?? "-")")
                    if Self.repackagable(url) { self.repackage(item, channel: channel, url: url, generation: active) }
                    return
                }
                // No enabled sound track. An unselected audio rendition is selected first.
                if !selectedRendition {
                    selectedRendition = true
                    if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                       !group.options.isEmpty,
                       item.currentMediaSelection.selectedMediaOption(in: group) == nil {
                        item.select(group.defaultOption ?? group.options[0], in: group)
                        Diagnostics.shared.record(.info, "player", "audio rendition was unselected; selecting it")
                        continue
                    }
                }
                guard !audio.isEmpty else { return }
                silentTicks += 1
                guard silentTicks >= 8 else { continue }
                Diagnostics.shared.record(.warning, "player", "silent picture; no enabled audio track, repackaging host=\(url.host() ?? "-")")
                if Self.repackagable(url) { self.repackage(item, channel: channel, url: url, generation: active) }
                return
            }
        }
    }

    /// A picture never came: say so in the log and in the error, and give the channel's next line a chance first.
    private func noPicture(channel: Channel, url: URL, item: AVPlayerItem, generation active: UUID, why: String) {
        guard generation == active, !showsPicture, error == nil else { return }
        Diagnostics.shared.record(.error, "player", "\(why) host=\(transfer.host ?? "-") \(failureContext(channel, url: url, item: item))")
        // R65: a live HLS channel that brought no picture is repackaged once
        // before its next line or the next channel is tried.
        if retryConvertingAudio(after: nil, channel: channel, url: url, generation: active) { return }
        if tryNextLine(after: nil) { return }
        loading = false
        errorSymbol = "play.slash.fill"
        error = L10n.text("This video played no picture. Try another line or source.")
    }

    /// The wait is over: the picture (or a sound-only player) takes the screen.
    private func revealPicture() {
        guard !showsPicture else { return }
        showsPicture = true
        // R94: this line pictured, so it is the source's line now —
        // remembered on a real frame, not on ready (above).
        if let key = liveSourceKey, lines.count > 1 {
            rememberedLine = line
            onLinePlayed?(key, line)
        }
        // R78: the picture is up; a panel title gets its on-demand
        // forward buffer back for stall protection (the short start
        // buffer only held the first picture's wait down).
        // R97: a panel live channel is excepted — its buffer is
        // raised once its clock has really advanced
        // (`watchFirstFrameMoving`, and the stall watch in `sample`
        // as the backstop), not on the first frame, where asking
        // for twenty seconds ahead could hold that frame still.
        // R100: the first-frame clock watch runs for every pictured
        // start, not only panel live (R97). A normal on-demand title
        // froze on its first frame the same way and only the viewer's
        // manual pause/play revived it (2026-12-30) — the watch was
        // never armed for it, so it could never fire. It also raises
        // the on-demand/panel buffer to twenty seconds once the clock
        // moves, replacing the raise on the first frame itself.
        if let playing, let item,
           item.tracks.contains(where: { $0.assetTrack?.mediaType == .video && $0.isEnabled }) {
            watchFirstFrameMoving(item, channel: playing, url: playing.url,
                                  generation: generation,
                                  raiseBuffer: !isLive || isPanelLive(playing))
        }
        if player.timeControlStatus == .playing { buffering = false }
        liveProgressPosition = nil; liveProgressAt = .now
        showDriveCopyNoticeIfNeeded()
        // How long the viewer waited, and from where it plays: a slow resume shows up in a report (#1455).
        let seconds = player.currentTime().seconds
        Diagnostics.shared.record(.info, "player", "picture after=\(String(format: "%.2f", Date().timeIntervalSince(openedAt)))s at=\(seconds.isFinite ? Int(seconds) : -1)s")
    }

    private func repackageSegments(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID, listedHEVC: Bool = false) {
        Diagnostics.shared.record(.warning, "player", "hls plays no picture; repackaging host=\(url.host() ?? "-")")
        Remux.screenCaptured = Self.screenCaptured
        // R76: on a one-connection account (a live-list channel, a panel
        // title) the direct item still playing holds the only connection,
        // and the repackager's open beside it is refused — the 4K channel
        // stayed sound alone. The direct item is let go first, so the
        // repackaged open is the one connection; if it cannot open, the
        // direct item is put back and the late-frame wait runs as before.
        let releaseFirst = liveSourceKey != nil || isPanelVOD(channel)
        let releasedPosition = player.currentTime().seconds
        if releaseFirst {
            loading = true
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        note(L10n.text("Repackaging the video for this device"))
        preparation = Task { [weak self] in
            var remuxed: URL?
            var openError: Error?
            do { remuxed = try await HLSRemux.open(url, headers: channel.headers,
                                                   singleConnection: self?.isPanelChannel(channel) ?? false) }
            catch { openError = error }
            if remuxed == nil, let firstError = openError,
               IPTVVODPlayback.isPanelLive(url: url) || self?.isPanelVOD(channel) == true,
               Self.httpStatus(firstError) == 403 {
                try? await Task.sleep(for: .seconds(2.5))
                do { remuxed = try await HLSRemux.open(url, headers: channel.headers,
                                                       singleConnection: self?.isPanelChannel(channel) ?? false); openError = nil }
                catch { openError = error }
            }
            if let openError, !Task.isCancelled {
                Diagnostics.shared.record(.info, "player", "hls not repackaged \(Self.describe(openError))")
            }
            if remuxed != nil {
                HEVCTransportMemory.remember(self?.isPanelChannel(channel) == true ? channel.url : url, hevc: true)
            }
            guard let self, self.generation == active, !Task.isCancelled, self.item === item, let remuxed else {
                if let remuxed { Remux.stop(remuxed) }
                if remuxed == nil, releaseFirst, let self, self.generation == active, self.item === item {
                    self.player.replaceCurrentItem(with: item)
                    if item.duration.isNumeric, releasedPosition.isFinite, releasedPosition > 1 {
                        self.player.seek(to: CMTime(seconds: releasedPosition, preferredTimescale: 600),
                                         toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
                    }
                    self.loading = false
                    self.player.play()
                }
                // R93: a listed-HEVC stream the probe found nothing to
                // repackage in is not MPEG-TS (fMP4 HEVC draws as it
                // is; only its frame rate went unreported) — accept the
                // picture instead of naming it silent and moving on.
                if remuxed == nil, listedHEVC, let openError, Self.nothingToRepackage(openError),
                   let self, self.generation == active, self.item === item {
                    Diagnostics.shared.record(.info, "player", "hevc listed, nothing to repackage; picture accepted host=\(url.host() ?? "-")")
                    self.revealPicture()
                    return
                }
                // Sound with no picture and no way to repackage it: sound alone for ever was the old end of this. Wait a
                // little more for a late first frame (a slow 4K start), then name it and try the next line.
                if remuxed == nil { await self?.giveUpOnSilentPicture(item, channel: channel, url: url, generation: active) }
                return
            }
            let position = releaseFirst ? releasedPosition : self.player.currentTime().seconds
            // A live stream (no duration) has no place to return to: it opens again at its live edge.
            if self.pendingResume == nil, item.duration.isNumeric, position.isFinite, position > 1 { self.pendingResume = position }
            self.loading = true
            self.detachItem(); self.observation = nil
            self.configure(channel, url: remuxed, generation: active)
            self.externalSubtitles.playing(remuxed)
            self.automatic = remuxed
        }
    }

    /// An HLS stream that played sound and drew no frame, and could not be repackaged: ten more seconds for a first frame,
    /// then the no-picture path (the next line, or the error), instead of a black player that plays on.
    @MainActor private func giveUpOnSilentPicture(_ item: AVPlayerItem, channel: Channel, url: URL, generation active: UUID) async {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(500))
            guard generation == active, self.item === item, !Task.isCancelled else { return }
            if item.tracks.contains(where: { $0.assetTrack?.mediaType == .video && $0.isEnabled && $0.currentVideoFrameRate > 0 }) { return }
        }
        guard generation == active, self.item === item else { return }
        noPicture(channel: channel, url: url, item: item, generation: active, why: "hls: no drawn frame, not repackaged, 16s")
    }

    /// Follows the episode's item (ready, failed, ended), the player's state, and the transfer, for this playback.
    private func watch(_ item: AVPlayerItem, channel: Channel, url: URL, generation activeGeneration: UUID) {
        self.item = item
        audioChoices = []; audioChoice = nil; hasOwnSubtitles = false; liveReadyAt = nil
        subtitleScope = channel.skipScope
        hasTimeline = item.status == .readyToPlay && item.duration.isNumeric
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let timeline = status == .readyToPlay && item.duration.isNumeric
            let failure = item.error
            let message = failure?.localizedDescription
            let detail = failure.map(Self.describe) ?? "-"
            let refused = Self.refusedLink(failure, log: item.errorLog())
            let network = Self.networkFailure(failure)
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.hasTimeline = timeline
                if status == .readyToPlay {
                    #if os(tvOS)
                    HDRDisplay.matchFrameRate(item)
                    #endif
                    if self.isLive { self.liveReadyAt = .now }
                    self.lineReadyAt = .now; self.lineWatch?.cancel(); self.lineWatch = nil
                    // R94: ready is not pictured. Remembering the line
                    // here remembered a black-but-ready open, and the
                    // next open started on that line ("line 2" failing
                    // first, BBC 1 HD 2026-12-28). `revealPicture`
                    // remembers it, on a real frame.
                    self.watchPicture(item, channel: channel, url: url, generation: activeGeneration)
                    if UngroupedAudio.playOne(item) { Diagnostics.shared.record(.info, "player", "ungrouped audio tracks; playing the first") }
                    Task { [weak self] in
                        let choices = await UngroupedAudio.choices(item)
                        guard let self, self.generation == activeGeneration, self.item === item else { return }
                        self.audioChoices = choices
                        self.audioChoice = choices.isEmpty ? nil : UngroupedAudio.playing(item)
                    }
                    Task { [weak self] in
                        let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
                        let own = group?.options.contains { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) } ?? false
                        guard let self, self.generation == activeGeneration, self.item === item else { return }
                        self.hasOwnSubtitles = own
                    }
                    Task { [weak self] in
                        // The track picked in the last episode, in place of a subtitle file that came on by itself.
                        guard let self else { return }
                        if await self.restoreSubtitleChoice(item, channel: channel) {
                            guard self.generation == activeGeneration, self.item === item else { return }
                            self.subtitles.refreshOutput()
                            self.externalSubtitles.nativePickedAutomatically()
                            return
                        }
                        // No remembered pick: a track the system selected by itself (the default
                        // Chinese track) shows in the menu but its cues may never arrive, or stick
                        // on the first line, until switched away and back. Do that switch here.
                        guard self.generation == activeGeneration, self.item === item,
                              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                              let option = item.currentMediaSelection.selectedMediaOption(in: group),
                              !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles),
                              group.allowsEmptySelection else { return }
                        self.subtitles.refreshOutput()
                        item.select(nil, in: group)
                        try? await Task.sleep(for: .milliseconds(350))
                        guard self.generation == activeGeneration, self.item === item else { return }
                        item.select(option, in: group)
                    }
                    self.checkingPicture = Self.repackagable(url)
                    self.restorePositionIfNeeded(item)
                    self.loading = self.pendingResume != nil || self.restoringPosition
                    Diagnostics.shared.record(.info, "player", "ready host=\(self.transfer.host ?? channel.url.host() ?? "-")")
                    Task { [weak self] in
                        let refused = await Self.recordVideoFormat(item)
                        guard let self, self.generation == activeGeneration, self.item === item, self.checkingPicture else { return }
                        // While it is repackaged, `checkingPicture` stays on: the once-a-second resume would otherwise
                        // jump to the saved position and play this item's sound with no picture until then (#515).
                        if Remux.showsPicture(refused) { self.repackage(item, channel: channel, url: url, generation: activeGeneration) }
                        else { self.checkingPicture = false; self.restorePositionIfNeeded(item) }
                    }
                    self.checkSegmentedPicture(item, channel: channel, url: url, generation: activeGeneration)
                    self.watchSound(item, channel: channel, url: url, generation: activeGeneration)
                }
                if status == .failed {
                    if self.retryRange(after: failure, channel: channel, url: url, generation: activeGeneration) { return }
                    if self.retryHDR(after: failure, channel: channel, url: url, generation: activeGeneration) { return }
                    if self.retryConvertingAudio(after: failure, channel: channel, url: url, generation: activeGeneration) { return }
                    if self.retryRepackagingFile(after: failure, channel: channel, url: url, generation: activeGeneration) { return }
                    if self.recoverLoopback(Self.urlErrorCode(failure), channel: channel, url: url, generation: activeGeneration) { return }
                    #if os(tvOS)
                    if self.retryViaProxy(after: failure, channel: channel, url: url, generation: activeGeneration) { return }
                    #endif
                    let giveUp: @MainActor () -> Void = { [weak self] in
                        guard let self else { return }
                        if self.resumeAfterDrop(failure, channel: channel, url: url, generation: activeGeneration) { return }
                        Diagnostics.shared.record(.error, "player", "failed host=\(self.transfer.host ?? channel.url.host() ?? "-") \(self.transfer.failure.map { "upstream=\($0) " } ?? "")\(detail) \(self.failureContext(channel, url: url, item: item))")
                        if self.tryNextLine(after: failure) { return }
                        // A refused link is usually an expired one: say so in plain words rather than the system's.
                        let expired = refused || [401, 403, 404, 410].contains(self.transfer.httpStatus ?? 0)
                        self.loading = false
                        self.errorSymbol = expired ? "clock.badge.exclamationmark" : network ? "wifi.exclamationmark" : "play.slash.fill"
                        self.error = expired && self.liveSourceKey == nil ? L10n.text("This episode's link may have expired. Open it again, or try another line.")
                            : Remux.isDolbyVision(url) && Self.refusedContent(failure) ? Self.dolbyVisionRefused
                            : message ?? L10n.text("This media cannot be played. Try another channel or source.")
                    }
                    if self.renewRefusedLink(after: failure, refused: refused, channel: channel, generation: activeGeneration, otherwise: giveUp) { return }
                    giveUp()
                }
            }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self, weak item] notification in
            let failure = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let message = failure?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                if self.retryHDR(after: failure, channel: channel, url: url, generation: activeGeneration) { return }
                if self.recoverLoopback(Self.urlErrorCode(failure), channel: channel, url: url, generation: activeGeneration) { return }
                let interrupted: @MainActor () -> Void = { [weak self] in
                    guard let self else { return }
                    if self.resumeAfterDrop(failure, channel: channel, url: url, generation: activeGeneration) { return }
                    Diagnostics.shared.record(.error, "player", "interrupted host=\(self.transfer.host ?? channel.url.host() ?? "-") at=\(Int(self.player.currentTime().seconds.isFinite ? self.player.currentTime().seconds : -1))s \(failure.map(Self.describe) ?? "-") \(self.failureContext(channel, url: url, item: item))")
                    if self.tryNextLine(after: failure) { return }
                    self.error = message ?? L10n.text("Playback was interrupted."); self.loading = false
                }
                if self.renewRefusedLink(after: failure, refused: false, channel: channel, generation: activeGeneration, otherwise: interrupted) { return }
                interrupted()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                // Sleep Timer, End of Episode: stop here; a queued next episode waits for Play.
                if SleepTimer.shared.endsWithItem {
                    self.saveHistory(completed: true)
                    _ = SleepTimer.shared.itemEnded()
                    return
                }
                // The queue plays the next episode by itself; `queueMoved` takes over from here.
                if self.upcoming != nil { return }
                self.saveHistory(completed: true)
                if self.looping {
                    self.skipPass = EpisodeSkipPass()
                    self.player.seek(to: .zero); self.player.play()
                } else { self.onPlaybackEnded?() }
            }
        }
        timeObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            let paused = player.timeControlStatus == .paused
            let playing = player.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.buffering = waiting
                self.paused = paused
                self.reassertSubtitle()
                // No plugin conversion ahead of time while a video plays or loads: it ran a core flat out (#1428).
                PluginConversionAhead.playbackChanged(!paused)
                #if os(macOS)
                self.displayAwake.hold(!paused)
                #endif
                if paused { self.clearBoost(); self.saveHistory() }
                // The first frame lands a beat after playback starts; keep the artwork until then, so no black flashes between.
                if playing, !self.showsPicture {
                    Task { @MainActor [weak self] in
                        await self?.revealPictureAfterFirstFrame(generation: activeGeneration)
                    }
                }
            }
        }
        muteObservation = player.observe(\.isMuted, options: [.initial, .new]) { [weak self] player, _ in
            let muted = player.isMuted
            Task { @MainActor [weak self] in self?.muted = muted }
        }
        // Every way of changing the player's sound goes through this property: AVKit's own slider, the Mac wheel
        // and arrow keys, and the Sleep Timer's fade. Keep the last level for the next launch.
        volumeObservation = player.observe(\.volume, options: [.new]) { [weak self] _, change in
            guard let level = change.newValue else { return }
            UserDefaults.standard.set(Double(level), forKey: "playerVolume")
            Task { @MainActor [weak self] in self?.volume = level }
        }
        sampler = Task { [weak self] in
            var history: [(date: Date, bytes: Int64)] = []
            var tick = 0
            while !Task.isCancelled {
                guard self?.sample(&history, tick: tick, channel: channel, url: url, generation: activeGeneration) == true else { return }
                tick += 1
                // R78 (tvOS heat): steady playback — picture up, not
                // loading or buffering — samples every two seconds;
                // stall/history/skip checks lose nothing at that rate.
                // Loading and buffering keep the one-second sample the
                // speed readout and the start watches read.
                let steady = self.map { $0.showsPicture && !$0.loading && !$0.buffering } ?? false
                try? await Task.sleep(for: .seconds(steady ? 2 : 1))
            }
        }
    }
    private func sample(_ history: inout [(date: Date, bytes: Int64)], tick: Int, channel: Channel, url: URL, generation activeGeneration: UUID) -> Bool {
        guard generation == activeGeneration else { return false }
        let origin = channel.url.host()
        // Once the queue has moved on, `queueMoved` is about to take over the next episode.
        guard let item, player.currentItem === item else { return true }
        restorePositionIfNeeded(item)
        if pendingResume == nil, !restoringPosition { markClock() }
        updateSkipping(item)
        throttleBoost(item)
        queueUpcomingIfDue(item)
        if let url = playing?.url { CENCStreams.updatePosition(for: url, seconds: pendingResume ?? player.currentTime().seconds) }
        if tick % 5 == 0 { saveHistory() }
        let events = item.accessLog()?.events ?? []
        let now = Date()
        var next = Transfer(received: events.reduce(Int64(0)) { $0 + max(0, $1.numberOfBytesTransferred) })
        // A resource-loader stream's bytes never reach the access log.
        let cloud = automatic.flatMap { CloudStreams.transfer(for: $0) ?? Remux.transfer(for: $0) }
        if let cloud { next.received = max(next.received, cloud.received) }
        // HLS through the local proxy (the Mac always, a panel
        // playlist since R90): the proxy sees upstream bytes and the
        // panel's refusal status as they arrive; AVPlayer sees a
        // segment only once the proxy has all of it.
        let upstream = proxy?.stats.snapshot
        if let upstream { next.received = max(next.received, upstream.received) }
        history.append((now, next.received))
        history.removeAll { now.timeIntervalSince($0.date) > 5 }
        if let first = history.first, now.timeIntervalSince(first.date) >= 1 {
            next.bytesPerSecond = Double(next.received - first.bytes) / now.timeIntervalSince(first.date)
        }
        // Prefer the decoded media's own bitrate; single-variant playlists declare none. AVFoundation's
        // average counts a half-fetched segment's bytes against finished durations, so it runs high
        // mid-segment and settles at each boundary: keep the lowest value seen.
        if let last = events.last {
            // The access log can report an infinite bitrate (crash d7b70a868820); skip it rather than show it.
            let media = max(0, last.averageVideoBitrate) + max(0, last.averageAudioBitrate)
            let indicated = last.indicatedBitrate
            let current = media > 0 && media.isFinite ? media / 8 : (indicated > 0 && indicated.isFinite ? indicated / 8 : nil)
            next.required = [current, transfer.required].compactMap { $0 }.min()
        }
        // The Mac plays HLS through a local proxy; name the real server instead.
        let segmentHost = events.last?.uri.flatMap { URL(string: $0)?.host() }
        next.host = segmentHost.flatMap { ["127.0.0.1", "localhost"].contains($0) ? nil : $0 } ?? cloud?.host ?? origin
        if let upstream {
            next.host = upstream.host ?? next.host
            next.httpStatus = upstream.status.flatMap { (400..<600).contains($0) ? $0 : nil }
            next.failure = upstream.failure ?? upstream.status.map { "HTTP \($0)" }
        }
        if next.failure == nil, let error = item.errorLog()?.events.last, let date = error.date, now.timeIntervalSince(date) < 30 {
            // The loopback server behind the episode stopped listening: AVPlayer would keep trying it for 30 s.
            if error.errorDomain == NSURLErrorDomain,
               recoverLoopback(error.errorStatusCode, channel: channel, url: url, generation: activeGeneration) { return false }
            if (400..<600).contains(error.errorStatusCode) { next.httpStatus = error.errorStatusCode }
            next.failure = error.errorComment ?? "\(error.errorDomain) \(error.errorStatusCode)"
        }
        transfer = next
        // R89: a pictured live channel whose clock froze — first frame,
        // then speed 0 for good. The stall rescues below only watch an
        // episode with a timeline, which a live stream never has, so
        // nothing reopened it: the panel had stopped feeding it (the
        // connection counted against another ask, a segment refused)
        // and AVPlayer waited behind the frozen frame forever. Ten
        // frozen seconds reopen the same line spaced (`LiveReconnect`);
        // a minute of moving picture earns the reconnect count back.
        if (liveSourceKey != nil || playing.map(isPanelVOD) == true), showsPicture, error == nil,
           !liveReconnectPending, !viewerPaused, !editingSkip,
           !restoringPosition, !seekingSegment,
           item.status == .readyToPlay, player.currentItem === item {
            let position = item.currentTime().seconds
            let drawing = player.timeControlStatus == .playing && item.tracks.contains {
                $0.assetTrack?.mediaType == .video && $0.isEnabled && $0.currentVideoFrameRate > 0
            }
            let moved = liveProgressPosition.map { position > $0 + 0.5 || position < $0 - 1 } ?? true
            // R97: for a panel channel, *playing* with a frame rate
            // above zero is not proof the picture moves — a frozen
            // first frame reports both, and resetting the freeze
            // clock on it every sample meant the stall watch could
            // never fire and only the viewer's manual pause/play
            // woke the picture (2026-12-29). Only the clock moving
            // resets it. An ordinary live line keeps the old signal.
            let panelLiveNow = playing.map(isPanelLive) == true
            let panelNow = panelLiveNow || playing.map(isPanelVOD) == true
            if position.isFinite, moved || (drawing && !panelNow) {
                liveProgressPosition = position
                liveProgressAt = .now
                liveProgressReceived = next.received
                if moved {
                    liveFreezeNudges = 0; liveFreezeNudgeAt = nil
                    // The clock moves: the panel live buffer raise
                    // deferred at the reveal (R97) lands now, if the
                    // first-frame watch did not already raise it.
                    if panelLiveNow, item.preferredForwardBufferDuration < 20 {
                        item.preferredForwardBufferDuration = 20
                    }
                }
                if liveGoodSince == nil { liveGoodSince = .now }
                else if let good = liveGoodSince, good.duration(to: .now) > .seconds(60) {
                    liveReconnects = 0; liveGoodSince = nil; liveOpenedAt = .now
                }
            } else if let since = liveProgressAt,
                      LiveReconnect.stallIsDead(
                          frozenSeconds: Self.seconds(since.duration(to: .now)),
                          receivedAtFreeze: liveProgressReceived,
                          receivedNow: next.received, httpStatus: next.httpStatus,
                          presentationFrozenAfterNudge: panelLiveNow && liveFreezeNudges > 0),
                      let current = playing ?? (lines.indices.contains(line) ? lines[line] : nil) {
                Diagnostics.shared.record(.warning, "player",
                    "panel stall host=\(next.host ?? "-") received=\(next.received) speed=\(Int(next.bytesPerSecond ?? -1)) status=\(next.httpStatus.map(String.init) ?? "-"); reopening the same line")
                liveProgressAt = .now
                if scheduleLiveReconnect(current, failure: nil, rotate: false) { return true }
                // Reconnects used up: name it and let the list move on,
                // never a frozen frame with speed 0 for good.
                loading = false
                errorSymbol = "play.slash.fill"
                error = L10n.text("This media cannot be played. Try another channel or source.")
                return true
            }
        }
        // R97: a pictured panel live clock frozen past the start
        // window (or through a reveal the first-frame watch did not
        // cover) gets the same automatic pause/play, spaced, at most
        // twice since the clock last moved; still frozen at ten
        // seconds, the stall watch above reopens the line even with
        // bytes arriving. The viewer's pause is never nudged over.
        if let playing, isPanelLive(playing), showsPicture, error == nil,
           !liveReconnectPending, !viewerPaused, !editingSkip,
           item.status == .readyToPlay, player.currentItem === item,
           player.timeControlStatus == .playing
               || player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
           let since = liveProgressAt,
           Self.seconds(since.duration(to: .now)) >= 3,
           liveFreezeNudges < PanelLive.FirstFrameWatch.maxFreezeNudges,
           liveFreezeNudgeAt.map({ Self.seconds($0.duration(to: .now)) >= 3 }) ?? true {
            liveFreezeNudges += 1
            liveFreezeNudgeAt = .now
            Diagnostics.shared.record(.warning, "player",
                "panel live clock frozen; pause/play nudge \(liveFreezeNudges) host=\(next.host ?? "-")")
            player.pause()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, self.generation == activeGeneration,
                      self.player.currentItem === item, !self.viewerPaused else { return }
                self.player.play()
            }
        }
        if reopenIfSilent(item, received: next.received, channel: channel, url: url, generation: activeGeneration) { return false }
        if reopenIfFrozen(item, channel: channel, url: url, generation: activeGeneration) { return false }
        if transfer.received == 0, next.received > 0 { note(L10n.text("Receiving video from %@", Self.server(next.host))) }
        if let failure = next.failure, failure != transfer.failure { note(L10n.text("Trouble with %@ (%@), trying again", Self.server(next.host), failure)) }
        // R78: assigning every sample invalidated the player UI once a
        // second even with the controls hidden and nothing to show.
        // Steady playback keeps the last transfer until something the
        // viewer can see changes; loading/buffering assign as before,
        // so the speed readout and start watches stay live.
        if loading || buffering || !showsPicture || next.failure != transfer.failure
            || next.httpStatus != transfer.httpStatus || next.host != transfer.host {
            transfer = next
        }
        #if DEBUG
        if QALaunch.page?.hasPrefix("play-source:") == true || QALaunch.page == "resume-last" || UserDefaults.standard.string(forKey: "qaPlay") != nil
            || UserDefaults.standard.string(forKey: "qaPlayURL") != nil || UserDefaults.standard.string(forKey: "qaPlayCaching") != nil
            || UserDefaults.standard.string(forKey: "qaPlayCached") != nil {
            let report: [String: Any] = ["seconds": position, "duration": duration, "ready": item.status == .readyToPlay,
                "rate": player.rate, "error": error ?? "",
                "errorDetail": item.error.map(Self.describe) ?? "", "videoWidth": item.presentationSize.width, "videoHeight": item.presentationSize.height,
                "screenHz": Self.screenRate,
                "introEnd": skipSettings.introEnd, "outroLength": skipSettings.outroLength,
                "requestedResumePosition": requestedResumePosition ?? 0, "restoredPosition": restoredPosition ?? 0]
            try? JSONSerialization.data(withJSONObject: report).write(to: URL.cachesDirectory.appending(path: "qa-playback.json"), options: .atomic)
        }
        #endif
        if (loading || buffering) && tick % 5 == 0 {
            Diagnostics.shared.record(.debug, "player", "waiting host=\(next.host ?? "-") received=\(next.received) speed=\(Int(next.bytesPerSecond ?? -1)) required=\(Int(next.required ?? -1)) failure=\(next.failure ?? "-")")
        }
        return true
    }
    /// Domain and code of the error and its underlying cause: AVFoundation's messages alone
    /// ("The operation could not be completed") don't tell an HTTP 403 from a decoder failure.
    nonisolated static func describe(_ error: Error) -> String { Diagnostics.describe(error) }
    #if DEBUG
    /// The screen's refresh rate now, which on Apple TV follows the display mode.
    private static var screenRate: Int {
        #if os(macOS)
        return NSScreen.main?.maximumFramesPerSecond ?? 0
        #else
        return UIApplication.shared.appWindowScene?.screen.maximumFramesPerSecond ?? 0
        #endif
    }
    #endif
    /// What a failure report needs besides the error: the source, the way the stream reaches AVPlayer,
    /// its format, and AVPlayer's own last network error (often the HTTP status of one segment).
    private func failureContext(_ channel: Channel, url: URL, item: AVPlayerItem?) -> String {
        let scheme = url.scheme ?? "-"
        let via = ["http", "https"].contains(scheme) ? (["127.0.0.1", "localhost"].contains(url.host() ?? "") ? "local-proxy" : "direct") : scheme
        let format = channel.url.pathExtension.isEmpty ? "-" : String(channel.url.pathExtension.lowercased().prefix(5))
        var text = "source=\(channel.historyContext?.sourceKey ?? "-") live=\(isLive) via=\(via) format=\(format)"
        // A repackaged file: what its playlist told AVPlayer, which may refuse it on that alone (#769).
        if let variant = Remux.variant(url) { text += " variant=\(variant)" }
        if let event = item?.errorLog()?.events.last {
            text += " log=\(event.errorStatusCode) \(event.errorDomain) \(event.errorComment ?? "-")"
        }
        if let item { text += " " + Self.pictureDetail(item) }
        return text
    }

    /// What the system player holds for a picture that never drew: each video track's codec tag, size, frame rate,
    /// data rate and transfer function (HDR/PQ/HLG), whether this device decodes HEVC in hardware, and the access
    /// log's bitrate and dropped frames. No address or header: a report names the cause (profile, 10-bit, tag) without
    /// a credential. A plain read of what AVFoundation already exposes, so it costs nothing on the play path.
    static func pictureDetail(_ item: AVPlayerItem) -> String {
        var parts = ["hwHEVC=\(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))", "status=\(item.status.rawValue)"]
        let size = item.presentationSize
        parts.append("presentation=\(Int(size.width))x\(Int(size.height))")
        for track in item.tracks where track.assetTrack?.mediaType == .video {
            guard let asset = track.assetTrack else { continue }
            var line = "video(enabled=\(track.isEnabled) fps=\(String(format: "%.1f", track.currentVideoFrameRate)) nominal=\(String(format: "%.1f", asset.nominalFrameRate)) natural=\(Int(asset.naturalSize.width))x\(Int(asset.naturalSize.height)) rate=\(Int(asset.estimatedDataRate / 1000))kbps"
            for format in (asset.formatDescriptions as? [CMFormatDescription]) ?? [] {
                let code = CMFormatDescriptionGetMediaSubType(format)
                let tag = String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, as: UTF8.self)
                let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String ?? "-"
                let depth = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent).map { "\($0)" } ?? "-"
                line += " tag=\(tag) transfer=\(transfer) bits=\(depth)"
            }
            parts.append(line + ")")
        }
        if let event = item.accessLog()?.events.last {
            parts.append("access(indicated=\(Int(event.indicatedBitrate / 1000))kbps observed=\(Int(event.observedBitrate / 1000))kbps dropped=\(event.numberOfDroppedVideoFrames) type=\(event.playbackType ?? "-"))")
        }
        return parts.joined(separator: " ")
    }
    func stop() {
        #if os(macOS)
        displayAwake.hold(false)
        #endif
        if let part = bilibiliPart, let item, item.status == .readyToPlay {
            let seconds = item.currentTime().seconds
            Task { await BilibiliHeartbeat.shared.report(part, seconds: seconds, final: true) }
        }
        saveHistory()
        discardUpcoming()
        upcomingAttempted = false; skipsToUpcoming = false; advanced = nil
        upcomingEpisode = nil; onAdvance = nil; playsOn = { false }; clearBoost()
        dolbyVisionFELActive = false
        if let url = playing?.url { CENCStreams.stop(url) }
        if let automatic { CloudStreams.stop(automatic); Remux.stop(automatic) }
        #if os(tvOS)
        HDRDisplay.reset()
        #endif
        if playing != nil { ErrorReports.shared.stoppedPlaying() }
        PluginConversionAhead.playbackChanged(false)
        playing = nil
        externalSubtitles.stop()
        subtitles.follow(nil)
        historyContext = nil; pendingResume = nil; restoringPosition = false
        requestedResumePosition = nil; restoredPosition = nil
        skipScope = nil; skipSettings = EpisodeSkipSettings(); skipPass = EpisodeSkipPass()
        skipNotice = nil; introNoticeUntil = nil
        clearDriveCopyNotice()
        position = 0; duration = 0; editingSkip = false; resumeAfterEditing = false; seekingSegment = false
        sourceSkips = []; skipOffer = nil; skippedSource = []; chapters = []; bilibiliPart = nil
        onPlaybackEnded = nil; onUnplayableFile = nil; onSourceExhausted = nil; renewLink = nil; resolveLiveLine = nil
        if player.currentItem != nil {
            let seconds = player.currentTime().seconds
            Diagnostics.shared.record(.info, "player", "stop at=\(seconds.isFinite ? Int(seconds) : -1)s")
        }
        generation = UUID()
        liveReconnectTask?.cancel(); liveReconnectTask = nil; liveReconnectPending = false
        liveProgressPosition = nil; liveProgressAt = nil
        preparation?.cancel(); preparation = nil
        lineWatch?.cancel(); lineWatch = nil
        sampler?.cancel(); sampler = nil
        transfer = Transfer(); steps = []
        if let proxy { Task { await proxy.stop() } }; proxy = nil
        observation = nil
        timeObservation = nil
        muteObservation = nil
        volumeObservation = nil
        buffering = false
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = nil
        player.pause(); player.removeAllItems(); item = nil
    }
    /// Records where the episode is; `item` is the episode's own, which the queue may already have moved past.
    func saveHistory(completed: Bool = false, item: AVPlayerItem? = nil) {
        guard let item = item ?? self.item, item.status == .readyToPlay,
              pendingResume == nil, !restoringPosition, !seekingSegment else { return }
        let length = item.duration.seconds
        let time = completed && length.isFinite ? length : item.currentTime().seconds
        guard time.isFinite, time >= 1 else { return }
        if let playing { recordCachedPlayback?(playing, time, length.isFinite ? length : 0) }
        guard let context = historyContext else { return }
        if lastHistoryPosition.map({ abs($0 - time) >= 0.25 }) ?? true {
            lastHistoryPosition = time
            history.record(context, position: time, duration: length.isFinite ? length : 0)
        }
        if let part = bilibiliPart { Task { await BilibiliHeartbeat.shared.report(part, seconds: time, final: completed) } }
    }

    /// Per-episode state: where its history goes, where it resumes, the intro and outro to skip.
    /// `live` is a live room: it always plays at 1×.
    private func begin(_ channel: Channel, live: Bool) {
        historyContext = channel.historyContext
        lastHistoryPosition = nil
        requestedResumePosition = channel.resumePosition
        pendingResume = channel.resumePosition.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        restoringPosition = false; restoredPosition = nil; checkingPicture = false; soughtAhead = nil
        skipScope = channel.skipScope
        skipSettings = skipScope.map { EpisodeSkipSettings.load(scope: $0, defaults: skipDefaults) } ?? EpisodeSkipSettings()
        // A new title starts at the speed set in Settings › Playback, when one is set. Its next episodes and other
        // lines keep the speed picked in the player (#1015, #1076). Channels without a title (live playlists, a
        // pasted address) keep the speed as before; live rooms play at 1×.
        if live {
            player.defaultRate = 1
        } else if let scope = channel.skipScope, scope != speedScope, let start = PlaybackSpeed.chosen() {
            player.defaultRate = start
        }
        if channel.skipScope != nil { speedScope = channel.skipScope }
        if player.rate != 0, boost == nil, player.rate != player.defaultRate { player.rate = player.defaultRate }
        skipPass = EpisodeSkipPass(); seekingSegment = false
        skipNotice = nil; introNoticeUntil = nil
        sourceSkips = channel.skips; skipOffer = nil; skippedSource = []; chapters = []
        bilibiliPart = channel.bilibiliPart
        position = 0; duration = 0
        upcomingAttempted = false
    }

    private func restorePositionIfNeeded(_ item: AVPlayerItem) {
        guard let requested = pendingResume, !restoringPosition, !checkingPicture, item.status == .readyToPlay else { return }
        // A live stream (a sports line a source lists as an episode) has no duration, so there is no place to
        // return to. Waiting for one left "loading" on and the player paused for good (#683, #717): play it from its live edge.
        if item.duration.isIndefinite {
            pendingResume = nil; soughtAhead = nil; loading = false
            if !editingSkip { player.play() }
            return
        }
        guard let target = PlaybackHistoryEntry.resumeTarget(requested, duration: item.duration.seconds) else { return }
        let activeGeneration = generation
        // The item opened at the saved place (`seekAhead`) and is there: it plays from where it already loaded.
        let ahead = soughtAhead; soughtAhead = nil
        let landed = player.currentTime().seconds
        if let ahead, abs(ahead - target) < 0.5, landed.isFinite, landed >= target - 10.5, landed <= target + 0.5 {
            pendingResume = nil; loading = false
            restoredPosition = landed
            Diagnostics.shared.record(.info, "player", "history resume requested=\(requested) restored=\(landed) opened there")
            Task { await self.playRestored(item, generation: activeGeneration) }
            return
        }
        restoringPosition = true
        let pattern: Duration.TimeFormatStyle.Pattern = target >= 3600 ? .hourMinuteSecond : .minuteSecond
        note(L10n.text("Jumping to %@", Duration.seconds(Int(target)).formatted(.time(pattern: pattern))))
        // Up to 10 s early, at the keyframe before the saved place: the player shows it without first reading and
        // decoding the frames up to the exact second (half a second and more from a cloud drive).
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: CMTime(seconds: 10, preferredTimescale: 600),
                    toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.restoringPosition = false; self.pendingResume = nil; self.loading = false
                guard finished else {
                    self.error = L10n.text("The player could not restore the saved position. Try again.")
                    return
                }
                self.restoredPosition = self.player.currentTime().seconds
                Diagnostics.shared.record(.info, "player", "history resume requested=\(requested) restored=\(self.restoredPosition ?? -1)")
                await self.playRestored(item, generation: activeGeneration)
            }
        }
    }

    /// A saved place is asked for as the item opens (#1455), so AVPlayer's first requests are for the video there.
    /// Seeking only once the item was ready had it load the start first, then throw that away and load the saved place:
    /// two waits where a fresh open has one. `restorePositionIfNeeded` checks it landed, and seeks again if not.
    private func seekAhead() {
        guard let target = pendingResume, target.isFinite, target > 0, !Self.oldResume else { return }
        soughtAhead = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: CMTime(seconds: 10, preferredTimescale: 600),
                    toleranceAfter: .zero)
    }

    /// Plays from the restored place. A drive bringing in several times what the video needs plays now, without
    /// AVPlayer's wait for a cushion first (1–1.5 s); anything else plays once a few seconds are in, as after a jump
    /// (`SeekResume`, #1213), rather than when AVPlayer predicts the whole download will keep up. Both still wait if
    /// the bytes fall behind later.
    private func playRestored(_ item: AVPlayerItem, generation activeGeneration: UUID) async {
        let drive = (item.asset as? AVURLAsset)?.url
        let quick = if let drive { await CloudStreams.keepsUp(drive) } else { false }
        guard generation == activeGeneration else { return }
        if !editingSkip {
            if quick { player.playImmediately(atRate: player.defaultRate) } else { player.play(); if !Self.oldResume { resumeAfterJump() } }
        }
        saveHistory()
    }

    /// `-qaOldResume 1`: resumes as before #1455 (open at the start, seek once ready, AVPlayer's own wait), to measure.
    private static var oldResume: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "qaOldResume")
        #else
        false
        #endif
    }
}

extension PlaybackSession {
    /// A catalog stream made ready for AVPlayer: past the plugin's proxy, at a cloud drive's CDN or a
    /// saved download, and on the Mac through the local HLS adapter, which stops with the episode.
    fileprivate struct Prepared {
        var url: URL
        /// A cloud drive's original in a container AVPlayer can't open (MKV, AVI, ...) that couldn't be repackaged.
        var matroska = false
        /// Every byte passes through the plugin runtime.
        var pluginProxy = false
        var adapter: HLSProxy?
    }

    fileprivate func prepare(_ channel: Channel) async throws -> Prepared {
        #if os(tvOS)
        // An HDR refusal while the TV stayed in SDR says nothing once Match Dynamic Range is switched (and back).
        if Remux.refusesHDR || Remux.refusesDolbyVision || Remux.refusesDolbyVisionFEL, Self.refusedMatching != HDRDisplay.matching {
            Remux.refusesHDR = false
            Remux.refusesDolbyVision = false
            Remux.refusesDolbyVisionFEL = false
        }
        #endif
        var address = channel.url
        do { address = try await EmbeddedJarHost.shared.recoverProxy(address) }
        catch {
            if !Task.isCancelled { Diagnostics.shared.failure("player", "plugin proxy source=\(channel.historyContext?.sourceKey ?? "-")", error) }
            throw error
        }
        var prepared = Prepared(url: address)
        // A file from Cloud Files streams from its drive.
        if CloudFiles.isFile(address) {
            note(L10n.text("Getting the file from the drive"))
            do { address = try await CloudFiles.prepare(address) }
            catch {
                if !Task.isCancelled { Diagnostics.shared.failure("player", "cloud file \(channel.historyContext?.episodeFlag ?? "-")", error) }
                throw error
            }
            prepared.url = address
        }
        // A cloud-drive file streams straight from its CDN: the plugin's proxy only reveals the
        // address. Otherwise every range AVPlayer opens costs the plugin a set of threads.
        if let media = await EmbeddedJarHost.shared.directMedia(address) {
            try Task.checkCancellation()
            let proxied = address
            address = CloudStreams.register(media) { await EmbeddedJarHost.shared.directMedia(proxied) }
            prepared.url = address
            Diagnostics.shared.record(.info, "player", "cloud direct host=\(media.url.host() ?? "-") length=\(media.length)")
        } else if let media = await CatPawOpen.proxiedMedia(address, headers: channel.headers) {
            try Task.checkCancellation()
            if let direct = await CatPawOpen.directMedia(media) {
                try Task.checkCancellation()
                // A drive file whose link the bundle's proxy reveals streams straight from the drive, like the plugins'
                // (above): through the bundle, a 4K file filled the heap of the phone's Node until it stopped (#530).
                address = CloudStreams.register(direct) { await CatPawOpen.renewedDirectMedia(media) }
                Diagnostics.shared.record(.info, "player", "catpaw direct host=\(direct.url.host() ?? "-") length=\(direct.length)")
            } else {
                // The bundle downloads each request with 10 to 16 threads of its own: reading ahead on six at once ran its
                // Node out of memory, and on one a 4K episode stalled whenever the drive slowed.
                // Its proxy moves to a new port when iOS took back the sockets of the suspended app (#485).
                address = CloudStreams.register(media, parallel: 2) { await CatPawOpen.relocated(media) }
                Diagnostics.shared.record(.info, "player", "catpaw stream length=\(media.length)")
            }
            prepared.url = address
        } else if let media = await EmbeddedJarHost.proxiedMedia(address, headers: channel.headers) {
            // The plugin revealed no direct link (tvbox 玩偶's Quark original): read its proxy through
            // CloudStreams (parallel, stall recovery) instead of one AVPlayer connection it can stall.
            try Task.checkCancellation()
            let proxied = address
            address = CloudStreams.register(media, parallel: 2) {
                if let direct = await EmbeddedJarHost.shared.directMedia(proxied) { return direct }
                guard let fresh = try? await EmbeddedJarHost.shared.recoverProxy(proxied) else { return nil }
                return await EmbeddedJarHost.proxiedMedia(fresh, headers: channel.headers)
            }
            prepared.url = address
            Diagnostics.shared.record(.info, "player", "plugin proxy cloud stream route=\(EmbeddedJarHost.proxyRoute(proxied)) length=\(media.length)")
        } else if await CatPawOpen.servesPlaylist(address, headers: channel.headers) {
            // A transcoded line (夸克极速) behind the bundle's proxy: a playlist, not file bytes. Its
            // segments want the channel's headers, as a drive's own HLS copy does; the original line
            // above is untouched.
            try Task.checkCancellation()
            address = CloudStreams.markCopy(LiveRepair.address(address, headers: channel.headers))
            prepared.url = address
            Diagnostics.shared.record(.info, "player", "catpaw playlist line host=\(address.host() ?? "-")")
        } else if EmbeddedJarHost.isPluginProxy(address) {
            Diagnostics.shared.record(.warning, "player", "plugin proxy stream \(EmbeddedJarHost.proxyRoute(address))")
            prepared.pluginProxy = true
        }
        // A bare UC CDN file link (a spider's normal UC原画 line): read it in parallel like the
        // 无限 line's proxy does, instead of one AVPlayer connection. Playlists keep their route.
        if prepared.url == address, address.pathExtension.lowercased() != "m3u8",
           let host = address.host()?.lowercased(), host.hasSuffix("yun.cn") || host.contains("uc.cn"),
           let media = await CloudStreams.rangedSource(address, headers: channel.headers) {
            try Task.checkCancellation()
            address = CloudStreams.register(media, parallel: DriveThreads.uc.count) { media }
            prepared.url = address
            Diagnostics.shared.record(.info, "player", "uc cdn parallel host=\(host) length=\(media.length)")
        }
        // MKV, AVI, FLV, WMV and RMVB from a drive play repackaged as HLS; AVPlayer opens none of them.
        if address.scheme == CloudStreams.scheme, await CloudStreams.needsRemux(address) {
            try Task.checkCancellation()
            note(L10n.text("Repackaging the video for this device"))
            if let source = await CloudStreams.remuxSource(for: address), let url = try await Self.remux(source, channel: channel) {
                prepared.url = url
                return prepared
            }
            try Task.checkCancellation()
            prepared.matroska = true
            return prepared
        }
        // A downloaded episode plays from disk: its file, or its HLS through a loopback server.
        if address.scheme == DownloadLibrary.scheme {
            note(L10n.text("Opening the cached video"))
            do {
                address = try await DownloadLibrary.shared.playbackAddress(for: address) { fraction in
                    Task { @MainActor [weak self] in
                        self?.note(L10n.text("Preparing the cached video for this device · %lld%%", Int(fraction * 100)), replacing: "rewrap")
                    }
                }
            }
            catch {
                if !Task.isCancelled { Diagnostics.shared.failure("player", "saved download", error) }
                throw error
            }
            prepared.url = address
        }
        // A plugin's own loopback server names no file (`/chunk?…`), so its first bytes say whether it is an MKV
        // or the like to repackage (#776); anything else goes to AVPlayer as before. R63: a portal's
        // movie link names no file either (`/play/<token>`, `play.php?…`) and AVPlayer answered
        // "Cannot Open" for the MKV/MPG behind it while the same portal's live HLS played — so an
        // on-demand address whose name is no known media file is sniffed the same way. Live lines
        // keep their route untouched.
        let unnamedFile = !isLive && ["http", "https"].contains(address.scheme ?? "")
            && !["m3u8", "mp4", "mov", "m4v", "mp3", "m4a", "aac", "wav", "flac"]
                .contains(address.pathExtension.lowercased())
            && !Remux.handles(name: address.lastPathComponent)
        if !prepared.pluginProxy, (channel.url.scheme == "http" && Remux.hidesName(address)) || unnamedFile,
           let source = await Remux.sniffedSource(address, headers: channel.headers,
                                                  singleConnection: isPanelVOD(channel)) {
            if Task.isCancelled { await source.close(); throw CancellationError() }
            note(L10n.text("Repackaging the video for this device"))
            Diagnostics.shared.record(.info, "player", "plugin server sends a file to repackage")
            if let url = try await Self.remux(source, channel: channel) {
                prepared.url = url
                return prepared
            }
            try Task.checkCancellation()
        }
        // A link or saved file whose name says MKV, a disc image and the like is repackaged too; when that fails
        // AVPlayer tries it as it is.
        if !isLive, Remux.handles(name: address.lastPathComponent) || DiscImage.handles(name: address.lastPathComponent),
           ["http", "https", "file"].contains(address.scheme) {
            note(L10n.text("Repackaging the video for this device"))
            let source: RemuxSource?
            if address.isFileURL { source = try? Remux.fileSource(address) }
            else {
                do { source = try await Remux.httpSource(address, headers: channel.headers,
                                                         singleConnection: isPanelVOD(channel)) }
                catch {
                    if !Task.isCancelled { Diagnostics.shared.failure("player", "remux link host=\(address.host() ?? "-")", error) }
                    source = nil
                }
            }
            try Task.checkCancellation()
            if let source, let url = try await Self.remux(source, channel: channel) {
                prepared.url = url
                return prepared
            }
        }
        // A drive transcoded playlist handed over directly (夸克极速 outside a proxy): its segments
        // want the channel's headers or the CDN refuses them, as with the drive's own HLS copy.
        if address.pathExtension.lowercased() == "m3u8", !channel.headers.isEmpty,
           let host = address.host()?.lowercased(),
           host.contains("quark") || host.contains("uc.cn") || host.hasSuffix("yun.cn") {
            address = CloudStreams.markCopy(LiveRepair.address(address, headers: channel.headers))
            prepared.url = address
        }
        // R65: an http live HLS line whose https spelling answers as a
        // playlist plays by https — its segments then come over https too
        // (ilook lists http channels with bare-IP http segments AVPlayer
        // never reaches on device, while the same channel over https
        // lists https segments). Probed once per host; a server without
        // TLS keeps its http line exactly as before.
        // R75: never probe a panel live line's https spelling. The probe
        // is another credentialed open of the account's one connection —
        // on a panel with intermittent 403 sharing refusals it spends
        // the connection the playback itself needs, and its https
        // spelling keeps the panel's plain-HTTP port anyway.
        if liveSourceKey != nil, prepared.url == address,
           !IPTVVODPlayback.isPanelLive(url: address),
           let upgraded = Playlist.httpsUpgrade(address),
           await Self.httpsPlaylistAnswers(upgraded, headers: channel.headers) {
            try Task.checkCancellation()
            Diagnostics.shared.record(.info, "player", "live http hls upgraded to https host=\(address.host() ?? "-")")
            address = upgraded
            prepared.url = address
        }
        // R90: a panel playlist (Xtream live/VOD, a Stalker .m3u8)
        // plays through the loopback adapter on every platform, so
        // its segments and keys are asked under the playlist's name
        // (`PanelHLS`) — directly, AVPlayer asked for the playlist
        // as VLC and a redirected segment as itself, and the panel
        // refused the segment. One channel, one .m3u8 address; the
        // adapter only carries it. If the adapter cannot listen,
        // the direct open stands as before.
        // R92 点播源播放重构: the one route decision (`PanelHLS.route`)
        // for a panel live channel, movie and episode alike.
        if prepared.url == address,
           PanelHLS.route(url: address, headers: channel.headers,
                          panelVOD: isPanelVOD(channel)) != .direct,
           channel.url.scheme != DownloadLibrary.scheme {
            // R91: the names this open may ask under (`PanelHLS`):
            // the one remembered for the host, the channel's own
            // ask, the native name in full (R90's bare
            // "AppleCoreMedia/1.0.0" is no player's name and panels
            // refuse it), then Smarters/okhttp — alb4k refused VLC
            // and the bare native name with HTTP 401 while other
            // players played. A Stalker portal's MAG name is the
            // account itself: no other name is tried there.
            let mag = channel.headers.contains { $0.key.lowercased() == "x-user-agent"
                && $0.value.contains("MAG") }
            // R96: apl-tv tryNames exactly — remembered, native,
            // VLC, Smarters, okhttp. R92-R95 asked the list's
            // browser name first among the untried; a panel that
            // answers player_api to a browser refuses that name on
            // the stream, and the refused first ask held the one
            // connection against every name behind it (alb4k still
            // HTTP 401 on R95, 2026-12-28 23:50). The lists instead
            // take the remembered stream name once one is known
            // (`xtreamAPI`), so lists and stream share one name
            // without ever asking a browser name for video.
            let remembered = HLSProxy.rememberedName(host: address.host())
            let names = mag ? [] : PanelHLS.nameOrder(
                native: Self.nativePlayerName, remembered: remembered)
            let formats = HLSProxy.offeredFormats(host: address.host())
            Diagnostics.shared.record(.info, "player",
                "panel open host=\(address.host() ?? "-") ext=\(address.pathExtension.lowercased()) names=\(names.map { PanelHLS.nameLabel($0) }.joined(separator: ",")) remembered=\(PanelHLS.nameLabel(remembered)) formats=\(formats.isEmpty ? "-" : formats.joined(separator: ",")) hls=\(PanelHLS.offersHLS(formats: formats)) gate=\(PanelPlaybackGate.anyActive)")
            let adapter = HLSProxy(headers: channel.headers.isEmpty
                ? ["User-Agent": Self.nativePlayerName] : channel.headers,
                serial: true, names: names, panelHost: address.host())
            if let proxied = try? await adapter.start(
                url: address,
                playlist: address.pathExtension.lowercased() == "m3u8") {
                if Task.isCancelled { Task { await adapter.stop() }; throw CancellationError() }
                Diagnostics.shared.record(.info, "player",
                    "panel hls unified headers host=\(address.host() ?? "-")")
                prepared.url = proxied
                prepared.adapter = adapter
                return prepared
            }
            Task { await adapter.stop() }
            Diagnostics.shared.record(.warning, "player",
                "panel hls adapter failed host=\(address.host() ?? "-"); direct")
        }
        #if os(macOS)
        if address.pathExtension.lowercased() == "m3u8", ["http", "https"].contains(address.scheme), channel.url.scheme != DownloadLibrary.scheme {
            let adapter = HLSProxy(headers: channel.headers.merging(CloudStreams.playlistHeaders(for: address) ?? [:]) { $1 })
            do { prepared.url = try await adapter.start(url: address) }
            catch {
                if !Task.isCancelled { Diagnostics.shared.record(.error, "player", "proxy failed host=\(channel.url.host() ?? "-") \(Self.describe(error))") }
                throw error
            }
            prepared.adapter = adapter
        }
        #else
        // A video whose playlist carries spliced-in ads opens through the loader that cuts them (#567); any other plays as it is.
        if prepared.url == address, (liveSourceKey != nil
               ? LivePlayback.routesAds(live: true)
               : IPTVVODPlayback.routesAds(panelVOD: isPanelVOD(channel))),
           address.pathExtension.lowercased() == "m3u8", ["http", "https"].contains(address.scheme),
           channel.url.scheme != DownloadLibrary.scheme,
           let routed = await AdSkip.route(address, headers: channel.headers.merging(CloudStreams.playlistHeaders(for: address) ?? [:]) { $1 }) {
            prepared.url = routed
        }
        #endif
        return prepared
    }

    /// Hosts whose https playlist spelling answered (R65), and hosts where
    /// it did not, so a channel change does not probe again.
    private static var httpsHosts: [String: Bool] = [:]
    /// Whether the https spelling of a live channel's playlist answers as a
    /// playlist within a few seconds. Only the answer is kept, per host.
    private static func httpsPlaylistAnswers(_ url: URL, headers: [String: String]) async -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        if let known = httpsHosts[host] { return known }
        var request = URLRequest(url: url, timeoutInterval: 4)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let answers: Bool
        if let (data, response) = try? await URLSession.shared.data(for: request),
           (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
           String(decoding: data.prefix(64), as: UTF8.self)
               .trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
            answers = true
        } else { answers = false }
        httpsHosts[host] = answers
        return answers
    }

    /// Why a Dolby Vision 5 file didn't play: it was refused, and so was its conversion to SDR. While the screen is
    /// mirrored or recorded iOS plays no HDR stream; with Match Dynamic Range an Apple TV plays it in HDR instead.
    private static var dolbyVisionRefused: String {
        #if os(tvOS)
        if !HDRDisplay.matching {
            return L10n.text("This Dolby Vision video couldn't be converted to SDR. Try another line, or turn on Settings › Video and Audio › Match Content › Match Dynamic Range to play it in HDR.")
        }
        #endif
        return screenCaptured ? L10n.text("Dolby Vision video can't play while the screen is mirrored or recorded. Stop mirroring or recording, then try again.")
            : L10n.text("This Dolby Vision video couldn't be converted to SDR on this device. Try another line.")
    }

    /// Whether the screen is mirrored or recorded right now (`Remux.screenCaptured`).
    static var screenCaptured: Bool {
        #if canImport(UIKit)
        UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.traitCollection.sceneCaptureState == .active }
        #else
        false
        #endif
    }

    /// The repackaged file's address, nil when FFmpeg can't read it. A disc image that can't play says why:
    /// AVPlayer can't open it either.
    fileprivate static func remux(_ source: RemuxSource, channel: Channel) async throws -> URL? {
        Remux.screenCaptured = screenCaptured
        // Only the files for this episode: a drive's folder holds every episode's.
        let video = SubtitleMatch.episode(channel.name) != nil ? channel.name : channel.url.lastPathComponent.removingPercentEncoding ?? channel.name
        let files = Array(SubtitleMatch.candidates(channel.subtitles, video: video).prefix(8))
        do { return try await Remux.open(source, subtitles: files, headers: channel.headers) }
        catch let error as DiscImage.Failure {
            Diagnostics.shared.record(.warning, "player", "disc image \(error)")
            throw error
        } catch {
            if !Task.isCancelled { Diagnostics.shared.failure("player", "remux source=\(channel.historyContext?.sourceKey ?? "-")", error) }
            return nil
        }
    }

    /// The local HLS adapter, or repackager, of a stream that won't play after all.
    fileprivate static func stopAdapter(_ prepared: Prepared) {
        Remux.stop(prepared.url)
        if let adapter = prepared.adapter { Task { await adapter.stop() } }
    }
}

extension PlaybackSession {
    /// Near the end of an episode, resolves the next one and queues it behind this one, where it loads
    /// while this one finishes; the queue then plays it straight on. When it can't be queued (no next
    /// episode, a plugin-proxied stream or an original that won't play, a failure), the episode ends and
    /// switches as before.
    fileprivate func queueUpcomingIfDue(_ item: AVPlayerItem) {
        if upcoming != nil, looping || !playsOn() { return discardUpcoming() }
        guard !upcomingAttempted, !looping, !isLive, playsOn(), let upcomingEpisode, item.status == .readyToPlay,
              pendingResume == nil, !restoringPosition,
              // R74: a panel title's next episode is not preloaded behind
              // this one — that is a second connection on a one-connection
              // account, and the provider can stop the playing title for it.
              playing.map({ IPTVVODPlayback.queuesUpcoming(panelVOD: isPanelVOD($0)) }) ?? true
        else { return }
        let length = item.duration.seconds, time = item.currentTime().seconds
        guard length.isFinite, length > 0, time.isFinite else { return }
        let end = skipSettings.enabled && skipSettings.outroLength > 0 ? length - skipSettings.outroLength : length
        guard end - time <= Self.upcomingLead else { return }
        upcomingAttempted = true
        let activeGeneration = generation
        upcomingTask = Task { [weak self] in
            guard let next = await upcomingEpisode(), let self, self.generation == activeGeneration, !Task.isCancelled else { return }
            let prepared: Prepared
            do { prepared = try await self.prepare(next) }
            catch {
                Diagnostics.shared.record(.warning, "player", "upcoming not prepared \(Self.describe(error))")
                return
            }
            guard self.generation == activeGeneration, !Task.isCancelled, !self.looping, self.playsOn(),
                  !prepared.matroska, !prepared.pluginProxy, self.player.currentItem === item else {
                return Self.release(next, prepared)
            }
            let queued = self.makeItem(next, url: prepared.url)
            guard self.player.canInsert(queued, after: item) else { return Self.release(next, prepared) }
            self.player.insert(queued, after: item)
            self.player.actionAtItemEnd = SleepTimer.shared.endsWithItem ? .pause : .advance
            self.upcoming = Upcoming(channel: next, item: queued, prepared: prepared)
            Diagnostics.shared.record(.info, "player", "upcoming queued name=\(next.name) left=\(Int(length - item.currentTime().seconds))s")
            // The next episode starts past its intro when that is skipped, rather than jumping there once it plays.
            let intro = next.skipScope.map { EpisodeSkipSettings.load(scope: $0, defaults: self.skipDefaults) }
            self.upcomingObservation = queued.observe(\.status, options: [.initial, .new]) { [weak self] queued, _ in
                let status = queued.status, failure = queued.error
                Task { @MainActor [weak self] in
                    guard let self, self.upcoming?.item === queued else { return }
                    if status == .failed {
                        Diagnostics.shared.record(.warning, "player", "upcoming failed \(failure.map(Self.describe) ?? "-")")
                        self.discardUpcoming()
                    } else if status == .readyToPlay {
                        // Before it plays, so a file with ungrouped dubs starts with one of them.
                        UngroupedAudio.playOne(queued)
                        Task { [weak self] in await self?.restoreSubtitleChoice(queued, channel: next) }
                        if let intro, intro.enabled, intro.introEnd > 0,
                           intro.validationError(duration: queued.duration.seconds) == nil, queued.currentTime().seconds < intro.introEnd {
                            queued.seek(to: CMTime(seconds: intro.introEnd, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
                            self.upcomingSkippedIntro = true
                        }
                    }
                }
            }
        }
    }

    /// Takes the queued episode out again: auto-play went off, looping came on, or its stream failed.
    /// The episode then ends paused and switches the ordinary way.
    fileprivate func discardUpcoming() {
        upcomingTask?.cancel(); upcomingTask = nil
        upcomingObservation = nil; upcomingSkippedIntro = false
        player.actionAtItemEnd = .pause
        guard let upcoming else { return }
        self.upcoming = nil
        player.remove(upcoming.item)
        Self.release(upcoming.channel, upcoming.prepared)
    }

    /// Stops the streams a prepared episode opened.
    fileprivate static func release(_ channel: Channel, _ prepared: Prepared) {
        CENCStreams.stop(channel.url)
        CloudStreams.stop(prepared.url)
        stopAdapter(prepared)
    }

    /// The Sleep Timer ran out: the sound fades away and the video pauses.
    private func sleepTimerFired() {
        guard player.rate != 0 else { return }
        viewerPaused = true
        SleepTimer.fadeOut(player) { [weak self] in self?.player.pause() }
    }

    /// With End of Episode set, the player pauses at the end instead of moving on to the queued episode.
    private func followSleepTimer() {
        guard upcoming != nil else { return }
        player.actionAtItemEnd = SleepTimer.shared.endsWithItem ? .pause : .advance
    }

    /// Plays the queued next episode now (the Next Episode button); false when none is queued yet.
    func playUpcoming() -> Bool {
        guard let upcoming, upcoming.item.status != .failed, player.currentItem === item else { return false }
        skipsToUpcoming = true
        player.advanceToNextItem()
        player.play()
        return true
    }

    /// The queue moved on to the episode it held: that episode takes over the session, its item already
    /// playing, without the wait a new start would show.
    fileprivate func queueMoved() {
        guard let upcoming, player.currentItem === upcoming.item else { return }
        saveHistory(completed: !skipsToUpcoming, item: item)
        skipsToUpcoming = false
        let channel = upcoming.channel
        Diagnostics.shared.record(.info, "player", "advance name=\(channel.name) ready=\(upcoming.item.status == .readyToPlay)")
        // Let go of the finished episode's stream; the queued one's becomes the session's.
        if let url = playing?.url { CENCStreams.stop(url) }
        if let automatic { CloudStreams.stop(automatic); Remux.stop(automatic) }
        if let proxy { Task { await proxy.stop() } }
        proxy = upcoming.prepared.adapter
        detachItem(); observation = nil
        upcomingObservation = nil; upcomingTask = nil; self.upcoming = nil
        player.actionAtItemEnd = .pause
        generation = UUID()
        let activeGeneration = generation
        transfer = Transfer(); steps = []
        error = nil; switchNotice = nil; quality = nil
        // A queued next episode is a point video, never live.
        begin(channel, live: false)
        loading = upcoming.item.status != .readyToPlay
        playing = channel; automatic = upcoming.prepared.url
        showDriveCopyNoticeIfNeeded()
        externalSubtitles.begin(channel, playing: upcoming.prepared.url)
        loadPartExtras(channel, generation: activeGeneration)
        dolbyVisionFELActive = Remux.isComposingDolbyVisionFEL(upcoming.prepared.url)
        player.allowsExternalPlayback = !Remux.isRemuxed(upcoming.prepared.url) && !dolbyVisionFELActive
        qualities = DashStreams.qualities(for: upcoming.prepared.url)
        watch(upcoming.item, channel: channel, url: upcoming.prepared.url, generation: activeGeneration)
        if upcomingSkippedIntro { showIntroSkipped(from: 0) }
        upcomingSkippedIntro = false
        advanced = channel
        onAdvance?(channel)
    }
}

extension PlaybackSession {
    /// The player's wait, with download speed against what the video needs.
    var loadingProgress: LoadingProgress {
        let transfer = transfer
        // AVPlayer counts the first segment only once it finishes, so zero bytes means "not yet", not "stalled".
        let speed = transfer.received > 0 ? transfer.bytesPerSecond.map(Self.rate) : nil
        var progress = LoadingProgress(title: L10n.text(loading ? "Connecting…" : "Buffering…"))
        if loading || !showsPicture { progress.steps = steps }
        // R90: a spaced reconnect says one named line — not the
        // waiting detail, the connecting step and the reconnect step
        // stacked (R89's phone screenshot).
        if liveReconnectPending {
            progress.steps = Array(steps.suffix(1))
            return progress
        }
        if let switchNotice {
            progress.reason = switchNotice
            return progress
        }
        if let speed {
            progress.detail = transfer.required.map { L10n.text("%@ · needs %@", speed, Self.rate($0)) }
                ?? L10n.text("Downloading at %@", speed)
        } else if let host = transfer.host {
            progress.detail = L10n.text("Waiting for %@", host)
        }
        let server = transfer.host ?? L10n.text("The video server")
        if let status = transfer.httpStatus {
            progress.reason = L10n.text("%@ returned an error (%@). The link may have expired: go back and play the episode again, or choose another line.", server, "HTTP \(status)")
        } else if let failure = transfer.failure {
            progress.reason = L10n.text("Couldn't load video from %@ (%@). Check the connection, or choose another line.", server, failure)
        } else if transfer.received == 0 {
            progress.reason = L10n.text("%@ hasn't delivered the first part of the video yet. The server may be slow or down; try another line.", server)
        } else if let bytes = transfer.bytesPerSecond, let required = transfer.required, bytes < required {
            progress.reason = L10n.text("%@ sends %@, but this video needs about %@. Try another line, or wait without skipping.", server, Self.rate(bytes), Self.rate(required))
        } else {
            progress.reason = L10n.text("The player is filling its buffer before playback continues.")
        }
        return progress
    }
    /// A server's name for the wait's small print; this device's own proxies stand for the source's server.
    static func server(_ host: String?) -> String {
        guard let host, !host.isEmpty, !["127.0.0.1", "localhost"].contains(host) else { return L10n.text("the video server") }
        return host
    }
    private static func rate(_ bytesPerSecond: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false // "0 KB", not "Zero KB"
        // Int64(_:) traps on infinity, NaN and anything past Int64.max.
        let bytes = bytesPerSecond.isFinite ? Int64(min(max(0, bytesPerSecond), 1e15)) : 0
        return L10n.text("%@/s", formatter.string(fromByteCount: bytes))
    }
}

extension PlaybackSession {
    /// Whether the server refused the link (HTTP 401, 403, 404 or 410), which for a catalog episode usually means it expired.
    /// AVFoundation reports these as URL or Core Media errors more often than as a status in the error log.
    nonisolated static func refusedLink(_ error: Error?, log: AVPlayerItemErrorLog?) -> Bool {
        if [401, 403, 404, 410].contains(log?.events.last?.errorStatusCode ?? 0) { return true }
        var current = error as NSError?
        while let error = current {
            if error.domain == NSURLErrorDomain,
               [NSURLErrorNoPermissionsToReadFile, NSURLErrorFileDoesNotExist, NSURLErrorUserAuthenticationRequired].contains(error.code) { return true }
            // Core Media's codes for HTTP 403 and 404.
            if error.domain == "CoreMediaErrorDomain", [-12660, -12938].contains(error.code) { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// The server sent a different length than the byte range AVPlayer asked for (CoreMedia -12939,
    /// "byte range length mismatch"; an OSStatus on older systems).
    nonisolated static func ignoredRange(_ error: Error?) -> Bool {
        var current = error as NSError?
        while let error = current {
            if ["CoreMediaErrorDomain", NSOSStatusErrorDomain].contains(error.domain), error.code == -12939 { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// AVPlayer won't play the stream's content on this device (AVFoundation -11868, Core Media -17223).
    /// Core Media refusing every variant of a stream: -1002 when the variant names its HDR range, else -12927.
    nonisolated static func refusedVariant(_ error: Error?) -> Bool {
        var current = error as NSError?
        while let error = current {
            if error.domain == "CoreMediaErrorDomain", [-1002, -12927].contains(error.code) { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// AVPlayer can't decode what the stream carries: CoreMedia's 'fmt?' (1718449215), as for MP2 sound in MPEG-TS.
    nonisolated static func unsupportedFormat(_ error: Error?) -> Bool {
        var current = error as NSError?
        while let error = current {
            if error.domain == "CoreMediaErrorDomain", error.code == 1718449215 { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// AVPlayer could not open the file at all (AVFoundation -11828, "Cannot Open").
    nonisolated static func cannotOpen(_ error: Error?) -> Bool {
        var current = error as NSError?
        while let error = current {
            if error.domain == AVFoundationErrorDomain, error.code == -11828 { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    nonisolated static func refusedContent(_ error: Error?) -> Bool {
        var current = error as NSError?
        while let error = current {
            if error.domain == AVFoundationErrorDomain, error.code == -11868 { return true }
            if error.domain == "CoreMediaErrorDomain", error.code == -17223 { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// A failure to reach the server at all: offline, timed out, or the host could not be found.
    nonisolated static func networkFailure(_ error: Error?) -> Bool {
        var current = error as NSError?
        while let error = current {
            if error.domain == NSURLErrorDomain, [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotFindHost,
                                                   NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost].contains(error.code) { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

extension PlaybackSession {
    /// The waiting screen's words: the facts `loadingProgress` reports, said calmly. Past
    /// `PlaybackWait.detailsAfter` the small print joins them: how the download goes, and what the player did to get here.
    func wait(elapsed: TimeInterval, resume: Double?, linesHint: Bool) -> PlaybackWait {
        var wait = message(elapsed: elapsed, resume: resume, linesHint: linesHint)
        if elapsed >= PlaybackWait.detailsAfter {
            // R91: a refused ask says one line (the trouble step),
            // not the message, the waiting detail and the step
            // stacked — R90's screenshot showed all three.
            if LiveReconnect.isRefusedStatus(transfer.httpStatus) {
                if loading || !showsPicture { wait.steps = Array(steps.suffix(1)) }
            } else {
                wait.detail = downloadLine
                if loading || !showsPicture { wait.steps = steps }
            }
        }
        return wait
    }

    /// How the download goes: its speed (against what the video needs, once known) and how much has arrived;
    /// before the first bytes, the server it waits on.
    private var downloadLine: String? {
        guard transfer.received > 0 else { return transfer.host.map { L10n.text("Waiting for %@", Self.server($0)) } }
        let received = L10n.text("%@ received", ByteCountFormatter.string(fromByteCount: transfer.received, countStyle: .file))
        guard let bytes = transfer.bytesPerSecond else { return received }
        let speed = transfer.required.map { L10n.text("%@ · needs %@", Self.rate(bytes), Self.rate($0)) } ?? Self.rate(bytes)
        return speed + " · " + received
    }

    /// The one calm line, and a second one suggesting another line only once the wait has run long.
    private func message(elapsed: TimeInterval, resume: Double?, linesHint: Bool) -> PlaybackWait {
        if let switchNotice { return PlaybackWait(message: Self.preparing(resume), caption: switchNotice) }
        // A drive's transcoded copy says so while it loads (on Apple TV this caption is the start notice);
        // the original plays without a word.
        if playsDriveCopy { return PlaybackWait(message: Self.preparing(resume), caption: Self.driveCopyNoticeText) }
        // A saved download waits only on this device (making its MP4, say): no server, line or connection to blame.
        if savedDownload { return PlaybackWait(message: loading ? Self.preparing(resume) : L10n.text("Buffering…")) }
        // AVFoundation retries a failed request by itself; give it a moment before saying so.
        if elapsed >= 4, transfer.httpStatus != nil || transfer.failure != nil {
            return PlaybackWait(message: L10n.text("This line isn't answering right now."), suggestsLines: linesHint)
        }
        if elapsed >= LoadingCard.patience {
            if transfer.received == 0 {
                return PlaybackWait(message: L10n.text("The server hasn't answered yet. Still trying…"), suggestsLines: linesHint)
            }
            if let bytes = transfer.bytesPerSecond, let required = transfer.required, bytes < required {
                return PlaybackWait(message: L10n.text("The connection is a little slow. Still loading…"), suggestsLines: linesHint)
            }
        }
        return PlaybackWait(message: loading ? Self.preparing(resume) : L10n.text("Buffering…"))
    }

    /// "Getting it ready", with the place playback picks up from when there is one.
    static func preparing(_ resume: Double?) -> String {
        guard let resume, resume.isFinite, resume >= 5 else { return L10n.text("Getting it ready") }
        let pattern: Duration.TimeFormatStyle.Pattern = resume >= 3600 ? .hourMinuteSecond : .minuteSecond
        return L10n.text("Getting it ready · from %@", Duration.seconds(Int(resume)).formatted(.time(pattern: pattern)))
    }
}

#if os(macOS)
/// Our own hold on the Mac's display while a video plays. AVPlayer's `preventsDisplaySleepDuringVideoPlayback`
/// leaves it to Core Media, which holds the display only while it counts the picture as on screen, so a Mac
/// could still dim, start the screen saver and lock mid-film (#565). IINA and VLC hold one of their own too.
final class DisplayAwake {
    private var assertion: IOPMAssertionID?

    func hold(_ on: Bool) {
        if on, assertion == nil {
            var id = IOPMAssertionID(0)
            let made = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                   IOPMAssertionLevel(kIOPMAssertionLevelOn), "Yingxia is playing a video" as CFString, &id)
            if made == kIOReturnSuccess { assertion = id }
        } else if !on, let id = assertion {
            IOPMAssertionRelease(id)
            assertion = nil
        }
    }

    deinit { if let assertion { IOPMAssertionRelease(assertion) } }
}
#endif

#if os(tvOS)
/// With Match Dynamic Range on, an Apple TV kept in SDR switches to HDR for an HDR video. AVKit asks for the switch
/// once the item has loaded, but AVPlayer refuses the HDR variant of a repackaged HLS stream (-11868/-17223) while the
/// display is still in SDR, before it loads. So the player asks for the switch itself first, and waits for it.
@MainActor enum HDRDisplay {
    /// The picture the display was last asked to show, until the player stops.
    private(set) static var requested: Remux.HDRPicture?

    private static var manager: AVDisplayManager? {
        UIApplication.shared.connectedScenes.compactMap { scene -> UIWindow? in
            guard let scene = scene as? UIWindowScene else { return nil }
            return scene.keyWindow ?? scene.windows.first
        }.first?.avDisplayManager
    }

    /// Settings › Video and Audio › Match Content › Match Dynamic Range.
    static var matching: Bool { manager?.isDisplayCriteriaMatchingEnabled ?? false }

    /// Only with Match Dynamic Range on: otherwise tvOS keeps the mode, and waiting for a switch only costs a second.
    static func needsSwitch(to picture: Remux.HDRPicture) -> Bool { matching && requested != picture }

    /// Asks for `picture`'s dynamic range (and frame rate, with Match Frame Rate on) and returns once the TV has
    /// switched, or when it doesn't begin to (already in that mode).
    static func switchTo(_ picture: Remux.HDRPicture) async {
        guard let manager, manager.isDisplayCriteriaMatchingEnabled, let format = format(picture) else { return }
        requested = picture
        manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: Float(picture.frameRate), formatDescription: format)
        let start = Date()
        var began = false
        while Date().timeIntervalSince(start) < 10 {
            if manager.isDisplayModeSwitchInProgress { began = true }
            else if began || Date().timeIntervalSince(start) > 1 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        Diagnostics.shared.record(.info, "player", "display hdr matching=\(manager.isDisplayCriteriaMatchingEnabled) transfer=\(picture.transfer) dv=\(picture.dolbyVision) rate=\(picture.frameRate) switched=\(began) ms=\(Int(Date().timeIntervalSince(start) * 1000))")
    }

    /// The converted-to-HDR picture's display mode, asked while SDR to HDR draws (T270c): rate and size, since
    /// AVDisplayCriteria has no equality. The rate is the video's own, so only the dynamic range changes.
    private static var converted: (rate: Double, width: Int, height: Int)?

    /// SDR to HDR conversion started or its picture changed: the TV goes to the converted frames' HLG mode.
    static func switchToConverted(rate: Double, format: CMFormatDescription) {
        guard let manager, manager.isDisplayCriteriaMatchingEnabled else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        if let current = converted, current.rate == rate, current.width == Int(dimensions.width), current.height == Int(dimensions.height) { return }
        converted = (rate, Int(dimensions.width), Int(dimensions.height))
        manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: Float(rate), formatDescription: format)
        Diagnostics.shared.record(.info, "player", "display sdr-to-hdr criteria rate=\(rate) size=\(dimensions.width)x\(dimensions.height)")
    }

    /// Match the TV's refresh rate to the video's own (23.976 film on a 60 Hz mode judders —
    /// the trembling picture). AVKit only asks for HDR titles here; SDR ones never switched.
    /// Only with Match Content on, and never over an HDR request.
    static func matchFrameRate(_ item: AVPlayerItem) {
        guard matching, requested == nil, converted == nil else { return }
        Task { @MainActor in
            guard let track = try? await item.asset.loadTracks(withMediaType: .video).first,
                  let rate = try? await track.load(.nominalFrameRate), rate >= 20, rate <= 60,
                  let format = try? await track.load(.formatDescriptions).first,
                  requested == nil, converted == nil, let manager else { return }
            manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: rate, formatDescription: format)
            Diagnostics.shared.record(.info, "player", "display frame-rate match rate=\(rate)")
        }
    }

    /// SDR to HDR conversion stopped: back to the mode chosen in Settings, unless a native HDR request stands.
    static func resetConverted() {
        guard converted != nil else { return }
        converted = nil
        if requested == nil { manager?.preferredDisplayCriteria = nil }
    }

    /// Back to the mode chosen in Settings.
    static func reset() {
        guard requested != nil || converted != nil || manager?.preferredDisplayCriteria != nil else { return }
        requested = nil
        converted = nil
        manager?.preferredDisplayCriteria = nil
    }

    private static func format(_ picture: Remux.HDRPicture) -> CMFormatDescription? {
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: picture.transfer == 18
                ? kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG : kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
        ]
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                       codecType: picture.dolbyVision ? kCMVideoCodecType_DolbyVisionHEVC : kCMVideoCodecType_HEVC,
                                       width: Int32(max(picture.width, 1)), height: Int32(max(picture.height, 1)),
                                       extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        return format
    }
}
#endif


/// What was found out about a stream's picture in MPEG-TS HLS, by address: true when it carries HEVC (opens repackaged),
/// false when it plays as it is. Nothing kept for an address not looked at.
enum HEVCTransportMemory {
    private static let key = "hevcTransportVerdicts"
    private static var all: [String: Bool] { UserDefaults.standard.dictionary(forKey: key) as? [String: Bool] ?? [:] }
    static func verdict(_ url: URL) -> Bool? { all[url.absoluteString] }
    static func remember(_ url: URL, hevc: Bool) {
        var list = all
        list[url.absoluteString] = hevc
        if list.count > 300 { list = Dictionary(uniqueKeysWithValues: list.suffix(200).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(list, forKey: key)
    }
}

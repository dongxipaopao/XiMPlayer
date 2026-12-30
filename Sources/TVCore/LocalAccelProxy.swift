import Foundation

/// A spider's own loopback accelerator: the Quark guest script, for one, hands over
/// `http://127.0.0.1:<port>/s/<session>` and already downloads the file behind it on dozens of
/// threads of its own. Reading that address the way a drive CDN is read — six chunk connections
/// bursting to the device's ceiling, read-ahead competing with the bytes the first frame waits
/// for — starves the start it was meant to speed up, and the tightened stall watches then kill
/// a start that was only slow. So an address like that is read on at most `parallel` connections
/// and keeps the untightened watches (20 s for a picture, 25 s for bytes), whatever other lines
/// or sources could play the episode. Remote addresses — a Quark or UC CDN link included — are
/// never this, and keep every tightened watch and thread count they had.
public enum LocalAccelProxy {
    /// Connections this app reads a loopback accelerator on. Its own threads do the downloading;
    /// more range requests here only make it start that work again per request. Two still lets
    /// the index and the start of the file arrive together. A stream held to this many never
    /// bursts or grows past it (`CloudByteStream`).
    public static let parallel = 2

    /// Whether `url` is a loopback accelerator's address: `/s/<session>` (whatever the session
    /// is named, extension or not), or any other extensionless loopback path, which is how the
    /// other spiders' proxies name a file too. A named file or playlist on loopback is left
    /// alone, as are this app's own loopback servers (the repackager's, a saved download's):
    /// those are not accelerators, and their watches stay as they were.
    public static func isProxy(_ url: URL) -> Bool {
        guard url.scheme == "http",
              ["127.0.0.1", "localhost", "::1", "[::1]", "0.0.0.0"].contains(url.host()?.lowercased() ?? ""),
              !Remux.isRemuxed(url), !LocalMediaServer.shared.serves(url) else { return false }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard !parts.isEmpty else { return false }
        if parts.first == "s", parts.count > 1 { return true }
        return url.pathExtension.isEmpty
    }

    /// Whether any of `urls` is a loopback accelerator's address: the episode's own address
    /// still names the proxy after the file behind it was repackaged or put through the cloud
    /// stream, whose addresses no longer do.
    public static func isProxy(anyOf urls: URL?...) -> Bool {
        urls.compactMap { $0 }.contains { isProxy($0) }
    }

    /// The connections to read `url` on: at most `parallel` through a loopback accelerator,
    /// `requested` anywhere else.
    public static func cappedParallel(_ requested: Int, for url: URL) -> Int {
        isProxy(url) ? min(max(1, requested), parallel) : requested
    }

    /// How long a start may stay silent before another line or source is tried, or the error
    /// shows: a loopback accelerator gets the full wait even with lines to fall back on — its
    /// first bytes wait on its own threads spinning up, not on a dead host.
    public static func startWait(hasMultipleLines: Bool, localProxy: Bool) -> TimeInterval {
        localProxy || !hasMultipleLines ? 25 : 10
    }

    /// The first check inside `startWait`: a source that has sent nothing by now gives way,
    /// unless it is a loopback accelerator, which is only checked at the full wait.
    public static func startSilentCheck(hasMultipleLines: Bool, localProxy: Bool) -> TimeInterval {
        localProxy ? startWait(hasMultipleLines: hasMultipleLines, localProxy: true)
            : min(startWait(hasMultipleLines: hasMultipleLines, localProxy: false), tightSilentLimit)
    }

    /// The tightened no-bytes watch, for a stream with another line or source to fall back on.
    public static let tightSilentLimit: TimeInterval = 12

    /// How long playback may wait with next to no bytes arriving (`SilentStall`): the tightened
    /// 12 s only where falling back is possible and no loopback accelerator is in the way.
    public static func silentLimit(hasFallback: Bool, localProxy: Bool) -> TimeInterval {
        hasFallback && !localProxy ? tightSilentLimit : SilentStall.limit
    }

    /// How long buffering without a picture may go on (`PictureWaitBudget`, quarter-second
    /// ticks): the tightened 12 s under the same conditions as `silentLimit`, else 20 s.
    public static func pictureStallTicks(hasFallback: Bool, localProxy: Bool) -> Int {
        hasFallback && !localProxy ? 48 : PictureWaitBudget.stallTicks
    }

    /// How long playback may sit at one position (`ProgressStall`): tightened to 15 s where
    /// falling back is possible, the viewer's chosen wait through a loopback accelerator.
    public static func progressLimit(chosen: TimeInterval, hasFallback: Bool, localProxy: Bool) -> TimeInterval {
        hasFallback && !localProxy ? min(chosen, 15) : chosen
    }
}

/// How a live-list channel (Xtream/Stalker/M3U) opens, R70. A panel account
/// often allows one connection: every extra open of the same stream before
/// AVPlayer's own — the ad-skip playlist fetch (its rule only ever applies
/// to a finished VOD playlist), the HEVC look-ahead downloading the playlist
/// and its first segments — spends that connection, and the real open is
/// refused or starved, so most channels fail and one plays now and then,
/// while a player that opens the stream once plays them all. So a live
/// channel opens exactly once, directly; the no-picture repackager still
/// catches HEVC-in-TS and MP2 sound after the direct open, and a channel
/// already known to carry HEVC still opens repackaged at once (that fetch
/// is the playback, not a look-ahead). A slow 4K start also keeps the full
/// waits: silence still gives way to the next line at ten seconds, but a
/// line that is sending bytes is not killed at ten, and no 20-second
/// forward buffer is asked of a live edge.
public enum LivePlayback {
    /// Whether the channel's own name/group says 4K/HEVC (R76): such a
    /// live channel is HEVC in MPEG-TS in practice, which AVPlayer plays
    /// as sound alone, so it opens repackaged first instead of playing
    /// sound for seconds and then restarting. The repackaged open is the
    /// playback itself, not a look-ahead on top of a direct open, so a
    /// one-connection panel account still opens the stream once; a
    /// channel that turns out not to carry HEVC is remembered and opens
    /// directly from then on.
    public static func nameHintsHEVC(_ name: String, group: String) -> Bool {
        let text = (name + " " + group).lowercased()
        return ["4k", "uhd", "2160", "3840", "hevc", "h265", "h.265"].contains { text.contains($0) }
    }

    /// Whether the HEVC look-ahead runs before play: never for a live
    /// channel not already known to carry HEVC, unless its name says
    /// 4K/HEVC and nothing is known yet (R76, `nameHintsHEVC`).
    public static func preprobesHEVC(live: Bool, verdict: Bool?, nameHintsHEVC: Bool = false,
                                     panel: Bool = false) -> Bool {
        // R90: a panel channel never preprobes on its name alone. The
        // look-ahead fetches the playlist and up to four segments at
        // once; on a one-connection account (alb4k, F1 UHD FEED FHD,
        // 2026-12-28) that burst is refused, the refusal is not a
        // verdict so nothing is remembered, and the direct open right
        // behind it — and every spaced reconnect after it — repeats
        // the burst and is refused in turn: black screen, "connection
        // dropped, reconnecting", for good. A channel already known
        // to carry HEVC still opens repackaged (that fetch is the
        // playback); an unknown one opens directly and the
        // no-picture repackager still catches HEVC-in-TS after it.
        if panel { return verdict == true }
        return live ? verdict == true || (verdict == nil && nameHintsHEVC) : verdict != false
    }

    /// R76: a live channel starts as soon as it can instead of waiting
    /// to build a stall-proof buffer first — channel changes and the
    /// first picture were slow while AVPlayer held the start back.
    /// On-demand playback keeps the system's stall-minimising wait.
    public static func waitsToMinimizeStalling(live: Bool) -> Bool { !live }

    /// Whether the ad-skip playlist fetch runs: its rule needs a finished
    /// playlist, so never for a live channel.
    public static func routesAds(live: Bool) -> Bool { !live }

    /// How long a live start may take while bytes are arriving, before the
    /// next line is tried: the full wait, lines to fall back on or not.
    public static func startWait(live: Bool, hasMultipleLines: Bool, localProxy: Bool) -> TimeInterval {
        live && !localProxy ? 25
            : LocalAccelProxy.startWait(hasMultipleLines: hasMultipleLines, localProxy: localProxy)
    }

    /// The silence check inside `startWait`: a live line that has sent
    /// nothing by now gives way, as before; one that is sending keeps the
    /// rest of the full wait.
    public static func startSilentCheck(live: Bool, hasMultipleLines: Bool, localProxy: Bool) -> TimeInterval {
        // R83: twenty silent seconds before a live line gives way
        // (was 10/12): a slow panel's first segment — a big 4K one
        // especially — had not landed by then, the byte count still
        // read zero, and the channel was skipped before it loaded,
        // while other players that wait play it.
        live && !localProxy ? 20
            : LocalAccelProxy.startSilentCheck(hasMultipleLines: hasMultipleLines, localProxy: localProxy)
    }

    /// Buffering without a picture: a live channel keeps the full 20 s
    /// (80 quarter-second ticks), not the tightened 12 s a fallback allows.
    public static func pictureStallTicks(live: Bool, hasFallback: Bool, localProxy: Bool) -> Int {
        live && !localProxy ? PictureWaitBudget.stallTicks
            : LocalAccelProxy.pictureStallTicks(hasFallback: hasFallback, localProxy: localProxy)
    }

    /// The forward buffer asked of the item at the start: six seconds
    /// live or on-demand (R76 live; R100 on-demand — asking twenty
    /// seconds before the first frame, with the stall-minimising
    /// wait on, held every on-demand start behind building that
    /// buffer: 点播起播慢, 2026-12-30). An on-demand item's buffer
    /// is raised to twenty once its clock really moves
    /// (`watchFirstFrameMoving`), so stall protection is unchanged
    /// once it is actually playing.
    public static func forwardBufferDuration(live: Bool, localProxy: Bool) -> TimeInterval? {
        localProxy ? nil : 6
    }
}

/// R78: a start that is still receiving bytes is not cut for taking
/// long (user: 有速度，加载慢，就直接给断了？). The start wait extends
/// in rounds while the received count keeps growing between checks;
/// a line that sent nothing, or stopped sending, gives way as before.
/// Bounded, so a negligible trickle cannot hold a channel forever.
public struct StartProgress {
    public private(set) var lastReceived: Int64
    public private(set) var extensions = 0
    public static let maxExtensions = 8
    public init(received: Int64) { lastReceived = received }
    public mutating func shouldExtend(received: Int64) -> Bool {
        guard received > lastReceived, extensions < Self.maxExtensions else { return false }
        lastReceived = received
        extensions += 1
        return true
    }
}

/// R74: an Xtream/Stalker movie or episode (点播) opens like a live channel
/// does since R70 — once, on the account's one connection. It used to open
/// several times over: an .m3u8 movie was fetched by the ad-skip route,
/// fetched again with its first segment by the HEVC look-ahead, then opened
/// by AVPlayer; an .mkv/.avi/.ts movie was repackaged from a byte stream
/// reading six range connections at once; and the next episode was queued
/// (and so preloaded) while this one still played. A panel account that
/// allows one connection refuses or starves every open past the first, so
/// some titles played and others sat at "the server didn't answer" —
/// apl-tv opens a movie once, reads no second copy of the file while it
/// plays on a one-screen account, and only asks again after a refusal.
/// A slow panel also keeps the full start wait: twelve silent seconds is
/// a panel still preparing the file, not a dead host, when there is no
/// other line to give way to.
public enum IPTVVODPlayback {
    /// Whether this is a panel/portal title: its catalog source is the
    /// Xtream/Stalker one (`iptv-…`, IPTVSource.subscription), or its
    /// address is the panel's own movie/series file
    /// (`/movie/<user>/<pass>/<id>.<ext>`, `/series/…`).
    public static func isPanelVOD(sourceKey: String?, url: URL) -> Bool {
        if sourceKey?.hasPrefix("iptv-") == true { return true }
        let parts = url.pathComponents.filter { $0 != "/" }
        for (index, part) in parts.enumerated() where part == "movie" || part == "series" {
            if parts.count - index >= 4 { return true }
        }
        return false
    }

    /// Whether this address is a panel's live line
    /// (`/live/<user>/<pass>/<id>.m3u8`, the same shape `isPanelVOD`
    /// reads for `/movie/` and `/series/`).
    public static func isPanelLive(url: URL) -> Bool {
        let parts = url.pathComponents.filter { $0 != "/" }
        for (index, part) in parts.enumerated() where part == "live" {
            if parts.count - index >= 4 { return true }
        }
        return false
    }

    /// R75: whether a panel line refused before it ever played is asked
    /// again as it stands, instead of giving way at once. Panels like
    /// spacextv.live (tested 2026-12-27) answer a share of stream asks
    /// with an HTTP 403 "Account sharing detected" page and the same ask
    /// seconds later with the stream; walking straight to the next line
    /// (the same account, the same panel) burned every line in one burst
    /// and the channel/title failed while other players, which ask
    /// again, played it. Twice, spaced, and only before the line ever
    /// became ready — a refusal mid-play keeps its existing routes.
    public static func refusedRetry(panel: Bool, httpStatus: Int?, ready: Bool, retries: Int,
                                    untriedAlternate: Bool = false) -> Bool {
        // R88: a refusal with an untried fallback ask waiting (the same
        // address under another name) goes there at once, as apl-tv's
        // tryNames does — retrying the refused ask twice first held a
        // black screen while the ask that would play waited. The
        // spaced same-ask retry remains for the last ask, where an
        // intermittent 403 sharing page is answered seconds later.
        panel && httpStatus == 403 && !ready && retries < 2 && !untriedAlternate
    }

    /// No HEVC look-ahead for a panel title not already known to carry
    /// HEVC (as live); a known one still opens repackaged at once, and
    /// the no-picture repackager still catches the rest after the open.
    public static func preprobesHEVC(panelVOD: Bool, verdict: Bool?) -> Bool {
        panelVOD ? verdict == true : LivePlayback.preprobesHEVC(live: false, verdict: verdict)
    }

    /// The ad-skip fetch is another open of the same playlist: never for
    /// a panel title (its playlists carry no spliced ads to cut).
    public static func routesAds(panelVOD: Bool) -> Bool { !panelVOD }

    /// The full 25 s start wait, lines to fall back on or not.
    public static func startWait(panelVOD: Bool, hasMultipleLines: Bool, localProxy: Bool) -> TimeInterval {
        panelVOD && !localProxy ? 25
            : LivePlayback.startWait(live: false, hasMultipleLines: hasMultipleLines, localProxy: localProxy)
    }

    /// Silence gives way at twelve seconds only when another line can
    /// play the title; a single panel line keeps the whole wait.
    public static func startSilentCheck(panelVOD: Bool, hasMultipleLines: Bool, localProxy: Bool) -> TimeInterval {
        panelVOD && !localProxy ? 20
            : LivePlayback.startSilentCheck(live: false, hasMultipleLines: hasMultipleLines, localProxy: localProxy)
    }

    /// A repackaged panel file is read on one connection, chunk after
    /// chunk, never six at once.
    public static func remuxParallel(panelVOD: Bool, requested: Int, url: URL) -> Int {
        panelVOD ? 1 : LocalAccelProxy.cappedParallel(requested, for: url)
    }

    /// R78: a panel title starts like a live channel (起播速度): no
    /// stall-minimising wait and a short forward buffer until the
    /// picture shows, then the on-demand buffer is restored for
    /// stall protection (`revealPicture`). Waiting to hold 20 s
    /// ahead held the first picture back on a slow panel.
    public static func waitsToMinimizeStalling(panelVOD: Bool) -> Bool { true }
    public static func startForwardBuffer(panelVOD: Bool) -> TimeInterval? {
        // R100: a panel title starts on six seconds, raised to twenty
        // once its clock really moves (`watchFirstFrameMoving`).
        // R88 kept the system's buffer (twenty seconds asked before
        // the first frame) after R78's no-wait + 3 s black stall;
        // the wait stays (R78's fault was dropping it), only the
        // buffer asked up front shrinks, so a slow panel shows its
        // first picture sooner instead of building twenty seconds
        // behind the loading card (直播点播起播慢, 2026-12-30).
        panelVOD ? 6 : nil
    }

    /// The next episode is not queued behind a panel title: queueing
    /// preloads it on a second connection while this one still plays.
    /// It opens when this one ends, as a channel change does.
    public static func queuesUpcoming(panelVOD: Bool) -> Bool { !panelVOD }
}

/// R89: a live channel that fails is opened again, spaced, before it is
/// given up on — never skipped in seconds, and never left loading for
/// good. R88 on the phone (alb4k panel, 2026-12-28) either skipped a
/// channel every ~3 s or sat on the loading card: an instant failure
/// (the panel refusing the ask, HTTP 401/403 — a one-connection account
/// still counting the stream just closed) bypassed every wait the start
/// had. The 20 s loading timeout only watched silence, the picture
/// budget only ran after `readyToPlay`, the spaced 403 re-ask needed a
/// status the one-second sampler had not filled in yet (and never
/// covered 401), and the repackager was sent to fetch the same refused
/// address while the failed item still held the connection. Both asks
/// (VLC name, native name) burned in about a second, the error showed,
/// and the list stepped to the next channel 0.7 s later — whose ask the
/// panel then refused the same way, because the burst itself kept the
/// account's one connection counted. A channel that instead trickled
/// bytes without a picture could hold the loading card for minutes
/// (the receiving budget counted sampler updates, not time).
///
/// The shape is alp-tv's (player.js `reconnect`/`watchdog`/`watchStall`,
/// principle only): the same address opened again after growing waits,
/// longer waits when the provider refused the connection, a start
/// watchdog, and a stall watch while it plays. Here the waits are
/// bounded by the viewer's own loading timeout for the source (20 s by
/// default): a channel that has not pictured by then, reconnects
/// included, is judged — the named error, then the list's next channel
/// as before. A channel that pictured and then dropped or froze
/// reconnects the same line up to five times whatever its age; a minute
/// of good playback earns the count back.
public enum LiveReconnect {
    /// Waits before reopening after an ordinary failure, growing.
    public static let delays: [TimeInterval] = [2, 4, 6, 8, 10]
    /// Waits after the provider refused the connection (the account's
    /// one connection still counted, a sharing page): longer, so the
    /// panel has let go before the same address is asked again.
    public static let busyDelays: [TimeInterval] = [3, 6, 10, 15, 20]
    /// HTTP statuses that read as the provider refusing this ask for
    /// now, not as the channel being gone: 401/403 (name or sharing),
    /// 429/458/503/509 (too many connections, in panels' dialects).
    public static func isRefusedStatus(_ status: Int?) -> Bool {
        [401, 403, 429, 458, 503, 509].contains(status ?? 0)
    }
    /// The wait before reconnect number `attempt + 1` of this channel,
    /// or nil when it is judged instead. `elapsed` is since the channel
    /// first opened, `timeout` the source's loading timeout, `played`
    /// whether a picture had shown (a drop mid-watch is not bounded by
    /// the start timeout). One wait may carry the reopen past the
    /// timeout — cutting it short asks again while the panel still
    /// counts the connection — but no new reconnect is scheduled once
    /// the timeout has run out.
    public static func delay(attempt: Int, refused: Bool, elapsed: TimeInterval,
                             timeout: TimeInterval, played: Bool) -> TimeInterval? {
        let list = refused ? busyDelays : delays
        guard attempt >= 0, attempt < list.count else { return nil }
        guard played || elapsed < max(timeout, 1) else { return nil }
        return list[attempt]
    }
    /// The pause before the live list steps to the next channel after
    /// `failures` channels in a row could not play: the first keeps the
    /// old short pause, a run of them slows down instead of burning
    /// through the list (each burst keeps a one-connection account
    /// refused). The run still stops at the list's existing cap.
    public static func skipDelay(failures: Int) -> TimeInterval {
        switch failures {
        case ..<2: 0.7
        case 2: 2
        case 3: 4
        case 4: 6
        default: 8
        }
    }
    /// How long a pictured live channel may sit at one position (no
    /// frame drawn, clock frozen) before the same line is reopened:
    /// alp-tv's ten seconds for live. Nothing watched a pictured live
    /// channel before — a stall after the start buffered for good.
    public static let stallSeconds: TimeInterval = 10

    /// R90: whether a pictured channel frozen for `frozenSeconds` is
    /// dead, not merely buffering. R89 reopened on the frozen clock
    /// alone, so a UHD start still receiving its first segments —
    /// clock frozen, bytes flowing — was torn down at ten seconds and
    /// reconnected from nothing, for ever. Bytes arriving means the
    /// panel is feeding it: wait. No new bytes, or the panel refusing
    /// the segment (401/403…), is the dead stream R89 meant to catch.
    public static func stallIsDead(frozenSeconds: TimeInterval, receivedAtFreeze: Int64,
                                   receivedNow: Int64, httpStatus: Int?,
                                   presentationFrozenAfterNudge: Bool = false) -> Bool {
        guard frozenSeconds >= stallSeconds else { return false }
        // R97: a panel live picture whose clock stayed frozen through
        // the automatic pause/play nudge (the viewer's manual one,
        // done by the player) is a stuck presentation, not buffering:
        // bytes arriving behind a frame that never moves for ten
        // seconds do not revive it, so the same line is reopened
        // spaced instead of holding the frozen first frame for good
        // (起播第一帧卡住，手动暂停再播放才正常, 2026-12-29). Without
        // a nudge having been tried, bytes arriving still mean wait
        // (R90), and panel VOD never sets this.
        if presentationFrozenAfterNudge { return true }
        return receivedNow <= receivedAtFreeze || isRefusedStatus(httpStatus)
    }
}

/// R90: an Xtream/Stalker panel playlist plays through the loopback
/// HLS adapter, so every upstream ask — master playlist, variant,
/// segment, key, on whatever host the playlist names — carries the
/// same headers (VLC's name for Xtream, the MAG name for Stalker).
/// Directly, AVPlayer's asset options are best-effort: the playlist
/// goes out under VLC's name and a redirected segment under
/// AVPlayer's own (the asset code says as much), and a panel that
/// binds its one connection to the name that opened it refuses the
/// segment — playlist answered, no picture, first frame frozen at
/// speed 0, reconnect loop (alb4k on the phone, R87-R89, while
/// players that ask under one name throughout play it). The Mac has
/// always played HLS this way (`HLSProxy`); iOS/tvOS now do for
/// panel playlists only. Ordinary m3u/py/cat/TG/drive lines, panel
/// movie files and Stalker links as the portal spelled them are
/// untouched: one channel, one .m3u8 address, as R88 settled.
public enum PanelHLS {
    /// Whether this open goes through the loopback adapter: a panel
    /// live line (`/live/<user>/<pass>/<id>.m3u8`), a panel movie or
    /// episode playlist, or a Stalker link the portal answered with
    /// an .m3u8 (its MAG headers name it) — never an ordinary source.
    public static func usesUnifiedHeaders(url: URL, headers: [String: String],
                                          panelVOD: Bool) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.pathExtension.lowercased() == "m3u8",
              !["127.0.0.1", "localhost", "::1"].contains(url.host()?.lowercased() ?? "")
        else { return false }
        if IPTVVODPlayback.isPanelLive(url: url) || panelVOD { return true }
        return headers.contains { $0.key.lowercased() == "x-user-agent"
            && $0.value.contains("MAG") }
    }

    /// R90 third symptom (点播播几秒断流): a panel movie/episode file
    /// AVPlayer can open as it stands (mp4/mov/m4v) also goes through
    /// the adapter, serially, so its range asks carry the playlist's
    /// name and never run beside each other — directly, AVPlayer's
    /// parallel range connections are several opens of the account's
    /// one connection, and the panel stops feeding the title seconds
    /// in. Files that need repackaging (mkv/avi/ts…) keep that route,
    /// already single-connection; ordinary sources are untouched.
    public static func usesUnifiedFileHeaders(url: URL, panelVOD: Bool) -> Bool {
        panelVOD && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased())
            && !["127.0.0.1", "localhost", "::1"].contains(url.host()?.lowercased() ?? "")
    }

    /// R92 点播源播放重构: one decision for every panel open, in
    /// one place and tested, instead of the conditions accreting
    /// across `prepare`. A panel playlist and a panel file AVPlayer
    /// opens as it stands go through the loopback adapter (one
    /// name, one upstream ask at a time, bytes streamed through —
    /// never whole-fetched: R90/R91 downloaded a whole segment and
    /// a whole movie range before AVPlayer saw a byte, so titles
    /// that played stopped picturing at all, 2026-12-28 log
    /// received=530 playlist-only / mp4 stuck at 65538). A file
    /// that needs repackaging keeps the repackager; everything
    /// else is direct and untouched.
    public enum Route: Equatable, Sendable {
        case adapterPlaylist, adapterFile, direct
    }
    public static func route(url: URL, headers: [String: String],
                             panelVOD: Bool) -> Route {
        if usesUnifiedHeaders(url: url, headers: headers, panelVOD: panelVOD) {
            return .adapterPlaylist
        }
        if usesUnifiedFileHeaders(url: url, panelVOD: panelVOD) {
            return .adapterFile
        }
        return .direct
    }
    /// Whether an upstream answer is buffered whole (a playlist,
    /// rewritten) or streamed through as it arrives (a segment, a
    /// movie range): buffering a segment or a range whole is what
    /// starved the picture in R90/R91.
    public static func buffersWhole(url: URL) -> Bool {
        url.pathExtension.lowercased() == "m3u8"
    }

    /// R91: the names a panel lets in (apl-tv core.js `PLAYER_UAS`,
    /// player.js `tryNames`). R90 asked under VLC's name, then the
    /// native name, and alb4k answered both with HTTP 401 on the
    /// phone (2026-12-28 screenshot) while other players played the
    /// same channel: some panels refuse VLC and the native name and
    /// let IPTV Smarters or okhttp in — apl-tv's iPhone report was
    /// the same shape (lists and guide came, every video 401).
    /// The asks are the same one .m3u8 address under another name,
    /// spaced, never a burst, and the name that works is remembered
    /// for that host so the next channel asks that way at once.
    public static let playerNames = ["VLC/3.0.21 LibVLC/3.0.21",
                                     "IPTVSmartersPro", "okhttp/4.12.0"]
    /// R92: the rest of apl-tv's name table (`UA_NAMES`), asked
    /// after the three players: alb4k refused VLC, the native
    /// name, Smarters and okhttp all with HTTP 401 on the playlist
    /// itself (2026-12-28 diagnostics, four spaced asks logged),
    /// so the names never yet asked there are the list's own name
    /// (below) and these two.
    public static let extraNames = [
        "Kodi/21.1 (Linux; Android 11) Android/11.0.0 Sys_CPU/armv8l App_Bitness/64 Version/21.1",
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"]
    /// HTTP statuses that read as "not under that name" (apl-tv
    /// `REFUSED`): another name is tried; a 404/410 is the address.
    public static func nameRefused(_ status: Int?) -> Bool {
        [401, 403, 406, 451].contains(status ?? 0)
    }
    /// R96: a remembered name is only trusted when it is one apl-tv
    /// would ask under — a player name or the native name. R92-R95
    /// asked the stream under the list's own name first (a truncated
    /// browser name, `HTTPClient.userAgent`) and, before R95,
    /// remembered a name on the playlist's answer alone, so that
    /// browser name could be persisted as the host's stream name and
    /// asked first on every open for good. Panels that answer
    /// player_api to a browser routinely refuse a browser name on
    /// the stream itself (that refusal is the anti-sharing check),
    /// and a refused first ask can hold the account's one
    /// connection against the names behind it. apl-tv never asks a
    /// browser name for a video: tryNames is [known vidUA, own
    /// name] + PLAYER_UAS, and its list name only becomes the video
    /// name when the lists themselves needed a player name
    /// (`uaFor`). A remembered browser/Kodi/Chrome name is dropped.
    public static func validRememberedName(_ name: String?) -> String? {
        guard let name, !name.isEmpty else { return nil }
        if playerNames.contains(name) { return name }
        if name.hasPrefix("AppleCoreMedia/") { return name }
        return nil
    }
    /// The order names are asked in, apl-tv tryNames exactly: the
    /// remembered name for this host (validated above), the native
    /// (own) name, then VLC, Smarters, okhttp — each once. R92's
    /// list-name-first and the channel's VLC header as a separate
    /// first ask are gone (R96, above); Kodi/Chrome stay out (R95).
    public static func nameOrder(native: String?,
                                 remembered: String?) -> [String] {
        var order: [String] = []
        for name in [validRememberedName(remembered), native] + playerNames {
            if let name, !name.isEmpty, !order.contains(name) { order.append(name) }
        }
        return order
    }
    /// A name's short label for the diagnostic log (never a
    /// credential): VLC / Smarters / okhttp / native / other.
    public static func nameLabel(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "-" }
        if name.hasPrefix("VLC/") { return "VLC" }
        if name.hasPrefix("IPTVSmarters") { return "Smarters" }
        if name.hasPrefix("okhttp/") { return "okhttp" }
        if name.hasPrefix("AppleCoreMedia/") { return "native" }
        if name.hasPrefix("Mozilla/") { return "browser" }
        return String(name.split(separator: "/").first ?? "-")
    }
    /// Whether the account's own `allowed_output_formats` offers
    /// HLS. The spelling stays .m3u8 (the viewer's rule, and what
    /// played before); this only names the case in the log — a
    /// panel that offers no m3u8 refuses every name alike, which
    /// reads exactly like a name refusal until formats are logged
    /// beside it (apl-tv streamUrl switches such an account to ts;
    /// a raw live TS has no repackaged route here yet).
    public static func offersHLS(formats: [String]) -> Bool {
        formats.isEmpty || formats.contains { $0.lowercased() == "m3u8" }
    }
    /// What the panel wrote with its refusal, when it is a short
    /// sentence (apl-tv `serverSays`): "Account sharing detected"
    /// and "blocked" call for different fixes, and the log held
    /// only the number. Never a credential: a title or a plain
    /// sentence, length-capped, no markup.
    public static func refusalSays(_ body: Data) -> String? {
        let text = String(decoding: body.prefix(4096), as: UTF8.self)
        var said: String?
        if let open = text.range(of: "<title", options: .caseInsensitive),
           let close = text.range(of: "</title>", options: .caseInsensitive,
                                  range: open.upperBound..<text.endIndex),
           let gt = text.range(of: ">", range: open.upperBound..<close.lowerBound) {
            said = String(text[gt.upperBound..<close.lowerBound])
        } else if !text.contains("<") {
            said = text
        }
        guard var value = said?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.count <= 140,
              value.range(of: "[A-Za-z]{3}", options: .regularExpression) != nil,
              !value.hasPrefix("{"), !value.hasPrefix("[") else { return nil }
        value = value.replacingOccurrences(of: "\n", with: " ")
        return value
    }
    /// A host that refused every name is not burst again at once
    /// (apl-tv `refusedAll`): the spaced reconnect asks the first
    /// name only. R96: two minutes, not apl-tv's ten. apl-tv's mark
    /// only skips its probe — its live reconnect still asks the
    /// known name and the channel can recover when the panel lets
    /// go of the held connection. Here the mark blocks the whole
    /// rotation, so at ten minutes a viewer retrying by hand after
    /// the panel released the connection still never reached the
    /// name that plays: every open was the first name's HTTP 401
    /// (alb4k, 2026-12-28 23:50, R95). Two minutes still prevents a
    /// burst and outlasts a held connection's usual release.
    public static func refusedAllFresh(at: Date?, now: Date = Date()) -> Bool {
        guard let at else { return false }
        return now.timeIntervalSince(at) < 120
    }
    /// R95: every panel upstream ask queues on the one connection,
    /// playlist included. R94 let the playlist bypass the queue and
    /// ask beside the segment in flight: two opens of a
    /// one-connection account at once, and the panel answered one
    /// of them HTTP 401 (BBC 1 HEVC, 2026-12-28). Other players
    /// reload the playlist beside the segment on the SAME
    /// connection (keep-alive, one name); the adapter now does the
    /// same by queueing the playlist first among waiters and
    /// reusing one upstream session, never by asking in parallel.
    public static func queuesUpstream(serial: Bool, isPlaylist: Bool) -> Bool {
        _ = isPlaylist
        return serial
    }
    /// R95: a refused name gives way to the next only on a playlist
    /// ask, before anything has played (apl-tv `tryNames`: only
    /// while not started, once per open). Rotating on a segment
    /// mid-open changed the name under the playlist that had just
    /// answered, and concurrent asks raced the shared tried-set.
    /// A refused segment fails the open; the spaced reconnect
    /// re-asks the playlist, where rotation belongs.
    public static func rotatesName(isPlaylist: Bool) -> Bool { isPlaylist }
    /// R95: a name is remembered for the host only once a segment
    /// or file has answered under it, not on the playlist alone:
    /// a playlist that answers while every segment is refused
    /// poisoned the remembered name, and every later channel
    /// started with the refused ask.
    public static func remembersName(isPlaylist: Bool) -> Bool { !isPlaylist }
    /// R95: `refusedAll` is marked only when a playlist rotation
    /// has actually exhausted every name — never on a single
    /// segment refusal, and never refreshed by an attempt the
    /// mark itself blocked. R91-R94 persisted the mark and
    /// re-stamped it on every blocked attempt, so trying again
    /// within ten minutes extended the lockout for ever and no
    /// name was ever retried. apl-tv keeps it in memory only.
    public static func marksRefusedAll(isPlaylist: Bool, namesExhausted: Bool) -> Bool {
        isPlaylist && namesExhausted
    }

    /// A playlist with every address it names — variant, segment,
    /// key, map — handed to `register`, which names it on the
    /// loopback adapter. Relative, absolute, other-host and tokened
    /// addresses all resolve against the playlist they came from
    /// (after redirects, `origin`), so no ask escapes the headers.
    public static func rewrite(_ text: String, origin: URL,
                               register: (URL) -> String) -> String {
        text.components(separatedBy: .newlines).map { line in
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.isEmpty { return line }
            if !value.hasPrefix("#"),
               let url = URL(string: value, relativeTo: origin)?.absoluteURL {
                return register(url)
            }
            guard let regex = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\"")
            else { return line }
            var result = line
            for match in regex.matches(in: line,
                                       range: NSRange(line.startIndex..., in: line)).reversed() {
                guard let range = Range(match.range(at: 1), in: line),
                      let url = URL(string: String(line[range]),
                                    relativeTo: origin)?.absoluteURL,
                      let target = Range(match.range(at: 1), in: result)
                else { continue }
                result.replaceSubrange(target, with: register(url))
            }
            return result
        }.joined(separator: "\n")
    }
}

/// R94: Xtream and Stalker live, rewritten as two separate one-line
/// chains instead of one pile of fallbacks (2026-12-28: UK - BBC 1 HD
/// black for ~32 s with no status, then a reopen that failed on
/// "line 2" — the same address asked without its headers, remembered
/// because the black item had merely become ready).
///
/// Xtream chain: player_api lists the channel, its stream_id spells
/// ONE .m3u8 address, asked under one name throughout (the list's own
/// name first, `PanelHLS.nameOrder`) through the loopback adapter so
/// playlist, variant, segment and key all carry that name.
/// Stalker chain: handshake/get_profile, then create_link's address
/// exactly as the portal spelled it, MAG headers throughout, never
/// renamed; an .m3u8 answer takes the same adapter, anything else
/// plays as it stands (repackaged only by the no-picture fallback).
///
/// What the rewrite cuts: the same-address second "line" (it was not
/// another server, only the same ask without headers, and it burned
/// the account's one connection a second time), layer-ready counting
/// as a drawn picture for a panel channel (any codec — R93 fixed that
/// only for known HEVC in one of the two watches, so an H.264 BBC
/// channel revealed a black frame and no status ever showed), a
/// listed non-HEVC picture being accepted without a frame, and the
/// playlist queueing behind a whole segment in the adapter.
/// What stays: one connection, one name, the HEVC/MP2 repackager as
/// the no-picture fallback, and bounded spaced reconnect of the same
/// address. Ordinary m3u/py/cat/TG/drive lines and panel VOD keep
/// their existing behaviour exactly.
public enum PanelLive {
    public enum Kind: Equatable, Sendable { case xtream, stalker, ordinary }
    /// Which chain a live channel belongs to, from its address and
    /// headers alone: an Xtream /live/<user>/<pass>/<id> address, a
    /// Stalker MAG header, or neither (ordinary).
    public static func kind(url: URL, headers: [String: String]) -> Kind {
        if IPTVVODPlayback.isPanelLive(url: url) { return .xtream }
        if headers.contains(where: { $0.key.lowercased() == "x-user-agent"
            && $0.value.contains("MAG") }) { return .stalker }
        return .ordinary
    }
    public static func isPanel(kind: Kind) -> Bool { kind != .ordinary }
    /// One channel, one address, one ask: no same-address second line
    /// for either protocol. Ordinary multi-address playlists keep
    /// their lines.
    public static func singleLine(kind: Kind) -> Bool { isPanel(kind: kind) }
    /// A panel live picture is drawn only when frames are really
    /// drawn. The layer reporting ready-for-display over a black
    /// frame is the black screen itself, whatever the codec (HEVC in
    /// TS, interlaced H.264, a segment starved behind the queue).
    /// Ordinary lines keep the layer signal (a covered/PiP layer
    /// reports no frame rate for a real picture).
    public static func frameDrawn(frameRate: Double, layerReady: Bool, panelLive: Bool) -> Bool {
        panelLive ? frameRate > 0 : frameRate > 0 || layerReady
    }
    /// A listed panel picture with no drawn frame is never accepted
    /// as playing-as-listed, HEVC or not: it gets the one nudge, then
    /// the repackager, then the bounded reconnect. Ordinary lines
    /// keep the R88 rule (only known HEVC is repackaged).
    public static func playsAsListed(listedHEVC: Bool?, panelLive: Bool) -> Bool {
        panelLive ? false : listedHEVC != true
    }
    /// The forward buffer a panel live item STARTS with: one
    /// segment (six seconds), so the first frame is not held
    /// behind fetching twenty seconds ahead on the one connection
    /// (起播慢, 2026-12-28 — R94 asked for 20 s from the start and
    /// the picture waited, or moved only after a manual
    /// pause/play). Once a real frame is drawn the player raises
    /// it to twenty seconds for stall protection, as panel VOD
    /// already did. Nil keeps the caller's existing choice.
    public static func forwardBuffer(panelLive: Bool) -> TimeInterval? {
        panelLive ? 6 : nil
    }
    /// Quarter-second ticks of ready-with-bytes-but-no-frame after
    /// which a panel live start is nudged pause/play automatically
    /// — the manual pause/play that made the picture move, done
    /// by the player at two seconds instead of waiting for the
    /// viewer (起播慢/手动暂停播放画面才动, 2026-12-28). The old
    /// nudge waited for 4-6 s of *playing* state, which a start
    /// stuck in waiting/paused never accumulated.
    public static let earlyNudgeTicks = 8
    /// Quarter-second ticks a panel live start may spend receiving
    /// bytes with no picture: the viewer's loading timeout, not the
    /// fixed forty seconds that held BBC 1 HD past it.
    public static func receivingTicks(timeout: TimeInterval) -> Int {
        max(20, Int(timeout) * 4)
    }

    /// R97: the first frame is not proof the picture is moving.
    /// Every start watch used to end on it: `PictureWaitBudget`
    /// reveals on a drawn frame and `watchPicture` returns, the
    /// segmented watch accepts, and R95's early nudge required *no*
    /// drawn frame — so a panel live start that drew one frame and
    /// froze on it (起播第一帧卡住，手动暂停再播放才正常,
    /// 2026-12-29) was watched by nothing that could wake it. The
    /// pictured stall watch could not either: it reset its freeze
    /// clock whenever the player said *playing* with a frame rate
    /// above zero, which a frozen first frame still reports. This
    /// watch runs after the reveal, on the presentation clock
    /// alone: the clock must actually advance. Frozen for
    /// `freezeNudgeTicks` quarter-seconds while playing or waiting
    /// (never while the viewer paused), it asks for the viewer's
    /// manual pause/play automatically, at most `maxFreezeNudges`
    /// times spaced by the same wait; three seconds of real clock
    /// advance ends it as moving, and twenty seconds ends it either
    /// way, leaving the pictured stall watch (which now also
    /// counts a frozen clock, nudge or not) to reopen the line.
    /// Pure state, so tests drive it without a player.
    public struct FirstFrameWatch {
        public enum Outcome: Equatable, Sendable {
            /// Nothing decided: keep watching.
            case waiting
            /// The clock advanced for real: the picture is moving.
            case moving
            /// Frozen long enough: pause/play once, automatically.
            case nudge
            /// The start window is over; the stall watch owns it now.
            case expired
        }
        /// 10 x 250ms = 2.5s frozen before the automatic nudge.
        public static let freezeNudgeTicks = 10
        public static let maxFreezeNudges = 2
        /// 80 x 250ms = 20s of start window.
        public static let windowTicks = 80
        /// Seconds of clock advance that prove the picture moves.
        public static let movingSeconds = 3.0

        public private(set) var nudges = 0
        private var ticks = 0
        private var frozenTicks = 0
        private var firstPosition: Double?
        private var anchor: Double?

        public init() {}

        /// Whether the clock moved enough to count as advancing
        /// (the pictured stall watch's own thresholds).
        public static func clockAdvanced(from: Double, to: Double) -> Bool {
            to > from + 0.5 || to < from - 1
        }

        /// One quarter-second tick. `position` is the item's clock;
        /// `active` is playing-or-waiting and not viewer-paused. An
        /// inactive tick spends no freeze budget and re-anchors, so
        /// the viewer's own pause is never nudged over.
        public mutating func tick(position: Double?, active: Bool) -> Outcome {
            ticks += 1
            guard let position, position.isFinite else {
                return ticks >= Self.windowTicks ? .expired : .waiting
            }
            if firstPosition == nil { firstPosition = position }
            if anchor == nil { anchor = position }
            guard active else {
                anchor = position; frozenTicks = 0
                return ticks >= Self.windowTicks ? .expired : .waiting
            }
            if let firstPosition, position - firstPosition >= Self.movingSeconds {
                return .moving
            }
            if let anchor, Self.clockAdvanced(from: anchor, to: position) {
                self.anchor = position; frozenTicks = 0
            } else {
                frozenTicks += 1
                if frozenTicks >= Self.freezeNudgeTicks, nudges < Self.maxFreezeNudges {
                    nudges += 1; frozenTicks = 0
                    return .nudge
                }
            }
            return ticks >= Self.windowTicks ? .expired : .waiting
        }
    }
}

/// R96: which panel/portal hosts have a stream open right now, so
/// background work that asks the same panel — the adjacent-group
/// prefetch (R66) above all — stays off the account while a channel
/// or title is opening or playing. The prefetch was fired the
/// moment a source opened, beside the first channel's own open:
/// player_api asks under the list's browser name, on the shared
/// session pool's sockets, while the stream asked under a player
/// name on the adapter's socket. To a one-connection panel that
/// reads as the account in use under two names at once, and the
/// stream is the ask it refuses (HTTP 401, alb4k through R95).
/// Other players ask nothing else of the panel while a stream
/// opens. User-asked list loads are not gated; only the prefetch.
public final class PanelPlaybackGate: @unchecked Sendable {
    public static let shared = PanelPlaybackGate()
    private let lock = NSLock()
    private var active: [String: Int] = [:]
    public static func begin(host: String?) { shared.begin(host: host) }
    public static func end(host: String?) { shared.end(host: host) }
    public static func isActive(host: String) -> Bool { shared.isActive(host: host) }
    public static var anyActive: Bool { shared.anyActive }
    private func begin(host: String?) {
        guard let host, !host.isEmpty else { return }
        lock.lock(); active[host, default: 0] += 1; lock.unlock()
    }
    private func end(host: String?) {
        guard let host, !host.isEmpty else { return }
        lock.lock()
        if let count = active[host] {
            if count <= 1 { active[host] = nil } else { active[host] = count - 1 }
        }
        lock.unlock()
    }
    private func isActive(host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (active[host] ?? 0) > 0
    }
    private var anyActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !active.isEmpty
    }
}

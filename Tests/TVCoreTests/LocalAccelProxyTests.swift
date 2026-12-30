import Foundation
import Testing
@testable import TVCore

/// A spider's loopback accelerator (the Quark guest script's `http://127.0.0.1:<port>/s/<session>`,
/// downloading behind its address on its own threads) is read on few connections and keeps the
/// untightened stall watches; every remote address keeps the tightened ones.
struct LocalAccelProxyTests {
    private func url(_ text: String) -> URL { URL(string: text)! }

    @Test func aLoopbackAcceleratorIsRecognised() {
        // The Quark guest script's session address, named however the session is named.
        #expect(LocalAccelProxy.isProxy(url("http://127.0.0.1:18080/s/abc123")))
        #expect(LocalAccelProxy.isProxy(url("http://127.0.0.1:18080/s/abc123.mkv")))
        #expect(LocalAccelProxy.isProxy(url("http://localhost:18080/s/abc123?token=1")))
        // Any other extensionless loopback path: the other spiders' proxies name a file so.
        #expect(LocalAccelProxy.isProxy(url("http://127.0.0.1:19981/chunk?id=139f76bf")))
        #expect(LocalAccelProxy.isProxy(url("http://127.0.0.1:9978/spider/key/3/proxy/quark/session1")))
        #expect(LocalAccelProxy.isProxy(url("http://[::1]:18080/chunk")))
        // The episode's own address still names it once repackaging hid it.
        #expect(LocalAccelProxy.isProxy(anyOf: url("http://127.0.0.1:18080/s/abc123"),
                                        url("http://127.0.0.1:49152/token/session/master.m3u8")))
        #expect(!LocalAccelProxy.isProxy(anyOf: nil, url("https://dl.example.com/film.mp4")))
    }

    @Test func remoteAndNamedAddressesAreNotAccelerators() {
        // A drive CDN link, however it is named: ordinary Quark and UC keep their threads and watches.
        #expect(!LocalAccelProxy.isProxy(url("https://dl-pc-zb.pds.quark.cn/file/abc123")))
        #expect(!LocalAccelProxy.isProxy(url("https://dl-uc.pds.yun.cn/s/abc123")))
        #expect(!LocalAccelProxy.isProxy(url("https://example.com/chunk?id=1")))
        // A named file or playlist on loopback, and loopback's root, are left alone.
        #expect(!LocalAccelProxy.isProxy(url("http://127.0.0.1:19981/film.mkv")))
        #expect(!LocalAccelProxy.isProxy(url("http://127.0.0.1:19981/live/index.m3u8?id=1")))
        #expect(!LocalAccelProxy.isProxy(url("http://127.0.0.1:49152/token/session/master.m3u8")))
        #expect(!LocalAccelProxy.isProxy(url("http://127.0.0.1:18080/")))
        // The accelerator serves plain HTTP on loopback; anything else is not it.
        #expect(!LocalAccelProxy.isProxy(url("https://127.0.0.1:18080/s/abc123")))
    }

    @Test func readsThroughAnAcceleratorAreCapped() {
        let proxy = url("http://127.0.0.1:18080/s/abc123")
        #expect(LocalAccelProxy.cappedParallel(12, for: proxy) == LocalAccelProxy.parallel)
        #expect(LocalAccelProxy.cappedParallel(6, for: proxy) == LocalAccelProxy.parallel)
        #expect(LocalAccelProxy.cappedParallel(1, for: proxy) == 1)
        #expect(LocalAccelProxy.parallel >= 1 && LocalAccelProxy.parallel <= 2)
        // A drive's own link keeps the thread count it was given.
        #expect(LocalAccelProxy.cappedParallel(12, for: url("https://dl-uc.pds.yun.cn/file/abc")) == 12)
        #expect(LocalAccelProxy.cappedParallel(8, for: url("https://dl-pc-zb.pds.quark.cn/file/abc")) == 8)
    }

    @Test func anAcceleratorKeepsTheUntightenedWatches() {
        // No bytes: 25 s through an accelerator, tightened to 12 s only with a fallback elsewhere.
        #expect(LocalAccelProxy.silentLimit(hasFallback: true, localProxy: true) == 25)
        #expect(LocalAccelProxy.silentLimit(hasFallback: true, localProxy: false) == 12)
        #expect(LocalAccelProxy.silentLimit(hasFallback: false, localProxy: false) == 25)
        // No picture: 20 s of buffering (80 quarter-second ticks), tightened to 12 s (48).
        #expect(LocalAccelProxy.pictureStallTicks(hasFallback: true, localProxy: true) == 80)
        #expect(LocalAccelProxy.pictureStallTicks(hasFallback: true, localProxy: false) == 48)
        #expect(LocalAccelProxy.pictureStallTicks(hasFallback: false, localProxy: false) == 80)
        // One position: the chosen wait through an accelerator, tightened to 15 s with a fallback.
        #expect(LocalAccelProxy.progressLimit(chosen: 45, hasFallback: true, localProxy: true) == 45)
        #expect(LocalAccelProxy.progressLimit(chosen: 45, hasFallback: true, localProxy: false) == 15)
        #expect(LocalAccelProxy.progressLimit(chosen: 15, hasFallback: true, localProxy: true) == 15)
        // A start: the full 25 s and no silent check inside it through an accelerator, even
        // with lines to fall back on; elsewhere 10 s between lines, silence checked at 12 s.
        #expect(LocalAccelProxy.startWait(hasMultipleLines: true, localProxy: true) == 25)
        #expect(LocalAccelProxy.startSilentCheck(hasMultipleLines: true, localProxy: true) == 25)
        #expect(LocalAccelProxy.startWait(hasMultipleLines: true, localProxy: false) == 10)
        #expect(LocalAccelProxy.startSilentCheck(hasMultipleLines: true, localProxy: false) == 10)
        #expect(LocalAccelProxy.startWait(hasMultipleLines: false, localProxy: false) == 25)
        #expect(LocalAccelProxy.startSilentCheck(hasMultipleLines: false, localProxy: false) == 12)
    }

    /// R70: a live channel opens its stream once. The ad-skip fetch and the
    /// HEVC look-ahead each opened it again before AVPlayer, spending a
    /// one-connection panel account's only connection, so most Xtream
    /// channels failed and one played now and then.
    @Test func aLiveChannelOpensItsStreamOnce() {
        // No look-ahead for a live channel not already known to carry HEVC;
        // a known-HEVC one still opens repackaged, and VOD is unchanged.
        #expect(!LivePlayback.preprobesHEVC(live: true, verdict: nil))
        #expect(!LivePlayback.preprobesHEVC(live: true, verdict: false))
        #expect(LivePlayback.preprobesHEVC(live: true, verdict: true))
        #expect(LivePlayback.preprobesHEVC(live: false, verdict: nil))
        #expect(LivePlayback.preprobesHEVC(live: false, verdict: true))
        #expect(!LivePlayback.preprobesHEVC(live: false, verdict: false))
        // The ad-skip rule needs a finished playlist: never fetched live.
        #expect(!LivePlayback.routesAds(live: true))
        #expect(LivePlayback.routesAds(live: false))
    }

    @Test func aSlowLiveStartKeepsTheFullWaits() {
        // Silence gives way at ten seconds between lines, as before; a line
        // that is sending bytes keeps the full 25 s instead of dying at ten
        // (a slow 4K channel), and a single line is checked at twelve.
        #expect(LivePlayback.startWait(live: true, hasMultipleLines: true, localProxy: false) == 25)
        #expect(LivePlayback.startSilentCheck(live: true, hasMultipleLines: true, localProxy: false) == 20)
        #expect(LivePlayback.startWait(live: true, hasMultipleLines: false, localProxy: false) == 25)
        #expect(LivePlayback.startSilentCheck(live: true, hasMultipleLines: false, localProxy: false) == 20)
        // On-demand and loopback-accelerator waits are exactly as before.
        #expect(LivePlayback.startWait(live: false, hasMultipleLines: true, localProxy: false) == 10)
        #expect(LivePlayback.startSilentCheck(live: false, hasMultipleLines: true, localProxy: false) == 10)
        #expect(LivePlayback.startWait(live: true, hasMultipleLines: true, localProxy: true) == 25)
        #expect(LivePlayback.startSilentCheck(live: true, hasMultipleLines: true, localProxy: true) == 25)
        // Buffering without a picture: the full 20 s live, tightened only
        // on demand with a fallback.
        #expect(LivePlayback.pictureStallTicks(live: true, hasFallback: true, localProxy: false) == 80)
        #expect(LivePlayback.pictureStallTicks(live: false, hasFallback: true, localProxy: false) == 48)
        #expect(LivePlayback.pictureStallTicks(live: false, hasFallback: false, localProxy: false) == 80)
        // A short three-second forward buffer at a live edge (R76), and
        // no stall-minimising wait holding the first picture back.
        #expect(LivePlayback.forwardBufferDuration(live: true, localProxy: false) == 6)
        #expect(LivePlayback.forwardBufferDuration(live: true, localProxy: true) == nil)
        #expect(!LivePlayback.waitsToMinimizeStalling(live: true))
        #expect(LivePlayback.waitsToMinimizeStalling(live: false))
        #expect(LivePlayback.forwardBufferDuration(live: false, localProxy: false) == 6) // R100 start buffer, raised once moving
        #expect(LivePlayback.forwardBufferDuration(live: false, localProxy: true) == nil)
    }

    /// R74: an Xtream/Stalker movie or episode opens once on the account's
    /// one connection, as a live channel does since R70. It was opened by
    /// the ad-skip fetch, the HEVC look-ahead and AVPlayer in turn (an
    /// .m3u8 title), repackaged on six chunk connections at once (an
    /// .mkv/.ts title), and preloaded behind the previous episode — so
    /// some titles played and others never answered.
    @Test func aPanelTitleOpensOnceOnOneConnection() {
        // Recognised by its catalog source, or by the panel's own file
        // address; an ordinary source's movie path is not one.
        #expect(IPTVVODPlayback.isPanelVOD(sourceKey: "iptv-0123456789ab",
                                          url: url("http://portal.example.com/play/9f2")))
        #expect(IPTVVODPlayback.isPanelVOD(sourceKey: nil,
                                          url: url("http://panel.example.com:8080/movie/u/p/123.mkv")))
        #expect(IPTVVODPlayback.isPanelVOD(sourceKey: "other",
                                          url: url("https://panel.example.com/series/u/p/456.mp4")))
        #expect(!IPTVVODPlayback.isPanelVOD(sourceKey: "other",
                                           url: url("https://cdn.example.com/movie/123.mp4")))
        #expect(!IPTVVODPlayback.isPanelVOD(sourceKey: nil,
                                           url: url("https://cdn.example.com/film.mkv")))
        // No ad-skip fetch, no HEVC look-ahead unless already known HEVC.
        #expect(!IPTVVODPlayback.routesAds(panelVOD: true))
        #expect(IPTVVODPlayback.routesAds(panelVOD: false))
        #expect(!IPTVVODPlayback.preprobesHEVC(panelVOD: true, verdict: nil))
        #expect(!IPTVVODPlayback.preprobesHEVC(panelVOD: true, verdict: false))
        #expect(IPTVVODPlayback.preprobesHEVC(panelVOD: true, verdict: true))
        #expect(IPTVVODPlayback.preprobesHEVC(panelVOD: false, verdict: nil))
        // Repackaged on one connection; other files keep their threads.
        #expect(IPTVVODPlayback.remuxParallel(panelVOD: true, requested: 6,
                                              url: url("http://panel.example.com/movie/u/p/1.mkv")) == 1)
        #expect(IPTVVODPlayback.remuxParallel(panelVOD: false, requested: 6,
                                              url: url("https://cdn.example.com/film.mkv")) == 6)
        // The next episode is not preloaded behind a panel title.
        #expect(!IPTVVODPlayback.queuesUpcoming(panelVOD: true))
        #expect(IPTVVODPlayback.queuesUpcoming(panelVOD: false))
        // A slow panel keeps the full start wait: silence is not death at
        // twelve seconds when no other line can play the title.
        #expect(IPTVVODPlayback.startWait(panelVOD: true, hasMultipleLines: false, localProxy: false) == 25)
        #expect(IPTVVODPlayback.startSilentCheck(panelVOD: true, hasMultipleLines: false, localProxy: false) == 20)
        #expect(IPTVVODPlayback.startSilentCheck(panelVOD: true, hasMultipleLines: true, localProxy: false) == 20)
        #expect(IPTVVODPlayback.startSilentCheck(panelVOD: false, hasMultipleLines: false, localProxy: false) == 12)
    }

    /// R74: a panel/portal cover in any of the forms they answer — empty
    /// first field, a list, protocol-relative, server-relative — comes out
    /// as an absolute address, or whole sources show no covers.
    @Test func aPanelCoverIsMadeAbsolute() {
        let server = HTTPClient.coverBase(server: url("http://panel.example.com:8080"))
        let keys = ["stream_icon", "cover", "backdrop_path"]
        // An empty first field no longer blocks the ones behind it.
        #expect(HTTPClient.cover(["stream_icon": .string(""), "cover": .string("https://img.example.com/a.jpg")],
                                 keys: keys, base: server) == "https://img.example.com/a.jpg")
        // Server-relative and bare paths read against the server.
        #expect(HTTPClient.cover(["stream_icon": .string("/images/a.jpg")], keys: keys, base: server)
                == "http://panel.example.com:8080/images/a.jpg")
        #expect(HTTPClient.cover(["stream_icon": .string("images/a.jpg")], keys: keys, base: server)
                == "http://panel.example.com:8080/images/a.jpg")
        // Protocol-relative keeps the server's scheme.
        #expect(HTTPClient.cover(["stream_icon": .string("//cdn.example.com/a.jpg")], keys: keys, base: server)
                == "http://cdn.example.com/a.jpg")
        // A list field's first usable entry.
        #expect(HTTPClient.cover(["backdrop_path": .array([.string(""), .string("/b.jpg")])],
                                 keys: keys, base: server) == "http://panel.example.com:8080/b.jpg")
        // Nothing usable: empty, as before.
        #expect(HTTPClient.cover(["stream_icon": .string("  ")], keys: keys, base: server) == "")
        // A Stalker cover reads against the portal root, and a bare logo
        // file name against its logos folder.
        let portal = HTTPClient.coverBase(portal: url("http://portal.example.com/stalker_portal/c"))
        #expect(HTTPClient.cover(["screenshot_uri": .string("/stalker_portal/screenshots/a.jpg")],
                                 keys: ["screenshot_uri", "logo"], base: portal, logoPrefix: "stalker_portal/misc/logos/320/")
                == "http://portal.example.com/stalker_portal/screenshots/a.jpg")
        #expect(HTTPClient.cover(["screenshot_uri": .string(""), "logo": .string("123.png")],
                                 keys: ["screenshot_uri", "logo"], base: portal, logoPrefix: "stalker_portal/misc/logos/320/")
                == "http://portal.example.com/stalker_portal/misc/logos/320/123.png")
    }

    /// R74: an Xtream/Stalker account lists under Settings' Live Sources,
    /// not TVBox — loaded or not, movies/series on or off. Its one catalog
    /// source used to make the whole subscription read as TVBox.
    @Test func aPanelAccountListsUnderLiveSources() {
        let xtream = IPTVSource.xtream(server: "http://panel.example.com:8080",
                                       username: "u", password: "p")!
        #expect(SubscriptionCategory.of(address: xtream.address.absoluteString,
                                        document: xtream.subscription()) == .live)
        #expect(SubscriptionCategory.base(address: xtream.address.absoluteString,
                                          document: xtream.subscription()) == .live)
        #expect(SubscriptionCategory.of(address: xtream.address.absoluteString, document: nil) == .live)
        let stalker = IPTVSource.stalker(portal: "http://portal.example.com/c",
                                         mac: "00:1A:79:12:34:56")!
        #expect(SubscriptionCategory.of(address: stalker.address.absoluteString,
                                        document: stalker.subscription()) == .live)
        #expect(SubscriptionCategory.of(address: stalker.address.absoluteString, document: nil) == .live)
        // A panel address pasted as a subscription reads the same way.
        #expect(SubscriptionCategory.of(
            address: "http://panel.example.com/get.php?username=u&password=p&type=m3u_plus",
            document: nil) == .live)
        // An ordinary TVBox subscription is untouched.
        #expect(SubscriptionCategory.of(address: "https://example.com/tang.json", document: nil) == .tvbox)
    }

    /// R75: a panel line refused with the panel's intermittent 403
    /// sharing page before it ever played is asked again as it stands,
    /// twice; anything else keeps its existing route.
    @Test func startWithBytesArrivingIsNotCut() {
        var progress = StartProgress(received: 0)
        var extended = progress.shouldExtend(received: 1_000_000)
        #expect(extended)
        extended = progress.shouldExtend(received: 2_000_000)
        #expect(extended)
        extended = progress.shouldExtend(received: 2_000_000)
        #expect(!extended)
        var trickle = StartProgress(received: 0)
        for i in 1...StartProgress.maxExtensions {
            extended = trickle.shouldExtend(received: Int64(i))
            #expect(extended)
        }
        extended = trickle.shouldExtend(received: 999_999)
        #expect(!extended)
    }

    @Test func panelTitleStartsLikeLive() {
        #expect(IPTVVODPlayback.waitsToMinimizeStalling(panelVOD: true))
        #expect(IPTVVODPlayback.waitsToMinimizeStalling(panelVOD: false))
        #expect(IPTVVODPlayback.startForwardBuffer(panelVOD: true) == 6) // R100
        #expect(IPTVVODPlayback.startForwardBuffer(panelVOD: false) == nil)
    }

    @Test func aRefusedPanelLineIsAskedAgain() {
        #expect(IPTVVODPlayback.isPanelLive(url: url("http://panel.example.com:8080/live/u/p/123.m3u8")))
        #expect(!IPTVVODPlayback.isPanelLive(url: url("https://cdn.example.com/live/123.m3u8")))
        #expect(!IPTVVODPlayback.isPanelLive(url: url("http://panel.example.com:8080/movie/u/p/123.mkv")))
        #expect(IPTVVODPlayback.refusedRetry(panel: true, httpStatus: 403, ready: false, retries: 0))
        #expect(IPTVVODPlayback.refusedRetry(panel: true, httpStatus: 403, ready: false, retries: 1))
        #expect(!IPTVVODPlayback.refusedRetry(panel: true, httpStatus: 403, ready: false, retries: 2))
        #expect(!IPTVVODPlayback.refusedRetry(panel: true, httpStatus: 403, ready: true, retries: 0))
        #expect(!IPTVVODPlayback.refusedRetry(panel: true, httpStatus: 404, ready: false, retries: 0))
        #expect(!IPTVVODPlayback.refusedRetry(panel: true, httpStatus: nil, ready: false, retries: 0))
        #expect(!IPTVVODPlayback.refusedRetry(panel: false, httpStatus: 403, ready: false, retries: 0))
        #expect(!IPTVVODPlayback.refusedRetry(panel: true, httpStatus: 403, ready: false, retries: 0, untriedAlternate: true))
    }

    /// R76: a live channel whose name says 4K/HEVC opens repackaged
    /// first — HEVC in MPEG-TS plays as sound alone in AVPlayer, and
    /// waiting to find that out was seconds of sound with no picture.
    /// The repackaged open is the playback, so a one-connection panel
    /// still opens the stream once; a channel already known not to
    /// carry HEVC, and an unnamed one, open directly as before.
    @Test func a4KNamedLiveChannelOpensRepackagedFirst() {
        #expect(LivePlayback.nameHintsHEVC("CCTV 4K", group: "央视"))
        #expect(LivePlayback.nameHintsHEVC("Movie UHD", group: ""))
        #expect(LivePlayback.nameHintsHEVC("Channel", group: "HEVC 2160p"))
        #expect(LivePlayback.nameHintsHEVC("H.265 Live", group: ""))
        #expect(!LivePlayback.nameHintsHEVC("CCTV-1 HD", group: "央视"))
        #expect(LivePlayback.preprobesHEVC(live: true, verdict: nil, nameHintsHEVC: true))
        #expect(!LivePlayback.preprobesHEVC(live: true, verdict: false, nameHintsHEVC: true))
        #expect(LivePlayback.preprobesHEVC(live: true, verdict: true, nameHintsHEVC: false))
        #expect(!LivePlayback.preprobesHEVC(live: true, verdict: nil, nameHintsHEVC: false))
    }

    /// R89: a live channel refused at once (401/403, the account's one
    /// connection still counted) is asked again after growing waits,
    /// bounded by the source's loading timeout, before it is judged —
    /// never skipped in seconds, never loading for good. A pictured
    /// channel that drops reconnects whatever its age.
    @Test func aRefusedLiveChannelReconnectsSpacedWithinItsTimeout() {
        #expect(LiveReconnect.isRefusedStatus(401))
        #expect(LiveReconnect.isRefusedStatus(403))
        #expect(LiveReconnect.isRefusedStatus(429))
        #expect(!LiveReconnect.isRefusedStatus(404))
        #expect(!LiveReconnect.isRefusedStatus(nil))
        // Instant refusals of both asks at ~1 s: busy waits, growing.
        #expect(LiveReconnect.delay(attempt: 0, refused: true, elapsed: 1, timeout: 20, played: false) == 3)
        #expect(LiveReconnect.delay(attempt: 1, refused: true, elapsed: 5, timeout: 20, played: false) == 6)
        #expect(LiveReconnect.delay(attempt: 2, refused: true, elapsed: 12, timeout: 20, played: false) == 10)
        // The timeout has run out: judged, no new reconnect scheduled.
        #expect(LiveReconnect.delay(attempt: 3, refused: true, elapsed: 23, timeout: 20, played: false) == nil)
        // A longer viewer timeout earns the longer busy waits.
        #expect(LiveReconnect.delay(attempt: 3, refused: true, elapsed: 23, timeout: 60, played: false) == 15)
        #expect(LiveReconnect.delay(attempt: 4, refused: true, elapsed: 40, timeout: 60, played: false) == 20)
        #expect(LiveReconnect.delay(attempt: 5, refused: true, elapsed: 40, timeout: 60, played: false) == nil)
        // Ordinary failures wait less; a short viewer timeout judges sooner.
        #expect(LiveReconnect.delay(attempt: 0, refused: false, elapsed: 1, timeout: 20, played: false) == 2)
        #expect(LiveReconnect.delay(attempt: 0, refused: false, elapsed: 6, timeout: 5, played: false) == nil)
        // Pictured, then dropped/frozen (first frame, speed 0): the same
        // line reconnects regardless of the start timeout, five times.
        #expect(LiveReconnect.delay(attempt: 0, refused: false, elapsed: 3600, timeout: 20, played: true) == 2)
        #expect(LiveReconnect.delay(attempt: 4, refused: true, elapsed: 3600, timeout: 20, played: true) == 20)
        #expect(LiveReconnect.delay(attempt: 5, refused: false, elapsed: 3600, timeout: 20, played: true) == nil)
        #expect(LiveReconnect.stallSeconds == 10)
    }

    /// R89: a run of channels that cannot play slows the list's step
    /// instead of burning through it; the first keeps the old pause.
    @Test func aRunOfDeadChannelsSlowsTheStep() {
        #expect(LiveReconnect.skipDelay(failures: 1) == 0.7)
        #expect(LiveReconnect.skipDelay(failures: 2) == 2)
        #expect(LiveReconnect.skipDelay(failures: 3) == 4)
        #expect(LiveReconnect.skipDelay(failures: 4) == 6)
        #expect(LiveReconnect.skipDelay(failures: 9) == 8)
    }

    /// R90: a panel playlist plays through the loopback adapter so
    /// its segments are asked under the playlist's name; ordinary
    /// sources and panel movie files are untouched.
    @Test func aPanelPlaylistAsksUnderOneNameThroughout() {
        let vlc = ["User-Agent": "VLC/3.0.21 LibVLC/3.0.21"]
        #expect(PanelHLS.usesUnifiedHeaders(
            url: URL(string: "http://panel.example/live/u/p/42.m3u8")!,
            headers: vlc, panelVOD: false))
        #expect(PanelHLS.usesUnifiedHeaders(
            url: URL(string: "http://panel.example/movie/u/p/7.m3u8")!,
            headers: vlc, panelVOD: true))
        #expect(PanelHLS.usesUnifiedHeaders(
            url: URL(string: "http://portal.example/ch/9.m3u8?token=x")!,
            headers: ["User-Agent": "Mozilla/5.0 MAG200",
                      "X-User-Agent": "Model: MAG250; Link: WiFi"],
            panelVOD: false))
        // Ordinary m3u live, a panel movie file, a loopback line: as before.
        #expect(!PanelHLS.usesUnifiedHeaders(
            url: URL(string: "http://cdn.example/live/news.m3u8")!,
            headers: vlc, panelVOD: false))
        #expect(!PanelHLS.usesUnifiedHeaders(
            url: URL(string: "http://panel.example/movie/u/p/7.mkv")!,
            headers: vlc, panelVOD: true))
        #expect(!PanelHLS.usesUnifiedHeaders(
            url: URL(string: "http://127.0.0.1:8080/live/u/p/42.m3u8")!,
            headers: vlc, panelVOD: false))
        // A panel movie file AVPlayer opens as it stands takes the
        // adapter too (range asks, one name, serially); mkv keeps
        // the repackager, an ordinary mp4 is untouched.
        #expect(PanelHLS.usesUnifiedFileHeaders(
            url: URL(string: "http://panel.example/movie/u/p/7.mp4")!, panelVOD: true))
        #expect(!PanelHLS.usesUnifiedFileHeaders(
            url: URL(string: "http://panel.example/movie/u/p/7.mkv")!, panelVOD: true))
        #expect(!PanelHLS.usesUnifiedFileHeaders(
            url: URL(string: "http://cdn.example/movie/7.mp4")!, panelVOD: false))
    }

    /// R90: every address a panel playlist names — relative segment,
    /// other-host tokened segment, key, variant — is registered on
    /// the adapter; none escapes to be asked under another name.
    @Test func aPanelPlaylistRewritesEveryAddressItNames() {
        var registered: [String] = []
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=8000000
        variant/uhd.m3u8?tok=1
        """
        let rewrittenMaster = PanelHLS.rewrite(
            master, origin: URL(string: "http://panel.example/live/u/p/42.m3u8")!) {
            registered.append($0.absoluteString); return "http://127.0.0.1:9/t/v.m3u8"
        }
        #expect(registered == ["http://panel.example/live/u/p/variant/uhd.m3u8?tok=1"])
        #expect(rewrittenMaster.contains("http://127.0.0.1:9/t/v.m3u8"))

        registered = []
        let media = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin?tok=2"
        #EXTINF:6,
        seg-1.ts
        #EXTINF:6,
        https://edge.example:8443/s/seg-2.ts?tok=3
        """
        let rewritten = PanelHLS.rewrite(
            media, origin: URL(string: "https://panel.example/hls/42/index.m3u8")!) {
            registered.append($0.absoluteString)
            return "http://127.0.0.1:9/t/\(registered.count).ts"
        }
        #expect(registered == ["https://panel.example/hls/42/key.bin?tok=2",
                                "https://panel.example/hls/42/seg-1.ts",
                                "https://edge.example:8443/s/seg-2.ts?tok=3"])
        #expect(!rewritten.contains("edge.example"))
        #expect(!rewritten.contains("seg-1.ts\n"))
    }

    /// R90: a panel channel's UHD name no longer preprobes (the
    /// look-ahead burst was refused on the one connection, then the
    /// direct open behind it was); a known-HEVC one still opens
    /// repackaged, and an ordinary 4K channel is unchanged.
    @Test func aPanelUHDChannelDoesNotPreprobeOnItsName() {
        #expect(LivePlayback.nameHintsHEVC("F1 - F1 TV - UHD FEED FHD", group: ""))
        #expect(!LivePlayback.preprobesHEVC(live: true, verdict: nil,
                                            nameHintsHEVC: true, panel: true))
        #expect(LivePlayback.preprobesHEVC(live: true, verdict: true,
                                           nameHintsHEVC: true, panel: true))
        #expect(!LivePlayback.preprobesHEVC(live: true, verdict: false,
                                            nameHintsHEVC: true, panel: true))
        #expect(LivePlayback.preprobesHEVC(live: true, verdict: nil,
                                           nameHintsHEVC: true, panel: false))
    }

    /// R91: alb4k refused both VLC's name and the native name with
    /// HTTP 401 while other players played; the names apl-tv asks
    /// under (Smarters, okhttp) were never tried. Order: remembered
    /// for the host, the channel's own ask, native, then the
    /// players' names, each once; only a name refusal tries another.
    @Test func aPanelRefusingVLCIsAskedUnderTheOtherPlayerNames() {
        #expect(PanelHLS.playerNames == ["VLC/3.0.21 LibVLC/3.0.21",
                                         "IPTVSmartersPro", "okhttp/4.12.0"])
        // R96: apl-tv tryNames exactly — remembered, native, then
        // the players. The list's browser name is never asked for
        // video, and a remembered browser/Kodi/Chrome name (R92-R95
        // pollution) is dropped, not asked first.
        #expect(PanelHLS.nameOrder(native: "AppleCoreMedia/1.0.0.1 (iPhone)",
                                   remembered: nil)
            == ["AppleCoreMedia/1.0.0.1 (iPhone)",
                "VLC/3.0.21 LibVLC/3.0.21",
                "IPTVSmartersPro", "okhttp/4.12.0"])
        #expect(PanelHLS.nameOrder(native: "AppleCoreMedia/1.0.0.1 (iPhone)",
                                   remembered: "IPTVSmartersPro").first == "IPTVSmartersPro")
        #expect(PanelHLS.nameOrder(native: "AppleCoreMedia/1.0.0.1 (iPhone)",
                                   remembered: "Mozilla/5.0 (Windows NT 10.0) AppleWebKit/537.36")
            .first == "AppleCoreMedia/1.0.0.1 (iPhone)")
        #expect(PanelHLS.validRememberedName("Mozilla/5.0") == nil)
        #expect(PanelHLS.validRememberedName(PanelHLS.extraNames[0]) == nil)
        #expect(PanelHLS.validRememberedName("okhttp/4.12.0") == "okhttp/4.12.0")
        #expect(PanelHLS.nameOrder(native: nil, remembered: nil)
            == PanelHLS.playerNames)
        #expect(PanelHLS.offersHLS(formats: []))
        #expect(PanelHLS.offersHLS(formats: ["ts", "m3u8"]))
        #expect(!PanelHLS.offersHLS(formats: ["ts"]))
        // R96: no background panel asks beside an open stream.
        PanelPlaybackGate.begin(host: "panel.example")
        #expect(PanelPlaybackGate.isActive(host: "panel.example"))
        #expect(PanelPlaybackGate.anyActive)
        PanelPlaybackGate.end(host: "panel.example")
        #expect(!PanelPlaybackGate.isActive(host: "panel.example"))
        // R95 (BBC 1 HEVC HTTP 401): the playlist queues on the one
        // connection like every ask; names rotate only on a
        // playlist; a name is remembered only on a segment/file;
        // refusedAll marks only an exhausted playlist rotation.
        #expect(PanelHLS.queuesUpstream(serial: true, isPlaylist: true))
        #expect(PanelHLS.queuesUpstream(serial: true, isPlaylist: false))
        #expect(!PanelHLS.queuesUpstream(serial: false, isPlaylist: true))
        #expect(PanelHLS.rotatesName(isPlaylist: true))
        #expect(!PanelHLS.rotatesName(isPlaylist: false))
        #expect(!PanelHLS.remembersName(isPlaylist: true))
        #expect(PanelHLS.remembersName(isPlaylist: false))
        #expect(PanelHLS.marksRefusedAll(isPlaylist: true, namesExhausted: true))
        #expect(!PanelHLS.marksRefusedAll(isPlaylist: true, namesExhausted: false))
        #expect(!PanelHLS.marksRefusedAll(isPlaylist: false, namesExhausted: true))
        // R92 点播重构: one route decision; playlists buffer,
        // segments and movie ranges stream.
        let live = URL(string: "http://h:80/live/u/p/1.m3u8")!
        let movie = URL(string: "http://h:80/movie/u/p/1.mp4")!
        let mkv = URL(string: "http://h:80/movie/u/p/1.mkv")!
        #expect(PanelHLS.route(url: live, headers: [:], panelVOD: false) == .adapterPlaylist)
        #expect(PanelHLS.route(url: movie, headers: [:], panelVOD: true) == .adapterFile)
        #expect(PanelHLS.route(url: mkv, headers: [:], panelVOD: true) == .direct)
        #expect(PanelHLS.route(url: movie, headers: [:], panelVOD: false) == .direct)
        #expect(PanelHLS.buffersWhole(url: live))
        #expect(!PanelHLS.buffersWhole(url: movie))
        #expect(!PanelHLS.buffersWhole(url: URL(string: "http://h/s/1.ts")!))
        #expect(PanelHLS.refusalSays(Data("<html><title>Account sharing detected</title></html>".utf8))
            == "Account sharing detected")
        #expect(PanelHLS.refusalSays(Data("Unauthorized".utf8)) == "Unauthorized")
        #expect(PanelHLS.refusalSays(Data("{\"error\":1}".utf8)) == nil)
        #expect(PanelHLS.nameRefused(401) && PanelHLS.nameRefused(403)
            && PanelHLS.nameRefused(406) && PanelHLS.nameRefused(451))
        #expect(!PanelHLS.nameRefused(404) && !PanelHLS.nameRefused(200)
            && !PanelHLS.nameRefused(nil))
        let now = Date()
        // R96: two minutes — long enough to not burst, short
        // enough that a manual retry after the panel lets go of
        // the held connection reaches the other names again.
        #expect(PanelHLS.refusedAllFresh(at: now.addingTimeInterval(-60), now: now))
        #expect(!PanelHLS.refusedAllFresh(at: now.addingTimeInterval(-121), now: now))
        #expect(!PanelHLS.refusedAllFresh(at: nil, now: now))
    }

    /// R90: a pictured channel frozen while bytes still arrive is
    /// buffering, not dead — reopening it at ten seconds restarted
    /// the buffer for ever. No new bytes, or a refused segment, is.
    @Test func aFrozenClockWithBytesArrivingIsNotAStall() {
        #expect(!LiveReconnect.stallIsDead(frozenSeconds: 9, receivedAtFreeze: 100,
                                           receivedNow: 100, httpStatus: nil))
        #expect(!LiveReconnect.stallIsDead(frozenSeconds: 30, receivedAtFreeze: 100,
                                           receivedNow: 5_000_000, httpStatus: nil))
        #expect(LiveReconnect.stallIsDead(frozenSeconds: 10, receivedAtFreeze: 100,
                                          receivedNow: 100, httpStatus: nil))
        #expect(LiveReconnect.stallIsDead(frozenSeconds: 10, receivedAtFreeze: 100,
                                          receivedNow: 5_000_000, httpStatus: 401))
    }

    /// R94: Xtream and Stalker live are two one-line chains. A panel
    /// picture with a ready layer and no drawn frame is black for
    /// any codec (BBC 1 HD H.264 revealed black and no status ever
    /// showed); a listed non-HEVC panel picture is not accepted
    /// without a frame; ordinary lines keep both old signals.
    @Test func panelLiveIsOneLineAndOnlyRealFramesCount() {
        let xtream = URL(string: "http://h:80/live/u/p/1.m3u8")!
        #expect(PanelLive.kind(url: xtream, headers: [:]) == .xtream)
        #expect(PanelLive.kind(url: URL(string: "http://h/play/abc.m3u8")!,
                               headers: ["X-User-Agent": "Model: MAG250; Link: Ethernet"]) == .stalker)
        #expect(PanelLive.kind(url: URL(string: "http://h/live/1.m3u8")!, headers: [:]) == .ordinary)
        #expect(PanelLive.singleLine(kind: .xtream) && PanelLive.singleLine(kind: .stalker))
        #expect(!PanelLive.singleLine(kind: .ordinary))
        #expect(!PanelLive.frameDrawn(frameRate: 0, layerReady: true, panelLive: true))
        #expect(PanelLive.frameDrawn(frameRate: 25, layerReady: false, panelLive: true))
        #expect(PanelLive.frameDrawn(frameRate: 0, layerReady: true, panelLive: false))
        #expect(!PanelLive.playsAsListed(listedHEVC: false, panelLive: true))
        #expect(!PanelLive.playsAsListed(listedHEVC: nil, panelLive: true))
        #expect(PanelLive.playsAsListed(listedHEVC: false, panelLive: false))
        #expect(PanelLive.forwardBuffer(panelLive: true) == 6)
        #expect(PanelLive.earlyNudgeTicks == 8)
        #expect(PanelLive.forwardBuffer(panelLive: false) == nil)
        #expect(PanelLive.receivingTicks(timeout: 20) == 80)
    }

    /// R97: a panel live start that draws its first frame and
    /// freezes on it. The old watches all ended on that frame and
    /// the stall clock reset on *playing* + frame rate, so only a
    /// manual pause/play woke it. The first-frame watch judges the
    /// clock alone: frozen 2.5 s nudges, at most twice; a moving
    /// clock ends it; the viewer's pause spends nothing; and a
    /// clock still frozen at ten seconds after a nudge is dead
    /// even with bytes arriving, while an un-nudged freeze with
    /// bytes arriving is still just buffering (R90).
    @Test func firstFrameFreezeIsNudgedOnTheClockAlone() {
        var frozen = PanelLive.FirstFrameWatch()
        var outcomes: [PanelLive.FirstFrameWatch.Outcome] = []
        for _ in 0..<40 { outcomes.append(frozen.tick(position: 100, active: true)) }
        #expect(outcomes.filter { $0 == .nudge }.count == 2)
        #expect(outcomes.firstIndex(of: .nudge) == 9)
        #expect(frozen.nudges == 2)

        var moving = PanelLive.FirstFrameWatch()
        var last = PanelLive.FirstFrameWatch.Outcome.waiting
        for tick in 0..<20 { last = moving.tick(position: 100 + Double(tick) * 0.25, active: true) }
        #expect(last == .moving)
        #expect(moving.nudges == 0)

        var viewerPaused = PanelLive.FirstFrameWatch()
        for _ in 0..<40 { _ = viewerPaused.tick(position: 100, active: false) }
        #expect(viewerPaused.nudges == 0)

        // Advance, freeze, advance again: the freeze budget restarts
        // and no nudge is spent on a picture that moves.
        var hiccup = PanelLive.FirstFrameWatch()
        for tick in 0..<8 { _ = hiccup.tick(position: 100 + Double(tick) * 0.25, active: true) }
        for _ in 0..<6 { _ = hiccup.tick(position: 102, active: true) }
        #expect(hiccup.tick(position: 103.5, active: true) == .moving)
        #expect(hiccup.nudges == 0)

        #expect(LiveReconnect.stallIsDead(frozenSeconds: 10, receivedAtFreeze: 100,
                                          receivedNow: 5_000_000, httpStatus: nil,
                                          presentationFrozenAfterNudge: true))
        #expect(!LiveReconnect.stallIsDead(frozenSeconds: 10, receivedAtFreeze: 100,
                                           receivedNow: 5_000_000, httpStatus: nil,
                                           presentationFrozenAfterNudge: false))
        #expect(!LiveReconnect.stallIsDead(frozenSeconds: 9, receivedAtFreeze: 100,
                                           receivedNow: 5_000_000, httpStatus: nil,
                                           presentationFrozenAfterNudge: true))
    }
}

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
        #expect(LivePlayback.startSilentCheck(live: true, hasMultipleLines: true, localProxy: false) == 10)
        #expect(LivePlayback.startWait(live: true, hasMultipleLines: false, localProxy: false) == 25)
        #expect(LivePlayback.startSilentCheck(live: true, hasMultipleLines: false, localProxy: false) == 12)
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
        // No 20-second forward buffer asked of a live edge.
        #expect(LivePlayback.forwardBufferDuration(live: true, localProxy: false) == nil)
        #expect(LivePlayback.forwardBufferDuration(live: false, localProxy: false) == 20)
        #expect(LivePlayback.forwardBufferDuration(live: false, localProxy: true) == nil)
    }
}

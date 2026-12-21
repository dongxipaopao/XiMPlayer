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

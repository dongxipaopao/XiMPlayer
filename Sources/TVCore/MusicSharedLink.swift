import Foundation

/// A NetEase Cloud Music playlist someone shared: pasted into the music search box, the share
/// text or a bare link opens the playlist itself instead of searching for the words.
public enum MusicSharedLink {
    /// The text holds a NetEase playlist link, or a 163cn.tv short link that may be one: the
    /// share message wraps the link in the playlist's name and the app's tag.
    public static func mentionsNetEasePlaylist(_ text: String) -> Bool {
        playlistURL(in: text) != nil
    }

    /// The playlist the text's link points to, following a 163cn.tv short link first. Nil when
    /// it is not a playlist or the link could not be read.
    public static func neteasePlaylist(in text: String) async -> MusicCollection? {
        guard let id = await resolvePlaylistID(in: text) else { return nil }
        return await details(id: id)
    }

    /// Resolve and hydrate before saving: an incomplete public response is a failure, not a partial import.
    public static func neteasePlaylistWithTracks(in text: String) async throws -> (collection: MusicCollection, tracks: [MusicTrack]) {
        guard let id = await resolvePlaylistID(in: text) else { throw MusicProviderError.noMatch }
        return try await NeteaseMusicCatalog().fullPlaylist(id: id)
    }

    private static func resolvePlaylistID(in text: String) async -> String? {
        guard let url = playlistURL(in: text) else { return nil }
        if let direct = playlistID(url) { return direct }
        if isShortLink(url), let target = await follow(url) { return playlistID(target) }
        return nil
    }

    private static func urls(in text: String) -> [URL] {
        let source = text as NSString
        let regex = try! NSRegularExpression(pattern: #"https?://[^\s，。；、（）()"'<>]+"#)
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length))
            .compactMap { URL(string: source.substring(with: $0.range)) }
    }

    private static func playlistURL(in text: String) -> URL? {
        urls(in: text).first { playlistID($0) != nil || isShortLink($0) }
    }

    private static func onHost(_ url: URL, _ base: String) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return host == base || host.hasSuffix("." + base)
    }

    /// A link on NetEase's own shortener, which the share sheet produces.
    static func isShortLink(_ url: URL) -> Bool { onHost(url, "163cn.tv") }

    /// The playlist id in a music.163.com playlist URL, in any of its share forms: /playlist?id=,
    /// /m/playlist?id=, or the older #/playlist?id= fragment.
    static func playlistID(_ url: URL) -> String? {
        guard onHost(url, "music.163.com") else { return nil }
        let whole = url.absoluteString
        guard url.path.split(separator: "/").last == "playlist" || url.fragment()?.hasPrefix("/playlist?") == true, let match = whole.range(of: #"[?&]id=\d+"#, options: .regularExpression) else { return nil }
        return String(whole[match].dropFirst(4))
    }

    /// Where a short link leads: the session follows the redirect, so the response's URL is the
    /// target. Some shorteners answer only a GET, which the retry covers.
    static func follow(_ url: URL) async -> URL? {
        let head = { () -> URLRequest in
            var request = MusicHTTP.request(url, timeout: 15, headers: ["Referer": "https://music.163.com/"])
            request.httpMethod = "HEAD"
            return request
        }()
        if let (_, response) = try? await URLSession.shared.data(for: head),
           let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
           let target = response.url, target != url { return target }
        return try? await URLSession.shared.data(for: MusicHTTP.request(url, timeout: 15, headers: ["Referer": "https://music.163.com/"])).1.url
    }

    /// The playlist's name, creator and cover, so its page opens named rather than blank. One
    /// track is listed: the page reads them all itself when it opens.
    static func details(id: String) async -> MusicCollection? {
        let url = MusicHTTP.url("https://music.163.com/api/v6/playlist/detail", [("id", id), ("n", "1")])
        guard let json = try? await NeteaseMusicCatalog().neteaseJSON(url), let list = json["playlist"] else { return nil }
        return NeteaseMusicCatalog.playlist(list)
    }
}

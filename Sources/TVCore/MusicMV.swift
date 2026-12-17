import Foundation

/// Where a song's music video plays from: a direct video address a platform handed out, or a Bilibili video the
/// player opens the way the Bilibili tab does.
public enum MusicMVSource: Sendable, Equatable {
    case direct(URL, platform: MusicPlatform)
    case bilibili(bvid: String, title: String)
}

/// Finds a song's music video (#T504). Platform MVs come first, each looked up from the song's own ID or, where the
/// catalog has none, from a search that must match strictly; Bilibili's search is the last resort. Nothing is
/// returned unless there is something to play, so the player shows its MV button only for a hit.
public struct MusicMVResolver: Sendable {
    let transport: MusicTransport
    /// Looks Bilibili up; replaceable so tests need no network.
    let bilibiliSearch: @Sendable (String) async throws -> [BilibiliHit]
    static let stepTimeout: TimeInterval = 6

    public struct BilibiliHit: Sendable, Equatable {
        public var bvid: String
        public var title: String
        public var author: String
        public var duration: Double?
        public init(bvid: String, title: String, author: String, duration: Double?) {
            self.bvid = bvid; self.title = title; self.author = author; self.duration = duration
        }
    }

    public init(transport: MusicTransport = URLSessionMusicTransport()) {
        self.transport = transport
        bilibiliSearch = { keyword in try await Self.liveBilibiliSearch(keyword) }
    }

    init(transport: MusicTransport, bilibiliSearch: @escaping @Sendable (String) async throws -> [BilibiliHit]) {
        self.transport = transport
        self.bilibiliSearch = bilibiliSearch
    }

    public func resolve(_ track: MusicTrack, excluding: [MusicMVSource] = []) async -> MusicMVSource? {
        guard track.source == nil else { return nil }
        let steps: [@Sendable () async throws -> MusicMVSource?] = [
            { try await netease(track).map { MusicMVSource.direct($0, platform: .netease) } },
            { try await qq(track).map { MusicMVSource.direct($0, platform: .qq) } },
            { try await kuwo(track).map { MusicMVSource.direct($0, platform: .kuwo) } },
            { try await kugou(track).map { MusicMVSource.direct($0, platform: .kugou) } },
            { try await bilibili(track) },
        ]
        // The chain is deterministic, so a playback failure retries it with the tried sources excluded: the next
        // platform's video comes out (#T587).
        for step in steps {
            if Task.isCancelled { return nil }
            if let source = try? await MusicHTTP.withTimeout(Self.stepTimeout, step), !excluding.contains(source) { return source }
        }
        return nil
    }

    // MARK: Strict matching

    private static let rejected = ["reaction", "教学", "教程", "谱", "翻跳", "混剪", "串烧", "合集", "盘点", "歌词版", "字幕版", "伴奏", "reaction", "鬼畜"]

    /// Whether a video called `title` by `author` is this song's video: the title holds the song's name, an artist
    /// shows in the title or author, the version tags agree and a known duration is close.
    public static func accepts(title candidate: String, author: String, duration: Double?, for track: MusicTrack) -> Bool {
        let plain = candidate.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let candidateText = MusicMatching.normalize(plain)
        let song = MusicMatching.normalize(baseTitle(track.title))
        guard song.count >= 1, candidateText.contains(song) else { return false }
        let authorText = MusicMatching.normalize(author)
        let artists = track.artists.map(MusicMatching.normalize).filter { !$0.isEmpty }
        if !artists.isEmpty, !artists.contains(where: { candidateText.contains($0) || (!authorText.isEmpty && authorText.contains($0)) }) { return false }
        // Loose MV uploads often put version words after the title without brackets or a dash.
        // Read that suffix separately so words in the song's own title (such as Live Forever) do not count.
        let titleRange = plain.range(of: baseTitle(track.title), options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
        let looseTags = titleRange.map { MusicMatching.tags(inQuery: String(plain[$0.upperBound...])) } ?? []
        let outsideTitle = titleRange.map { plain.replacingCharacters(in: $0, with: " ") } ?? plain
        if MusicMatching.tags(in: outsideTitle).union(looseTags) != track.tags { return false }
        let lowered = plain.lowercased()
        if rejected.contains(where: { lowered.contains($0) }) { return false }
        if let duration, let known = track.duration, abs(duration - known) > max(20, known * 0.2) { return false }
        return true
    }

    /// "海阔天空 (Live)" → "海阔天空": the part of a title before its first bracket or dash suffix.
    static func baseTitle(_ title: String) -> String {
        var text = title
        if let range = text.range(of: "[\\(（\\[【「]", options: .regularExpression) { text = String(text[..<range.lowerBound]) }
        if let range = text.range(of: "\\s[-–—]\\s", options: .regularExpression) { text = String(text[..<range.lowerBound]) }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? title : trimmed
    }

    private static func videoURL(_ text: String?) -> URL? {
        guard let text, text.hasPrefix("http"), let url = URL(string: text.replacingOccurrences(of: "http://", with: "https://")) else { return nil }
        let ext = url.pathExtension.lowercased()
        return ["mp4", "m3u8", "mkv", "flv", "mov", "m4v"].contains(ext) ? url : nil
    }

    // MARK: NetEase

    /// NetEase's own MV: by the song's NetEase id when the track carries one. A song playing from another catalog
    /// has none, so it is looked up by title and artist with the strict match, then its id's MV the same way (#T587).
    func netease(_ track: MusicTrack) async throws -> URL? {
        if let songID = track.ids[.netease] { return try await neteaseMV(songID, for: track) }
        let keyword = track.title + " " + (track.artists.first ?? "")
        let search = try await MusicHTTP.json(transport, MusicHTTP.request(
            MusicHTTP.url("https://music.163.com/api/search/get", [("s", keyword), ("type", "1"), ("limit", "10")]), timeout: Self.stepTimeout,
            headers: ["Referer": "https://music.163.com/"]), timeout: Self.stepTimeout)
        for item in search[path: "result", "songs"]?.array ?? [] {
            guard let songID = item["id"]?.int else { continue }
            let artist = (item["artists"]?.array ?? []).compactMap { $0["name"]?.string }.joined(separator: "/")
            guard Self.accepts(title: item["name"]?.string ?? "", author: artist,
                               duration: item["duration"]?.double.map { $0 / 1000 }, for: track) else { continue }
            if let url = try await neteaseMV(String(songID), for: track) { return url }
        }
        return nil
    }

    private func neteaseMV(_ songID: String, for track: MusicTrack) async throws -> URL? {
        let detail = try await MusicHTTP.json(transport, MusicHTTP.request(
            MusicHTTP.url("https://music.163.com/api/song/detail/", [("ids", "[\(songID)]")]), timeout: Self.stepTimeout,
            headers: ["Referer": "https://music.163.com/"]), timeout: Self.stepTimeout)
        guard let mvid = detail[path: "songs"]?.array?.first?["mvid"]?.int, mvid > 0 else { return nil }
        let mv = try await MusicHTTP.json(transport, MusicHTTP.request(
            MusicHTTP.url("https://music.163.com/api/mv/detail", [("id", String(mvid)), ("type", "mp4")]), timeout: Self.stepTimeout,
            headers: ["Referer": "https://music.163.com/"]), timeout: Self.stepTimeout)
        guard let data = mv["data"], let brs = data["brs"]?.object else { return nil }
        if let name = data["name"]?.string, !Self.looseTitle(name, track) { return nil }
        return Self.bestNetease(brs)
    }

    static func bestNetease(_ brs: [String: JSONValue]) -> URL? {
        for key in brs.keys.compactMap({ Int($0) }).sorted(by: >) where key <= 1080 {
            if let url = videoURL(brs[String(key)]?.string) { return url }
        }
        return nil
    }

    /// A platform's own MV for the song needs only its name to agree.
    private static func looseTitle(_ name: String, _ track: MusicTrack) -> Bool {
        let a = MusicMatching.normalize(name), b = MusicMatching.normalize(baseTitle(track.title))
        return a.contains(b) || b.contains(a)
    }

    // MARK: QQ

    private func qqCall(_ module: String, _ method: String, _ param: [String: Any]) async throws -> JSONValue {
        let body: [String: Any] = ["comm": ["ct": 11, "cv": "1003006", "uin": "0"], "req": ["module": module, "method": method, "param": param]]
        var request = MusicHTTP.request(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!, timeout: Self.stepTimeout,
                                        headers: ["Referer": "https://y.qq.com/", "Content-Type": "application/json"])
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await MusicHTTP.json(transport, request, timeout: Self.stepTimeout)
    }

    func qq(_ track: MusicTrack) async throws -> URL? {
        guard let mid = track.ids[.qq] else { return nil }
        let detail = try await qqCall("music.pf_song_detail_svr", "get_song_detail_yqq", ["song_mid": mid])
        guard let vid = detail[path: "req", "data", "track_info", "mv", "vid"]?.string, !vid.isEmpty else { return nil }
        let urls = try await qqCall("gosrf.Stream.MvUrlProxy", "GetMvUrls", ["vids": [vid], "request_type": 10003, "addrtype": 3, "format": 264])
        return Self.qqURL(urls, vid: vid)
    }

    static func qqURL(_ json: JSONValue, vid: String) -> URL? {
        guard let entry = json[path: "req", "data", vid] else { return nil }
        for kind in ["mp4", "hls"] {
            for item in (entry[kind]?.array ?? []).reversed() {
                for link in item["freeflow_url"]?.array ?? [] {
                    if let url = videoURL(link.string) { return url }
                }
            }
        }
        return nil
    }

    // MARK: Kuwo

    func kuwo(_ track: MusicTrack) async throws -> URL? {
        let keyword = track.title + " " + (track.artists.first ?? "")
        let url = MusicHTTP.url("http://search.kuwo.cn/r.s", [("all", keyword), ("ft", "music"), ("itemset", "web_2013"), ("client", "kt"),
                                                              ("pn", "0"), ("rn", "10"), ("rformat", "json"), ("encoding", "utf8")])
        let response = try await MusicHTTP.withTimeout(Self.stepTimeout) { try await transport.send(MusicHTTP.request(url, timeout: Self.stepTimeout), limit: MusicHTTP.jsonLimit) }
        // Kuwo answers JSON with single quotes.
        guard var text = String(data: response.body, encoding: .utf8) else { return nil }
        text = text.replacingOccurrences(of: "'", with: "\"").replacingOccurrences(of: "\\\\u0026", with: "&")
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
              let list = json["abslist"]?.array else { return nil }
        for item in list {
            guard item["MVFLAG"]?.string == "1", let rid = item["MKVRID"]?.string, rid.hasPrefix("MV_"), rid != "MV_0" else { continue }
            let name = (item["SONGNAME"]?.string ?? item["NAME"]?.string ?? "").replacingOccurrences(of: "&nbsp;", with: " ")
            let artist = (item["ARTIST"]?.string ?? "").replacingOccurrences(of: "&nbsp;", with: " ")
            guard Self.accepts(title: name, author: artist, duration: item["DURATION"]?.double, for: track) else { continue }
            let anti = MusicHTTP.url("http://antiserver.kuwo.cn/anti.s", [("format", "mp4"), ("rid", rid), ("type", "convert_url"), ("response", "url")])
            let reply = try await MusicHTTP.withTimeout(Self.stepTimeout) { try await transport.send(MusicHTTP.request(anti, timeout: Self.stepTimeout), limit: 4096) }
            if let link = String(data: reply.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let video = Self.videoURL(link) { return video }
        }
        return nil
    }

    // MARK: Kugou

    func kugou(_ track: MusicTrack) async throws -> URL? {
        let keyword = track.title + " " + (track.artists.first ?? "")
        let search = try await MusicHTTP.json(transport, MusicHTTP.request(
            MusicHTTP.url("https://mobiles.kugou.com/api/v3/search/song", [("keyword", keyword), ("page", "1"), ("pagesize", "10"), ("format", "json")]),
            timeout: Self.stepTimeout), timeout: Self.stepTimeout)
        for item in search[path: "data", "info"]?.array ?? [] {
            guard let hash = item["mvhash"]?.string, !hash.isEmpty else { continue }
            guard Self.accepts(title: item["songname"]?.string ?? "", author: item["singername"]?.string ?? "",
                               duration: item["duration"]?.double, for: track) else { continue }
            let mv = try await MusicHTTP.json(transport, MusicHTTP.request(
                MusicHTTP.url("http://m.kugou.com/app/i/mv.php", [("cmd", "100"), ("hash", hash), ("ismp3", "0"), ("ext", "mp4")]),
                timeout: Self.stepTimeout), timeout: Self.stepTimeout)
            if let url = Self.kugouURL(mv) { return url }
        }
        return nil
    }

    static func kugouURL(_ json: JSONValue) -> URL? {
        guard let data = json["mvdata"]?.object else { return nil }
        for quality in ["rq", "hd", "sd", "le"] {
            guard let entry = data[quality] else { continue }
            for key in ["downurl", "backupdownurl"] {
                if let url = videoURL(entry[key]?.string) { return url }
            }
        }
        return nil
    }

    // MARK: Bilibili

    func bilibili(_ track: MusicTrack) async throws -> MusicMVSource? {
        let keyword = track.title + " " + (track.artists.first ?? "") + " MV"
        for hit in try await bilibiliSearch(keyword) where Self.accepts(title: hit.title, author: hit.author, duration: hit.duration, for: track) {
            return .bilibili(bvid: hit.bvid, title: hit.title.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
        }
        return nil
    }

    static func liveBilibiliSearch(_ keyword: String) async throws -> [BilibiliHit] {
        let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/wbi/search/type",
                                              signed: ["search_type": "video", "keyword": keyword, "page": "1"])
        return parseBilibili(reply)
    }

    static func parseBilibili(_ reply: [String: JSONValue]) -> [BilibiliHit] {
        (reply["data"]?["result"]?.array ?? []).compactMap { item in
            guard let bvid = item["bvid"]?.string, let title = item["title"]?.string else { return nil }
            return BilibiliHit(bvid: bvid, title: title, author: item["author"]?.string ?? "", duration: clock(item["duration"]?.string))
        }
    }

    /// "3:45" → 225.
    static func clock(_ text: String?) -> Double? {
        guard let text else { return nil }
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty, parts.count == text.split(separator: ":").count else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}

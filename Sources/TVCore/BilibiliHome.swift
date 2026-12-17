import Foundation

/// Bilibili's own front pages for the big-screen entry: Recommended, Popular, Ranking and the account's Subscriptions,
/// and the address a video plays from. It talks to Bilibili's public web interface directly, like the rest of
/// `BilibiliAPI`, and needs no subscription. It is an unofficial viewer, not Bilibili's own client.
public enum BilibiliHome {
    /// Where each video was left, by its part address (`aid_cid`), kept on the device so it carries on after leaving to the list (T409).
    public enum Resume {
        private static let key = "bilibiliResumePositions"
        public static func position(for address: String) -> Double? {
            let saved = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]]
            guard let value = saved?[address]?.first, value > 5 else { return nil }
            return value
        }
        /// Near the end (or finished) the video counts as watched and starts over next time.
        public static func save(_ address: String, position: Double, duration: Double) {
            var saved = (UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]]) ?? [:]
            if position < 5 || (duration > 0 && position > duration - 15) { saved[address] = nil }
            else { saved[address] = [position, Date().timeIntervalSince1970] }
            if saved.count > 300 {
                for old in saved.sorted(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) }).prefix(saved.count - 300) { saved[old.key] = nil }
            }
            UserDefaults.standard.set(saved, forKey: key)
        }
        /// `channel` set to start at its saved place.
        public static func applied(to channel: Channel) -> Channel {
            guard let part = channel.bilibiliPart, let at = position(for: part.address) else { return channel }
            return Channel(name: channel.name, group: channel.group, url: channel.url, logo: channel.logo, headers: channel.headers,
                           skipScope: channel.skipScope, historyContext: channel.historyContext, resumePosition: at,
                           subtitles: channel.subtitles, skips: channel.skips, bilibiliPart: part)
        }
    }
    public enum Category: String, CaseIterable, Sendable, Identifiable {
        case recommended, popular, ranking, subscriptions
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .recommended: L10n.text("Recommended")
            case .popular: L10n.text("Popular")
            case .ranking: L10n.text("Ranking")
            case .subscriptions: L10n.text("Subscriptions")
            }
        }
    }

    public struct Page: Sendable {
        public let videos: [Video]
        public let next: String?
    }

    /// Compatibility for callers that only need a numbered public feed.
    public static func videos(_ category: Category, page: Int = 1) async throws -> [Video] {
        try await batch(category, cursor: page > 1 ? String(page) : nil).videos
    }

    /// Public feeds use page numbers; subscriptions use the opaque offset returned by Bilibili.
    /// Rankings are a finite snapshot and must never repeat as an invented next page.
    public static func batch(_ category: Category, cursor: String? = nil) async throws -> Page {
        let page = max(1, cursor.flatMap(Int.init) ?? 1)
        switch category {
        case .popular:
            let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/popular?ps=24&pn=\(page)")
            let videos = items(reply["data"]?.object?["list"]?.array)
            return Page(videos: videos, next: videos.isEmpty ? nil : String(page + 1))
        case .ranking:
            guard cursor == nil else { return Page(videos: [], next: nil) }
            let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/ranking/v2?rid=0&type=all")
            return Page(videos: items(reply["data"]?.object?["list"]?.array), next: nil)
        case .recommended:
            let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/wbi/index/top/feed/rcmd",
                                                  signed: ["fresh_type": "4", "ps": "24", "fresh_idx": String(page), "fresh_idx_1h": String(page), "feed_version": "V8"])
            let videos = items(reply["data"]?.object?["item"]?.array)
            return Page(videos: videos, next: videos.isEmpty ? nil : String(page + 1))
        case .subscriptions:
            guard BilibiliAPI.signedIn else { throw TVError.unsupported(L10n.text("Sign in to Bilibili in Settings to see your subscriptions.")) }
            var url = URLComponents(string: "https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/all")!
            url.queryItems = [URLQueryItem(name: "type", value: "video"), URLQueryItem(name: "timezone_offset", value: "-480")]
            if let cursor { url.queryItems?.append(URLQueryItem(name: "offset", value: cursor)) }
            let reply = try await BilibiliAPI.get(url.string!)
            let data = reply["data"]?.object ?? [:]
            let videos = dynamicVideos(data)
            return Page(videos: videos, next: subscriptionCursor(data, previous: cursor))
        }
    }

    /// An UP主 the account follows, as the subscription feed shows them: the face, the name and when they last posted.
    public struct Creator: Sendable, Identifiable, Equatable {
        public let mid: Int
        public let name: String
        public let face: URL?
        public let updated: Date?
        public var id: Int { mid }
    }

    public struct CreatorPage: Sendable {
        public let creators: [Creator]
        public let next: String?
    }

    /// The UP主 of the subscription feed, newest update first, one entry each within the page. The feed is already
    /// ordered by posting time, so paging with its offset reaches older and older updates.
    public static func subscriptionCreators(cursor: String? = nil) async throws -> CreatorPage {
        guard BilibiliAPI.signedIn else { throw TVError.unsupported(L10n.text("Sign in to Bilibili in Settings to see your subscriptions.")) }
        var url = URLComponents(string: "https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/all")!
        url.queryItems = [URLQueryItem(name: "type", value: "video"), URLQueryItem(name: "timezone_offset", value: "-480")]
        if let cursor { url.queryItems?.append(URLQueryItem(name: "offset", value: cursor)) }
        let reply = try await BilibiliAPI.get(url.string!)
        let data = reply["data"]?.object ?? [:]
        var seen = Set<Int>()
        let creators = (data["items"]?.array ?? []).compactMap(\.object).compactMap { item -> Creator? in
            guard let author = item["modules"]?.object?["module_author"]?.object,
                  let mid = author["mid"]?.int, mid > 0, seen.insert(mid).inserted else { return nil }
            let name = author["name"]?.string ?? ""
            guard !name.isEmpty else { return nil }
            let stamp = author["pub_ts"]?.int.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            return Creator(mid: mid, name: name, face: BilibiliAPI.picture(author["face"]), updated: stamp)
        }
        return CreatorPage(creators: creators, next: subscriptionCursor(data, previous: cursor))
    }

    /// The video posts of a dynamic feed's reply, in the order Bilibili lists them (newest first).
    static func dynamicVideos(_ data: [String: JSONValue]) -> [Video] {
        (data["items"]?.array ?? []).compactMap(\.object).compactMap { item -> Video? in
            let modules = item["modules"]?.object
            guard let archive = modules?["module_dynamic"]?.object?["major"]?.object?["archive"]?.object,
                  let id = archive["bvid"]?.string, !id.isEmpty else { return nil }
            let owner = modules?["module_author"]?.object?["name"]?.string ?? ""
            let views = archive["stat"]?.object?["play"]?.string ?? ""
            let remarks = [archive["duration_text"]?.string ?? "", owner, views.isEmpty ? "" : views + L10n.text(" views")].filter { !$0.isEmpty }.joined(separator: " · ")
            return Video(id: id, name: HTMLText.name(archive["title"]?.string ?? id), poster: BilibiliAPI.picture(archive["cover"]),
                         posterHeaders: Bilibili.mediaHeaders, remarks: remarks)
        }
    }

    /// One followed UP主's own videos, newest first, paged with Bilibili's offset like the subscription feed.
    public static func creatorBatch(mid: Int, cursor: String? = nil) async throws -> Page {
        var url = URLComponents(string: "https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/space")!
        url.queryItems = [URLQueryItem(name: "host_mid", value: String(mid)), URLQueryItem(name: "timezone_offset", value: "-480")]
        if let cursor { url.queryItems?.append(URLQueryItem(name: "offset", value: cursor)) }
        let reply = try await BilibiliAPI.get(url.string!)
        let data = reply["data"]?.object ?? [:]
        return Page(videos: dynamicVideos(data), next: subscriptionCursor(data, previous: cursor))
    }

    static func subscriptionCursor(_ data: [String: JSONValue], previous: String?) -> String? {
        guard case .bool(true) = data["has_more"], let offset = data["offset"]?.string,
              !offset.isEmpty, offset != previous else { return nil }
        return offset
    }

    private static func items(_ list: [JSONValue]?) -> [Video] {
        (list ?? []).compactMap(\.object).compactMap { item in
            guard let id = item["bvid"]?.string, !id.isEmpty else { return nil }
            if let goto = item["goto"]?.string, goto != "av" { return nil }
            let seconds = item["duration"]?.int ?? 0
            let clock = seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
            let views = item["stat"]?.object?["view"]?.int
            let remarks = [seconds > 0 ? clock : "", item["owner"]?.object?["name"]?.string ?? "",
                           views.map { BilibiliAPI.count($0) + L10n.text(" views") } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            // A title that strips to nothing left the card's cover placeholder and an empty caption reading as a hole
            // in the grid (user 23:18, T458): fall back to the bvid so the card always shows something.
            let title = HTMLText.name(item["title"]?.string ?? "")
            return Video(id: id, name: title.isEmpty ? id : title, poster: BilibiliAPI.picture(item["pic"]),
                         posterHeaders: Bilibili.mediaHeaders, remarks: remarks)
        }
    }

    /// What plays for a video's first part: Bilibili's own single-file stream, with the headers its CDN needs.
    /// `quality` is Bilibili's qn: 80 (1080p) for playback, where Bilibili gives the best it has up to that (a signed-out
    /// viewer, or an account without membership, gets 720p or less for most videos); lower for a card's muted preview (T298).
    /// From 64 up the video comes as DASH when Bilibili answers with it, every quality up to 1080p in one stream that
    /// the player's Quality menu switches between; a single file otherwise.
    public static func channel(bvid: String, title: String, quality: Int = 80) async throws -> Channel {
        // A video resolved a moment ago (a focused card's prefetch, the queue's next video) is reused: opening one costs
        // several requests in a row, which is the wait after a tap (T408). Stream addresses last hours; 10 minutes is kept.
        let key = "\(bvid)#\(quality)"
        if let task = resolveCache.task(for: key) {
            if let channel = try? await task.value { return channel }
            resolveCache.drop(key, task)
        }
        let task = Task { try await resolveChannel(bvid: bvid, title: title, quality: quality) }
        resolveCache.store(task, for: key)
        do { return try await task.value } catch { resolveCache.drop(key, task); throw error }
    }

    /// Starts resolving `bvid` ahead of a tap; the result waits in the cache. Failures are dropped quietly.
    public static func prefetch(bvid: String, title: String) {
        Task { _ = try? await channel(bvid: bvid, title: title) }
    }

    private static let resolveCache = ResolveCache()

    private final class ResolveCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (task: Task<Channel, Error>, at: Date)] = [:]
        func task(for key: String) -> Task<Channel, Error>? {
            lock.lock(); defer { lock.unlock() }
            guard let entry = entries[key], Date().timeIntervalSince(entry.at) < 600 else { entries[key] = nil; return nil }
            return entry.task
        }
        func store(_ task: Task<Channel, Error>, for key: String) {
            lock.lock(); defer { lock.unlock() }
            if entries.count > 40 { entries = entries.filter { Date().timeIntervalSince($0.value.at) < 600 } }
            entries[key] = (task, Date())
        }
        func drop(_ key: String, _ task: Task<Channel, Error>) {
            lock.lock(); defer { lock.unlock() }
            if entries[key]?.task == task { entries[key] = nil }
        }
    }

    private static func resolveChannel(bvid: String, title: String, quality: Int) async throws -> Channel {
        let view = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/view?bvid=" + (bvid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? bvid))
        guard let data = view["data"]?.object, let aid = data["aid"]?.int, let cid = data["cid"]?.int ?? data["pages"]?.array?.first?.object?["cid"]?.int, aid > 0, cid > 0 else {
            throw TVError.unsupported(L10n.text("Bilibili refused the request. Try again later."))
        }
        // Only the desktop platform answers with DASH, which carries 1080p: `html5` is capped at a 720p single file (this
        // is why even a signed-in account stopped at 720p). The DASH answer counts when it reaches 720p or more; a
        // signed-out viewer gets 480p at most from it, and then the single 720p file below is the better stream.
        if quality >= 64,
           let dashReply = try? await BilibiliAPI.get("https://api.bilibili.com/x/player/wbi/playurl",
                                                      signed: ["bvid": bvid, "cid": String(cid), "qn": String(quality), "fnval": "4048", "fnver": "0", "fourk": "0", "platform": "pc", "high_quality": "1"]),
           let dash = dashReply["data"]?.object?["dash"]?.object {
            let play = dashPlay(dash)
            let best = play["video"]?.array?.compactMap { $0.object?["id"]?.int }.max() ?? 0
            if best >= 64, let master = (try? await DashStreams.stream(play, headers: Bilibili.mediaHeaders)) ?? nil {
                let name = HTMLText.name(data["title"]?.string ?? title)
                return Channel(name: name.isEmpty ? title : name, group: L10n.text("Bilibili"), url: master, headers: Bilibili.mediaHeaders,
                               bilibiliPart: BilibiliAPI.Part(address: "\(aid)_\(cid)"))
            }
        }
        let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/player/wbi/playurl",
                                              signed: ["bvid": bvid, "cid": String(cid), "qn": String(quality), "fnval": "1", "fnver": "0", "fourk": "0", "platform": "html5", "high_quality": "1"])
        guard let text = reply["data"]?.object?["durl"]?.array?.first?.object?["url"]?.string, let url = URL(string: text) else {
            throw TVError.unsupported(L10n.text("Bilibili gave no stream for this video."))
        }
        let name = HTMLText.name(data["title"]?.string ?? title)
        return Channel(name: name.isEmpty ? title : name, group: L10n.text("Bilibili"), url: url, headers: Bilibili.mediaHeaders,
                       bilibiliPart: BilibiliAPI.Part(address: "\(aid)_\(cid)"))
    }

    /// Bilibili's `dash` as the player's DASH reader wants it: each file with its addresses and byte ranges. Video above 1080p
    /// (1080P+, 4K, HDR, 8K) is left out, so the stream starts at 1080p as asked, and the Quality menu lists 1080p and below.
    static func dashPlay(_ dash: [String: JSONValue]) -> [String: JSONValue] {
        func files(_ list: [JSONValue]?, video: Bool) -> JSONValue {
            .array((list ?? []).compactMap(\.object).compactMap { item -> JSONValue? in
                guard let id = item["id"]?.int, !video || id <= 80 else { return nil }
                let base = item["baseUrl"]?.string ?? item["base_url"]?.string
                let backups = (item["backupUrl"] ?? item["backup_url"])?.array?.compactMap(\.string) ?? []
                let urls = ([base].compactMap { $0 } + backups).map { JSONValue.string($0) }
                let segment = (item["SegmentBase"] ?? item["segment_base"])?.object
                guard !urls.isEmpty, let initialization = (segment?["Initialization"] ?? segment?["initialization"])?.string,
                      let index = (segment?["indexRange"] ?? segment?["index_range"])?.string else { return nil }
                var out: [String: JSONValue] = ["id": .number(Double(id)), "urls": .array(urls), "initialization": .string(initialization),
                                                "indexRange": .string(index), "codecs": .string(item["codecs"]?.string ?? "")]
                if let bandwidth = item["bandwidth"]?.int { out["bandwidth"] = .number(Double(bandwidth)) }
                if let width = item["width"]?.int { out["width"] = .number(Double(width)) }
                if let height = item["height"]?.int { out["height"] = .number(Double(height)) }
                if let rate = item["frameRate"]?.string ?? item["frame_rate"]?.string { out["frameRate"] = .string(rate) }
                return .object(out)
            })
        }
        var out: [String: JSONValue] = ["video": files(dash["video"]?.array, video: true), "audio": files(dash["audio"]?.array, video: false)]
        if let seconds = dash["duration"]?.int { out["duration"] = .string(String(seconds)) }
        return out
    }

    /// A work's trailer someone posted, searched by name and played through the same stream API as the
    /// section. Free and reachable where Douban has no trailer and IMDb is blocked. Nil when the search
    /// or Bilibili's risk control refuses.
    public static func trailer(keyword: String) async -> Channel? {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return nil }
        guard let reply = try? await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/wbi/search/type",
                                                     signed: ["search_type": "video", "keyword": keyword, "page": "1"]),
              let bvid = trailerBVID(reply["data"]?.object?["result"]?.array ?? []) else { return nil }
        // T369: quality 32 (480p) is below 64, so the answer is one plain https file. From 64 up it is a DASH master on the
        // custom tvbox-dash scheme (T334/T335), which the https check in the trailer resolver refused: no trailer button.
        return try? await channel(bvid: bvid, title: "", quality: 32)
    }

    /// The search result most likely to be the trailer: the first video whose title says so, else the
    /// first video at all (the keyword already names it).
    static func trailerBVID(_ results: [JSONValue]) -> String? {
        let videos = results.compactMap { $0.object }.filter { !($0["bvid"]?.string ?? "").isEmpty }
        let named = videos.filter { item in
            // Search results highlight the keyword with <em> tags; plain strips them first.
            let title = HTMLText.plain(item["title"]?.string ?? "")
            return title.contains("预告") || title.localizedCaseInsensitiveContains("trailer") || title.localizedCaseInsensitiveContains("teaser")
        }
        return (named.first ?? videos.first)?["bvid"]?.string
    }
}

import Foundation

/// A public Telegram channel as a source of its own, read from Telegram's public preview
/// (`t.me/s/<channel>`) without signing in: the viewer adds the channel's address
/// (`https://t.me/<channel>`) as a subscription, and its posts list as titles. A post's
/// episodes are the video it carries, the episode-range links into its comment thread
/// (short-drama channels post one range per comment), and any external "main line" link;
/// playback resolves a comment or embed page to its direct video address when the public
/// page carries one, and otherwise hands the page to the usual web detection. Private
/// channels and invite links have no public preview and are not accepted.
public enum TelegramSource {
    public static let keyPrefix = "builtin.telegram."
    static let api = "csp_YingxiaTelegram"
    static let officialHosts: Set<String> = ["t.me", "telegram.me", "telegram.dog", "www.t.me"]
    /// A complete browser user agent for preview pages and their video. The shared
    /// `HTTPClient.userAgent` is a truncated string with no browser token, which
    /// bot checks in front of some mirrors (tg.gendago.cc sits behind one) refuse
    /// while the same page opens in a browser.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
    /// The headers a preview read carries: a browser navigating, in Chinese
    /// first. Some mirrors' bot checks and Telegram's own preview both answer
    /// differently to a bare request with no `Accept`/`Accept-Language` than
    /// to the browser the user agent claims to be; the referer stays the site
    /// being asked, never t.me's sent to a mirror.
    static func requestHeaders(referer: String) -> [String: String] {
        ["User-Agent": userAgent, "Referer": referer,
         "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
         "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"]
    }
    /// Where the channel's preview is read: Telegram's own site, or the web mirror the viewer gave (reachable without a VPN).
    static func origin(of url: URL) -> String {
        guard let host = url.host()?.lowercased(), !officialHosts.contains(host) else { return "t.me" }
        return host
    }

    /// The public channel a Telegram address names: `t.me/<channel>`, its preview
    /// `t.me/s/<channel>`, or a post in it. Invite links (`t.me/+…`, `t.me/joinchat/…`)
    /// and private channels (`t.me/c/…`) name none.
    public static func channel(_ url: URL) -> String? {
        guard let host = url.host()?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        if !officialHosts.contains(host) {
            // A web mirror of the public preview (`https://tg.example.com/s/<channel>`): only the preview's own address shape.
            guard url.scheme?.lowercased() == "https", parts.count == 2, parts[0].lowercased() == "s" else { return nil }
            let candidate = parts[1].hasPrefix("@") ? String(parts[1].dropFirst()) : parts[1]
            return isUsername(candidate) ? candidate : nil
        }
        guard let first = parts.first else { return nil }
        let rawCandidate: String
        if first.lowercased() == "s" {
            guard parts.count >= 2 else { return nil }
            rawCandidate = parts[1]
        } else {
            rawCandidate = first
        }
        let candidate = rawCandidate.hasPrefix("@") ? String(rawCandidate.dropFirst()) : rawCandidate
        return isUsername(candidate) ? candidate : nil
    }

    /// The channel one written form names, in the spelling it was written with: a bare id,
    /// `@name`, `t.me/name`, `https://telegram.me/s/name/`, a post address, or a mirror's
    /// `https://host/s/name`. Trailing slashes and a query/fragment do not change the channel.
    /// Nil for anything else (invite/private links included), so callers never guess.
    public static func channelName(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        if value.hasPrefix("@") {
            let name = String(value.dropFirst())
            return isUsername(name) ? name : nil
        }
        if isUsername(value) { return value }
        // A bare official address (`t.me/name`) has no scheme for `channel(_:)` to read.
        if let url = try? WebAddress.resolve(typed: value), let name = channel(url) { return name }
        return nil
    }

    /// The identity two spellings of one channel share: the username lowercased
    /// (Telegram usernames are case-insensitive). Nil when `text` names no channel.
    /// An address only counts on Telegram's own hosts, as `@name`/a bare id, or on a
    /// known preview mirror: an ordinary subscription that happens to live at
    /// `https://example.com/s/SomeName` is a configuration, not this channel, and
    /// must never be deduplicated away against it.
    public static func identity(ofAddress text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") || isUsername(value) { return channelName(value)?.lowercased() }
        guard let url = try? WebAddress.resolve(typed: value), let host = url.host()?.lowercased() else { return nil }
        let mirrors = Set(defaultProxies.compactMap { URL(string: $0)?.host()?.lowercased() })
        guard officialHosts.contains(host) || mirrors.contains(host) else { return nil }
        return channel(url)?.lowercased()
    }

    /// Channel names with repeats dropped, first spelling and order kept: `Foo`, `@foo`
    /// and `https://t.me/FOO/` are one channel. A name that names no channel is kept
    /// as written (exact repeats still dropped), so saved lists lose nothing unrecognised.
    public static func deduplicatedChannels(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.compactMap { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let shown = channelName(trimmed) ?? trimmed
            let identity = channelName(trimmed)?.lowercased() ?? "raw:" + trimmed
            return seen.insert(identity).inserted ? shown : nil
        }
    }

    /// The channels a typed entry names when it lists channels the quick way (T540): ids or addresses split by commas, spaces or
    /// new lines, `@name`, `t.me/name`, `t.me/s/name`, or one address followed by more ids (`https://t.me/A,B,C`).
    /// Order kept, repeats dropped. nil when the entry is not such a list (one ordinary address, anything else), so the
    /// usual import handles it.
    public static func channels(typed text: String) -> [String]? {
        let tokens = text.components(separatedBy: CharacterSet(charactersIn: ",，、;；").union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        var found: [String] = []
        for token in tokens {
            guard let name = channelName(token) else { return nil }
            if !found.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { found.append(name) }
        }
        // One full address is the ordinary path (it keeps the address as typed, mirror host
        // included); a lone id or @name (a trailing slash aside) is new here.
        if tokens.count == 1, tokens[0].contains(".") { return nil }
        return found
    }

    /// A subscription holding just this channel's source.
    public static func subscription(_ channel: String, origin: URL) -> Subscription {
        Subscription(origin: origin, importedAt: Date(), sites: [site(channel, host: Self.origin(of: origin))], lives: [], raw: [:])
    }

    public static let searchKey = "builtin.telegramsearch"
    /// The built-in 「频道搜索」 entry: type a channel name, @name or t.me link and browse
    /// its public preview without joining or subscribing.
    public static func searchSite() -> Site {
        let raw: [String: JSONValue] = ["key": .string(searchKey), "name": .string("频道搜索"), "type": .number(3),
                                        "api": .string(api), "searchable": .number(0), "quickSearch": .number(0)]
        return Site(key: searchKey, name: "频道搜索", type: 3, api: api, raw: raw)
    }

    /// A channel to browse without joining: its ordinary source, not added to subscriptions.
    public static func browseSite(_ channel: String) -> Site { site(channel) }

    public struct ChannelInfo: Equatable, Sendable, Identifiable {
        public let channel: String
        public let title: String
        public let posts: Int
        public var id: String { channel }
    }

    /// Whether a public channel exists and what it is called, from its preview page.
    public static func lookup(_ channel: String, http: HTTPClient = HTTPClient()) async throws -> ChannelInfo {
        try await lookup(channel, http: http, proxies: proxies())
    }

    static func lookup(_ channel: String, http: HTTPClient, proxies: [String]) async throws -> ChannelInfo {
        let html = try await previewHTML(channel: channel, host: "t.me", http: http, proxies: proxies)
        let found = posts(in: html, channel: channel)
        if found.isEmpty, let signedIn = await signedInPosts(channel: channel, page: 1, query: nil), !signedIn.isEmpty {
            return ChannelInfo(channel: channel, title: channel, posts: signedIn.count)
        }
        guard !found.isEmpty else { throw emptyPreviewError(channel: channel, html: html) }
        var title = first("<title>([^<]+)</title>", in: html) ?? channel
        title = HTMLText.plain(title).replacingOccurrences(of: " – Telegram", with: "")
            .replacingOccurrences(of: " - Telegram", with: "")
            .replacingOccurrences(of: "Telegram: View @\(channel)", with: channel)
            .replacingOccurrences(of: "Telegram: Contact @\(channel)", with: channel)
            .trimmingCharacters(in: .whitespaces)
        return ChannelInfo(channel: channel, title: title.isEmpty ? channel : title, posts: found.count)
    }

    static func site(_ channel: String, host: String = "t.me") -> Site {
        let key = keyPrefix + channel.lowercased(), name = "@\(channel)"
        var ext: [String: JSONValue] = ["channel": .string(channel)]
        if host != "t.me" { ext["host"] = .string(host) }
        let raw: [String: JSONValue] = ["key": .string(key), "name": .string(name), "type": .number(3), "api": .string(api),
                                        "searchable": .number(1), "quickSearch": .number(1),
                                        "ext": .object(ext)]
        return Site(key: key, name: name, type: 3, api: api, raw: raw)
    }

    /// The channel a Telegram source browses, however its entry spells it: the ext's
    /// `channel` (`Foo`, `@foo`, a t.me address), a string ext naming the channel, the
    /// `builtin.telegram.<channel>` key (any case, a merge's `@tag` suffix aside), or —
    /// for an entry running this source's own api — an `@name`/`t.me/name` title.
    /// A source with none of that evidence is not claimed as a channel.
    public static func channel(of site: Site) -> String? {
        if let channel = site.raw["ext"]?.object?["channel"]?.string, let name = channelName(channel),
           site.key.lowercased().hasPrefix(keyPrefix) || site.api == api
            || channel.hasPrefix("@") || channel.lowercased().contains("t.me/") {
            return name
        }
        if site.key.lowercased().hasPrefix(keyPrefix) {
            // A merged repeat may carry the merge's rename (`builtin.telegram.foo@a1b2c3`).
            let suffix = String(site.key.dropFirst(keyPrefix.count))
            if let name = channelName(String(suffix.split(separator: "@").first ?? "")) { return name }
        }
        if let ext = site.raw["ext"]?.string, ext.lowercased().contains("t.me/"),
           let name = channelName(ext) { return name }
        guard site.api == api else { return nil }
        if let ext = site.raw["ext"]?.string, let name = channelName(ext) { return name }
        let title = site.name.hasPrefix("Telegram ") ? String(site.name.dropFirst("Telegram ".count)) : site.name
        if title.hasPrefix("@") || title.lowercased().contains("t.me/") { return channelName(title) }
        return nil
    }

    /// What makes two entries the same Telegram-group channel, for deduplication:
    /// one public channel however spelled, the one 「盘搜」, or the one 「频道搜索」.
    /// Nil for every other source, which deduplication never touches.
    public static func identity(of site: Site) -> String? {
        if site.isPanSou { return PanSouSource.key }
        if site.isTelegramSearch { return searchKey }
        if let channel = channel(of: site) { return keyPrefix + channel.lowercased() }
        // This source's own api with no channel named is a copy of 「频道搜索」.
        if site.api == api { return searchKey }
        return nil
    }

    /// `sites` with each Telegram-group channel once: the first spelling, in its
    /// first place, with its own name/host/ext; later spellings of the same channel
    /// (and repeat 「盘搜」/「频道搜索」 entries) drop. Other sources pass through
    /// untouched, repeats included, and the order of what stays is the order given.
    public static func deduplicated(_ sites: [Site]) -> [Site] {
        var seen = Set<String>()
        return sites.filter { site in
            guard let identity = identity(of: site) else { return true }
            return seen.insert(identity).inserted
        }
    }

    /// The host a Telegram source reads its preview from.
    public static func host(of site: Site) -> String {
        if let host = site.raw["ext"]?.object?["host"]?.string, !host.isEmpty, !host.contains("/") { return host }
        return "t.me"
    }

    /// The setting behind the source menu's "Hide Promotional Posts".
    public static let hidePromoKey = "telegram.hidePromo"

    /// Promotion posts are hidden unless the user switched that off (T555: on by default).
    static var hidesPromo: Bool { UserDefaults.standard.object(forKey: hidePromoKey) as? Bool ?? true }

    /// Advertising and promotion posts: ad and sponsorship wording, or a post with nothing to play whose text only points elsewhere.
    static func isPromo(_ post: Post) -> Bool {
        // A resource post (structured title, drive links) stays even when its footer
        // carries an ad line (vip115hot appends a USDT ad to every post).
        if !post.links.isEmpty, structured(post.text).title != nil { return false }
        let text = post.text.lowercased()
        let words = ["广告", "推广", "赞助", "招商", "代理", "开户", "博彩", "彩票", "棋牌", "返水", "充值", "加盟", "合作联系", "商务合作", "广告位", "sponsored", "advertisement"]
        if words.contains(where: { text.contains($0) }) { return true }
        // Betting-site posts (the sample channel Macau_movie): their own vocabulary, and posts with no words at all.
        let betting = ["usdt", "u存u取", "返水", "反水", "注册送", "体验金", "出款", "提款", "担保", "爆庄", "限红", "国际娱乐", "赔率", "pc28", "盘总", "大玩家", "爆奖", "vip等级", "信誉台", "全网最大", "存取款", "电子爆率", "真人视讯"]
        if betting.contains(where: { text.contains($0) }) { return true }
        let weak = ["红包", "平台", "老板", "储备金", "官方网址", "专用域名", "客服", "体育"]
        if weak.filter({ text.contains($0) }).count >= 2 { return true }
        // A bot's start link ("t.me/kuai?start=…") with nothing to play is a bot ad (T555).
        if post.video == nil, post.links.isEmpty, text.contains("?start=") { return true }
        if post.video == nil, post.links.isEmpty, !text.contains(where: { $0.isLetter || $0.isNumber }) { return true }
        return post.video == nil && post.links.isEmpty && (text.contains("http://") || text.contains("https://"))
    }

    /// The tag a music post carries (`vod_tag`), so its detail page and the music player know it.
    public static let musicTag = "音乐"

    /// A music channel's post: an album or single shared as audio files, not a film. Music
    /// channels write it plainly — 「名称：U2 - 2026 - Carnaval De Luz (FLAC 24bit 48kHz)」,
    /// 「标签：#无损音乐 #音乐」 — so a music hashtag, a 标签 line naming music, an audio
    /// format beside an album word, or a direct audio link marks it. A post carrying its
    /// own video and no drive link is a video post whatever its text says (an MV, a concert
    /// clip), and film wording without a format stays a film.
    static func isMusicPost(_ post: Post) -> Bool {
        if post.audio { return true }
        if post.video != nil, post.links.isEmpty { return false }
        let text = (post.title + "\n" + post.text).lowercased()
        if post.links.contains(where: { CloudFile.isAudioTrack(URL(string: $0.url)?.lastPathComponent ?? $0.url) }) { return true }
        let tags = ["#无损音乐", "#音乐", "#music", "#flac", "#专辑", "#单曲", "#lossless"]
        if tags.contains(where: { text.contains($0) }) { return true }
        for line in text.components(separatedBy: "\n") where line.hasPrefix("标签") || line.hasPrefix("標籤") {
            if line.contains("音乐") || line.contains("music") || line.contains("无损") { return true }
        }
        let formats = ["flac", "mp3", "m4a", "wav", "ape", "dsd", "无损", "24bit", "24-bit", "qobuz", "hires", "hi-res"]
        let albumWords = ["专辑", "單曲", "单曲", "album", "single", "ep ", "音乐", "歌曲", "歌手", "乐队", "樂隊"]
        return formats.contains(where: { text.contains($0) }) && albumWords.contains(where: { text.contains($0) })
    }

    /// Whether a post matches a search query: every query word appears in
    /// its title or text, ignoring case, spaces and punctuation.
    static func matches(_ query: String, _ post: Post) -> Bool {
        func normalized(_ text: String) -> String {
            String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }
        let haystack = normalized(post.title + " " + post.text)
        let words = query.split(whereSeparator: { $0.isWhitespace }).map { normalized(String($0)) }.filter { !$0.isEmpty }
        return !words.isEmpty && words.allSatisfy { haystack.contains($0) }
    }

    /// Answers a spider request (`play`, `ids`, `wd`, or the home page) in TVBox's JSON.
    static func request(_ site: Site, params: [String: String], http: HTTPClient) async throws -> [String: JSONValue] {
        guard let channel = channel(of: site) else { throw TVError.invalidURL }
        let mirror = host(of: site)
        if let address = params["play"] { return try await play(address, host: mirror, http: http) }
        if let ids = params["ids"], let id = Int(ids) {
            let fields = try details(try await post(channel: channel, id: id, host: mirror, http: http), channel: channel, host: mirror)
            return ["list": .array([.object(await expandDriveShares(fields))])]
        }
        let page = max(1, Int(params["pg"] ?? "") ?? 1)
        let query = params["wd"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !(query?.isEmpty ?? true)
        // Telegram searches the channel's whole history with `?q=`; every page keeps it, so `pg` walks the matches.
        let fetched = try await posts(channel: channel, page: page, query: searching ? query : nil, host: mirror, http: http)
        var shown = hidesPromo ? fetched.filter { !isPromo($0) } : fetched
        // Some mirrors ignore ?q= and answer a search with the latest posts;
        // only posts actually matching the query may show as search results.
        if searching, let query { shown = shown.filter { matches(query, $0) } }
        // A channel whose every post trips the promo filter still browses: show them all
        // rather than an empty channel (some resource channels append ads to every post).
        if shown.isEmpty, !fetched.isEmpty, !searching { shown = fetched }
        let pageCount = Double(fetched.isEmpty ? page : 1000)
        if searching { return ["list": .array(shown.map { .object(videoFields($0)) }), "pagecount": .number(pageCount)] }
        if page == 1, fetched.isEmpty {
            throw TVError.unsupported(L10n.text("This Telegram channel's public preview is empty. Only public channels can be added, and some public channels do not show their posts in the web preview."))
        }
        // No category chips for a channel (R51): the list itself is newest first,
        // so a 推荐/最新 pair only repeated the same order behind two taps.
        return ["class": .array([]),
                "list": .array(shown.sorted { $0.id > $1.id }.map { .object(videoFields($0)) }), "pagecount": .number(pageCount)]
    }

    // MARK: - Video feed (T559)

    /// A channel post that carries a directly playable video, for the channel's swipe feed.
    public struct FeedPost: Equatable, Sendable {
        public let id: Int
        public let title: String
        public let date: String
        /// The video's direct address as the preview page gave it: fresh, but its token does expire, so a post
        /// opened much later than its page was read may need the page re-read (a failed feed video moves on).
        public let video: String
        public init(id: Int, title: String, date: String, video: String) { self.id = id; self.title = title; self.date = date; self.video = video }
    }

    /// One preview page's video posts, newest first. `before` walks to older pages (pass the previous answer's
    /// `oldest`); the answer's `oldest` is the next page's cursor, nil at the channel's beginning. Only posts with a
    /// directly playable video are listed; the promotion filter applies as it does to the channel's page.
    public static func feed(channel: String, host: String = "t.me", before: Int? = nil, http: HTTPClient = HTTPClient()) async throws -> (posts: [FeedPost], oldest: Int?) {
        var items: [URLQueryItem] = []
        if let before { items.append(URLQueryItem(name: "before", value: String(before))) }
        let html: String
        if before == nil {
            html = try await previewHTML(channel: channel, host: host, http: http)
        } else {
            html = try await fetchPage("s/\(channel)", query: items, host: host, http: http)
        }
        let page = Array(posts(in: html, channel: channel).reversed())
        if page.isEmpty, pageKind(html) == .join || pageKind(html) == .other {
            // Withheld preview: the signed-in reader lists the same feed,
            // its videos resolved to loopback streams that download as played.
            if let provider = TelegramSignedIn.provider, await provider.isReady(),
               let signedIn = try? await provider.posts(channel: channel, beforeID: before, query: nil) {
                let videos = signedIn.map(post(from:)).filter { $0.video != nil && !$0.audio && (!hidesPromo || !isPromo($0)) }
                var feed: [FeedPost] = []
                for post in videos {
                    guard let url = try? await provider.playVideo(address: post.video!) else { continue }
                    feed.append(FeedPost(id: post.id, title: post.title, date: post.date, video: url.absoluteString))
                }
                return (feed, signedIn.last?.id)
            }
            if before == nil { throw withheldError(channel: channel) }
            return ([], nil)
        }
        let shown = page.filter { $0.video != nil && !$0.audio && (!hidesPromo || !isPromo($0)) }
        return (shown.map { FeedPost(id: $0.id, title: $0.title, date: $0.date, video: $0.video!) }, page.last?.id)
    }

    /// One post as a feed post, when it carries a directly playable video; nil when it doesn't, so a net-disk-only
    /// post keeps its ordinary detail page (T559: a waterfall card's tap plays straight into the feed).
    public static func feedPost(channel: String, id: Int, host: String = "t.me", http: HTTPClient = HTTPClient()) async -> FeedPost? {
        guard let post = try? await post(channel: channel, id: id, host: host, http: http), let video = post.video, !post.audio else { return nil }
        return FeedPost(id: post.id, title: post.title, date: post.date, video: video)
    }

    /// The channel a feed post plays as: its direct video address with the headers the CDN wants. The feed's swipe
    /// and queue behaviour keys off `telegramPost`.
    public static func feedChannel(_ post: FeedPost, channel: String, host: String = "t.me") -> Channel? {
        guard let url = URL(string: post.video) else { return nil }
        var result = Channel(name: post.title, group: "@\(channel)", url: url,
                             headers: ["Referer": "https://\(host)/", "User-Agent": userAgent])
        result.telegramPost = TelegramPost(channel: channel, id: post.id)
        return result
    }

    /// A direct media address plays as-is. A Telegram embed or comment page is read for the
    /// video address it carries, so playback stays in the app; a page without one (an
    /// external line, or a video too large for the public widget) goes to web detection.
    private static func play(_ address: String, host: String = "t.me", http: HTTPClient) async throws -> [String: JSONValue] {
        // A line with no usable address (empty, or not http(s)) says so, instead of "Enter a valid HTTP or HTTPS URL".
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        // A signed-in post's own video: downloads through MTProto and plays while it downloads.
        if TelegramSignedIn.isVideoAddress(trimmed) {
            guard let provider = TelegramSignedIn.provider, await provider.isReady() else {
                throw TVError.unsupported(L10n.text("Sign in to Telegram in Account → Telegram Sign-in Browsing first, then play this video again."))
            }
            let url = try await provider.playVideo(address: trimmed)
            return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
        }
        if trimmed.isEmpty || !(trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://")) {
            Diagnostics.shared.record(.info, "telegram", "line has no playable address: \(trimmed.prefix(80))")
            throw TVError.unsupported(L10n.text("This episode has no playable link in the post."))
        }
        // A Xunlei share plays through the viewer's own sign-in (no membership): restore + original link.
        if XunleiShare.address(trimmed) != nil {
            let url = try await XunleiShare.play(trimmed)
            return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
        }
        if QuarkShare.address(address) != nil { return try await playQuark(address) }
        if let link = Yun139Share.address(address) { return try await playYun139(link) }
        if let url = URL(string: address), let link = BaiduShareLink(url: url) { return try await playBaidu(link) }
        let header: JSONValue = .object(["Referer": .string("https://\(host)/"), "User-Agent": .string(userAgent)])
        if CatalogClient.isDirectMedia(address) { return ["parse": .number(0), "url": .string(address), "header": header] }
        if let url = try? WebAddress.resolve(address), let html = try? await fetchAddress(url, host: host, http: http), let video = video(in: html) {
            return ["parse": .number(0), "url": .string(video), "header": header]
        }
        return ["parse": .number(1), "url": .string(address), "header": header]
    }

    /// A Baidu share link plays straight from the share, with nothing saved to the viewer's drive.
    private static func playBaidu(_ link: BaiduShareLink) async throws -> [String: JSONValue] {
        do {
            let url = try await BaiduFiles.shared.shareStream(from: link)
            return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
        } catch CloudFilesError.signInRequired(_) {
            throw TVError.unsupported(L10n.text("Sign in to Baidu Netdisk under Cloud Drive Accounts first, then play this line again."))
        }
    }

    /// A Quark share link plays from the share's own preview link: no sign-in needed, nothing saved to a drive.
    private static func playQuark(_ address: String) async throws -> [String: JSONValue] {
        do {
            let url = try await QuarkShare.play(address)
            return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
        } catch TVError.invalidURL {
            // R40 showed "Enter a valid HTTP or HTTPS URL" for a Quark file line (T556): say what failed and keep the address in the log.
            Diagnostics.shared.record(.info, "telegram", "quark line gave an invalid address: \(address.prefix(120))")
            throw TVError.unsupported(L10n.text("Quark returned no usable video address for this file. Try again, or play another line."))
        } catch CloudFilesError.signInRequired(_) {
            if QuarkShare.address(address)?.uc == true {
                throw TVError.unsupported(L10n.text("Sign in to UC Drive under Cloud Drive Accounts first, then play this line again."))
            }
            throw TVError.unsupported(L10n.text("Quark didn't offer this share for playing without an account. Sign in to Quark under Cloud Drive Accounts, then play this line again."))
        }
    }

    /// A 139 cloud drive share link plays anonymously straight from the share's own transcoded stream: no
    /// sign-in, nothing saved to a drive (T577).
    private static func playYun139(_ link: Yun139Share.Address) async throws -> [String: JSONValue] {
        let url = try await Yun139Share.play(link)
        return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
    }

    /// Which drive a share address belongs to, and the line name its episodes are grouped under.
    enum DriveShare {
        case quark(QuarkShare.Address), baidu(BaiduShareLink), xunlei, yun139(Yun139Share.Address)
        var label: String {
            switch self {
            case .quark(let share): share.uc ? "UC" : L10n.text("Quark")
            case .baidu: L10n.text("Baidu Netdisk")
            case .xunlei: L10n.text("Xunlei")
            case .yun139: L10n.text("139 Cloud")
            }
        }
    }

    static func driveShare(_ address: String) -> DriveShare? {
        if let share = QuarkShare.address(address), share.fid == nil { return .quark(share) }
        if let url = URL(string: address), let link = BaiduShareLink(url: url), link.fid == nil { return .baidu(link) }
        if let share = Yun139Share.address(address), share.coID == nil { return .yun139(share) }
        if URL(string: address)?.host()?.lowercased().hasSuffix("xunlei.com") == true { return .xunlei }
        return nil
    }

    /// Episode order: by the episode number a name carries (S01E03, 第3集, 03), then natural name
    /// order. Lists always start ascending; the double-arrow button reverses them in the UI.
    static func episodeOrder(_ a: String, _ b: String) -> Bool {
        let (x, y) = (episodeNumber(a), episodeNumber(b))
        if let x, let y, x != y { return x < y }
        return a.localizedStandardCompare(b) == .orderedAscending
    }

    static func episodeNumber(_ name: String) -> Int? {
        let patterns = [#"[Ss]\d{1,2}[Ee](\d{1,4})"#, #"第\s*(\d{1,4})\s*[集话期]"#, #"[Ee][Pp]?\s*(\d{1,4})"#, #"(?:^|[^0-9])(\d{1,4})(?:[^0-9]|$)"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                  let range = Range(match.range(at: 1), in: name) else { continue }
            return Int(name[range])
        }
        return nil
    }

    /// A collection folder's title: "京夜归稚（47集）郭鑫蕊＆林世杰" is the show
    /// 京夜归稚, the rest is its episode count and cast. Anything else stands as-is.
    static func folderTitle(_ folder: String) -> String {
        let name = folder.trimmingCharacters(in: .whitespaces)
        if let match = name.firstMatch(of: /^(.+?)[（(]\d+\s*集[）)]/) {
            return String(match.1).trimmingCharacters(in: .whitespaces)
        }
        return name
    }

    /// Whether a share's videos are a multi-title collection: several folders whose
    /// episode names repeat across them (every title has its own 第1集). Then each
    /// episode carries its folder's title, so the detail page's title capsules
    /// filter the playlist per show instead of one mixed list of 第1集s. A single
    /// show's season folders, or movies with distinct names, stay ungrouped.
    static func collectionTitles(_ videos: [(folder: String, name: String)]) -> [String: String] {
        var foldersByName: [String: Set<String>] = [:]
        for video in videos where !video.folder.isEmpty {
            foldersByName[video.name, default: []].insert(video.folder)
        }
        guard foldersByName.values.contains(where: { $0.count > 1 }) else { return [:] }
        var titles: [String: String] = [:]
        for video in videos where !video.folder.isEmpty {
            titles[video.folder] = folderTitle(video.folder)
        }
        return Set(titles.values).count > 1 ? titles : [:]
    }

    /// Every drive share among the episodes becomes its own line （源） — 夸克 / 百度网盘 / 迅雷 side by
    /// side in the detail page — with one episode per video found three folder levels deep in the
    /// share, in ascending episode order. A share that can't be listed stays as its line's single
    /// episode, so the source still shows and tapping it says why. Non-drive episodes keep their
    /// original line. Generic sources get the same treatment (`CatalogClient.detail`).
    static func expandDriveShares(_ fields: [String: JSONValue]) async -> [String: JSONValue] {
        let flags = (fields["vod_play_from"]?.string ?? "").components(separatedBy: "$$$")
        let groups = (fields["vod_play_url"]?.string ?? "").components(separatedBy: "$$$")
        guard groups.contains(where: { $0.contains("pan.quark.cn") || $0.contains("uc.cn") || $0.contains("baidu.com")
            || $0.contains("xunlei.com") || $0.contains(Yun139Share.host) }) else { return fields }
        var order: [String] = []
        var lines: [String: [(name: String, address: String)]] = [:]
        // A share that can't be listed leaves a placeholder named after its drive (夸克). It is not
        // a playable episode, so it only stands when its line has no real videos at all — otherwise
        // it would sit in the episode grid as a bogus 「夸克」 entry among the episodes.
        var placeholders: [String: (name: String, address: String)] = [:]
        var expandedQuark = false, expandedUC = false
        func add(_ flag: String, _ episodes: [(name: String, address: String)]) {
            if lines[flag] == nil { order.append(flag); lines[flag] = [] }
            for episode in episodes where !lines[flag]!.contains(where: { $0.address == episode.address }) {
                lines[flag]!.append(episode)
            }
        }
        func placeholder(_ flag: String, _ episode: (name: String, address: String)) {
            if lines[flag] == nil { order.append(flag); lines[flag] = [] }
            // Canonical, fragment-free (a posted UC link's `#/list/share` would
            // split the episode list and never reach the UC play route).
            let episode = (episode.name, QuarkShare.lineAddress(episode.address) ?? episode.address)
            if placeholders[flag] == nil { placeholders[flag] = episode }
        }
        // R32: a drive listing refused under the detail page's search concurrency
        // is usually transient. Three tries with backoff before the share settles
        // as a placeholder, and the refusal is logged instead of swallowed by
        // `try?` — a one-episode 「夸克」 line used to leave no trace of why.
        func listed<T>(_ what: String, _ fetch: () async throws -> [T]) async -> [T]? {
            var failure = "empty listing"
            for attempt in 0..<3 {
                do {
                    let videos = try await fetch()
                    if !videos.isEmpty { return videos }
                } catch { failure = error.localizedDescription }
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(attempt == 0 ? 400 : 1200)) }
            }
            Diagnostics.shared.record(.warning, "telegram", "drive share expansion failed (\(what)): \(failure)")
            return nil
        }
        for (index, group) in groups.enumerated() {
            let flag = index < flags.count ? flags[index] : ""
            for entry in group.split(separator: "#", omittingEmptySubsequences: true) {
                let pieces = entry.components(separatedBy: "$")
                guard pieces.count == 2 else { add(flag, [(String(entry), String(entry))]); continue }
                let (name, address) = (pieces[0], pieces[1])
                guard let drive = driveShare(address) else { add(flag, [(name, address)]); continue }
                let label = drive.label
                // A multi-title post's episode keeps its title through expansion, so the
                // detail page filters by title; the placeholder keeps it too, so a share
                // that couldn't list still shows under its title and plays on tap.
                let title = titleAndName(name).title
                func titled(_ episode: String) -> String { title.map { $0 + titleSeparator + episode } ?? episode }
                switch drive {
                case .quark(let share):
                    if let videos = await listed(label) { try await QuarkShare.videos(of: share) } {
                        if share.uc { expandedUC = true } else { expandedQuark = true }
                        let titles = title == nil
                            ? collectionTitles(videos.map { (folder: $0.folder, name: $0.name) }) : [:]
                        add(label, videos.map { video in
                            // An archive that couldn't be listed stands under its own name
                            // (12.zip), never as a bare 「夸克」 button with no playlist.
                            let episode = video.archive && video.zipEntry == nil
                                ? lineName(video.name) + L10n.text(" (archive)")
                                : episodeName(video.name)
                            let grouped = titles[video.folder].map { lineName($0) + titleSeparator + episode }
                            return (grouped ?? titled(episode),
                                    QuarkShare.fileAddress(share, fid: video.fid, zip: video.zipEntry))
                        })
                    } else { placeholder(label, (name.isEmpty ? titled(label) : name, address)) }
                case .baidu(let link):
                    if let videos = await listed(label) { try await BaiduFiles.shared.shareVideos(from: link) } {
                        let titles = title == nil
                            ? collectionTitles(videos.map { (folder: $0.folder, name: $0.name) }) : [:]
                        add(label, videos.map { video in
                            let episode = video.archive && video.zipEntry == nil
                                ? lineName(video.name) + L10n.text(" (archive)")
                                : episodeName(video.name)
                            let grouped = titles[video.folder].map { lineName($0) + titleSeparator + episode }
                            return (grouped ?? titled(episode), link.fileAddress(fsID: video.fsID, zip: video.zipEntry))
                        })
                    } else { placeholder(label, (name.isEmpty ? titled(label) : name, address)) }
                case .yun139(let share):
                    if let videos = await listed(label) { try await Yun139Share.videos(of: share) } {
                        let titles = title == nil
                            ? collectionTitles(videos.map { (folder: $0.folderName, name: $0.name) }) : [:]
                        add(label, videos.map { video in
                            let episode = episodeName(video.name)
                            let grouped = titles[video.folderName].map { lineName($0) + titleSeparator + episode }
                            return (grouped ?? titled(episode), Yun139Share.fileAddress(share, file: video))
                        })
                    } else { placeholder(label, (name.isEmpty ? titled(label) : name, address)) }
                case .xunlei:
                    break // Xunlei hidden at the viewer's request: no source line
                }
            }
        }
        for flag in order where lines[flag]!.isEmpty {
            if let held = placeholders[flag] { lines[flag] = [held] }
        }
        order.removeAll { lines[$0]!.isEmpty }
        // The viewer asked for no Telegram entry in the netdisk source filter: when drive
        // lines exist, the post's own Telegram line is dropped from the filter row.
        if order.contains(where: { $0 != "Telegram" }) { order.removeAll { $0 == "Telegram" } }
        // Drive lines keep the order the post wrote them; a leftover original line (the post's own
        // video) stays first only when it holds something that isn't a drive share.
        var out = fields
        out["vod_play_from"] = .string(order.joined(separator: "$$$"))
        out["vod_play_url"] = .string(order.map { flag in
            // Titles stay grouped in first-appearance order; episodes ascend inside
            // their title. Sorting by episode name alone mixed a collection's ten
            // shows into one list where every 第1集 sat together.
            var titleOrder: [String: Int] = [:]
            for episode in lines[flag]! {
                let title = titleAndName(episode.name).title ?? ""
                if titleOrder[title] == nil { titleOrder[title] = titleOrder.count }
            }
            return lines[flag]!.sorted { a, b in
                let (ta, tb) = (titleOrder[titleAndName(a.name).title ?? ""] ?? 0,
                                titleOrder[titleAndName(b.name).title ?? ""] ?? 0)
                return ta != tb ? ta < tb
                    : episodeOrder(titleAndName(a.name).name, titleAndName(b.name).name)
            }.map { "\($0.name)$\($0.address)" }.joined(separator: "#")
        }.joined(separator: "$$$"))
        if expandedQuark || expandedUC {
            let note = expandedQuark
                ? L10n.text("A Quark share plays straight from the share. Only when that fails is the video saved into the “%@” folder of your Quark drive, and deleted again after 24 hours.", QuarkShare.transferFolderName)
                : L10n.text("A UC share plays straight from the share. Only when the original can't play does the drive's transcoded copy play instead.")
            out["vod_content"] = .string(note + "\n\n" + (fields["vod_content"]?.string ?? ""))
        }
        return out
    }

    /// The old name, kept for generic sources: same drive-line expansion.
    static func expandQuarkShares(_ fields: [String: JSONValue]) async -> [String: JSONValue] {
        await expandDriveShares(fields)
    }

    /// A signed-in post in the preview post's shape (no poster: the signed-in
    /// read does not download thumbnails just to list).
    static func post(from signedIn: TelegramSignedInPost) -> Post {
        Post(id: signedIn.id, title: signedIn.title, text: signedIn.text, poster: nil, date: signedIn.date,
             video: signedIn.videoAddress, links: signedIn.links.map { Link(name: $0.name, url: $0.url) },
             audio: signedIn.isAudio)
    }

    /// Page N read signed in, walking the message-id cursor; nil when no
    /// signed-in session is ready or the read fails.
    static func signedInPosts(channel: String, page: Int, query: String?) async -> [Post]? {
        guard let provider = TelegramSignedIn.provider, await provider.isReady() else { return nil }
        var before: Int?
        var shown: [Post] = []
        for _ in 1...page {
            guard let fetched = try? await provider.posts(channel: channel, beforeID: before, query: query) else { return nil }
            shown = fetched.map(post(from:))
            guard let oldest = shown.last?.id else { return [] }
            before = oldest
        }
        return shown
    }

    /// One page of the channel's posts, newest first: the public preview,
    /// and when Telegram withholds it (or the preview read fails) the
    /// signed-in reader, once the viewer has signed in.
    private static func posts(channel: String, page: Int, query: String?, host: String, http: HTTPClient) async throws -> [Post] {
        do {
            return try await previewPosts(channel: channel, page: page, query: query, host: host, http: http)
        } catch {
            if let signedIn = await signedInPosts(channel: channel, page: page, query: query) { return signedIn }
            throw error
        }
    }

    /// The preview holds about twenty posts; older ones come from
    /// `?before=<oldest id>`, so page N walks down from the newest page.
    private static func previewPosts(channel: String, page: Int, query: String?, host: String, http: HTTPClient) async throws -> [Post] {
        var before: Int?
        var shown: [Post] = []
        for _ in 1...page {
            var items: [URLQueryItem] = []
            if let query, !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
            if let before { items.append(URLQueryItem(name: "before", value: String(before))) }
            let html = try await fetchPage("s/\(channel)", query: items, host: host, http: http)
            shown = Array(posts(in: html, channel: channel).reversed())
            if shown.isEmpty, before == nil, pageKind(html) == .join || pageKind(html) == .other {
                // Some channels answer the plain preview with a join page but serve posts
                // to the search form of the same page; try that before giving up. A real
                // preview page with no posts (an empty channel, a search with no matches)
                // needs no second read and stays an ordinary empty result.
                if query == nil,
                   let retry = try? await fetchPage("s/\(channel)", query: [URLQueryItem(name: "q", value: "")], host: host, http: http) {
                    let retried = Array(posts(in: retry, channel: channel).reversed())
                    if !retried.isEmpty { shown = retried }
                }
                // Every egress answered with the join page: Telegram is withholding this
                // channel's public preview. Say so (with the channel's address) instead
                // of reporting an empty channel or a search with no matches.
                if shown.isEmpty { throw withheldError(channel: channel) }
            }
            guard let oldest = shown.last?.id else { return [] }
            before = oldest
        }
        return shown
    }

    /// The episode count a title or text states ("更新至10集", "至12集", "全30集"), as the card's "至N集".
    static func episodeNote(_ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "(?:更新至|更新到|更至|更|至|全)\\s*(?:第)?\\s*(\\d{1,4})\\s*集") else { return nil }
        let source = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: source.length)) else { return nil }
        let count = source.substring(with: match.range(at: 1))
        return source.substring(with: match.range).hasPrefix("全") ? L10n.text("%@ episodes", count) : L10n.text("Up to episode %@", count)
    }

    /// The channel's preview page: the plain form, and when that answers with a join
    /// page (or anything that is not a preview) and no posts, the search form of the
    /// same page, which some such channels do serve posts to.
    private static func previewHTML(channel: String, host: String, http: HTTPClient, proxies: [String] = proxies()) async throws -> String {
        let html = try await fetchPage("s/\(channel)", host: host, http: http, proxies: proxies)
        guard posts(in: html, channel: channel).isEmpty, pageKind(html) != .preview,
              let retry = try? await fetchPage("s/\(channel)", query: [URLQueryItem(name: "q", value: "")], host: host, http: http, proxies: proxies),
              !posts(in: retry, channel: channel).isEmpty else { return html }
        return retry
    }

    /// The preview page's posts, newest first.
    private static func latest(channel: String, host: String = "t.me", http: HTTPClient) async throws -> [Post] {
        let html = try await previewHTML(channel: channel, host: host, http: http)
        return Array(posts(in: html, channel: channel).reversed())
    }

    /// One post, from its embed page; the preview page is the fallback when the embed
    /// page carries no post of its own.
    private static func post(channel: String, id: Int, host: String = "t.me", http: HTTPClient) async throws -> Post {
        if let html = try? await fetchPage("\(channel)/\(id)", query: [URLQueryItem(name: "embed", value: "1")], host: host, http: http),
           let post = posts(in: html, channel: channel).first(where: { $0.id == id }) { return post }
        if let post = try? await latest(channel: channel, host: host, http: http).first(where: { $0.id == id }) { return post }
        // Withheld preview: read the post signed in.
        if let provider = TelegramSignedIn.provider, await provider.isReady(),
           let signedIn = try? await provider.post(channel: channel, id: id) {
            return post(from: signedIn)
        }
        throw TVError.unsupported(L10n.text("This Telegram post is no longer in the channel's public preview."))
    }

    // MARK: - Proxies

    /// The setting behind Settings' Telegram proxies: one address per line, tried in order before t.me itself.
    public static let proxiesKey = "telegram.proxies"
    /// The working proxies, raced together, in this order: tg.beipao first, tg.gendago.cc
    /// second, then tg1/tg0.beipao. tg/tg1/tg0 each serve the channel page in ~1-2s
    /// (measured 2026-12-18); tg.gendago.cc is the original mirror the app shipped with
    /// (same `https://proxy/s/<channel>` preview shape, so covers, text, links and video
    /// parse exactly as through the others) and joins the race as the second entry. From
    /// some networks it answers 403 "Access denied" (measured 2026-12-20 from a datacenter
    /// address); a refused candidate simply loses the race to the others. The old default
    /// tg.paobei.dpdns.org answers with an empty reply and is dropped on migration.
    public static let defaultProxies = ["https://tg.beipao.dpdns.org", "https://tg.gendago.cc",
                                        "https://tg1.beipao.dpdns.org", "https://tg0.beipao.dpdns.org"]
    public static let defaultProxy = defaultProxies.joined(separator: "\n")
    static let deadProxy = "https://tg.paobei.dpdns.org"

    /// `text` completed to the current default set: a saved list that names any default
    /// proxy (the old three beipao entries, tg.gendago.cc alone, or the dead paobei
    /// default) gains the missing ones in the canonical order above, so existing installs
    /// pick up tg.gendago.cc second without a settings edit. Entries the viewer added
    /// themselves stay, after the defaults, in their typed order; a purely custom list
    /// (no default entry at all) is left exactly as typed.
    static func migrated(_ text: String) -> String {
        let entries = text.split(whereSeparator: { $0 == "\n" || $0 == "," || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        func normalized(_ entry: String) -> String {
            var value = entry
            while value.hasSuffix("/") { value.removeLast() }
            return value.lowercased()
        }
        let defaults = Set(defaultProxies.map(normalized))
        guard entries.contains(where: { defaults.contains(normalized($0)) || normalized($0) == deadProxy }) else {
            return text
        }
        var seen = defaults
        var custom: [String] = []
        for entry in entries {
            let key = normalized(entry)
            guard key != deadProxy, seen.insert(key).inserted else { continue }
            custom.append(entry)
        }
        return (defaultProxies + custom).joined(separator: "\n")
    }

    /// The proxies the viewer set (the default one when they never did), as base addresses without a trailing slash.
    public static func proxies(_ text: String? = nil) -> [String] {
        var raw = text ?? UserDefaults.standard.string(forKey: proxiesKey) ?? defaultProxy
        // An empty saved value (a LiveContainer guest's defaults can hold one) means the default
        // proxy, not a direct t.me read that simply fails where Telegram is unreachable.
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { raw = defaultProxy }
        // An old saved list is completed to the four defaults (see `migrated`); the saved
        // setting is rewritten once so Settings shows the same list that races.
        let moved = migrated(raw)
        if moved != raw {
            if text == nil { UserDefaults.standard.set(moved, forKey: proxiesKey) }
            raw = moved
        }
        var seen = Set<String>()
        return raw.split(whereSeparator: { $0 == "\n" || $0 == "," || $0 == " " }).compactMap { piece in
            var value = String(piece).trimmingCharacters(in: .whitespacesAndNewlines)
            while value.hasSuffix("/") { value.removeLast() }
            guard let url = URL(string: value), url.scheme?.lowercased() == "https", url.host() != nil,
                  seen.insert(value.lowercased()).inserted else { return nil }
            return value
        }
    }

    /// Every address a t.me page may be read from, in racing tiers. A mirror the
    /// source names is used alone (one tier, one address). Otherwise a channel
    /// page (`s/<channel>`) races lean first: each proxy's mirror form
    /// (`https://proxy/s/<channel>`, the form the default proxies serve) plus
    /// t.me itself — five routes with the four defaults. The prefix form
    /// (`https://proxy/https://t.me/s/<channel>`, how GitHub mirrors work) used
    /// to race in the same breath, nine routes at once; on a phone (in
    /// LiveContainer especially) they starved each other of bandwidth, and the
    /// one slow route actually carrying posts could time out and be dropped.
    /// So the prefix forms, and Telegram's other spellings of the same preview
    /// (`telegram.me/s/…`, `telegram.dog/s/…`), form a second tier that only
    /// runs when the first settled with nothing but join pages, unusable pages
    /// or failures. A page with posts, or a definitive-empty preview, wins its
    /// tier at once and the next tier never runs. A post page (`<channel>/<id>`)
    /// has no mirror form: its first tier is the prefix forms plus t.me, as
    /// before, with the other official spellings behind them.
    static func candidateTiers(_ path: String, query: [URLQueryItem] = [], host: String, proxies: [String] = proxies()) -> [[URL]] {
        func url(_ host: String) -> URL? {
            var components = URLComponents()
            components.scheme = "https"; components.host = host; components.path = "/" + path
            if !query.isEmpty { components.queryItems = query }
            return components.url
        }
        guard host == "t.me" else { return [url(host)].compactMap { $0 }.map { [$0] } }
        guard let direct = url("t.me") else { return [] }
        let prefixed = proxies.compactMap { URL(string: $0 + "/" + direct.absoluteString) }
        let spellings = ["telegram.me", "telegram.dog"].compactMap { url($0) }
        var tiers: [[URL]]
        if path.hasPrefix("s/") {
            let mirrored = proxies.compactMap { proxy in URL(string: proxy)?.host().flatMap { url($0) } }
            tiers = [mirrored + [direct], prefixed + spellings]
        } else {
            tiers = [prefixed + [direct], spellings]
        }
        // No address races twice, within a tier or across tiers (a custom proxy
        // can spell a default, or telegram.me itself).
        var seen = Set<String>()
        return tiers.map { tier in tier.filter { seen.insert($0.absoluteString.lowercased()).inserted } }
            .filter { !$0.isEmpty }
    }

    /// Every candidate address, tier after tier (see `candidateTiers`).
    static func candidates(_ path: String, query: [URLQueryItem] = [], host: String, proxies: [String] = proxies()) -> [URL] {
        candidateTiers(path, query: query, host: host, proxies: proxies).flatMap { $0 }
    }

    /// What a fetched page is. Measured 2026-12-20 on a channel whose preview
    /// Telegram withholds from some egresses (hanguo684): t.me answers
    /// `s/<channel>` with a 302 to the join page (`tgme_page_title`, a "Preview
    /// channel" button pointing back at the same address, no posts), and the
    /// beipao mirrors serve that same join page at the preview address with a
    /// 200. A real preview page, even a search with no matches or an empty
    /// channel, carries `tgme_channel_info` (and `tme_no_messages` when it
    /// definitively holds nothing); a page with posts carries `data-post=`.
    enum PageKind: Equatable {
        case posts, preview, join, other
    }

    static func pageKind(_ html: String) -> PageKind {
        if html.contains("data-post=") || video(in: html) != nil { return .posts }
        if html.contains("tgme_channel_info") { return .preview }
        if html.contains("tgme_page_title") || html.contains("Preview channel") { return .join }
        return .other
    }

    /// A real preview page that definitively holds nothing: a search with no
    /// matches, a page past the channel's beginning, an empty channel.
    private static func isDefinitiveEmpty(_ html: String) -> Bool {
        pageKind(html) == .preview && html.contains("tme_no_messages")
    }

    /// The channel's own address, for opening it in Telegram itself.
    public static func channelAddress(_ channel: String) -> String { "https://t.me/\(channel)" }

    /// The channel address an error message carries (see `withheldError`), for
    /// the error UI's open-in-Telegram button; nil when it carries none.
    public static func channelAddress(in text: String) -> URL? {
        guard let range = text.range(of: "https://t.me/") else { return nil }
        let name = text[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        guard isUsername(String(name)) else { return nil }
        return URL(string: channelAddress(String(name)))
    }

    /// Every egress answered with the join page and no posts: Telegram withholds
    /// this channel's public preview from the networks asking (measured
    /// 2026-12-20; changing the user agent, the official host spelling or the
    /// embed form did not change it). Being able to read the channel signed in
    /// to Telegram does not mean its public preview carries posts, and without
    /// a signed-in (MTProto) session there is nothing more to read here — so
    /// the message says that plainly and carries the channel's address, which
    /// the error UI turns into an "open in Telegram" button (the address stays
    /// readable as text where it cannot be tapped, e.g. on tvOS).
    static func withheldError(channel: String, settings: TelegramLoginSettings = .load()) -> TVError {
        let base = L10n.text("Telegram is withholding this channel's public preview: every route answered with the join page and no posts. Reading it signed in to Telegram does not mean the public preview shows posts, so XiMPlayer can't list it without a Telegram sign-in. Open it in Telegram: %@",
                             channelAddress(channel))
        // The signed-in route's exact next step, from the configuration state:
        // apply for api_id/api_hash and fill them in, or (once filled) sign in.
        let next: String
        switch settings.route {
        case .needsConfiguration:
            next = L10n.text("To browse such channels signed in, apply for your own api_id/api_hash at my.telegram.org, then fill them in Account → Telegram Sign-in Browsing and sign in by scanning the QR code with Telegram on your phone, or with your phone number and the code Telegram sends you.")
        case .configured:
            next = L10n.text("Your api_id/api_hash are saved: sign in in Account → Telegram Sign-in Browsing (MTProto) by scanning the QR code with Telegram on your phone, or with your phone number and the code Telegram sends you, then this channel lists and plays here without joining.")
        }
        return .unsupported(base + " " + next)
    }

    /// No posts on a page that is a real preview (an empty channel) keeps the
    /// old wording; a join page means the preview is withheld, above.
    static func emptyPreviewError(channel: String, html: String) -> TVError {
        if pageKind(html) == .join || pageKind(html) == .other { return withheldError(channel: channel) }
        return .unsupported(L10n.text("This Telegram channel's public preview is empty. Only public channels can be added, and some public channels do not show their posts in the web preview."))
    }

    /// How one tier's race settled: a page that wins outright (posts, or a
    /// definitive-empty preview), only fallback pages (join page, preview
    /// shell, anything unusable), or nothing but failures.
    enum RaceOutcome {
        case won(String)
        case fallback(String)
        case failed(Error)
    }

    /// Whether a settled tier sends the read on to the next one: anything but
    /// a winning page does, so a join page never ends the search while a
    /// route that might carry the posts is still untried.
    static func needsNextTier(_ outcome: RaceOutcome) -> Bool {
        if case .won = outcome { return false }
        return true
    }

    /// The first candidate that answers with a page carrying channel posts or a video; the last error otherwise.
    /// Candidates race in tiers (see `candidateTiers`): tried one by one, a hanging prefix form or a direct
    /// t.me read burned its whole timeout before the working mirror was reached, which read as "the proxy
    /// doesn't work" in LiveContainer while the same page opened on tvOS; raced all at once, nine routes
    /// starved each other the same way.
    ///
    /// A join page never wins a race. Whether a channel's preview is served
    /// depends on the egress asking: one proxy (or t.me itself, when it is
    /// reachable at all) can answer with the join page at once while another
    /// proxy is still bringing the posts. Accepting the first empty page —
    /// t.me's used to be accepted unconditionally — showed such a channel as
    /// empty even though a slower candidate had its posts. Join and other
    /// unusable pages are kept only as a fallback, returned once every tier
    /// has settled, so the caller still reports a withheld/empty preview
    /// rather than a proxy error; a definitive-empty preview page (a search
    /// with no matches) still answers at once, from any candidate.
    private static func fetchPage(_ path: String, query: [URLQueryItem] = [], host: String, http: HTTPClient, proxies: [String] = proxies()) async throws -> String {
        let tiers = candidateTiers(path, query: query, host: host, proxies: proxies)
        guard tiers.flatMap({ $0 }).count > 1 else {
            guard let url = tiers.first?.first else { throw TVError.invalidURL }
            let html = try await fetch(url, host: host, http: http)
            // A mirror the source names is read alone, but when it answers with a
            // join page its egress is one Telegram withholds the preview from;
            // the full tiered race may reach an egress that is served the posts.
            // Only a page with posts, or a real preview page, replaces the mirror's.
            if host != "t.me", pageKind(html) == .join || pageKind(html) == .other,
               let raced = try? await fetchPage(path, query: query, host: "t.me", http: http, proxies: proxies),
               pageKind(raced) == .posts || pageKind(raced) == .preview {
                return raced
            }
            return html
        }
        var fallback: String?
        var fallbackKind = PageKind.other
        var failure: Error = TVError.invalidURL
        for tier in tiers {
            switch await race(tier, host: host, http: http) {
            case .won(let html):
                return html
            case .fallback(let html):
                // A preview shell outranks a join page as the fallback, across
                // tiers as within one; the first page of the best kind is kept.
                let kind = pageKind(html)
                if fallback == nil || (kind == .preview && fallbackKind != .preview) {
                    fallback = html
                    fallbackKind = kind
                }
            case .failed(let error):
                failure = error
            }
        }
        if let fallback { return fallback }
        throw failure
    }

    private static func race(_ urls: [URL], host: String, http: HTTPClient) async -> RaceOutcome {
        await withTaskGroup(of: Result<String, Error>.self) { group in
            for url in urls {
                group.addTask {
                    do { return .success(try await fetch(url, host: host, http: http)) }
                    catch { return .failure(error) }
                }
            }
            var fallback: String?
            var fallbackKind = PageKind.other
            var failure: Error = TVError.invalidURL
            for await result in group {
                switch result {
                case .success(let html):
                    let kind = pageKind(html)
                    if kind == .posts || isDefinitiveEmpty(html) {
                        group.cancelAll()
                        return .won(html)
                    }
                    if fallback == nil || (kind == .preview && fallbackKind != .preview) {
                        fallback = html
                        fallbackKind = kind
                    }
                case .failure(let error):
                    failure = error
                }
            }
            if let fallback { return .fallback(fallback) }
            return .failed(failure)
        }
    }

    /// A t.me address read through the proxies; any other address is read as it is.
    private static func fetchAddress(_ url: URL, host: String, http: HTTPClient) async throws -> String {
        guard let target = url.host()?.lowercased(), officialHosts.contains(target) else { return try await fetch(url, host: host, http: http) }
        let path = String(url.path.dropFirst())
        if path.isEmpty { return try await fetch(url, host: host, http: http) }
        return try await fetchPage(path, query: URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [], host: host, http: http)
    }

    private static func fetch(_ url: URL, host: String = "t.me", http: HTTPClient) async throws -> String {
        // Read as a browser navigating the site being asked: a complete user
        // agent (see `userAgent`) and that site's own referer, not t.me's sent
        // to a mirror.
        let referer = url.host().map { "https://\($0)/" } ?? "https://\(host)/"
        let (data, _) = try await http.get(url, headers: requestHeaders(referer: referer))
        guard let text = String(data: data, encoding: .utf8) else {
            throw TVError.unsupported(L10n.text("Telegram returned a page Yingxia can't read."))
        }
        return text
    }

    static func videoFields(_ post: Post) -> [String: JSONValue] {
        var fields: [String: JSONValue] = ["vod_id": .string(String(post.id)), "vod_name": .string(post.title)]
        if let poster = post.poster { fields["vod_pic"] = .string(poster) }
        let note = episodeNote(post.title) ?? episodeNote(post.text)
        let remarks = [post.date, note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        if !remarks.isEmpty { fields["vod_remarks"] = .string(remarks) }
        if isMusicPost(post) { fields["vod_tag"] = .string(musicTag) }
        return fields
    }

    /// One post carrying several titles, each with its own drive links: an episode name
    /// carries its title in front of this separator, so expansion keeps the grouping and
    /// the detail page can filter episodes by title. Never shown as-is.
    public static let titleSeparator = "\u{1F}"

    /// An episode name's title (multi-title post) and the name itself.
    public static func titleAndName(_ name: String) -> (title: String?, name: String) {
        guard let range = name.range(of: titleSeparator) else { return (nil, name) }
        let title = String(name[..<range.lowerBound])
        return (title.isEmpty ? nil : title, String(name[range.upperBound...]))
    }

    /// Which title each of a post's links belongs to, by the text above it: a multi-title
    /// post writes 片名, then that title's drive links, then the next 片名. Only drive
    /// links are titled, and only when at least two titles appear — an ordinary post is
    /// untouched. Keyed by link address.
    static func linkTitles(_ post: Post) -> [String: String] {
        func marker(_ url: String) -> String {
            // The share id in the address: the text line carrying the link contains it
            // even when the address itself is written short.
            let parts = (URL(string: url)?.path ?? "").split(separator: "/").map(String.init)
            return parts.last ?? url
        }
        func isDrive(_ url: String) -> Bool {
            let host = URL(string: url)?.host()?.lowercased() ?? ""
            return host.hasSuffix("quark.cn") || host.hasSuffix("uc.cn") || host.hasSuffix("baidu.com")
                || host.hasSuffix("xunlei.com") || host == Yun139Share.host
        }
        func plausibleTitle(_ raw: String) -> String? {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // 名称：X / 片名：X names the title outright.
            if let match = line.firstMatch(of: /^([^：:]{1,8})[：:]\s*(.+)$/), nameKeys.contains(String(match.1)) {
                line = String(match.2).trimmingCharacters(in: .whitespaces)
            } else if line.contains("：") || line.contains(":") || line.lowercased().contains("http") {
                return nil
            }
            line = String(line.drop { !$0.isLetter && !$0.isNumber }).trimmingCharacters(in: .whitespaces)
            guard (1...40).contains(line.count), line.contains(where: { $0.isLetter }) else { return nil }
            let lowered = line.lowercased()
            let notTitles = ["提取码", "密码", "链接", "网盘", "资源", "简介", "描述", "剧情", "大小", "标签",
                             "夸克", "迅雷", "百度", "阿里", "天翼", "移动", "更新", "集数", "via", "http"]
            guard !notTitles.contains(where: { lowered.hasPrefix($0.lowercased()) }) else { return nil }
            return line
        }
        var titles: [String: String] = [:]
        var current: String?
        var pending = post.links.filter { isDrive($0.url) }
        for raw in post.text.components(separatedBy: "\n") {
            if let next = pending.first, raw.contains(marker(next.url)) {
                if let current { titles[next.url] = current }
                pending.removeFirst()
                // Several links can share one line; keep consuming while they match.
                while let more = pending.first, raw.contains(marker(more.url)) {
                    if let current { titles[more.url] = current }
                    pending.removeFirst()
                }
                continue
            }
            if let title = plausibleTitle(raw) { current = title }
        }
        // Links the text never spelled out keep the last title seen, in order.
        for link in pending { if let current { titles[link.url] = current } }
        guard Set(titles.values).count >= 2 else { return [:] }
        return titles
    }

    /// A post's details: its own video first, then its comment-thread episode ranges and
    /// external lines, in the order the post writes them.
    static func details(_ post: Post, channel: String, host: String = "t.me") throws -> [String: JSONValue] {
        var episodes: [(name: String, address: String)] = []
        var seen = Set<String>()
        func add(_ name: String, _ address: String) {
            // A 139 share's own address carries its id in the fragment, and a `#` splits an episode list (T584):
            // it is stored in the fragment-free line form. A UC/Quark share as posted carries
            // `#/list/share` the same way, and split the same: stored canonical, it reaches
            // the drive play route (UC links play the cat-source UC route, named UC).
            let address = Yun139Share.lineAddress(address) ?? QuarkShare.lineAddress(address) ?? address
            guard seen.insert(address).inserted else { return }
            episodes.append((lineName(name.isEmpty || name.hasPrefix("http") ? linkLabel(address) : name), address))
        }
        if let video = post.video { add(L10n.text("Play"), video) }
        let titles = linkTitles(post)
        for link in post.links {
            let name = link.name.isEmpty || link.name.hasPrefix("http") ? linkLabel(link.url) : link.name
            add(titles[link.url].map { $0 + titleSeparator + name } ?? link.name, embedAddress(link.url, host: host))
        }
        guard !episodes.isEmpty else {
            throw TVError.unsupported(L10n.text("This Telegram post has no playable video."))
        }
        var fields = videoFields(post)
        fields["vod_content"] = .string(post.description ?? post.text)
        fields["vod_play_from"] = .string("Telegram")
        fields["vod_play_url"] = .string(episodes.map { "\($0.name)$\($0.address)" }.joined(separator: "#"))
        return fields
    }

    /// What an episode that is only an address is called: the drive it points at, else a plain "Play".
    static func linkLabel(_ address: String) -> String {
        let host = URL(string: address)?.host()?.lowercased() ?? ""
        if host.hasSuffix("baidu.com") { return L10n.text("Baidu Netdisk") }
        if host.hasSuffix("uc.cn") { return "UC" }
        if host.hasSuffix("quark.cn") { return L10n.text("Quark") }
        if host.hasSuffix("xunlei.com") { return L10n.text("Xunlei") }
        return L10n.text("Play")
    }

    /// An expanded share file's episode name: a video loses its extension, a song keeps
    /// it (「01. Vertigo.flac」), so the detail page shows the format and the music
    /// player recognizes the track even when the post itself wasn't tagged music.
    static func episodeName(_ fileName: String) -> String {
        let base = (fileName as NSString).lastPathComponent
        return lineName(CloudFile.isAudioTrack(base) ? base : (base as NSString).deletingPathExtension)
    }

    /// TVBox's play lists separate episodes with `#` and names from addresses with `$`.
    private static func lineName(_ name: String) -> String {
        name.replacingOccurrences(of: "$", with: "＄").replacingOccurrences(of: "#", with: "＃")
    }

    /// A Telegram post or comment address as its embed page, which carries the video.
    static func embedAddress(_ address: String, host mirror: String = "t.me") -> String {
        guard var components = URLComponents(string: address), let host = components.host?.lowercased(),
              host == "t.me" || host == "telegram.me" || host == mirror else { return address }
        var items = components.queryItems ?? []
        if !items.contains(where: { $0.name == "embed" }) { items.append(URLQueryItem(name: "embed", value: "1")) }
        components.queryItems = items
        return components.url?.absoluteString ?? address
    }

    // MARK: - Public preview parsing

    struct Link: Equatable {
        let name: String
        let url: String
    }

    struct Post: Equatable {
        let id: Int
        let title: String
        let text: String
        let poster: String?
        let date: String
        let video: String?
        let links: [Link]
        /// What a "名称：… 描述：…" post says under 描述 (or 简介, 剧情…); nil when the post isn't written that way.
        var description: String? = nil
        /// The file the post itself carries is a song (an audio attachment), not a video.
        var audio: Bool = false
    }

    private static let nameKeys: Set<String> = ["名称", "片名", "名字", "标题", "剧名", "影片名称", "资源名称", "名稱"]
    private static let descriptionKeys: Set<String> = ["描述", "简介", "剧情", "介绍", "内容简介", "剧情简介", "劇情", "簡介", "描述信息"]
    /// Other "key: value" lines of a post: they end a description and are not part of it.
    private static let otherKeys: Set<String> = ["大小", "标签", "標籤", "类型", "类别", "年份", "年代", "评分", "导演", "主演", "演员", "地区", "语言", "清晰度", "画质",
                                                 "格式", "时长", "更新", "状态", "集数", "版本", "夸克", "迅雷", "百度", "阿里", "UC", "天翼", "移动", "115", "链接",
                                                 "資源", "资源", "来源", "文件大小", "分享", "网盘", "提取码", "密码", "访问码", "via"]

    /// A post written as "键：值" lines: its title (名称) and its description (描述, which can run over several lines until the
    /// next such line). Nil values when the post isn't written that way, so a free-text post keeps its first line and whole text.
    static func structured(_ text: String) -> (title: String?, description: String?) {
        guard let regex = try? NSRegularExpression(pattern: "^[^\\p{L}\\p{N}]*([\\p{L}\\p{N}]{1,8})\\s*[:：]\\s*(.*)$") else { return (nil, nil) }
        var title: String?
        var lines: [String] = []
        var inDescription = false
        var sawDescription = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let range = NSRange(location: 0, length: (line as NSString).length)
            if let match = regex.firstMatch(in: line, range: range) {
                let key = (line as NSString).substring(with: match.range(at: 1))
                let value = (line as NSString).substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                if nameKeys.contains(key) { title = value.isEmpty ? title : value; inDescription = false; continue }
                if descriptionKeys.contains(key) { sawDescription = true; inDescription = true; if !value.isEmpty { lines.append(value) }; continue }
                if otherKeys.contains(key) || otherKeys.contains(key.uppercased()) { inDescription = false; continue }
            }
            if inDescription, !line.isEmpty { lines.append(line) }
        }
        let description = sawDescription && !lines.isEmpty ? lines.joined(separator: "\n") : nil
        return (title, description)
    }

    /// Every post a preview or embed page carries, in page order. A mirror that
    /// rewrites the page may quote attributes with single quotes or none, so
    /// every attribute pattern here accepts all three spellings.
    static func posts(in html: String, channel: String) -> [Post] {
        guard let regex = try? NSRegularExpression(pattern: "data-post\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))") else { return [] }
        let source = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: source.length))
        var posts: [Post] = []
        for (index, match) in matches.enumerated() {
            let named = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            let parts = source.substring(with: named).split(separator: "/")
            guard parts.count == 2, let id = Int(parts[1]) else { continue }
            let start = match.range.location
            let end = index + 1 < matches.count ? matches[index + 1].range.location : source.length
            posts.append(parse(source.substring(with: NSRange(location: start, length: end - start)), id: id, channel: channel))
        }
        return posts
    }

    private static func parse(_ chunk: String, id: Int, channel: String) -> Post {
        let poster = (first("background-image\\s*:\\s*url\\(\\s*[\"']?([^\"')]+)[\"']?\\s*\\)", in: chunk)
            ?? first("<video[^>]*\\bposter\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: chunk)
            ?? first("<img[^>]+\\bsrc\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: chunk))
            .map { HTMLText.name($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        let textHTML = messageTextHTML(in: chunk)
        let text = HTMLText.plain(textHTML)
        let layout = structured(text)
        let title = layout.title ?? text.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        let date = first("<time[^>]+datetime\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: chunk).map { String($0.prefix(10)) } ?? ""
        // A post's drive and episode links often sit in its inline keyboard
        // buttons rather than its text; those anchors carry the same links
        // through the same filtering (mentions, other channels and bot starts
        // stay out), after the text's own links.
        let textLinks = links(in: textHTML, channel: channel, postID: id)
        let buttonHTML = groups("<a[^>]*>.*?</a>", in: chunk).map { $0[0] }
            .filter { $0.contains("tgme_widget_message_inline_button") }.joined()
        let buttonLinks = links(in: buttonHTML, channel: channel, postID: id)
            .filter { button in !textLinks.contains(where: { $0.url == button.url }) }
        let video = video(in: chunk)
        let audio = video == nil ? self.audio(in: chunk) : nil
        return Post(id: id, title: title.isEmpty ? L10n.text("Telegram post") : title, text: text, poster: poster,
                    date: date, video: video ?? audio, links: withTypedCodes(textLinks + buttonLinks, text: text),
                    description: layout.description, audio: audio != nil)
    }

    /// A post's message text markup, up to its own closing `</div>`: the text can
    /// hold nested divs (a quote, a code block), and stopping at the first
    /// `</div>` cut the text — and every link after the nested block — short.
    private static func messageTextHTML(in chunk: String) -> String {
        let source = chunk as NSString
        guard let regex = try? NSRegularExpression(pattern: "tgme_widget_message_text[^>]*>", options: [.caseInsensitive]),
              let match = regex.firstMatch(in: chunk, range: NSRange(location: 0, length: source.length)) else { return "" }
        let start = match.range.location + match.range.length
        var depth = 1
        var location = start
        while location < source.length {
            let rest = NSRange(location: location, length: source.length - location)
            let open = source.range(of: "<div", options: [.caseInsensitive], range: rest)
            let close = source.range(of: "</div>", options: [.caseInsensitive], range: rest)
            guard close.location != NSNotFound else { break }
            if open.location != NSNotFound, open.location < close.location {
                depth += 1
                location = open.location + 4
            } else {
                depth -= 1
                if depth == 0 {
                    return source.substring(with: NSRange(location: start, length: close.location - start))
                }
                location = close.location + 6
            }
        }
        return source.substring(from: start)
    }

    /// The direct video address a page carries, if any.
    /// The direct audio address a page carries (a song attachment), if any.
    static func audio(in html: String) -> String? {
        first("<audio[^>]*\\bsrc\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: html)
            .map { HTMLText.name($0) }
    }

    static func video(in html: String) -> String? {
        (first("<video[^>]*\\bsrc\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: html)
            ?? first("<source[^>]*\\bsrc\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: html)
            ?? first("property\\s*=\\s*[\"']og:video(?::secure_url)?[\"'][^>]*content\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: html)
            ?? first("content\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))[^>]*property\\s*=\\s*[\"']og:video(?::secure_url)?[\"']", in: html))
            .map { HTMLText.name($0) }
    }

    /// The episode links in a post's text: its comment-thread ranges, links to other posts
    /// of the channel, and external lines. Mentions, hashtags and the channel's own
    /// address stay out.
    private static func links(in html: String, channel: String, postID: Int) -> [Link] {
        let labels = lineLabels(in: html)
        return groups("<a[^>]+href\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))[^>]*>(.*?)</a>", in: html).compactMap { match in
            // A web mirror writes Telegram's own addresses behind its host (`https://mirror/https://t.me/user`): unwrapped, a
            // mention is a mention again and a post link is a post link, instead of both turning into "external lines"
            // (T542: `@djya5` listed as an episode that could only be sniffed).
            let rawHref = match[1].isEmpty ? match[2] : match[1]
            let href = unwrapMirror(HTMLText.name(rawHref))
            var name = HTMLText.name(match[3].replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
            // "夸克：<link>" lines (T554): when the link's own text is only an address, the line's label names the episode.
            if name.isEmpty || name.lowercased().hasPrefix("http"), let label = labels[rawHref] { name = label }
            guard let url = URL(string: href), let host = url.host()?.lowercased() else { return nil }
            if officialHosts.contains(host) || url.pathComponents.filter({ $0 != "/" }).first?.lowercased() == channel.lowercased() {
                let parts = url.pathComponents.filter { $0 != "/" }
                guard parts.count == 2, parts[0].lowercased() == channel.lowercased(), let id = Int(parts[1]) else { return nil }
                // The post's own address is its date link, not an episode; its comment thread is.
                let isComment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "comment" }) == true
                if id == postID, !isComment { return nil }
                return Link(name: name, url: href)
            }
            // Aliyun Drive shares can't be played here (no reader for them): not listed, so no episode that can only fail.
            if host.hasSuffix("alipan.com") || host.hasSuffix("aliyundrive.com") { return nil }
            // Guangya Drive shares (guangyapan.com) have no reader either (T556).
            if host.hasSuffix("guangyapan.com") { return nil }
            return href.contains("?q=") ? nil : Link(name: name, url: href)
        }
    }

    /// "标签：链接" lines: each link's address mapped to the short label in front of it on its own line
    /// ("夸克：…" gives "夸克"). Leading emoji and symbols are dropped; labels longer than 12 characters are not labels.
    static func lineLabels(in html: String) -> [String: String] {
        var result: [String: String] = [:]
        for match in groups("(?:^|<br\\s*/?>|</div>|\\n)([^<>：:\\n]{1,16})[：:]\\s*<a[^>]+href\\s*=\\s*(?:[\"']([^\"']+)[\"']|([^\\s>]+))", in: html) {
            let raw = HTMLText.name(match[1])
            let href = match[2].isEmpty ? match[3] : match[2]
            let label = String(raw.drop { !$0.isLetter && !$0.isNumber }).trimmingCharacters(in: .whitespaces)
            if !label.isEmpty, label.count <= 12, result[href] == nil { result[href] = label }
        }
        return result
    }

    /// A drive link whose extraction code sits beside it in the post's text ("提取码：ab12", "密码 ab12", "pwd=ab12") and not in
    /// the address: the code joins the address as `pwd`, so the share opens without asking. One code goes to every drive
    /// link that has none; as many codes as bare links go to them in order. Links with a `pwd` already, other links,
    /// and codes that are not four letters or digits stay as they are.
    static func withTypedCodes(_ links: [Link], text: String) -> [Link] {
        let codes = groups("(?:提取码|访问码|密码|校验码|pwd|code)\\s*[:：=]?\\s*([A-Za-z0-9]{4})(?![A-Za-z0-9])", in: text).compactMap { $0.count > 1 ? $0[1] : nil }
        guard !codes.isEmpty else { return links }
        func isDrive(_ url: URL) -> Bool {
            let host = url.host()?.lowercased() ?? ""
            return host.hasSuffix("baidu.com") || host.hasSuffix("quark.cn") || host == "drive.uc.cn" || host == "fast.uc.cn"
        }
        func bare(_ link: Link) -> Bool {
            guard let url = URL(string: link.url), isDrive(url) else { return false }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "pwd" } != true
        }
        let bareCount = links.filter(bare).count
        guard bareCount > 0, codes.count == 1 || codes.count == bareCount else { return links }
        var next = 0
        return links.map { link in
            guard bare(link), var parts = URLComponents(string: link.url) else { return link }
            let code = codes.count == 1 ? codes[0] : codes[next]
            next += 1
            var items = parts.queryItems ?? []
            items.append(URLQueryItem(name: "pwd", value: code))
            parts.queryItems = items
            return Link(name: link.name, url: parts.url?.absoluteString ?? link.url)
        }
    }

    /// `https://mirror/https://t.me/x` as `https://t.me/x`; any other address as it is.
    static func unwrapMirror(_ href: String) -> String {
        guard let range = href.range(of: "^https?://[^/]+/(?=https?://(?:www\\.)?(?:t\\.me|telegram\\.me|telegram\\.dog)/)", options: .regularExpression)
        else { return href }
        return String(href[range.upperBound...])
    }

    /// The first match's first non-empty capture: attribute patterns offer the
    /// quoted and unquoted spellings as alternative captures.
    private static func first(_ pattern: String, in text: String) -> String? {
        groups(pattern, in: text).first.flatMap { $0.dropFirst().first(where: { !$0.isEmpty }) }
    }

    private static func groups(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            (0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : source.substring(with: range)
            }
        }
    }

    private static let reserved: Set<String> = ["joinchat", "addstickers", "addlist", "share", "iv", "proxy", "socks",
                                                "setlanguage", "confirmphone", "login", "stickers", "wallpapers", "themes",
                                                "giftcode", "boost", "premium", "passport", "invoice", "telegram", "tme"]

    /// A Telegram username: 5–32 ASCII letters, digits and underscores, starting with a letter.
    private static func isUsername(_ value: String) -> Bool {
        guard (5...32).contains(value.count), !reserved.contains(value.lowercased()),
              let first = value.first, first.isASCII, first.isLetter else { return false }
        return value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}

extension Site {
    /// A public Telegram channel, browsed from its public preview. The key's case
    /// is a spelling, not a different source (`builtin.telegram.Foo` in a kept copy),
    /// and a configuration's copy running this source's api for a named channel is
    /// the same channel source under another key.
    public var isTelegram: Bool {
        key.lowercased().hasPrefix(TelegramSource.keyPrefix)
            || (api == TelegramSource.api && TelegramSource.channel(of: self) != nil)
    }

    /// Older kept copies carried a "Telegram " prefix on the channel name; lists show just the @name (T569).
    public var telegramDisplayNamed: Site {
        guard isTelegram, name.hasPrefix("Telegram @") else { return self }
        let short = String(name.dropFirst("Telegram ".count))
        var raw = raw
        raw["name"] = .string(short)
        var copy = Site(key: key, name: short, type: type, api: api, raw: raw)
        copy.provenance = provenance
        copy.detectedRuntime = detectedRuntime
        return copy
    }
}

extension Subscription {
    /// Telegram channel names without the old "Telegram " prefix (T569).
    public func withTelegramDisplayNames() -> Subscription {
        guard sites.contains(where: { $0.isTelegram && $0.name.hasPrefix("Telegram @") }) else { return self }
        return Subscription(origin: origin, importedAt: importedAt, sites: sites.map { $0.telegramDisplayNamed }, lives: lives, raw: raw)
    }

    /// Each Telegram-group channel once, first spelling and order kept. Applied to a
    /// kept copy as it loads (decoding bypasses `Subscription.parse`) and as it is
    /// kept, so a saved configuration that listed one channel several ways — case,
    /// `@name`, t.me address, trailing slash — shows and searches it once.
    public func deduplicatingTelegramChannels() -> Subscription {
        let deduped = TelegramSource.deduplicated(sites)
        guard deduped.count != sites.count else { return self }
        return Subscription(origin: origin, importedAt: importedAt, sites: deduped, lives: lives, raw: raw)
    }
}

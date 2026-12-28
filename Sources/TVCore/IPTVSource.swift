import Foundation

/// An Xtream Codes account or a Stalker (MAG/Ministra) portal, added as a live
/// source of its own (R52). The semantics follow apl-tv's data.js / stalker.js:
/// Xtream authenticates on `player_api.php`, then reads live categories and
/// streams; a Stalker portal handshakes for a token with a MAG user agent and
/// the MAC in a cookie, lists genres and all channels, and only turns a
/// channel's `cmd` into a playable address at play time (`create_link`).
///
/// The account travels in the subscription address itself, so nothing else in
/// the app changes: `xtream://host:port?username=…&password=…` (xtreams for
/// https), `stalker://host/c?mac=00:1A:…`. A pasted `player_api.php` address
/// with username/password, and a portal address carrying `?mac=`, read the
/// same way. Existing M3U/TXT/TVBox addresses are untouched — an Xtream
/// `get.php` M3U address still imports as the playlist it always was.
public enum IPTVSource: Equatable, Sendable {
    case xtream(server: URL, username: String, password: String, options: Options = Options())
    case stalker(portal: URL, mac: String, options: Options = Options())

    /// What to load from the panel/portal (XiTV's checkboxes): live channels,
    /// movies and series are each optional, the list editor pops after loading
    /// when asked, and an encrypted/password list is pulled with `listPassword`
    /// (0000 unless the viewer typed another).
    public struct Options: Equatable, Sendable {
        public var live = true
        public var movies = true
        public var series = true
        public var editList = true
        public var listPassword = "0000"
        public init() {}
    }

    public var options: Options {
        switch self {
        case .xtream(_, _, _, let options), .stalker(_, _, let options): return options
        }
    }
    public func with(options: Options) -> IPTVSource {
        switch self {
        case .xtream(let server, let user, let pass, _):
            return .xtream(server: server, username: user, password: pass, options: options)
        case .stalker(let portal, let mac, _):
            return .stalker(portal: portal, mac: mac, options: options)
        }
    }

    /// The canonical address this source is stored under.
    public var address: URL {
        switch self {
        case .xtream(let server, let username, let password, let options):
            var parts = URLComponents(url: server, resolvingAgainstBaseURL: false)!
            parts.scheme = server.scheme == "https" ? "xtreams" : "xtream"
            parts.queryItems = [URLQueryItem(name: "username", value: username),
                                URLQueryItem(name: "password", value: password)]
                + Self.optionItems(options)
            return parts.url!
        case .stalker(let portal, let mac, let options):
            var parts = URLComponents(url: portal, resolvingAgainstBaseURL: false)!
            parts.scheme = portal.scheme == "https" ? "stalkers" : "stalker"
            parts.queryItems = [URLQueryItem(name: "mac", value: mac)] + Self.optionItems(options)
            return parts.url!
        }
    }

    public var host: String {
        switch self {
        case .xtream(let server, _, _, _): return server.host() ?? "Xtream"
        case .stalker(let portal, _, _): return portal.host() ?? "Stalker"
        }
    }

    private static func optionItems(_ options: Options) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if !options.live { items.append(URLQueryItem(name: "live", value: "0")) }
        let vod = [options.movies ? "movies" : nil, options.series ? "series" : nil]
            .compactMap { $0 }.joined(separator: ",")
        items.append(URLQueryItem(name: "vod", value: vod.isEmpty ? "none" : vod))
        if !options.editList { items.append(URLQueryItem(name: "edit", value: "0")) }
        items.append(URLQueryItem(name: "pwd", value: options.listPassword))
        return items
    }

    static func options(from query: [String: String]) -> Options {
        var options = Options()
        if query["live"] == "0" { options.live = false }
        if let vod = query["vod"] {
            options.movies = vod.contains("movies")
            options.series = vod.contains("series")
        }
        if query["edit"] == "0" { options.editList = false }
        if let pwd = query["pwd"], !pwd.isEmpty { options.listPassword = pwd }
        return options
    }

    public var kindName: String {
        switch self {
        case .xtream: return "Xtream"
        case .stalker: return "Stalker"
        }
    }

    /// The source's short title (R77): "X-<host>" / "S-<host>". The old
    /// "Xtream · <host>" / "Stalker · <host>" was too long on a tile.
    public var shortName: String {
        switch self {
        case .xtream: return "X-" + host
        case .stalker: return "S-" + host
        }
    }

    /// A title saved under the old long form, shortened for display
    /// (R77): sources added before keep their stored name and identity,
    /// only the shown title drops the long prefix. Anything else is
    /// returned as it is, a viewer's own name included.
    public static func shortenedTitle(_ title: String) -> String {
        for (long, short) in [("Xtream · ", "X-"), ("Stalker · ", "S-")] where title.hasPrefix(long) {
            return short + title.dropFirst(long.count)
        }
        return title
    }

    /// The subscription this source imports as: its live playlist (when live
    /// is on) and one on-demand source for its movies/series (when either is
    /// on), both under the address it was added by.
    public func subscription() -> Subscription {
        let name = shortName
        var sites: [Site] = []
        if options.movies || options.series {
            let key = "iptv-" + String(PluginChecksum.sha256(Data(address.absoluteString.utf8)).prefix(12))
            sites = [Site(key: key, name: name, type: 4, api: address.absoluteString,
                          raw: ["key": .string(key), "name": .string(name), "type": .number(4),
                                "api": .string(address.absoluteString),
                                "iptv": .string(address.absoluteString)])]
        }
        return Subscription(origin: address, importedAt: Date(), sites: sites,
                            lives: options.live ? [LiveSource(name: name, url: address)] : [], raw: [:])
    }

    /// Reads an added address as an Xtream/Stalker source, or nil when it is
    /// anything else (a subscription, a playlist, a spider…).
    public static func parse(_ url: URL) -> IPTVSource? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host(), !host.isEmpty else { return nil }
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .compactMap { item in item.value.map { (item.name.lowercased(), $0) } },
            uniquingKeysWith: { first, _ in first })
        func httpURL(scheme: String, path: String) -> URL? {
            var parts = URLComponents()
            parts.scheme = scheme; parts.host = host; parts.port = url.port
            parts.path = path
            return parts.url
        }
        switch scheme {
        case "xtream", "xtreams":
            guard let user = query["username"], !user.isEmpty,
                  let pass = query["password"], !pass.isEmpty,
                  let server = httpURL(scheme: scheme == "xtreams" ? "https" : "http",
                                       path: Self.serverPath(url.path)) else { return nil }
            return .xtream(server: server, username: user, password: pass, options: Self.options(from: query))
        case "stalker", "stalkers":
            guard let mac = query["mac"].flatMap(Self.normalizedMAC),
                  let portal = httpURL(scheme: scheme == "stalkers" ? "https" : "http",
                                       path: url.path.isEmpty ? "/c" : url.path) else { return nil }
            return .stalker(portal: portal, mac: mac, options: Self.options(from: query))
        case "http", "https":
            let path = url.path.lowercased()
            if path.hasSuffix("/player_api.php") || path == "/player_api.php"
                || path.hasSuffix("/get.php") || path == "/get.php" {
                // An Xtream M3U subscription link (get.php?username=…&password=…&type=m3u_plus)
                // is the account itself: live, movies and series all read from the panel.
                guard let user = query["username"], !user.isEmpty,
                      let pass = query["password"], !pass.isEmpty,
                      let server = httpURL(scheme: scheme,
                                           path: Self.serverPath(String(url.path.dropLast(
                                               url.path.lowercased().hasSuffix("player_api.php")
                                                   ? "player_api.php".count : "get.php".count))))
                else { return nil }
                return .xtream(server: server, username: user, password: pass,
                               options: Self.options(from: query))
            }
            if let mac = query["mac"].flatMap(Self.normalizedMAC),
               path.hasSuffix("/c") || path.contains("portal.php") || path.contains("stalker") {
                guard let portal = httpURL(scheme: scheme, path: url.path) else { return nil }
                return .stalker(portal: portal, mac: mac, options: Self.options(from: query))
            }
            return nil
        default:
            return nil
        }
    }

    /// What a person typed in the add form: a bare host gets http://, an
    /// Xtream panel address loses its `/player_api.php` / `/get.php` tail.
    public static func xtream(server typed: String, username: String, password: String) -> IPTVSource? {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !pass.isEmpty,
              let url = try? WebAddress.resolve(typed: typed) else { return nil }
        var path = url.path
        for tail in ["/player_api.php", "/get.php", "/xmltv.php", "/panel_api.php"] where path.lowercased().hasSuffix(tail) {
            path = String(path.dropLast(tail.count))
        }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.path = Self.serverPath(path); parts.query = nil; parts.fragment = nil
        guard let server = parts.url else { return nil }
        return .xtream(server: server, username: user, password: pass)
    }

    public static func stalker(portal typed: String, mac typedMAC: String) -> IPTVSource? {
        guard let mac = normalizedMAC(typedMAC),
              let url = try? WebAddress.resolve(typed: typed) else { return nil }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if parts.path.isEmpty || parts.path == "/" { parts.path = "/c" }
        parts.query = nil; parts.fragment = nil
        guard let portal = parts.url else { return nil }
        return .stalker(portal: portal, mac: mac)
    }

    /// "001a79123456" / "00-1a-79-12-34-56" → "00:1A:79:12:34:56"; nil otherwise.
    public static func normalizedMAC(_ text: String) -> String? {
        let hex = text.filter { $0.isHexDigit }.uppercased()
        guard hex.count == 12 else { return nil }
        return stride(from: 0, to: 12, by: 2).map {
            String(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)])
        }.joined(separator: ":")
    }

    private static func serverPath(_ path: String) -> String {
        var path = path
        while path.hasSuffix("/") { path = String(path.dropLast()) }
        return path
    }
}

/// R66: panel/portal group metadata kept a few minutes, so opening a
/// group is one request, not five. Opening an Xtream group used to ask
/// auth + categories to name the groups, then auth + categories again
/// inside the channel read, then the category's streams — five serial
/// panel calls before a channel showed ("点开分组，频道加载不及时").
/// Auth, live categories and Stalker genres now answer from here while
/// fresh; the group's own channels are still read on opening it.
actor IPTVGroupCache {
    static let shared = IPTVGroupCache()
    private var xtreamAuth: [String: (at: Date, formats: [String])] = [:]
    private var xtreamCategories: [String: (at: Date, rows: [(id: String, name: String)])] = [:]
    private var stalkerGenres: [String: (at: Date, rows: [(id: String, title: String)])] = [:]
    private static let fresh: TimeInterval = 600
    func auth(_ key: String) -> [String]? {
        guard let hit = xtreamAuth[key], Date().timeIntervalSince(hit.at) < Self.fresh else { return nil }
        return hit.formats
    }
    func setAuth(_ key: String, _ formats: [String]) { xtreamAuth[key] = (Date(), formats) }
    func categories(_ key: String) -> [(id: String, name: String)]? {
        guard let hit = xtreamCategories[key], Date().timeIntervalSince(hit.at) < Self.fresh else { return nil }
        return hit.rows
    }
    func setCategories(_ key: String, _ rows: [(id: String, name: String)]) { xtreamCategories[key] = (Date(), rows) }
    func genres(_ key: String) -> [(id: String, title: String)]? {
        guard let hit = stalkerGenres[key], Date().timeIntervalSince(hit.at) < Self.fresh else { return nil }
        return hit.rows
    }
    func setGenres(_ key: String, _ rows: [(id: String, title: String)]) { stalkerGenres[key] = (Date(), rows) }
}

extension HTTPClient {
    /// Proves the account answers (Xtream auth / Stalker handshake) without
    /// reading the whole channel list: adding and refreshing stay light, the
    /// channels load when the live source is opened.
    public func iptvVerify(_ source: IPTVSource) async throws {
        switch source {
        case .xtream(let server, let user, let pass, _):
            _ = try await xtreamAuth(server: server, username: user, password: pass)
        case .stalker(let portal, let mac, _):
            _ = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self, fresh: true)
        }
    }

    /// The source's live channels, grouped as the panel/portal groups them.
    public func iptvChannels(_ source: IPTVSource) async throws -> [Channel] {
        let hidden = IPTVEditStore.hidden(for: source.address.absoluteString)
        let channels: [Channel]
        switch source {
        case .xtream(let server, let user, let pass, _):
            channels = try await xtreamChannels(server: server, username: user, password: pass, hidden: hidden)
        case .stalker(let portal, let mac, _):
            channels = try await stalkerChannels(portal: portal, mac: mac)
        }
        // Groups hidden in the list editor stay out — hiding every group
        // shows none (R54: the old all-hidden fallback put the whole huge
        // list back, so Hide All appeared to do nothing).
        return channels.filter { !hidden.contains("live:" + $0.group) }
    }

    /// R54, the Air Client shape: a panel/portal source is opened by its
    /// groups first — only the groups are read, and a group's channels are
    /// read when that group is opened, never the whole account up front.
    /// The shown live groups (hidden ones left out), in panel order.
    public func iptvShownLiveGroups(_ source: IPTVSource) async throws -> [String] {
        let hidden = IPTVEditStore.hidden(for: source.address.absoluteString)
        var seen = Set<String>()
        return try await iptvLiveGroups(source).filter {
            !$0.isEmpty && !hidden.contains("live:" + $0) && seen.insert($0).inserted
        }
    }

    /// One live group's channels, read on opening that group.
    public func iptvChannels(_ source: IPTVSource, group: String) async throws -> [Channel] {
        switch source {
        case .xtream(let server, let user, let pass, _):
            // R66: this group only, by category_id, straight away — the
            // categories (and auth) answer from IPTVGroupCache while fresh,
            // so opening a group is the one streams request, as Air Client
            // opens it, not five serial panel calls.
            let categories = try await xtreamLiveCategories(server: server, username: user, password: pass)
            guard let category = categories.first(where: { $0.name == group }) else { return [] }
            return try await xtreamChannels(server: server, username: user, password: pass,
                                            onlyCategoryID: category.id)
                .filter { $0.group == group }
        case .stalker(let portal, let mac, _):
            return try await stalkerGroupChannels(portal: portal, mac: mac, group: group)
        }
    }

    /// A Stalker genre's channels page by page (get_ordered_list, as OTT
    /// Navigator / apl-tv read a category); a portal that answers that
    /// badly falls back to the full list filtered to the group.
    private func stalkerGroupChannels(portal: URL, mac: String, group: String) async throws -> [Channel] {
        let session = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self)
        let genres = try await stalkerGenres(session: session, portal: portal, mac: mac)
        guard let genreID = genres.first(where: { $0.title == group })?.id else { return [] }
        do {
            var channels: [Channel] = [], seen = Set<String>()
            // R66: pages after the first are read six at a time, in page
            // order — a genre of hundreds is dozens of small pages, and
            // reading them one by one left the opened group blank for
            // seconds after the tap. The first page says how many there are.
            func pageRows(_ page: Int) async throws -> (rows: [JSONValue], total: Int) {
                let params = "type=itv&action=get_ordered_list&genre=\(genreID)"
                    + "&force_ch_link_check=&fav=0&sortby=number&hd=0&p=\(page)"
                let answer = try await stalkerCall(session: session, portal: portal, mac: mac, params: params)
                let rows = answer.object?["data"]?.array ?? answer.array ?? []
                return (rows, Int(answer.object?["total_items"]?.string ?? "") ?? rows.count)
            }
            let firstPage = try await pageRows(1)
            var pages: [[JSONValue]] = [firstPage.rows]
            if !firstPage.rows.isEmpty, firstPage.total > firstPage.rows.count {
                let pageCount = min(300, (firstPage.total + firstPage.rows.count - 1) / firstPage.rows.count)
                var next = 2
                while next <= pageCount {
                    let batch = Array(next...min(pageCount, next + 5))
                    let fetched = try await withThrowingTaskGroup(of: (Int, [JSONValue]).self) { tasks in
                        for page in batch {
                            tasks.addTask { (page, try await pageRows(page).rows) }
                        }
                        var byPage: [Int: [JSONValue]] = [:]
                        for try await (page, rows) in tasks { byPage[page] = rows }
                        return batch.map { byPage[$0] ?? [] }
                    }
                    pages += fetched
                    next += batch.count
                }
            }
            for rows in pages {
                for row in rows {
                    guard let fields = row.object,
                          let id = fields["id"]?.string, !id.isEmpty,
                          let name = fields["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !name.isEmpty, seen.insert(id).inserted else { continue }
                    var cmd = fields["cmd"]?.string ?? ""
                    if cmd.isEmpty, let first = fields["cmds"]?.array?.first?.object {
                        cmd = first["url"]?.string ?? first["cmd"]?.string ?? ""
                    }
                    if cmd.isEmpty { cmd = "ffrt http://localhost/ch/\(id)_" }
                    let logo = fields["logo"]?.string.flatMap {
                        $0.isEmpty ? nil : try? WebAddress.resolve($0, relativeTo: portal)
                    }
                    var channel = Channel(name: name, group: group,
                                          url: StalkerSession.playAddress(portal: portal, mac: mac, cmd: cmd),
                                          logo: logo, headers: StalkerSession.headers(portal: portal, mac: mac))
                    channel.guideID = fields["xmltv_id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                    channels.append(channel)
                }
            }
            if !channels.isEmpty { return channels }
        } catch {
            // Fall through to the full list below.
        }
        return try await stalkerChannels(portal: portal, mac: mac).filter { $0.group == group }
    }

    // MARK: Xtream

    func xtreamAPI(server: URL, username: String, password: String,
                   action: String? = nil, extra: [(String, String)] = []) async throws -> JSONValue {
        var parts = URLComponents(url: server.appending(path: "player_api.php"), resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "username", value: username),
                     URLQueryItem(name: "password", value: password)]
        if let action { items.append(URLQueryItem(name: "action", value: action)) }
        items += extra.map { URLQueryItem(name: $0.0, value: $0.1) }
        parts.queryItems = items
        guard let url = parts.url else { throw TVError.invalidURL }
        // R75: some panels (spacextv.live, tested 2026-12-27) answer a
        // share of player_api.php asks with an HTTP 403 "Account sharing
        // detected" page, and sometimes cut a long JSON answer short; the
        // same ask a few seconds later answers whole. One shot made the
        // channel/VOD list fail at random while other players, which ask
        // again, loaded it. Ask up to four times, spaced, before giving
        // up; a parsed answer (including an auth refusal) returns at once.
        var lastError: Error?
        for attempt in 0..<4 {
            if attempt > 0 {
                try await Task.sleep(for: .seconds(Double(attempt) * 1.2))
                Diagnostics.shared.record(.warning, "xtream",
                    "panel ask retry \(attempt) action=\(action ?? "auth") host=\(server.host() ?? "-")")
            }
            do {
                // R96: once a stream name is remembered for this
                // host, the lists ask under that same name (apl-tv
                // `uaFor`: one name for lists and video), not the
                // browser name beside it — two names on one account
                // at once is what sharing detection refuses. And
                // the ask closes its connection instead of leaving
                // an idle socket in the shared pool beside the
                // stream's own socket on the same host.
                var headers = ["Connection": "close"]
                if let host = server.host(),
                   let remembered = (UserDefaults.standard
                       .dictionary(forKey: "panelVidUA")?[host]) as? String,
                   let name = PanelHLS.validRememberedName(remembered) {
                    headers["User-Agent"] = name
                }
                let (data, _) = try await get(url, headers: headers,
                                              fresh: true, limit: Self.subscriptionLimit)
                if let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
                    return value
                }
                lastError = TVError.unsupported(L10n.text("The Xtream server did not answer as an Xtream panel. Check the server address."))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? TVError.unsupported(L10n.text("The Xtream server did not answer as an Xtream panel. Check the server address."))
    }

    /// The account check apl-tv makes first: auth must be 1 and the account
    /// active, said plainly when it is not. Returns the allowed output formats.
    private func xtreamCacheKey(server: URL, username: String, password: String) -> String {
        PluginChecksum.sha256(Data("\(server.absoluteString)|\(username)|\(password)".utf8))
    }

    /// The panel's live categories, from IPTVGroupCache while fresh (R66).
    private func xtreamLiveCategories(server: URL, username: String, password: String)
        async throws -> [(id: String, name: String)] {
        let key = xtreamCacheKey(server: server, username: username, password: password)
        if let cached = await IPTVGroupCache.shared.categories(key) { return cached }
        _ = try await xtreamAuth(server: server, username: username, password: password)
        let answer = try await xtreamAPI(server: server, username: username, password: password,
                                         action: "get_live_categories")
        let rows: [(id: String, name: String)] = (answer.array ?? []).compactMap { category in
            guard let fields = category.object, let id = fields["category_id"]?.string,
                  let name = fields["category_name"]?.string else { return nil }
            return (id, name)
        }
        await IPTVGroupCache.shared.setCategories(key, rows)
        return rows
    }

    /// A portal's genres, from IPTVGroupCache while fresh (R66).
    private func stalkerGenres(session: StalkerSession.Session, portal: URL, mac: String)
        async throws -> [(id: String, title: String)] {
        let key = portal.absoluteString + "|" + mac
        if let cached = await IPTVGroupCache.shared.genres(key) { return cached }
        let answer = try await stalkerCall(session: session, portal: portal, mac: mac,
                                           params: "type=itv&action=get_genres")
        let rows: [(id: String, title: String)] = (answer.array ?? []).compactMap { genre in
            guard let fields = genre.object, let id = fields["id"]?.string,
                  let title = fields["title"]?.string ?? fields["name"]?.string else { return nil }
            return (id, title)
        }
        await IPTVGroupCache.shared.setGenres(key, rows)
        return rows
    }

    private func xtreamAuth(server: URL, username: String, password: String) async throws -> [String] {
        let key = xtreamCacheKey(server: server, username: username, password: password)
        if let cached = await IPTVGroupCache.shared.auth(key) { return cached }
        let answer = try await xtreamAPI(server: server, username: username, password: password)
        guard let info = answer.object?["user_info"]?.object, info["auth"]?.string == "1" else {
            throw TVError.unsupported(L10n.text("The Xtream server refused this username or password."))
        }
        if let status = info["status"]?.string, !status.isEmpty, status.lowercased() != "active" {
            throw TVError.unsupported(L10n.text("This Xtream account is %@.", status))
        }
        let formats = info["allowed_output_formats"]?.array?.compactMap(\.string) ?? []
        // R96: what the account itself says, named in the log (no
        // credential): connections in use against the limit and
        // the formats offered. A stream refused under every name
        // while active_cons is already at max_connections, or with
        // no m3u8 offered, is not a name problem at all — apl-tv
        // asks the account exactly this after a refusal
        // (whyRefused); here it is recorded when the lists load,
        // and the formats are kept per host for the open's log.
        let active = info["active_cons"]?.string ?? "?"
        let maxCons = info["max_connections"]?.string ?? "?"
        Diagnostics.shared.record(.info, "xtream",
            "account host=\(server.host() ?? "-") active=\(active) max=\(maxCons) formats=\(formats.joined(separator: ",")) hls=\(PanelHLS.offersHLS(formats: formats))")
        if let host = server.host() {
            var map = UserDefaults.standard.dictionary(forKey: "panelFormats") ?? [:]
            map[host] = formats
            UserDefaults.standard.set(map, forKey: "panelFormats")
        }
        await IPTVGroupCache.shared.setAuth(key, formats)
        return formats
    }

    private func xtreamChannels(server: URL, username: String, password: String,
                                hidden: Set<String> = [], onlyCategoryID: String? = nil) async throws -> [Channel] {
        let formats = try await xtreamAuth(server: server, username: username, password: password)
        let categoryOrder = try await xtreamLiveCategories(server: server, username: username, password: password)
        var groupNames: [String: String] = [:]
        for category in categoryOrder { groupNames[category.id] = category.name }
        // R54: refresh reads only the shown lists. With groups hidden, ask
        // the panel per shown category instead of pulling every channel of
        // a huge account and throwing most of it away.
        let rows: [JSONValue]
        if let onlyCategoryID {
            let streams = try await xtreamAPI(server: server, username: username, password: password,
                                              action: "get_live_streams",
                                              extra: [("category_id", onlyCategoryID)])
            rows = streams.array ?? []
        } else if hidden.isEmpty {
            let streams = try await xtreamAPI(server: server, username: username, password: password,
                                              action: "get_live_streams")
            guard let all = streams.array else {
                throw TVError.unsupported(L10n.text("The Xtream server returned no channel list."))
            }
            rows = all
        } else {
            let shownIDs = categoryOrder.filter { !hidden.contains("live:" + $0.name) }.map(\.id)
            if shownIDs.isEmpty && !categoryOrder.isEmpty { return [] }
            var gathered: [JSONValue] = []
            for id in shownIDs {
                let streams = try await xtreamAPI(server: server, username: username, password: password,
                                                  action: "get_live_streams",
                                                  extra: [("category_id", id)])
                gathered += streams.array ?? []
            }
            rows = gathered
        }
        // R88: one channel, one address. The panel gives only a
        // stream_id; the play address is ours to spell, and the spelling
        // is .m3u8, full stop (apl-tv on iOS defaults liveFormat to m3u8;
        // AVPlayer cannot open a raw .ts at all). R61-R87 spelled three
        // "routes" (.m3u8, the same under VLC's name, .ts) and rotated
        // through them on the account's one connection — every rotation
        // was another open of the same channel, panels refused or held
        // the connection, and channels went black and were skipped while
        // other players, opening the one m3u8 address once, played.
        // Now: the single .m3u8 address, asked under VLC's name first
        // (apl-tv's first player name; panels that refuse AVPlayer's own
        // name let it in). The only fallback is the SAME address under
        // the native name, opened once, only after the first ask has
        // clearly failed and its connection is let go — no suffix
        // rotation, no .ts line.
        Diagnostics.shared.record(.info, "xtream",
            "live m3u8 host=\(server.host() ?? "-") formats=\(formats.joined(separator: ","))")
        var channels: [Channel] = [], seen = Set<String>()
        for row in rows {
            guard let fields = row.object,
                  let id = fields["stream_id"]?.string, !id.isEmpty,
                  let name = fields["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, seen.insert(id).inserted else { continue }
            func segment(_ text: String) -> String {
                text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
            }
            func line(_ ext: String) -> URL? {
                var parts = URLComponents(url: server, resolvingAgainstBaseURL: false)!
                parts.percentEncodedPath = (server.path.hasSuffix("/") ? String(server.path.dropLast()) : server.path)
                    + "/live/\(segment(username))/\(segment(password))/\(segment(id)).\(ext)"
                return parts.url
            }
            guard let first = line("m3u8") else { continue }
            let logo = fields["stream_icon"]?.string.flatMap {
                $0.isEmpty ? nil : try? WebAddress.resolve($0, relativeTo: server)
            }
            var channel = Channel(name: name,
                                  group: groupNames[fields["category_id"]?.string ?? ""] ?? "",
                                  url: first, logo: logo,
                                  headers: ["User-Agent": "VLC/3.0.21 LibVLC/3.0.21"])
            channel.guideID = fields["epg_channel_id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            // R94: no second line. The old alternate was this same
            // .m3u8 address without headers — not another server, only
            // the same ask again on the account's one connection, and
            // a black-but-ready open remembered it, so the next open
            // started on "line 2" and failed there (BBC 1 HD,
            // 2026-12-28). Name fallback lives inside the one ask
            // (`PanelHLS.nameOrder`); failure reconnects this address,
            // spaced and bounded.
            channels.append(channel)
        }
        guard !channels.isEmpty || !hidden.isEmpty else { throw TVError.emptyPlaylist }
        return channels
    }

    // MARK: Stalker

    private func stalkerChannels(portal: URL, mac: String) async throws -> [Channel] {
        let session = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self)
        async let genresAnswer = stalkerCall(session: session, portal: portal, mac: mac,
                                             params: "type=itv&action=get_genres")
        async let channelsAnswer = stalkerCall(session: session, portal: portal, mac: mac,
                                               params: "type=itv&action=get_all_channels")
        let genres = try await genresAnswer
        let answer = try await channelsAnswer
        var groupNames: [String: String] = [:]
        for genre in genres.array ?? [] {
            guard let fields = genre.object, let id = fields["id"]?.string,
                  let name = fields["title"]?.string ?? fields["name"]?.string else { continue }
            groupNames[id] = name
        }
        let rows = answer.object?["data"]?.array ?? answer.array ?? []
        var channels: [Channel] = [], seen = Set<String>()
        for row in rows {
            guard let fields = row.object,
                  let id = fields["id"]?.string, !id.isEmpty,
                  let name = fields["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, seen.insert(id).inserted else { continue }
            // The channel's cmd, else its first listed cmd, else the portal's
            // usual form for its id — create_link turns any of them into a link.
            var cmd = fields["cmd"]?.string ?? ""
            if cmd.isEmpty, let first = fields["cmds"]?.array?.first?.object {
                cmd = first["url"]?.string ?? first["cmd"]?.string ?? ""
            }
            if cmd.isEmpty { cmd = "ffrt http://localhost/ch/\(id)_" }
            let logo = fields["logo"]?.string.flatMap {
                $0.isEmpty ? nil : try? WebAddress.resolve($0, relativeTo: portal)
            }
            var channel = Channel(name: name,
                                  group: groupNames[fields["tv_genre_id"]?.string ?? ""] ?? "",
                                  url: StalkerSession.playAddress(portal: portal, mac: mac, cmd: cmd),
                                  logo: logo, headers: StalkerSession.headers(portal: portal, mac: mac))
            channel.guideID = fields["xmltv_id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            channels.append(channel)
        }
        guard !channels.isEmpty else { throw TVError.emptyPlaylist }
        return channels
    }

    /// One portal call with the session token; a token the portal forgot is
    /// re-handshaken once, as apl-tv does, never in a loop.
    func stalkerCall(session: StalkerSession.Session, portal: URL, mac: String,
                     params: String, retried: Bool = false) async throws -> JSONValue {
        do {
            let answer = try await StalkerSession.shared.request(api: session.api, portal: portal, mac: mac,
                                                                 token: session.token, params: params, http: self)
            // A token the portal forgot answers js:false / "Authorization
            // failed", not an HTTP error (apl-tv's tokenOk): handshake again.
            switch answer {
            case .null, .bool(false):
                throw TVError.unsupported(L10n.text("The portal refused this MAC address."))
            case .string(let text) where text.lowercased().contains("auth"):
                throw TVError.unsupported(L10n.text("The portal refused this MAC address."))
            default:
                return answer
            }
        } catch {
            guard !retried else { throw error }
            let fresh = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self, fresh: true)
            return try await stalkerCall(session: fresh, portal: portal, mac: mac, params: params, retried: true)
        }
    }
}

/// A Stalker portal session: the api address that answered the handshake and
/// its token, kept a few minutes so a refresh and a channel tap do not each
/// handshake (a new token ends the one other requests are using).
/// R73: the portal's last error text, written from the nested create_link
/// asks and read after them; a locked box so Swift 6 region isolation
/// accepts the capture (a plain captured var failed the archive).
final class PortalSaidBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    var text: String {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

actor StalkerSession {
    static let shared = StalkerSession()

    struct Session: Sendable {
        let api: URL
        let token: String
        let at: Date
    }

    private var sessions: [String: Session] = [:]

    private static let userAgent =
        "Mozilla/5.0 (QtEmbedded; U; Linux; C) AppleWebKit/533.3 (KHTML, like Gecko) MAG200 stbapp ver: 2 rev: 250 Safari/533.3"

    /// apl-tv's portal headers (stalker.js `headers`): the MAG name, the MAC
    /// cookie and the portal's own `/c/` as Referer. R60: the Referer was
    /// missing — portals that check it served the channel list but refused
    /// `create_link` / the stream itself, so a channel never started.
    static func headers(portal: URL, mac: String, token: String? = nil) -> [String: String] {
        let zone = TimeZone.current.identifier
        var headers = [
            "User-Agent": userAgent,
            "X-User-Agent": "Model: MAG250; Link: WiFi",
            "Referer": portalRoot(portal) + "/c/",
            "Cookie": "mac=\(mac.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? mac); stb_lang=en; timezone=\(zone.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? zone)",
        ]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        return headers
    }

    /// The portal's root, its `/c`, `portal.php`, `server/load.php` or
    /// `stalker_portal/…` tail taken off (apl-tv's Referer root).
    static func portalRoot(_ portal: URL) -> String {
        var root = portal.absoluteString
        while root.hasSuffix("/") { root = String(root.dropLast()) }
        if let range = root.range(of: "/stalker_portal", options: .caseInsensitive) {
            root = String(root[..<range.lowerBound])
        }
        for tail in ["/c", "/portal.php", "/server/load.php"] where root.lowercased().hasSuffix(tail) {
            root = String(root.dropLast(tail.count))
        }
        return root
    }

    /// A channel not yet resolved: its portal, MAC and cmd, turned into a real
    /// address by `resolve` when it is about to play. A video also carries its
    /// movie id (apl-tv's `::m<id>`), so a portal that gives no link for the
    /// cmd itself can be asked for the movie's files; an episode asked season
    /// by season carries its season/episode ids for the same reason.
    static func playAddress(portal: URL, mac: String, cmd: String, type: String = "itv",
                            movieID: String? = nil, series: String? = nil,
                            seasonID: String? = nil, episodeID: String? = nil) -> URL {
        var parts = URLComponents()
        parts.scheme = "stalker-play"
        parts.host = portal.host()
        parts.port = portal.port
        parts.path = portal.path
        var items = [URLQueryItem(name: "scheme", value: portal.scheme ?? "http"),
                     URLQueryItem(name: "mac", value: mac),
                     URLQueryItem(name: "type", value: type),
                     URLQueryItem(name: "cmd", value: cmd)]
        if let movieID, !movieID.isEmpty { items.append(URLQueryItem(name: "mid", value: movieID)) }
        if let series, !series.isEmpty { items.append(URLQueryItem(name: "series", value: series)) }
        if let seasonID, !seasonID.isEmpty { items.append(URLQueryItem(name: "sid", value: seasonID)) }
        if let episodeID, !episodeID.isEmpty { items.append(URLQueryItem(name: "eid", value: episodeID)) }
        parts.queryItems = items
        return parts.url!
    }

    static func isPlayAddress(_ url: URL) -> Bool { url.scheme?.lowercased() == "stalker-play" }

    func session(portal: URL, mac: String, http: HTTPClient, fresh: Bool = false) async throws -> Session {
        let key = portal.absoluteString + "|" + mac
        if !fresh, let kept = sessions[key], Date().timeIntervalSince(kept.at) < 20 * 60 {
            return kept
        }
        var lastError: Error = TVError.unsupported(
            L10n.text("The portal did not answer as a Stalker portal. Check the portal address and MAC."))
        for api in Self.apiCandidates(portal) {
            do {
                let answer = try await request(api: api, portal: portal, mac: mac, token: nil,
                                               params: "type=stb&action=handshake&token=&prehash=0", http: http)
                guard let token = answer.object?["token"]?.string, !token.isEmpty else { continue }
                // The box's profile, asked the way apl-tv (and a MAG box) asks
                // it: hd, the image/portal versions, the box type and
                // auth_second_step complete the authorization. R60: a bare
                // `get_profile` left some portals half-authorized — the list
                // loaded, but create_link / the stream was refused.
                let ver = "ImageDescription: 0.2.18-r23-250; PORTAL version: 5.6.1; API Version: JS API version: 343;"
                let profile = "type=stb&action=get_profile&hd=1&ver="
                    + (ver.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ver)
                    + "&num_banks=2&sn=&stb_type=MAG250&client_type=STB&image_version=218"
                    + "&video_out=hdmi&device_id=&device_id2=&signature=&auth_second_step=1"
                    + "&hw_version=1.7-BD-00&not_valid_token=0&timestamp=\(Int(Date().timeIntervalSince1970))"
                    + "&api_signature=262&prehash=0"
                let profileAnswer = try await request(api: api, portal: portal, mac: mac, token: token,
                                                      params: profile, http: http)
                if let fields = profileAnswer.object,
                   (fields["status"]?.string == "1" || fields["blocked"]?.string == "1"),
                   fields["id"]?.string == nil {
                    throw TVError.unsupported(L10n.text("The portal refused this MAC address."))
                }
                let session = Session(api: api, token: token, at: Date())
                sessions[key] = session
                return session
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// The addresses a pasted portal can mean, apl-tv's order: the .php itself,
    /// then portal.php / server/load.php / stalker_portal/server/load.php under
    /// its root, then under the bare host.
    static func apiCandidates(_ portal: URL) -> [URL] {
        var base = portal.absoluteString
        while base.hasSuffix("/") { base = String(base.dropLast()) }
        var out: [String] = []
        if base.lowercased().hasSuffix(".php") { out.append(base) }
        var root = base
        for tail in ["/c", "/portal.php", "/server/load.php"] where root.lowercased().hasSuffix(tail) {
            root = String(root.dropLast(tail.count))
        }
        if let range = root.range(of: "/stalker_portal", options: .caseInsensitive) {
            let hostRoot = String(root[..<range.lowerBound])
            out.append(hostRoot + "/stalker_portal/server/load.php")
            root = hostRoot
        }
        out += [root + "/portal.php", root + "/server/load.php", root + "/stalker_portal/server/load.php"]
        if let scheme = portal.scheme, let host = portal.host() {
            let bare = scheme + "://" + host + (portal.port.map { ":\($0)" } ?? "")
            if bare != root {
                out += [bare + "/portal.php", bare + "/server/load.php", bare + "/stalker_portal/server/load.php"]
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }.compactMap { URL(string: $0) }
    }

    func request(api: URL, portal: URL, mac: String, token: String?,
                 params: String, http: HTTPClient) async throws -> JSONValue {
        guard let url = URL(string: api.absoluteString + "?" + params + "&JsHttpRequest=1-xml") else {
            throw TVError.invalidURL
        }
        let (data, _) = try await http.get(url, headers: Self.headers(portal: portal, mac: mac, token: token),
                                           fresh: true, limit: HTTPClient.subscriptionLimit)
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            let text = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
            if text.contains("authoriz") || text.contains("forbidden") || text.contains("access denied") {
                throw TVError.unsupported(L10n.text("The portal refused this MAC address."))
            }
            throw TVError.unsupported(L10n.text("The portal did not answer as a Stalker portal. Check the portal address and MAC."))
        }
        return value.object?["js"] ?? value
    }

    /// `create_link` for a channel or video about to play; the answer's cmd,
    /// read the way apl-tv reads it (`linkOf` in stalker.js), is the playable
    /// address. R63: a video is asked the ways apl-tv asks it — its own cmd
    /// first, then its own list of files (the file's id as
    /// `/media/file_<id>.mpg`, the file's cmd, the file's own address) —
    /// because portals that keep a movie as files answer the cmd alone with
    /// "nothing_to_play" and no link, which is how every Stalker movie
    /// failed while live played. An episode asked season by season asks its
    /// files first, then its own cmd, as apl-tv's episodeLink does.
    func resolve(_ channel: Channel, http: HTTPClient) async throws -> Channel {
        let parts = URLComponents(url: channel.url, resolvingAgainstBaseURL: false)
        let query = Dictionary((parts?.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        }, uniquingKeysWith: { first, _ in first })
        guard let mac = query["mac"], let cmd = query["cmd"],
              var portalParts = parts else { throw TVError.invalidURL }
        portalParts.scheme = query["scheme"] ?? "http"
        portalParts.query = nil
        guard let portal = portalParts.url else { throw TVError.invalidURL }
        let type = ["itv", "vod", "series"].contains(query["type"] ?? "") ? query["type"]! : "itv"
        let linkType = type == "itv" ? "itv" : "vod"
        let session = try await session(portal: portal, mac: mac, http: http)
        let saidBox = PortalSaidBox()
        var said: String { saidBox.text }
        func ask(_ asked: String, series: String = "", ownFallback: Bool = true) async -> URL? {
            guard !asked.isEmpty else { return nil }
            let encoded = asked.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? asked
            guard let answer = try? await http.stalkerCall(
                session: session, portal: portal, mac: mac,
                params: "type=\(linkType)&action=create_link&cmd=\(encoded)&series=\(series)&forced_storage=0&disable_ad=0&download=0&force_ch_link_check=0")
            else { return nil }
            if let text = answer.object?["error"]?.string ?? answer.object?["msg"]?.string, !text.isEmpty {
                saidBox.text = text
            }
            return Self.playableLink(answerCmd: answer.object?["cmd"]?.string,
                                     askedCmd: ownFallback ? asked : "", portal: portal)
        }
        func files(movieID: String, seasonID: String, episodeID: String) async -> [[String: JSONValue]] {
            let answer = try? await http.stalkerCall(
                session: session, portal: portal, mac: mac,
                params: "type=\(type)&action=get_ordered_list&movie_id=\(movieID)&season_id=\(seasonID)&episode_id=\(episodeID)&p=1")
            return (answer?.object?["data"]?.array ?? []).compactMap(\.object)
        }
        func fileLink(_ file: [String: JSONValue]) async -> URL? {
            // apl-tv's fileWays: the file's id first, then its cmd, then its
            // own address as it is.
            if let id = file["id"]?.string, !id.isEmpty,
               let url = await ask("/media/file_\(id).mpg", ownFallback: false) { return url }
            if let fileCmd = file["cmd"]?.string, !fileCmd.isEmpty {
                if let url = await ask(fileCmd, ownFallback: false) { return url }
                if let url = Self.playableLink(answerCmd: nil, askedCmd: fileCmd, portal: portal) { return url }
            }
            return nil
        }
        var url: URL?
        if let episodeID = query["eid"], let movieID = query["mid"] {
            for file in await files(movieID: movieID, seasonID: query["sid"] ?? "0", episodeID: episodeID) {
                if let found = await fileLink(file) { url = found; break }
            }
            if url == nil { url = await ask(cmd) }
        } else {
            url = await ask(cmd, series: query["series"] ?? "")
            if url == nil, type != "itv", (query["series"] ?? "").isEmpty, let movieID = query["mid"] {
                for file in await files(movieID: movieID, seasonID: "0", episodeID: "0")
                where (file["cmd"]?.string ?? "") != cmd {
                    if let found = await fileLink(file) { url = found; break }
                }
            }
        }
        guard let url else {
            Diagnostics.shared.record(.warning, "stalker",
                "create_link gave no link host=\(portal.host() ?? "-") type=\(type)\(said.isEmpty ? "" : " portal said: " + String(said.prefix(80)))")
            throw TVError.unsupported(L10n.text(type == "itv"
                ? "The portal gave no playable address for this channel."
                : "The portal gave no playable address for this video.")
                + (said.isEmpty ? "" : " (" + String(said.prefix(80)) + ")"))
        }
        let headers = Self.headers(portal: portal, mac: mac)
        // R88: the address create_link gave, as it stands — no suffix
        // rewritten, no format rotation (apl-tv plays a portal's link
        // directly). R94: a live channel gets no second line — the
        // same address without the MAG headers is the same ask again
        // on the one connection, and a black-but-ready open
        // remembered it as "line 2". A movie/episode keeps that
        // fallback exactly as before (点播不回归).
        var resolved = Channel(name: channel.name, group: channel.group, url: url,
                               logo: channel.logo, headers: headers)
        if type != "itv" { resolved.alternates = [ChannelLine(url: url)] }
        resolved.guideID = channel.guideID
        Diagnostics.shared.record(.info, "stalker",
            "link resolved host=\(url.host() ?? "-") type=\(type) form=\(resolved.url.pathExtension.isEmpty ? "none" : resolved.url.pathExtension)")
        return resolved
    }

    /// apl-tv's `linkOf`: the portal's answer minus the player name a MAG box
    /// is told to run it with (`ffmpeg`, `ffrt`, `auto`, `rtsp` — R60: only
    /// `ffmpeg ` was stripped, so an `ffrt http://…` answer never resolved);
    /// an empty `stream=` filled from the cmd that was asked; a `localhost`
    /// placeholder read as the portal itself; and the channel's own cmd when
    /// the portal gives no link but the cmd already is one.
    static func playableLink(answerCmd: String?, askedCmd: String, portal: URL) -> URL? {
        func stripped(_ text: String, rtsp: Bool) -> String {
            let pattern = rtsp ? "^(ffmpeg|ffrt[0-9]*|auto|rtsp)\\s+" : "^(ffmpeg|ffrt[0-9]*|auto)\\s+"
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func absolute(_ text: String) -> URL? {
            guard let url = try? WebAddress.resolve(text, relativeTo: portal) else { return nil }
            guard ["localhost", "127.0.0.1"].contains(url.host()?.lowercased() ?? "") else { return url }
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.scheme = portal.scheme
            parts?.host = portal.host()
            parts?.port = portal.port
            return parts?.url
        }
        var link = stripped(answerCmd ?? "", rtsp: true)
        if link.range(of: "[?&]stream=(&|$)", options: .regularExpression) != nil,
           let match = askedCmd.range(of: "/ch/([0-9]+)", options: .regularExpression)
            ?? askedCmd.range(of: "[?&](stream|ch_id|channel_id)=([0-9]+)", options: .regularExpression) {
            let id = askedCmd[match].filter(\.isNumber)
            if !id.isEmpty {
                link = link.replacingOccurrences(of: "([?&]stream=)(&|$)", with: "$1" + id + "$2",
                                                 options: .regularExpression)
            }
        }
        if link.range(of: "^(https?|rtsp|rtmp)://", options: [.regularExpression, .caseInsensitive]) != nil,
           let url = absolute(link) {
            return url
        }
        let own = stripped(askedCmd, rtsp: false)
        guard own.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) != nil,
              !own.lowercased().contains("localhost") else { return nil }
        return absolute(own)
    }

    /// The HLS form of a raw-TS portal line, nil for any other address:
    /// `live.php?…&extension=ts` and `…/123.ts` become their `m3u8` form.
    static func hlsForm(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if var items = parts.queryItems,
           let index = items.firstIndex(where: { $0.name.lowercased() == "extension"
               && ($0.value ?? "").lowercased() == "ts" }) {
            items[index] = URLQueryItem(name: items[index].name, value: "m3u8")
            parts.queryItems = items
            return parts.url
        }
        if url.pathExtension.lowercased() == "ts" {
            parts.path = String(parts.path.dropLast(2)) + "m3u8"
            return parts.url
        }
        return nil
    }
}

extension HTTPClient {
    /// A Stalker channel about to play, resolved through create_link; nil when
    /// the channel is not one (it plays as it is).
    public func resolvedStalkerChannel(_ channel: Channel) async -> Channel? {
        guard StalkerSession.isPlayAddress(channel.url) else { return nil }
        do {
            return try await StalkerSession.shared.resolve(channel, http: self)
        } catch {
            // R60: this used to vanish into try? and the player was handed
            // the stalker-play address itself, black and "still trying".
            Diagnostics.shared.record(.warning, "stalker",
                "resolve failed host=\(channel.url.host() ?? "-"): \(error.localizedDescription)")
            return nil
        }
    }
}

extension Site {
    /// An Xtream/Stalker movies/series source added from the Live section.
    public var isIPTV: Bool { raw["iptv"] != nil }
}

/// The categories the viewer hid in the list editor after loading, per source
/// address: hidden live groups and movie/series categories stay out, and a
/// refresh only reads what is shown.
public enum IPTVEditStore {
    private static let key = "iptvHiddenCategories"
    public static func hidden(for address: String) -> Set<String> {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        return Set(all[address] ?? [])
    }
    public static func setHidden(_ hidden: Set<String>, for address: String) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        all[address] = Array(hidden)
        UserDefaults.standard.set(all, forKey: key)
    }
}

extension IPTVSource {
    /// One row of the list editor: a live group or a movie/series category.
    public struct ListRow: Identifiable, Sendable {
        public let id: String
        public let title: String
        public init(id: String, title: String) { self.id = id; self.title = title }
    }

    /// Every list this source offers, for the editor that pops after loading:
    /// live groups, then movie categories, then series categories, only the
    /// kinds that were switched on.
    public func listRows(http: HTTPClient) async throws -> [ListRow] {
        var rows: [ListRow] = []
        if options.live {
            for name in try await http.iptvLiveGroups(self) {
                rows.append(ListRow(id: "live:" + name, title: name))
            }
        }
        if options.movies || options.series {
            for category in try await http.iptvVODCategories(self, includeHidden: true) {
                // No 电影/剧集 prefix either: the editor's filter row
                // already names the kind being set (R79).
                var title = category.name
                for prefix in ["电影 · ", "剧集 · "] where title.hasPrefix(prefix) {
                    title = String(title.dropFirst(prefix.count))
                }
                rows.append(ListRow(id: category.id, title: title))
            }
        }
        return rows
    }
}

extension HTTPClient {
    func iptvLiveGroups(_ source: IPTVSource) async throws -> [String] {
        switch source {
        case .xtream(let server, let user, let pass, _):
            return try await xtreamLiveCategories(server: server, username: user, password: pass).map(\.name)
        case .stalker(let portal, let mac, _):
            let session = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self)
            return try await stalkerGenres(session: session, portal: portal, mac: mac).map(\.title)
        }
    }

    /// Movie and series categories as catalog categories (`m:<id>` / `s:<id>`),
    /// hidden ones left out.
    func iptvVODCategories(_ source: IPTVSource, includeHidden: Bool = false) async throws -> [Category] {
        let hidden = includeHidden ? [] : IPTVEditStore.hidden(for: source.address.absoluteString)
        var categories: [Category] = []
        func add(_ id: String, _ name: String) {
            if !hidden.contains(id) { categories.append(Category(id: id, name: name)) }
        }
        switch source {
        case .xtream(let server, let user, let pass, let options):
            if options.movies {
                let answer = try await xtreamAPI(server: server, username: user, password: pass,
                                                 action: "get_vod_categories")
                for row in answer.array ?? [] {
                    guard let fields = row.object, let id = fields["category_id"]?.string,
                          let name = fields["category_name"]?.string else { continue }
                    add("m:" + id, L10n.text("Movies") + " · " + name)
                }
            }
            if options.series {
                let answer = try await xtreamAPI(server: server, username: user, password: pass,
                                                 action: "get_series_categories")
                for row in answer.array ?? [] {
                    guard let fields = row.object, let id = fields["category_id"]?.string,
                          let name = fields["category_name"]?.string else { continue }
                    add("s:" + id, L10n.text("Series") + " · " + name)
                }
            }
        case .stalker(let portal, let mac, let options):
            let session = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self)
            if options.movies {
                let answer = try await stalkerCall(session: session, portal: portal, mac: mac,
                                                   params: "type=vod&action=get_categories")
                for row in answer.array ?? [] {
                    guard let fields = row.object, let id = fields["id"]?.string,
                          let name = fields["title"]?.string ?? fields["name"]?.string else { continue }
                    add("m:" + id, L10n.text("Movies") + " · " + name)
                }
            }
            if options.series {
                let answer = try? await stalkerCall(session: session, portal: portal, mac: mac,
                                                    params: "type=series&action=get_categories")
                for row in answer?.array ?? [] {
                    guard let fields = row.object, let id = fields["id"]?.string,
                          let name = fields["title"]?.string ?? fields["name"]?.string else { continue }
                    add("s:" + id, L10n.text("Series") + " · " + name)
                }
            }
        }
        return categories
    }

    /// Answers a catalog request for an Xtream/Stalker source in TVBox JSON,
    /// the way TelegramSource does: home categories, category pages, search,
    /// detail episodes, and play (a Stalker cmd resolves through create_link).
    static func iptvRequest(_ site: Site, params: [String: String],
                            http: HTTPClient) async throws -> [String: JSONValue] {
        guard let address = site.raw["iptv"]?.string, let url = URL(string: address),
              let source = IPTVSource.parse(url) else { throw TVError.invalidURL }
        if let play = params["play"] {
            if let playURL = URL(string: play), StalkerSession.isPlayAddress(playURL) {
                let channel = Channel(name: "", url: playURL)
                let resolved = try await StalkerSession.shared.resolve(channel, http: http)
                return ["parse": .number(0), "url": .string(resolved.url.absoluteString),
                        "header": .object(resolved.headers.mapValues { .string($0) })]
            }
            // R63: an Xtream movie/episode file plays under VLC's name, the
            // first of apl-tv's player names — panels that refuse AVPlayer's
            // own name served the list and the live HLS, then refused the
            // file itself, so 点播 failed while 直播 played.
            if case .xtream = source {
                return ["parse": .number(0), "url": .string(play),
                        "header": .object(["User-Agent": .string("VLC/3.0.21 LibVLC/3.0.21")])]
            }
            return ["parse": .number(0), "url": .string(play), "header": .object([:])]
        }
        if let ids = params["ids"], let first = ids.split(separator: ",").first {
            return ["list": .array([.object(try await http.iptvDetail(source, id: String(first)))])]
        }
        let page = max(1, Int(params["pg"] ?? "") ?? 1)
        let query = params["wd"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !query.isEmpty {
            let all = try await http.iptvVODItems(source, category: nil)
            let matched = all.filter {
                ($0["vod_name"]?.string ?? "").localizedCaseInsensitiveContains(query)
            }
            return ["list": .array(Self.page(matched, page)), "pagecount": .number(Double(Self.pages(matched)))]
        }
        if let category = params["t"], !category.isEmpty {
            let items = try await http.iptvVODItems(source, category: category)
            return ["list": .array(Self.page(items, page)), "pagecount": .number(Double(Self.pages(items)))]
        }
        // Home: the categories, with the first shown category's first page.
        let categories = try await http.iptvVODCategories(source)
        var list: [JSONValue] = []
        if let first = categories.first {
            list = Self.page(try await http.iptvVODItems(source, category: first.id), 1)
        }
        return ["class": .array(categories.map {
                    .object(["type_id": .string($0.id), "type_name": .string($0.name)])
                }),
                "list": .array(list), "pagecount": .number(1)]
    }

    private static func page(_ items: [JSONValue], _ page: Int) -> [JSONValue] {
        let size = 60, start = (page - 1) * size
        guard start < items.count else { return [] }
        return Array(items[start..<min(items.count, start + size)])
    }
    private static func pages(_ items: [JSONValue]) -> Int {
        max(1, (items.count + 59) / 60)
    }

    /// R74: a title's cover as an absolute http(s) address, from the first
    /// of `keys` that actually carries one. Panels and portals answer a
    /// missing cover as an empty string (which used to block every fallback
    /// field behind it), a list (`backdrop_path`), a protocol-relative
    /// `//cdn/…`, or a path relative to the server/portal (`/images/…`,
    /// `screenshots/…`) — read against the catalog's own origin those last
    /// forms resolved under the `xtream://`/`stalker://` scheme and were
    /// dropped, so whole sources showed no covers. Relative forms are read
    /// against the server (Xtream) or the portal root (Stalker, apl-tv's
    /// `img`), as the live logos already were.
    static func cover(_ fields: [String: JSONValue], keys: [String], base: URL,
                      logoPrefix: String = "") -> String {
        for key in keys {
            var values: [String] = []
            if let text = fields[key]?.string { values = [text] }
            else if let list = fields[key]?.array { values = list.compactMap(\.string) }
            for raw in values {
                var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty, value.lowercased() != "null" else { continue }
                // A Stalker logo given as a bare file name lives in the
                // portal's logos folder (apl-tv's chanLogo), not at its root.
                if !logoPrefix.isEmpty, key == "logo", !value.contains("/"),
                   !value.lowercased().hasPrefix("http") {
                    value = logoPrefix + value
                }
                // Protocol-relative: the server's own scheme, said out loud
                // rather than left to relative resolution.
                if value.hasPrefix("//") { value = (base.scheme ?? "http") + ":" + value }
                if let url = try? WebAddress.resolve(value, relativeTo: base) {
                    return url.absoluteString
                }
            }
        }
        return ""
    }

    /// The base a cover's relative form is read against: the Xtream
    /// server itself (a panel under a path keeps its covers under it).
    static func coverBase(server: URL) -> URL {
        server.absoluteString.hasSuffix("/") ? server : URL(string: server.absoluteString + "/") ?? server
    }

    /// The base a Stalker cover's relative form is read against: the
    /// portal root, its `/c`, `portal.php`, `server/load.php` and
    /// `/stalker_portal…` tails stripped (apl-tv's `img`).
    static func coverBase(portal: URL) -> URL {
        var root = portal.absoluteString
        for tail in ["/server/load.php", "/portal.php", "/c"] where root.lowercased().hasSuffix(tail) {
            root = String(root.dropLast(tail.count)); break
        }
        if let range = root.lowercased().range(of: "/stalker_portal") {
            root = String(root[..<range.lowerBound])
        }
        return URL(string: root + "/") ?? portal
    }

    /// One category's titles (or every title, for search) as TVBox list rows.
    /// Only the category asked for is read: hidden and unopened lists cost
    /// nothing, which is what makes a big panel bearable.
    func iptvVODItems(_ source: IPTVSource, category: String?) async throws -> [JSONValue] {
        switch source {
        case .xtream(let server, let user, let pass, let options):
            var rows: [JSONValue] = []
            func movies(categoryID: String?) async throws {
                let answer = try await xtreamAPI(server: server, username: user, password: pass,
                                                 action: "get_vod_streams",
                                                 extra: categoryID.map { [("category_id", $0)] } ?? [])
                for row in answer.array ?? [] {
                    guard let fields = row.object, let id = fields["stream_id"]?.string,
                          let name = fields["name"]?.string else { continue }
                    rows.append(.object([
                        "vod_id": .string("m:\(id):\(fields["container_extension"]?.string ?? "mp4")"),
                        "vod_name": .string(name),
                        "vod_pic": .string(Self.cover(fields, keys: ["stream_icon", "cover", "movie_image",
                                                                     "cover_big", "backdrop_path", "logo"],
                                                      base: Self.coverBase(server: server))),
                        "vod_remarks": .string(fields["rating"]?.string.map { "★ " + $0 } ?? ""),
                    ]))
                }
            }
            func series(categoryID: String?) async throws {
                let answer = try await xtreamAPI(server: server, username: user, password: pass,
                                                 action: "get_series",
                                                 extra: categoryID.map { [("category_id", $0)] } ?? [])
                for row in answer.array ?? [] {
                    guard let fields = row.object, let id = fields["series_id"]?.string,
                          let name = fields["name"]?.string else { continue }
                    rows.append(.object([
                        "vod_id": .string("s:\(id)"),
                        "vod_name": .string(name),
                        "vod_pic": .string(Self.cover(fields, keys: ["cover", "stream_icon", "cover_big",
                                                                     "movie_image", "backdrop_path", "logo"],
                                                      base: Self.coverBase(server: server))),
                        "vod_remarks": .string(fields["rating"]?.string.map { "★ " + $0 } ?? ""),
                    ]))
                }
            }
            if let category {
                if category.hasPrefix("m:") { try await movies(categoryID: String(category.dropFirst(2))) }
                else if category.hasPrefix("s:") { try await series(categoryID: String(category.dropFirst(2))) }
            } else {
                if options.movies { try await movies(categoryID: nil) }
                if options.series { try await series(categoryID: nil) }
            }
            return rows
        case .stalker(let portal, let mac, let options):
            let session = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self)
            var rows: [JSONValue] = []
            func ordered(type: String, categoryID: String, prefix: String) async throws {
                // The portal pages its ordered list; read up to 20 pages of the
                // one category asked for.
                var added = 0
                for page in 1...20 {
                    let answer = try await stalkerCall(
                        session: session, portal: portal, mac: mac,
                        params: "type=\(type)&action=get_ordered_list&category=\(categoryID)&genre=*&sortby=added&fav=0&p=\(page)")
                    let data = answer.object?["data"]?.array ?? []
                    for row in data {
                        guard let fields = row.object, let id = fields["id"]?.string,
                              let name = fields["name"]?.string ?? fields["o_name"]?.string else { continue }
                        let cmd = fields["cmd"]?.string ?? ""
                        // A series filed among the movies (is_series) is a
                        // series: its detail asks its seasons (apl-tv). A
                        // movie with no cmd still lists — its files answer.
                        let kind = prefix == "m" && fields["is_series"]?.string == "1" ? "v" : prefix
                        let play = StalkerSession.playAddress(
                            portal: portal, mac: mac, cmd: cmd,
                            type: kind == "s" ? "series" : "vod", movieID: id).absoluteString
                        let rating = fields["rating_imdb"]?.string ?? fields["rating_kinopoisk"]?.string
                        rows.append(.object([
                            "vod_id": .string("\(kind):\(id):\(play)"),
                            "vod_name": .string(name),
                            "vod_pic": .string(Self.cover(fields, keys: ["screenshot_uri", "cover_big", "cover",
                                                                         "screenshot", "poster", "logo"],
                                                          base: Self.coverBase(portal: portal),
                                                          logoPrefix: portal.path.contains("stalker_portal")
                                                              ? "stalker_portal/misc/logos/320/"
                                                              : "misc/logos/320/")),
                            "vod_remarks": .string(rating.flatMap { value in Double(value).map { _ in "★ " + value } } ?? ""),
                        ]))
                        added += 1
                    }
                    let total = answer.object?["total_items"]?.int ?? data.count
                    if data.isEmpty || added >= total { break }
                }
            }
            if let category {
                if category.hasPrefix("m:") {
                    try await ordered(type: "vod", categoryID: String(category.dropFirst(2)), prefix: "m")
                } else if category.hasPrefix("s:") {
                    try await ordered(type: "series", categoryID: String(category.dropFirst(2)), prefix: "s")
                }
            } else {
                // Search walks the shown categories only.
                for category in try await iptvVODCategories(source) {
                    rows += try await iptvVODItems(source, category: category.id)
                }
                _ = options
            }
            return rows
        }
    }

    /// One title's detail: a movie's single line, a series' seasons/episodes.
    func iptvDetail(_ source: IPTVSource, id: String) async throws -> [String: JSONValue] {
        let parts = id.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { throw TVError.invalidURL }
        switch source {
        case .xtream(let server, let user, let pass, _):
            func segment(_ text: String) -> String {
                text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
            }
            if parts[0] == "m" {
                let ext = parts.count > 2 ? parts[2] : "mp4"
                var components = URLComponents(url: server, resolvingAgainstBaseURL: false)!
                components.percentEncodedPath =
                    (server.path.hasSuffix("/") ? String(server.path.dropLast()) : server.path)
                    + "/movie/\(segment(user))/\(segment(pass))/\(segment(parts[1])).\(ext)"
                let url = components.url?.absoluteString ?? ""
                // The detail carries the title's own name/poster/plot: an
                // empty name left the page titled by the raw vod_id (R63).
                let info = (try? await xtreamAPI(server: server, username: user, password: pass,
                                                 action: "get_vod_info",
                                                 extra: [("vod_id", parts[1])]))?.object?["info"]?.object ?? [:]
                return ["vod_id": .string(id),
                        "vod_name": .string(info["name"]?.string ?? info["o_name"]?.string ?? ""),
                        "vod_pic": .string(Self.cover(info, keys: ["movie_image", "cover_big", "stream_icon",
                                                                   "cover", "backdrop_path", "logo"],
                                                      base: Self.coverBase(server: server))),
                        "vod_content": .string(info["plot"]?.string ?? info["description"]?.string ?? ""),
                        "vod_play_from": .string("Xtream"),
                        "vod_play_url": .string(L10n.text("Play") + "$" + url)]
            }
            let answer = try await xtreamAPI(server: server, username: user, password: pass,
                                             action: "get_series_info", extra: [("series_id", parts[1])])
            let info = answer.object?["info"]?.object ?? [:]
            let episodes = answer.object?["episodes"]?.object ?? [:]
            var flags: [String] = [], groups: [String] = []
            for season in episodes.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
                var lines: [String] = []
                for episode in episodes[season]?.array ?? [] {
                    guard let fields = episode.object, let episodeID = fields["id"]?.string else { continue }
                    let ext = fields["container_extension"]?.string ?? "mp4"
                    var components = URLComponents(url: server, resolvingAgainstBaseURL: false)!
                    components.percentEncodedPath =
                        (server.path.hasSuffix("/") ? String(server.path.dropLast()) : server.path)
                        + "/series/\(segment(user))/\(segment(pass))/\(segment(episodeID)).\(ext)"
                    let title = fields["title"]?.string
                        ?? fields["episode_num"]?.string.map { L10n.text("Episode %@", $0) } ?? episodeID
                    lines.append(title.replacingOccurrences(of: "$", with: " ")
                        + "$" + (components.url?.absoluteString ?? ""))
                }
                if !lines.isEmpty {
                    flags.append(L10n.text("Season %@", season))
                    groups.append(lines.joined(separator: "#"))
                }
            }
            return ["vod_id": .string(id),
                    "vod_name": .string(info["name"]?.string ?? ""),
                    "vod_pic": .string(Self.cover(info, keys: ["cover", "cover_big", "movie_image",
                                                               "stream_icon", "backdrop_path", "logo"],
                                                  base: Self.coverBase(server: server))),
                    "vod_content": .string(info["plot"]?.string ?? ""),
                    "vod_play_from": .string(flags.joined(separator: "$$$")),
                    "vod_play_url": .string(groups.joined(separator: "$$$"))]
        case .stalker(let portal, let mac, _):
            // The play address rode in the id (create_link resolves it at play).
            let play = parts.count > 2 ? parts[2] : ""
            if parts[0] == "m" {
                return ["vod_id": .string(id), "vod_name": .string(""),
                        "vod_play_from": .string("Stalker"),
                        "vod_play_url": .string(L10n.text("Play") + "$" + play)]
            }
            // A series: its seasons and episodes, asked the way apl-tv asks
            // (seriesInfo) — from the series module, or from the video club
            // for a series filed among the movies ("v"). A season given
            // without episodes is asked one season at a time, each episode
            // playing through its own file.
            let type = parts[0] == "v" ? "vod" : "series"
            let session = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self)
            func list(seasonID: String, episodeID: String, page: Int) async throws -> [String: JSONValue] {
                let answer = try await stalkerCall(
                    session: session, portal: portal, mac: mac,
                    params: "type=\(type)&action=get_ordered_list&movie_id=\(parts[1])&season_id=\(seasonID)&episode_id=\(episodeID)&p=\(page)")
                return answer.object ?? [:]
            }
            func number(_ fields: [String: JSONValue], _ keys: [String], _ fallback: Int) -> Int {
                for key in keys { if let value = fields[key]?.int, value > 0 { return value } }
                return fallback
            }
            var seasons: [Int: [String]] = [:]
            var bare: [(season: Int, id: String)] = []
            var page = 1, seen = 0
            while page <= 10 {
                let answer = try await list(seasonID: "0", episodeID: "0", page: page)
                let data = answer["data"]?.array ?? []
                for (index, row) in data.enumerated() {
                    guard let fields = row.object else { continue }
                    let season = number(fields, ["season_number"], seen + index + 1)
                    let episodes = fields["series"]?.array ?? []
                    if episodes.isEmpty {
                        if fields["is_season"] != nil || fields["season_number"] != nil,
                           let seasonID = fields["id"]?.string {
                            bare.append((season, seasonID))
                        }
                        continue
                    }
                    let cmd = fields["cmd"]?.string ?? ""
                    seasons[season] = episodes.compactMap { $0.string }.map { episode in
                        let address = StalkerSession.playAddress(
                            portal: portal, mac: mac, cmd: cmd, type: "vod",
                            movieID: parts[1], series: episode).absoluteString
                        return L10n.text("Episode %@", episode) + "$" + address
                    }
                }
                seen += data.count
                let total = answer["total_items"]?.int ?? data.count
                if data.isEmpty || seen >= total { break }
                page += 1
            }
            for item in bare {
                var lines: [String] = []
                var episodePage = 1, episodeSeen = 0
                while episodePage <= 10 {
                    guard let answer = try? await list(seasonID: item.id, episodeID: "0", page: episodePage)
                    else { break }
                    let data = answer["data"]?.array ?? []
                    for (index, row) in data.enumerated() {
                        guard let fields = row.object, fields["is_season"] == nil,
                              let episodeID = fields["id"]?.string else { continue }
                        let episode = number(fields, ["series_number", "episode_number", "number"],
                                             episodeSeen + index + 1)
                        let address = StalkerSession.playAddress(
                            portal: portal, mac: mac, cmd: fields["cmd"]?.string ?? "",
                            type: type, movieID: parts[1],
                            seasonID: item.id, episodeID: episodeID).absoluteString
                        lines.append(L10n.text("Episode %@", String(episode)) + "$" + address)
                    }
                    episodeSeen += data.count
                    let total = answer["total_items"]?.int ?? data.count
                    if data.isEmpty || episodeSeen >= total { break }
                    episodePage += 1
                }
                if !lines.isEmpty { seasons[item.season] = lines }
            }
            if seasons.isEmpty {
                // No seasons answered: the title's own cmd as one line, so
                // play still asks create_link instead of showing nothing.
                return ["vod_id": .string(id), "vod_name": .string(""),
                        "vod_play_from": .string("Stalker"),
                        "vod_play_url": .string(L10n.text("Play") + "$" + play)]
            }
            let ordered = seasons.keys.sorted()
            return ["vod_id": .string(id), "vod_name": .string(""),
                    "vod_play_from": .string(ordered.map { L10n.text("Season %@", String($0)) }
                        .joined(separator: "$$$")),
                    "vod_play_url": .string(ordered.map { seasons[$0]!.joined(separator: "#") }
                        .joined(separator: "$$$"))]
        }
    }
}

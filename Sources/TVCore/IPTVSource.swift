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
    case xtream(server: URL, username: String, password: String)
    case stalker(portal: URL, mac: String)

    /// The canonical address this source is stored under.
    public var address: URL {
        switch self {
        case .xtream(let server, let username, let password):
            var parts = URLComponents(url: server, resolvingAgainstBaseURL: false)!
            parts.scheme = server.scheme == "https" ? "xtreams" : "xtream"
            parts.queryItems = [URLQueryItem(name: "username", value: username),
                                URLQueryItem(name: "password", value: password)]
            return parts.url!
        case .stalker(let portal, let mac):
            var parts = URLComponents(url: portal, resolvingAgainstBaseURL: false)!
            parts.scheme = portal.scheme == "https" ? "stalkers" : "stalker"
            parts.queryItems = [URLQueryItem(name: "mac", value: mac)]
            return parts.url!
        }
    }

    public var host: String {
        switch self {
        case .xtream(let server, _, _): return server.host() ?? "Xtream"
        case .stalker(let portal, _): return portal.host() ?? "Stalker"
        }
    }

    public var kindName: String {
        switch self {
        case .xtream: return "Xtream"
        case .stalker: return "Stalker"
        }
    }

    /// The one-live-playlist subscription this source imports as.
    public func subscription() -> Subscription {
        Subscription(origin: address, importedAt: Date(), sites: [],
                     lives: [LiveSource(name: "\(kindName) · \(host)", url: address)], raw: [:])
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
            return .xtream(server: server, username: user, password: pass)
        case "stalker", "stalkers":
            guard let mac = query["mac"].flatMap(Self.normalizedMAC),
                  let portal = httpURL(scheme: scheme == "stalkers" ? "https" : "http",
                                       path: url.path.isEmpty ? "/c" : url.path) else { return nil }
            return .stalker(portal: portal, mac: mac)
        case "http", "https":
            let path = url.path.lowercased()
            if path.hasSuffix("/player_api.php") || path == "/player_api.php" {
                guard let user = query["username"], !user.isEmpty,
                      let pass = query["password"], !pass.isEmpty,
                      let server = httpURL(scheme: scheme,
                                           path: Self.serverPath(String(url.path.dropLast("player_api.php".count))))
                else { return nil }
                return .xtream(server: server, username: user, password: pass)
            }
            if let mac = query["mac"].flatMap(Self.normalizedMAC),
               path.hasSuffix("/c") || path.contains("portal.php") || path.contains("stalker") {
                guard let portal = httpURL(scheme: scheme, path: url.path) else { return nil }
                return .stalker(portal: portal, mac: mac)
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

extension HTTPClient {
    /// Proves the account answers (Xtream auth / Stalker handshake) without
    /// reading the whole channel list: adding and refreshing stay light, the
    /// channels load when the live source is opened.
    public func iptvVerify(_ source: IPTVSource) async throws {
        switch source {
        case .xtream(let server, let user, let pass):
            _ = try await xtreamAuth(server: server, username: user, password: pass)
        case .stalker(let portal, let mac):
            _ = try await StalkerSession.shared.session(portal: portal, mac: mac, http: self, fresh: true)
        }
    }

    /// The source's live channels, grouped as the panel/portal groups them.
    public func iptvChannels(_ source: IPTVSource) async throws -> [Channel] {
        switch source {
        case .xtream(let server, let user, let pass):
            return try await xtreamChannels(server: server, username: user, password: pass)
        case .stalker(let portal, let mac):
            return try await stalkerChannels(portal: portal, mac: mac)
        }
    }

    // MARK: Xtream

    private func xtreamAPI(server: URL, username: String, password: String,
                           action: String? = nil) async throws -> JSONValue {
        var parts = URLComponents(url: server.appending(path: "player_api.php"), resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "username", value: username),
                     URLQueryItem(name: "password", value: password)]
        if let action { items.append(URLQueryItem(name: "action", value: action)) }
        parts.queryItems = items
        guard let url = parts.url else { throw TVError.invalidURL }
        let (data, _) = try await get(url, fresh: true, limit: Self.subscriptionLimit)
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw TVError.unsupported(L10n.text("The Xtream server did not answer as an Xtream panel. Check the server address."))
        }
        return value
    }

    /// The account check apl-tv makes first: auth must be 1 and the account
    /// active, said plainly when it is not. Returns the allowed output formats.
    private func xtreamAuth(server: URL, username: String, password: String) async throws -> [String] {
        let answer = try await xtreamAPI(server: server, username: username, password: password)
        guard let info = answer.object?["user_info"]?.object, info["auth"]?.string == "1" else {
            throw TVError.unsupported(L10n.text("The Xtream server refused this username or password."))
        }
        if let status = info["status"]?.string, !status.isEmpty, status.lowercased() != "active" {
            throw TVError.unsupported(L10n.text("This Xtream account is %@.", status))
        }
        return info["allowed_output_formats"]?.array?.compactMap(\.string) ?? []
    }

    private func xtreamChannels(server: URL, username: String, password: String) async throws -> [Channel] {
        let formats = try await xtreamAuth(server: server, username: username, password: password)
        async let categoriesAnswer = xtreamAPI(server: server, username: username, password: password,
                                               action: "get_live_categories")
        async let streamsAnswer = xtreamAPI(server: server, username: username, password: password,
                                            action: "get_live_streams")
        let categories = try await categoriesAnswer
        let streams = try await streamsAnswer
        guard let rows = streams.array else {
            throw TVError.unsupported(L10n.text("The Xtream server returned no channel list."))
        }
        var groupNames: [String: String] = [:]
        for category in categories.array ?? [] {
            guard let fields = category.object, let id = fields["category_id"]?.string,
                  let name = fields["category_name"]?.string else { continue }
            groupNames[id] = name
        }
        // The panel's own formats decide the line order; ts first, m3u8 as the
        // other line the player falls back to, as apl-tv switches TS↔HLS.
        let exts = ["ts", "m3u8"].filter { formats.isEmpty || formats.contains($0) }
        let ordered = exts.isEmpty ? ["ts"] : exts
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
            guard let first = line(ordered[0]) else { continue }
            let logo = fields["stream_icon"]?.string.flatMap {
                $0.isEmpty ? nil : try? WebAddress.resolve($0, relativeTo: server)
            }
            var channel = Channel(name: name,
                                  group: groupNames[fields["category_id"]?.string ?? ""] ?? "",
                                  url: first, logo: logo)
            channel.guideID = fields["epg_channel_id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            for ext in ordered.dropFirst() {
                if let alternate = line(ext) { channel.alternates.append(ChannelLine(url: alternate)) }
            }
            channels.append(channel)
        }
        guard !channels.isEmpty else { throw TVError.emptyPlaylist }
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
                                  logo: logo, headers: StalkerSession.headers(mac: mac))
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
            return try await StalkerSession.shared.request(api: session.api, portal: portal, mac: mac,
                                                           token: session.token, params: params, http: self)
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

    static func headers(mac: String, token: String? = nil) -> [String: String] {
        let zone = TimeZone.current.identifier
        var headers = [
            "User-Agent": userAgent,
            "X-User-Agent": "Model: MAG250; Link: WiFi",
            "Cookie": "mac=\(mac.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? mac); stb_lang=en; timezone=\(zone.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? zone)",
        ]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        return headers
    }

    /// A channel not yet resolved: its portal, MAC and cmd, turned into a real
    /// address by `resolve` when it is about to play.
    static func playAddress(portal: URL, mac: String, cmd: String) -> URL {
        var parts = URLComponents()
        parts.scheme = "stalker-play"
        parts.host = portal.host()
        parts.port = portal.port
        parts.path = portal.path
        parts.queryItems = [URLQueryItem(name: "scheme", value: portal.scheme ?? "http"),
                            URLQueryItem(name: "mac", value: mac),
                            URLQueryItem(name: "cmd", value: cmd)]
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
                let session = Session(api: api, token: token, at: Date())
                sessions[key] = session
                // The box's profile, as a MAG asks after the handshake; some
                // portals only serve channels to a box that asked. Best effort.
                _ = try? await request(api: api, portal: portal, mac: mac, token: token,
                                       params: "type=stb&action=get_profile", http: http)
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
        let (data, _) = try await http.get(url, headers: Self.headers(mac: mac, token: token),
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

    /// `create_link` for a channel about to play; the answer's cmd, minus the
    /// `ffmpeg ` a MAG box is told to run it with, is the playable address.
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
        let session = try await session(portal: portal, mac: mac, http: http)
        let encoded = cmd.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? cmd
        let answer = try await http.stalkerCall(
            session: session, portal: portal, mac: mac,
            params: "type=itv&action=create_link&cmd=\(encoded)&series=&forced_storage=0&disable_ad=0&download=0&force_ch_link_check=0")
        var address = answer.object?["cmd"]?.string ?? ""
        if address.lowercased().hasPrefix("ffmpeg ") { address = String(address.dropFirst(7)) }
        address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = try? WebAddress.resolve(address, relativeTo: portal) else {
            throw TVError.unsupported(L10n.text("The portal gave no playable address for this channel."))
        }
        var resolved = Channel(name: channel.name, group: channel.group, url: url,
                               logo: channel.logo, headers: Self.headers(mac: mac))
        resolved.guideID = channel.guideID
        return resolved
    }
}

extension HTTPClient {
    /// A Stalker channel about to play, resolved through create_link; nil when
    /// the channel is not one (it plays as it is).
    public func resolvedStalkerChannel(_ channel: Channel) async -> Channel? {
        guard StalkerSession.isPlayAddress(channel.url) else { return nil }
        return try? await StalkerSession.shared.resolve(channel, http: self)
    }
}

import Foundation

/// 「盘搜」: a built-in channel pinned first in the Telegram group. It has no posts of its own —
/// the page is a search box over a PanSou (fish2018/pansou) service: the keyword goes to
/// `POST /api/search` and the netdisk share links that come back list as titles. Opening one
/// builds an ordinary detail whose lines are those share links, so the existing drive-line
/// expansion （夸克/UC/百度网盘/迅雷 side by side, three folder levels deep), dead-link precheck
/// and playback all apply unchanged.
///
/// The viewer's own PanSou address is tried first; when it fails or answers with nothing, the
/// public instances below are tried in turn, and only when every address fails does the page
/// say so (in Chinese) instead of pretending a search happened.
public enum PanSouSource {
    public static let key = "builtin.pansou"
    static let api = "csp_YingxiaPanSou"
    /// One PanSou address the viewer can switch off and reorder (订阅 → 盘搜设置).
    public struct AddressEntry: Codable, Equatable, Identifiable, Sendable {
        public var url: String
        public var enabled: Bool
        public var id: String { url }
        public init(url: String, enabled: Bool = true) { self.url = url; self.enabled = enabled }
    }

    public static let addressesKey = "pansou.addresses"
    /// The address that shipped as the default stays first, the viewer's wpss.best second,
    /// then the public PanSou instances as fallbacks.
    public static let defaultEntries: [AddressEntry] = [
        AddressEntry(url: "https://tgsou.lmentor.dpdns.org"),
        AddressEntry(url: "https://www.wpss.best"),
        AddressEntry(url: "https://so.252035.xyz"),
        AddressEntry(url: "https://pansou.app"),
        AddressEntry(url: "https://pansou.259952.xyz"),
    ]
    public static var addresses: [String] { defaultEntries.map(\.url) }

    /// The saved list in the viewer's order; the defaults until they change anything.
    public static func entries(defaults: UserDefaults = .standard) -> [AddressEntry] {
        guard let data = defaults.data(forKey: addressesKey),
              let saved = try? JSONDecoder().decode([AddressEntry].self, from: data) else { return defaultEntries }
        return sanitized(saved)
    }

    public static func saveEntries(_ entries: [AddressEntry], defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(sanitized(entries)) { defaults.set(data, forKey: addressesKey) }
    }

    /// Only the switched-on addresses, in list order: earlier ones get a head start in search.
    public static func enabledAddresses(defaults: UserDefaults = .standard) -> [String] {
        entries(defaults: defaults).filter(\.enabled).map(\.url)
    }

    static func sanitized(_ entries: [AddressEntry]) -> [AddressEntry] {
        var seen: Set<String> = []
        return entries.compactMap { entry in
            guard let url = normalizedAddress(entry.url), seen.insert(url).inserted else { return nil }
            return AddressEntry(url: url, enabled: entry.enabled)
        }
    }

    /// "www.wpss.best/" -> "https://www.wpss.best"; nil for anything that is not an http(s) host.
    public static func normalizedAddress(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(" ") else { return nil }
        if !value.lowercased().hasPrefix("http://"), !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        while value.hasSuffix("/") { value.removeLast() }
        guard let url = URL(string: value), let host = url.host(), host.contains(".") else { return nil }
        return value
    }
    /// The drives the selector row offers, in order: PanSou's `cloud_types` names and their labels.
    public static let drives: [(key: String, label: String)] = [
        ("quark", "夸克"), ("baidu", "百度网盘"), ("uc", "UC"), ("mobile", "移动云盘"), ("115", "115"),
    ]
    static func label(_ drive: String) -> String {
        drives.first { $0.key == drive }?.label ?? drive
    }

    public static func site() -> Site {
        let raw: [String: JSONValue] = ["key": .string(key), "name": .string("盘搜"), "type": .number(3),
                                        "api": .string(api), "searchable": .number(1), "quickSearch": .number(1)]
        return Site(key: key, name: "盘搜", type: 3, api: api, raw: raw)
    }

    /// One share link a search found.
    public struct Link: Equatable, Sendable, Codable {
        public let url: String
        public let drive: String
        public let source: String
        public let date: String
        public init(url: String, drive: String, source: String = "", date: String = "") {
            self.url = url; self.drive = drive; self.source = source; self.date = date
        }
    }

    /// Search results sharing one title, merged into one title with a line per share link.
    public struct Group: Equatable, Sendable, Identifiable {
        public let title: String
        public let links: [Link]
        /// Encoded once: rows re-render often and encoding per render froze the page.
        public let videoID: String
        public init(title: String, links: [Link]) {
            self.title = title; self.links = links
            self.videoID = PanSouSource.encode(title: title, links: links)
        }
        public var id: String { videoID }
        public var driveKeys: [String] {
            var seen: [String] = []
            for link in links where !seen.contains(link.drive) { seen.append(link.drive) }
            return seen
        }
        /// 「夸克 · 百度网盘 · 来源 · 日期」 under the title.
        public var remarks: String {
            var parts = driveKeys.map { PanSouSource.label($0) }
            if let source = links.compactMap({ $0.source.components(separatedBy: "\u{1}").last }).first(where: { !$0.isEmpty }) { parts.append(source) }
            if let date = links.first(where: { !$0.date.isEmpty })?.date { parts.append(String(date.prefix(10))) }
            return parts.joined(separator: " · ")
        }
        /// The detail id carries the links themselves, so a favorite or history entry still
        /// opens after the search that found it is long gone.
        public var video: Video { Video(id: videoID, name: title, remarks: remarks) }
    }

    // MARK: - Search

    /// Searches every address in turn until one answers with results. An address that errors
    /// or returns nothing falls through to the next; all empty is "no results", all failing
    /// is a Chinese failure naming how many addresses were tried.
    private actor Cache {
        static let shared = Cache()
        private var entries: [String: (Date, [Group])] = [:]
        func get(_ key: String) -> [Group]? {
            guard let hit = entries[key], Date().timeIntervalSince(hit.0) < 600 else { return nil }
            return hit.1
        }
        func put(_ key: String, _ groups: [Group]) { entries[key] = (Date(), groups) }
    }

    public static func search(_ keyword: String, http: HTTPClient = HTTPClient()) async throws -> [Group] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return [] }
        let addresses = enabledAddresses()
        guard !addresses.isEmpty else {
            throw TVError.unsupported(L10n.text("All PanSou addresses are switched off. Turn one on under Subscriptions, PanSou Settings."))
        }
        // Ten-minute cache: re-searching the same title is instant. Keyed by the enabled
        // list too, so switching an address off or reordering never serves its old results.
        let cacheKey = kw + "\u{1}" + addresses.joined(separator: ",")
        if let hit = await Cache.shared.get(cacheKey) { return hit }
        // Race the enabled addresses; the first with results wins, the rest are cancelled.
        // List order is priority: each later address starts 0.7s after the one above it, so
        // dragging one up really does try it first without waiting out a dead address.
        let groups: [Group] = try await withThrowingTaskGroup(of: [Group]?.self) { group in
            for (index, address) in addresses.enumerated() {
                group.addTask {
                    do {
                        if index > 0 { try await Task.sleep(for: .milliseconds(700 * index)) }
                        return try await search(kw, at: address, http: http)
                    }
                    catch is CancellationError { return nil }
                    catch {
                        Diagnostics.shared.record(.warning, "pansou", "search failed at \(address)")
                        return nil
                    }
                }
            }
            var answeredEmpty = false
            for try await result in group {
                guard let found = result else { continue }
                if !found.isEmpty { group.cancelAll(); return found }
                answeredEmpty = true
            }
            if answeredEmpty {
                throw TVError.unsupported(L10n.text("PanSou found nothing for this keyword. Try another keyword."))
            }
            throw TVError.unsupported(L10n.text("PanSou search failed: none of the %lld addresses answered. Check the network and try again.", addresses.count))
        }
        await Cache.shared.put(cacheKey, groups)
        return groups
    }

    private static func search(_ kw: String, at address: String, http: HTTPClient) async throws -> [Group] {
        guard let url = URL(string: address + "/api/search") else { throw TVError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(HTTPClient.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(address + "/", forHTTPHeaderField: "Referer")
        // PanSou's documented body, with the older field spellings alongside: an instance
        // reads the ones it knows and ignores the rest.
        let body: [String: Any] = [
            "kw": kw,
            "cloud_types": drives.map(\.key),
            "source_type": "all", "src": "all",
            "res": "merged_by_type",
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await http.session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw TVError.invalidConfiguration }
        guard (200..<300).contains(httpResponse.statusCode) else { throw TVError.http(httpResponse.statusCode) }
        guard data.count <= 20_000_000 else {
            throw TVError.unsupported(L10n.text("PanSou returned too much data. Try a more specific keyword."))
        }
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        if let message = json.object?["message"]?.string ?? json.object?["error"]?.string,
           json.object?["data"] == nil, !message.isEmpty {
            throw TVError.unsupported(L10n.text("PanSou says: %@", message))
        }
        return groups(from: json, keyword: kw)
    }

    /// The answer's links, however this instance shapes them: `data.merged_by_type` grouped by
    /// drive, or a flat `results`/`list`/`items` array; field names vary the same way.
    static func groups(from json: JSONValue, keyword: String) -> [Group] {
        var links: [Link] = []
        func add(_ item: [String: JSONValue], drive hint: String?) {
            guard let link = link(from: item, drive: hint, keyword: keyword) else { return }
            if links.count < 600, !links.contains(where: { $0.url == link.url }) { links.append(link) }
        }
        func walk(_ value: JSONValue?, drive hint: String?) {
            guard let value else { return }
            if let items = value.array {
                for item in items {
                    if let fields = item.object { add(fields, drive: hint) }
                    else { walk(item, drive: hint) }
                }
            } else if let fields = value.object {
                // A grouping object: drive name -> its items (or an object holding them).
                let nested = ["list", "results", "items", "data"].compactMap { fields[$0] }.first
                if let nested, fields["url"] == nil, fields["link"] == nil, fields["share_url"] == nil {
                    walk(nested, drive: hint)
                } else if fields["url"] != nil || fields["link"] != nil || fields["share_url"] != nil || fields["share"] != nil {
                    add(fields, drive: hint)
                } else {
                    for (name, child) in fields.sorted(by: { $0.key < $1.key }) {
                        walk(child, drive: driveKey(name) ?? hint)
                    }
                }
            }
        }
        let root = json.object ?? [:]
        let data = root["data"] ?? json
        let merged = data.object?["merged_by_type"] ?? data.object?["mergedByType"] ?? data.object?["merged"]
            ?? root["merged_by_type"] ?? root["mergedByType"]
        if let merged {
            walk(merged, drive: nil)
        } else {
            for field in ["results", "list", "items", "data"] {
                if let value = data.object?[field] ?? root[field] { walk(value, drive: nil); if !links.isEmpty { break } }
            }
            if links.isEmpty { walk(data, drive: nil) }
        }
        // Same title, several drives: one title whose detail offers each share as its own line.
        var order: [String] = []
        var byTitle: [String: (title: String, links: [Link])] = [:]
        for link in links {
            let title = linkTitle(link, keyword: keyword)
            let key = title.lowercased().filter { $0.isLetter || $0.isNumber }
            if byTitle[key] == nil { order.append(key); byTitle[key] = (title, []) }
            if byTitle[key]!.links.count < 12 { byTitle[key]!.links.append(link) }
        }
        return order.prefix(80).map { Group(title: byTitle[$0]!.title, links: byTitle[$0]!.links) }
    }

    /// Titles ride along in `source`'s slot until grouping; see `link(from:drive:keyword:)`.
    private static func linkTitle(_ link: Link, keyword: String) -> String {
        link.source.components(separatedBy: "\u{1}").first.flatMap { $0.isEmpty ? nil : $0 } ?? keyword
    }

    private static func link(from item: [String: JSONValue], drive hint: String?, keyword: String) -> Link? {
        func field(_ names: [String]) -> String? {
            for name in names {
                if let text = item[name]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
            }
            return nil
        }
        guard var url = field(["url", "link", "share_url", "shareUrl", "share", "address", "href"]) else { return nil }
        if !url.lowercased().hasPrefix("http") {
            // The address buried in a line of text ("夸克：https://pan.quark.cn/s/… 提取码 ab12").
            guard let range = url.range(of: "https?://[^\\s\"'<>]+", options: .regularExpression) else { return nil }
            url = String(url[range])
        }
        while let last = url.last, "，。；、）)】」".contains(last) { url.removeLast() }
        let password = field(["password", "pwd", "code", "extract_code", "extractCode", "passcode"])
        if let password, !url.contains("pwd="), !url.contains("password="),
           var parts = URLComponents(string: url) {
            var items = parts.queryItems ?? []
            items.append(URLQueryItem(name: "pwd", value: password))
            parts.queryItems = items
            url = parts.url?.absoluteString ?? url
        }
        let title = field(["title", "note", "name", "file_name", "filename", "fileName"])
            .map { $0.split(separator: "\n").first.map(String.init) ?? $0 } ?? keyword
        let source = field(["source", "channel", "from", "plugin", "channel_name"]) ?? ""
        let date = field(["datetime", "date", "time", "created_at", "create_time", "update_time", "updated_at"]) ?? ""
        let drive = hint ?? field(["cloud_type", "cloudType", "type", "drive", "pan_type"]).flatMap(driveKey)
            ?? driveKey(forURL: url)
        guard drives.contains(where: { $0.key == drive }) else { return nil } // only the five kept drives
        // Title and source share the slot until grouping splits them apart again.
        return Link(url: url, drive: drive, source: title + "\u{1}" + source, date: date)
    }

    /// A drive name as an instance writes it ("quark", "百度", "alipan") as the selector's key.
    static func driveKey(_ name: String) -> String? {
        let value = name.lowercased()
        if drives.contains(where: { $0.key == value }) { return value }
        let aliases: [String: String] = [
            "夸克": "quark", "uc网盘": "uc", "百度": "baidu", "百度网盘": "baidu", "迅雷": "xunlei",
            "阿里": "aliyun", "阿里云盘": "aliyun", "alipan": "aliyun", "aliyundrive": "aliyun",
            "123云盘": "123", "123pan": "123", "天翼": "tianyi", "天翼云盘": "tianyi", "189": "tianyi",
            "移动": "mobile", "移动云盘": "mobile", "139": "mobile", "光鸭": "guangya", "其他": "others", "other": "others",
        ]
        return aliases[value] ?? aliases[name]
    }

    static func driveKey(forURL url: String) -> String {
        let host = URL(string: url)?.host()?.lowercased() ?? ""
        if host.hasSuffix("quark.cn") { return "quark" }
        if host.hasSuffix("uc.cn") { return "uc" }
        if host.hasSuffix("baidu.com") { return "baidu" }
        if host.hasSuffix("xunlei.com") { return "xunlei" }
        if host.hasSuffix("alipan.com") || host.hasSuffix("aliyundrive.com") { return "aliyun" }
        if host.contains("115") { return "115" }
        if host.contains("123pan") || host.contains("123684") || host.contains("123865") { return "123" }
        if host.hasSuffix("189.cn") { return "tianyi" }
        if host.hasSuffix("139.com") || host.contains("caiyun") { return "mobile" }
        if host.contains("pikpak") { return "pikpak" }
        if host.contains("guangya") { return "guangya" }
        return "others"
    }

    // MARK: - Detail id

    private struct Payload: Codable {
        var title: String
        var links: [Link]
    }

    static func encode(title: String, links: [Link]) -> String {
        let clean = links.map { Link(url: $0.url, drive: $0.drive,
                                     source: $0.source.components(separatedBy: "\u{1}").last ?? "", date: $0.date) }
        guard let data = try? JSONEncoder().encode(Payload(title: title, links: clean)) else { return title }
        return "pansou:" + data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ id: String) -> (title: String, links: [Link])? {
        guard id.hasPrefix("pansou:") else { return nil }
        var text = String(id.dropFirst("pansou:".count))
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text),
              let payload = try? JSONDecoder().decode(Payload.self, from: data), !payload.links.isEmpty else { return nil }
        return (payload.title, payload.links)
    }

    // MARK: - Spider answers

    /// Answers a spider request (`play`, `ids`, `wd`, or the home page) in TVBox's JSON.
    static func request(_ site: Site, params: [String: String], http: HTTPClient) async throws -> [String: JSONValue] {
        if let address = params["play"] { return try await play(address) }
        if let ids = params["ids"] {
            guard let found = decode(ids) else {
                throw TVError.unsupported(L10n.text("This PanSou result is no longer available. Search again."))
            }
            return ["list": .array([.object(detailFields(title: found.title, links: found.links, id: ids))])]
        }
        let query = params["wd"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !query.isEmpty {
            if (Int(params["pg"] ?? "") ?? 1) > 1 { return ["list": .array([]), "pagecount": .number(1)] }
            let found = try await search(query, http: http)
            return ["list": .array(found.map { .object(videoFields($0)) }), "pagecount": .number(1)]
        }
        // The home page is only the search box: no categories to browse, nothing listed.
        return ["class": .array([]), "list": .array([]), "pagecount": .number(1)]
    }

    static func videoFields(_ group: Group) -> [String: JSONValue] {
        ["vod_id": .string(group.videoID), "vod_name": .string(group.title),
         "vod_remarks": .string(group.remarks),
         "type_name": .string(group.driveKeys.map { label($0) }.joined(separator: ","))]
    }

    /// One line per share link, named for its drive. `CatalogClient.detail` expands the
    /// 夸克/UC/百度网盘/迅雷/移动 shares into their videos, as it does a Telegram post's.
    static func detailFields(title: String, links allLinks: [Link], id: String) -> [String: JSONValue] {
        let links = allLinks.filter { link in drives.contains { $0.key == link.drive } } // kept drives only, incl. old favorites
        var counts: [String: Int] = [:]
        for link in links { counts[link.drive, default: 0] += 1 }
        var seen: [String: Int] = [:]
        var flags: [String] = []
        var groups: [String] = []
        for link in links {
            let name = label(link.drive)
            seen[link.drive, default: 0] += 1
            let episode = counts[link.drive]! > 1 ? "\(name)\(seen[link.drive]!)" : name
            flags.append(name)
            groups.append("\(episode)$\(link.url)")
        }
        return ["vod_id": .string(id), "vod_name": .string(title),
                "vod_remarks": .string(Group(title: title, links: links).remarks),
                "vod_content": .string(L10n.text("Found by PanSou. Pick a drive line to play; a line that fails can be swapped for another drive's.")),
                "vod_play_from": .string(flags.joined(separator: "$$$")),
                "vod_play_url": .string(groups.joined(separator: "$$$"))]
    }

    /// A share link plays through the same readers a Telegram post's lines use.
    private static func play(_ address: String) async throws -> [String: JSONValue] {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if XunleiShare.address(trimmed) != nil {
            let url = try await XunleiShare.play(trimmed)
            return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
        }
        if QuarkShare.address(trimmed) != nil {
            do {
                let url = try await QuarkShare.play(trimmed)
                return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
            } catch CloudFilesError.signInRequired(_) {
                if QuarkShare.address(trimmed)?.uc == true {
                    throw TVError.unsupported(L10n.text("Sign in to UC Drive under Cloud Drive Accounts first, then play this line again."))
                }
                throw TVError.unsupported(L10n.text("Quark didn't offer this share for playing without an account. Sign in to Quark under Cloud Drive Accounts, then play this line again."))
            }
        }
        if let link = Yun139Share.address(trimmed) {
            let url = try await Yun139Share.play(link)
            return ["parse": .number(0), "url": .string(url.absoluteString), "header": .object([:])]
        }
        if let url = URL(string: trimmed), let link = BaiduShareLink(url: url) {
            do {
                let stream = try await BaiduFiles.shared.shareStream(from: link)
                return ["parse": .number(0), "url": .string(stream.absoluteString), "header": .object([:])]
            } catch CloudFilesError.signInRequired(_) {
                throw TVError.unsupported(L10n.text("Sign in to Baidu Netdisk under Cloud Drive Accounts first, then play this line again."))
            }
        }
        if CatalogClient.isDirectMedia(trimmed) {
            return ["parse": .number(0), "url": .string(trimmed), "header": .object([:])]
        }
        // Drives with no share reader here （阿里云盘/115/123云盘/天翼云盘…): say so plainly
        // instead of handing the page to web detection to fail obscurely.
        let drive = driveKey(forURL: trimmed)
        if drive != "others" {
            throw TVError.unsupported(L10n.text("%@ shares can't be played directly here yet. Pick another drive's line for this title.", label(drive)))
        }
        return ["parse": .number(1), "url": .string(trimmed), "header": .object([:])]
    }
}

extension Site {
    /// The built-in 「盘搜」 channel, however a configuration spells its entry:
    /// its key in any case, or its own api under another key.
    public var isPanSou: Bool { key.lowercased() == PanSouSource.key || api == PanSouSource.api }
    /// The built-in 「频道搜索」 entry: its key in any case, or a copy running the
    /// Telegram api while naming no channel.
    public var isTelegramSearch: Bool {
        key.lowercased() == TelegramSource.searchKey
            || (api == TelegramSource.api && TelegramSource.channel(of: self) == nil)
    }
}

import Foundation

public enum Playlist {
    /// R65: the https spelling of an http HLS channel address, when it has
    /// one worth probing. Some playlist servers (ilook/epg.one) list http
    /// channels whose https form answers with https segments, while the
    /// http form's bare-IP segments never reach AVPlayer on device; the
    /// player probes this spelling and only uses it when it answers as a
    /// playlist, so a server without TLS keeps its http line.
    public static func httpsUpgrade(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "http",
              url.pathExtension.lowercased() == "m3u8",
              let host = url.host(), host.contains(".") else { return nil }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.scheme = "https"
        if parts?.port == 80 { parts?.port = nil }
        return parts?.url
    }

    public static func parse(_ text: String, origin: URL, headers: [String: String] = [:]) throws -> [Channel] {
        var result: [Channel] = [], seen = Set<String>()
        // Where each named channel is in `result`, by group and name: the same channel again is another line of it.
        var named: [String: Int] = [:]
        var name: String?, logo: URL?, guideID: String?, group = "", entryHeaders = headers
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "").components(separatedBy: .newlines)
        let m3u = lines.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#EXTINF:") }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXTINF:") {
                // Commas inside quoted attributes are not the title separator.
                var quoted = false
                let separator = line.indices.first { i in
                    if line[i] == "\"" { quoted.toggle() }
                    return line[i] == "," && !quoted
                }
                name = separator.map { String(line[line.index(after: $0)...]) } ?? L10n.text("Unnamed channel")
                group = attribute("group-title", in: line) ?? ""
                logo = attribute("tvg-logo", in: line).flatMap { try? WebAddress.resolve($0, relativeTo: origin) }
                guideID = [attribute("tvg-id", in: line), attribute("tvg-name", in: line)]
                    .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
                entryHeaders = headers
                // APTV-style playlists put the headers on the entry itself; some servers answer only that user agent (#995).
                if let agent = attribute("http-user-agent", in: line), !agent.isEmpty { entryHeaders["User-Agent"] = agent }
                if let referrer = attribute("http-referrer", in: line) ?? attribute("http-referer", in: line), !referrer.isEmpty {
                    entryHeaders["Referer"] = referrer
                }
            } else if line.hasPrefix("#EXTGRP:") {
                group = String(line.dropFirst(8))
            } else if line.hasPrefix("#EXTVLCOPT:") {
                let option = line.dropFirst(11).split(separator: "=", maxSplits: 1).map(String.init)
                if option.count == 2 {
                    if option[0] == "http-user-agent" { entryHeaders["User-Agent"] = option[1] }
                    if option[0] == "http-referrer" { entryHeaders["Referer"] = option[1] }
                }
            } else if !line.hasPrefix("#") {
                var address = line
                if !m3u {
                    let parts = line.split(separator: ",", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { continue }
                    if parts[1].trimmingCharacters(in: .whitespaces) == "#genre#" { group = parts[0]; continue }
                    name = parts[0]; address = parts[1]; entryHeaders = headers
                }
                let lines = addresses(address).compactMap { Self.channelLine($0, headers: entryHeaders, origin: origin) }
                guard let first = lines.first else { name = nil; continue }
                if let name, let at = named[group + "|" + name] {
                    // The same channel again in its group: another line of it, as TVBox players treat it (#679).
                    for line in lines where line.url != result[at].url && !result[at].alternates.contains(where: { $0.url == line.url }) {
                        result[at].alternates.append(line)
                    }
                } else {
                    var channel = Channel(name: name ?? first.url.lastPathComponent, group: group, url: first.url, logo: logo, headers: first.headers)
                    channel.guideID = guideID
                    for line in lines.dropFirst() where line.url != channel.url && !channel.alternates.contains(where: { $0.url == line.url }) {
                        channel.alternates.append(line)
                    }
                    if seen.insert(channel.id).inserted {
                        if let name { named[group + "|" + name] = result.count }
                        result.append(channel)
                    }
                }
                name = nil; logo = nil; guideID = nil; entryHeaders = headers
            }
        }
        guard !result.isEmpty else { throw TVError.emptyPlaylist }
        return result
    }
    /// R45: a TVBox live spider's `liveContent` answer in its grouped form —
    /// `[{"name": group, "channel": [{"name": …, "logo": …, "urls": ["url$line", …],
    /// "ua": …, "referer": …, "header": {…}}]}]` (live_all.py's four-in-one shape).
    /// The Python host serialises that answer to JSON text; `parse` above only
    /// speaks M3U/TXT, so the Live section showed "returned no channels" for a
    /// source that listed fine as an on-demand py source. Returns [] when the
    /// text is not that shape, so playlist text still goes through `parse`.
    public static func parseSpiderLive(_ text: String, origin: URL) -> [Channel] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[") || trimmed.hasPrefix("{"),
              let value = try? JSONDecoder().decode(JSONValue.self, from: Data(trimmed.utf8)) else { return [] }
        var result: [Channel] = [], seen = Set<String>(), named: [String: Int] = [:]
        func add(_ fields: [String: JSONValue], group: String) {
            guard let name = (fields["name"]?.string ?? fields["title"]?.string)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
            var headers = fields["header"]?.object?.compactMapValues(\.string) ?? [:]
            if let ua = fields["ua"]?.string, !ua.isEmpty { headers["User-Agent"] = ua }
            if let referer = fields["referer"]?.string ?? fields["referrer"]?.string, !referer.isEmpty {
                headers["Referer"] = referer
            }
            var raw: [String] = []
            if let urls = fields["urls"]?.array {
                raw = urls.compactMap { $0.string ?? $0.object?["url"]?.string }
            } else if let url = fields["url"]?.string { raw = [url] }
            let lines = raw.flatMap { addresses($0) }
                .compactMap { channelLine($0, headers: headers, origin: origin) }
            guard let first = lines.first else { return }
            let group = (fields["group"]?.string ?? group).trimmingCharacters(in: .whitespacesAndNewlines)
            if let at = named[group + "|" + name] {
                for line in lines where line.url != result[at].url
                    && !result[at].alternates.contains(where: { $0.url == line.url }) {
                    result[at].alternates.append(line)
                }
                return
            }
            let logo = (fields["logo"]?.string ?? fields["pic"]?.string)
                .flatMap { $0.isEmpty ? nil : try? WebAddress.resolve($0, relativeTo: origin) }
            var channel = Channel(name: name, group: group, url: first.url, logo: logo, headers: first.headers)
            channel.guideID = [fields["tvgId"]?.string, fields["tvg-id"]?.string, fields["tvgName"]?.string]
                .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
            for line in lines.dropFirst() where line.url != channel.url
                && !channel.alternates.contains(where: { $0.url == line.url }) {
                channel.alternates.append(line)
            }
            if seen.insert(channel.id).inserted {
                named[group + "|" + name] = result.count
                result.append(channel)
            }
        }
        func walk(_ value: JSONValue, group: String) {
            switch value {
            case .array(let items):
                for item in items { walk(item, group: group) }
            case .object(let fields):
                if let channels = fields["channel"]?.array ?? fields["channels"]?.array {
                    let name = fields["name"]?.string ?? fields["group"]?.string ?? fields["title"]?.string ?? group
                    for channel in channels { walk(channel, group: name) }
                } else if fields["urls"] != nil || fields["url"] != nil {
                    add(fields, group: group)
                } else {
                    // A wrapper object: {"groups": […]}, {"list": […]}, {"live": …}.
                    for key in ["groups", "list", "channels", "live", "data"] {
                        if let inner = fields[key] { walk(inner, group: group) }
                    }
                }
            case .string(let inner):
                // The answer nested as JSON text inside JSON text.
                for channel in parseSpiderLive(inner, origin: origin) where seen.insert(channel.id).inserted {
                    named[channel.group + "|" + channel.name] = result.count
                    result.append(channel)
                }
            default: break
            }
        }
        walk(value, group: "")
        return result
    }

    /// The XMLTV guide an M3U's header names, `#EXTM3U x-tvg-url="…"` (or `url-tvg`); the first when it lists several
    /// (#802).
    public static func guideAddress(in text: String) -> String? {
        let header = text.prefix(4096).replacingOccurrences(of: "\u{FEFF}", with: "").components(separatedBy: .newlines)
            .first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#EXTM3U") }
        guard let header, let value = attribute("x-tvg-url", in: header) ?? attribute("url-tvg", in: header) else { return nil }
        return value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }

    /// TVBox lists a channel's lines in one entry, `url1#url2`. A `#` that doesn't start another address is the
    /// address's own (a fragment).
    static func addresses(_ text: String) -> [String] {
        let pieces = text.components(separatedBy: "#").map { $0.trimmingCharacters(in: .whitespaces) }
        return pieces.count > 1 && pieces.allSatisfy({ $0.contains("://") }) ? pieces : [text]
    }

    /// An address with the entry's headers, and its own after a `|` (`url|User-Agent=…&Referer=…`). A line's name
    /// after a `$` (`url$高清`) is dropped.
    private static func channelLine(_ address: String, headers: [String: String], origin: URL) -> ChannelLine? {
        let parts = address.split(separator: "|", maxSplits: 1).map(String.init)
        guard var first = parts.first else { return nil }
        if let dollar = first.lastIndex(of: "$"), !first[first.index(after: dollar)...].contains(where: { "/=&?".contains($0) }) {
            first = String(first[..<dollar])
        }
        guard let url = try? WebAddress.resolve(first, relativeTo: origin) else { return nil }
        var headers = headers
        if parts.count == 2 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { headers[kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
            }
        }
        return ChannelLine(url: url, headers: headers)
    }

    private static func attribute(_ key: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: key) + "=\"([^\"]*)\""),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

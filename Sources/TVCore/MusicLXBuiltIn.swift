import Foundation

/// LX Music sources shipped inside the app (published at github.com/pdone/lx-music-source). Their scripts are in the app, so
/// they work with no network and no VPN where GitHub is out of reach; "Refresh" fetches the newest copy from the address
/// (through the mirrors). They are only added to the list at launch, never started there, so start-up stays as fast.
/// The list's order is the playback priority, like any other source.
public struct LXBuiltInSource: Identifiable, Hashable, Sendable {
    public let key: String
    public let name: String
    /// The catalogs it declared and their qualities, read once when it was chosen, so listing it never runs the script.
    let sources: [String: [String]]
    /// On from the first launch: the few that answered best in testing (more on at once would make the runtime
    /// start and drop scripts as songs move between them).
    let onByDefault: Bool
    public var id: String { "builtin-" + key }
    var asset: String { "assets://music/lx/\(key).js" }
    public var script: String? { ScriptAssets.bundled(asset) }
    /// Where the script comes from, to refresh it.
    var origin: URL? {
        return URL(string: "https://raw.githubusercontent.com/pdone/lx-music-source/main/\(key)/latest.js")
    }

    private static func entry(_ key: String, _ name: String, _ declared: String, on: Bool = false) -> LXBuiltInSource {
        var sources: [String: [String]] = [:]
        for part in declared.split(separator: " ") {
            let pair = part.split(separator: ":")
            sources[String(pair[0])] = pair[1].split(separator: "/").map(String.init)
        }
        return LXBuiltInSource(key: key, name: name, sources: sources, onByDefault: on)
    }

    /// In the order they are added to the list.
    public static let all: [LXBuiltInSource] = [
        entry("fish", "fish_music", "kg:128k/320k/flac kw:128k/320k/flac/flac24bit mg:128k/320k/flac tx:128k/320k/flac/flac24bit wy:128k/320k/flac", on: true),
        entry("xinglan", "星澜聚合音源", "kg:128k/320k/flac kw:128k/320k/flac/flac24bit mg:128k/320k/flac/flac24bit tx:128k/320k/flac/flac24bit wy:128k/320k/flac", on: true),
        entry("jiexiang", "杰翔聚合音源", "kg:128k/320k/flac kw:128k/320k/flac/flac24bit mg:128k/320k/flac tx:128k/320k/flac wy:128k/320k/flac", on: true),
        entry("helloworld", "Hello World", "kg:128k/320k/flac kw:128k/320k/flac/flac24bit mg:128k/320k/flac tx:128k/320k/flac/flac24bit wy:128k/320k/flac/flac24bit"),
        entry("huanyin", "幻音音源", "kw:128k/320k/flac/flac24bit mg:128k/320k tx:128k/320k/flac/flac24bit wy:128k/320k/flac/flac24bit"),
        entry("qdy", "全豆要[聚合音源]", "kg:128k/320k/flac kw:128k/320k/flac mg:128k/320k/flac tx:128k/320k/flac wy:128k/320k/flac"),
        entry("changqing", "长青SVIP音源", "kg:128k/320k/flac kw:128k/320k/flac mg:128k/320k/flac tx:128k/320k/flac wy:128k/320k/flac"),
    ]
}

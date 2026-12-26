import Foundation
import TVCore

extension HTTPClient {
    /// The channels of a live playlist (M3U or TXT). A TXT list from a Chinese site is often GBK, so UTF-8 is tried first and
    /// GB 18030 after it.
    func liveChannels(_ source: LiveSource) async throws -> [Channel] {
        // R52: an Xtream/Stalker live source lists through its panel/portal.
        if let iptv = IPTVSource.parse(source.url) { return try await iptvChannels(iptv) }
        if let inline = source.inline { return try Playlist.parse(inline, origin: source.url, headers: source.headers) }
        let (data, finalURL) = try await get(source.url, headers: source.headers)
        guard let text = LivePlaylistText.decode(data) else {
            throw TVError.unsupported(L10n.text("This live playlist's text encoding is not supported."))
        }
        return try Playlist.parse(text, origin: finalURL, headers: source.headers)
    }
}

enum LivePlaylistText {
    static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gb))
    }
}

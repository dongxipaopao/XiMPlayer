import Foundation
import Testing
@testable import TVCore

struct PlaylistHTTPSUpgradeTests {
    @Test func httpHLSChannelUpgradesToHTTPS() {
        let url = URL(string: "http://edge.example.com/iptv/token/2402/index.m3u8")!
        #expect(Playlist.httpsUpgrade(url)?.absoluteString
            == "https://edge.example.com/iptv/token/2402/index.m3u8")
    }

    @Test func explicitHTTPPortIsDroppedOtherPortsKept() {
        #expect(Playlist.httpsUpgrade(URL(string: "http://edge.example.com:80/live/index.m3u8")!)?.absoluteString
            == "https://edge.example.com/live/index.m3u8")
        #expect(Playlist.httpsUpgrade(URL(string: "http://edge.example.com:8080/live/index.m3u8")!)?.absoluteString
            == "https://edge.example.com:8080/live/index.m3u8")
    }

    @Test func nonHLSAndHTTPSLinesAreLeftAlone() {
        #expect(Playlist.httpsUpgrade(URL(string: "https://edge.example.com/live/index.m3u8")!) == nil)
        #expect(Playlist.httpsUpgrade(URL(string: "http://edge.example.com/live/channel.ts")!) == nil)
        #expect(Playlist.httpsUpgrade(URL(string: "http://localhost/live/index.m3u8")!) == nil)
    }
}

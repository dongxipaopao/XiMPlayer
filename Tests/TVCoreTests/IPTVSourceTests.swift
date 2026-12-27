import Foundation
import Testing
@testable import TVCore

@Test func xtreamAddressesParse() throws {
    let stored = try #require(IPTVSource.parse(
        URL(string: "xtream://panel.example.com:8080?username=u1&password=p1")!))
    #expect(stored == .xtream(server: URL(string: "http://panel.example.com:8080")!,
                              username: "u1", password: "p1"))
    #expect(stored.address.absoluteString ==
            "xtream://panel.example.com:8080?username=u1&password=p1&vod=movies,series&pwd=0000")
    #expect(IPTVSource.parse(stored.address) == stored)
    // A pasted player_api.php address is the same account.
    let pasted = try #require(IPTVSource.parse(
        URL(string: "http://panel.example.com:8080/player_api.php?username=u1&password=p1")!))
    #expect(pasted == stored)
    // The add form: a bare host and a panel tail both normalize.
    #expect(IPTVSource.xtream(server: "panel.example.com:8080", username: "u1", password: "p1") == stored)
    #expect(IPTVSource.xtream(server: "http://panel.example.com:8080/player_api.php",
                              username: "u1", password: "p1") == stored)
    // An Xtream get.php M3U subscription link is the account itself.
    #expect(IPTVSource.parse(URL(string:
        "http://panel.example.com:8080/get.php?username=u1&password=p1&type=m3u_plus")!) == stored)
    #expect(IPTVSource.xtream(server: "panel.example.com:8080", username: "", password: "p1") == nil)
}

@Test func stalkerAddressesParse() throws {
    let stored = try #require(IPTVSource.parse(
        URL(string: "stalker://portal.example.com:8080/c?mac=00:1A:79:12:34:56")!))
    #expect(stored == .stalker(portal: URL(string: "http://portal.example.com:8080/c")!,
                               mac: "00:1A:79:12:34:56"))
    let pasted = try #require(IPTVSource.parse(
        URL(string: "http://portal.example.com:8080/c/?mac=001a79123456")!))
    #expect(pasted == stored)
    #expect(IPTVSource.stalker(portal: "portal.example.com:8080", mac: "00-1a-79-12-34-56") == stored)
    #expect(IPTVSource.normalizedMAC("00:1A:79:12:34") == nil)
    #expect(IPTVSource.stalker(portal: "portal.example.com", mac: "not-a-mac") == nil)
    // A plain subscription address is not a portal.
    #expect(IPTVSource.parse(URL(string: "https://example.com/config.json")!) == nil)
}

@Test func stalkerAPICandidatesFollowAplTVOrder() {
    let candidates = StalkerSession.apiCandidates(URL(string: "http://portal.example.com:8080/c")!)
        .map(\.absoluteString)
    #expect(candidates == [
        "http://portal.example.com:8080/portal.php",
        "http://portal.example.com:8080/server/load.php",
        "http://portal.example.com:8080/stalker_portal/server/load.php",
    ])
    let php = StalkerSession.apiCandidates(URL(string: "http://portal.example.com/stalker_portal/c")!)
        .map(\.absoluteString)
    #expect(php.first == "http://portal.example.com/stalker_portal/server/load.php")
}

@Test func stalkerPlayAddressRoundTrips() {
    let address = StalkerSession.playAddress(
        portal: URL(string: "http://portal.example.com:8080/c")!,
        mac: "00:1A:79:12:34:56", cmd: "ffrt http://localhost/ch/42_")
    #expect(StalkerSession.isPlayAddress(address))
    let query = Dictionary((URLComponents(url: address, resolvingAgainstBaseURL: false)?.queryItems ?? [])
        .compactMap { item in item.value.map { (item.name, $0) } },
        uniquingKeysWith: { first, _ in first })
    #expect(query["mac"] == "00:1A:79:12:34:56")
    #expect(query["cmd"] == "ffrt http://localhost/ch/42_")
    #expect(!StalkerSession.isPlayAddress(URL(string: "http://example.com/live.m3u8")!))
}

@Test func iptvSubscriptionIsOneLiveSource() throws {
    let source = try #require(IPTVSource.xtream(server: "panel.example.com:8080",
                                                username: "u1", password: "p1"))
    let subscription = source.subscription()
    #expect(subscription.sites.count == 1)
    #expect(subscription.sites[0].isIPTV)
    #expect(subscription.lives.count == 1)
    #expect(subscription.lives[0].url == source.address)
    #expect(IPTVSource.parse(subscription.lives[0].url) == source)
}

@Test func stalkerLinkParsingFollowsAplTV() {
    let portal = URL(string: "http://portal.example.com:8080/c")!
    // Every player-name prefix a portal answers with, not only ffmpeg.
    for prefix in ["ffmpeg", "ffrt", "ffrt2", "auto", "rtsp"] {
        #expect(StalkerSession.playableLink(
            answerCmd: "\(prefix) http://cdn.example.com/live.php?mac=00:1A:79:12:34:56&stream=42&extension=ts",
            askedCmd: "ffrt http://localhost/ch/42_", portal: portal)?.absoluteString
            == "http://cdn.example.com/live.php?mac=00:1A:79:12:34:56&stream=42&extension=ts")
    }
    // An empty stream= is filled from the cmd that was asked (apl-tv #83).
    #expect(StalkerSession.playableLink(
        answerCmd: "ffmpeg http://cdn.example.com/live.php?mac=00:1A:79:12:34:56&stream=&extension=ts",
        askedCmd: "ffrt http://localhost/ch/42_", portal: portal)?.absoluteString
        == "http://cdn.example.com/live.php?mac=00:1A:79:12:34:56&stream=42&extension=ts")
    // A localhost placeholder is the portal itself.
    #expect(StalkerSession.playableLink(
        answerCmd: "ffmpeg http://localhost:8080/ch/42_?token=abc",
        askedCmd: "ffrt http://localhost/ch/42_", portal: portal)?.absoluteString
        == "http://portal.example.com:8080/ch/42_?token=abc")
    // No link in the answer: the channel's own cmd, when it already is one.
    #expect(StalkerSession.playableLink(
        answerCmd: "", askedCmd: "ffmpeg http://cdn.example.com/ch/42.m3u8",
        portal: portal)?.absoluteString == "http://cdn.example.com/ch/42.m3u8")
    #expect(StalkerSession.playableLink(
        answerCmd: nil, askedCmd: "ffrt http://localhost/ch/42_", portal: portal) == nil)
    // The portal headers carry its /c/ as Referer, as apl-tv sends.
    let headers = StalkerSession.headers(portal: portal, mac: "00:1A:79:12:34:56")
    #expect(headers["Referer"] == "http://portal.example.com:8080/c/")
    #expect(headers["X-User-Agent"] == "Model: MAG250; Link: WiFi")
}

@Test func stalkerTSLineGetsItsHLSForm() {
    #expect(StalkerSession.hlsForm(URL(string:
        "http://cdn.example.com/live.php?mac=00:1A:79:12:34:56&stream=42&extension=ts&play_token=abc")!)?.absoluteString
        == "http://cdn.example.com/live.php?mac=00:1A:79:12:34:56&stream=42&extension=m3u8&play_token=abc")
    #expect(StalkerSession.hlsForm(URL(string: "http://cdn.example.com/live/42.ts?token=abc")!)?.absoluteString
        == "http://cdn.example.com/live/42.m3u8?token=abc")
    #expect(StalkerSession.hlsForm(URL(string: "http://cdn.example.com/live/42.m3u8")!) == nil)
    #expect(StalkerSession.hlsForm(URL(string: "http://cdn.example.com/ch/42_")!) == nil)
}

@Test func stalkerVideoPlayAddressCarriesMovieAndEpisode() {
    // R63: the movie id rides along so a portal that gives no link for the
    // cmd can be asked for the movie's files; an episode carries its ids.
    let movie = StalkerSession.playAddress(
        portal: URL(string: "http://portal.example.com:8080/c")!,
        mac: "00:1A:79:12:34:56", cmd: "eyJjbWQiOiIxIn0=", type: "vod", movieID: "622674")
    let query = Dictionary((URLComponents(url: movie, resolvingAgainstBaseURL: false)?.queryItems ?? [])
        .compactMap { item in item.value.map { (item.name, $0) } },
        uniquingKeysWith: { first, _ in first })
    #expect(query["type"] == "vod")
    #expect(query["mid"] == "622674")
    #expect(query["cmd"] == "eyJjbWQiOiIxIn0=")
    let episode = StalkerSession.playAddress(
        portal: URL(string: "http://portal.example.com:8080/c")!,
        mac: "00:1A:79:12:34:56", cmd: "", type: "series",
        movieID: "10", seasonID: "20", episodeID: "30")
    let episodeQuery = Dictionary((URLComponents(url: episode, resolvingAgainstBaseURL: false)?.queryItems ?? [])
        .compactMap { item in item.value.map { (item.name, $0) } },
        uniquingKeysWith: { first, _ in first })
    #expect(episodeQuery["sid"] == "20")
    #expect(episodeQuery["eid"] == "30")
    // A movie file AVPlayer cannot open is repackaged by name, live TS aside.
    #expect(Remux.handles(name: "movie.ts") && Remux.handles(name: "movie.m2ts"))
}

@Test func iptvTitlesAreShort() throws {
    // R77: "Xtream · <host>" was too long on a tile; the title is
    // "X-<host>" / "S-<host>", and a title saved under the old form
    // displays shortened without renaming the stored source.
    let xtream = try #require(IPTVSource.xtream(server: "panel.example.com:8080",
                                                username: "u1", password: "p1"))
    #expect(xtream.shortName == "X-panel.example.com")
    #expect(xtream.subscription().lives[0].name == "X-panel.example.com")
    #expect(xtream.subscription().sites[0].name == "X-panel.example.com")
    let stalker = try #require(IPTVSource.stalker(portal: "portal.example.com:8080/c",
                                                  mac: "00:1A:79:12:34:56"))
    #expect(stalker.shortName == "S-portal.example.com")
    #expect(stalker.subscription().lives[0].name == "S-portal.example.com")
    #expect(IPTVSource.shortenedTitle("Xtream · panel.example.com") == "X-panel.example.com")
    #expect(IPTVSource.shortenedTitle("Stalker · portal.example.com") == "S-portal.example.com")
    #expect(IPTVSource.shortenedTitle("X-panel.example.com") == "X-panel.example.com")
    #expect(IPTVSource.shortenedTitle("My Channels") == "My Channels")
    #expect(SubscriptionEntry(address: xtream.address.absoluteString).title == "X-panel.example.com")
    #expect(SubscriptionEntry(address: stalker.address.absoluteString).title == "S-portal.example.com")
}

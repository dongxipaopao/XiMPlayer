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

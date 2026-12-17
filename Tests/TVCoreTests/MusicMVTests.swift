import Foundation
import Testing
@testable import TVCore

private func song(_ title: String, _ artist: String, duration: Double? = 240) -> MusicTrack {
    MusicTrack(platform: .qq, songID: "x", title: title, artists: [artist], duration: duration)
}

@Test func strictMatchAcceptsTheSongsOwnMV() {
    let track = song("海阔天空", "Beyond")
    #expect(MusicMVResolver.accepts(title: "Beyond《海阔天空》官方MV", author: "Beyond官方", duration: 245, for: track))
}

@Test func strictMatchRejectsOtherVersionsAndOtherArtists() {
    let track = song("晴天", "周杰伦")
    #expect(!MusicMVResolver.accepts(title: "晴天 翻唱 cover", author: "路人", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "晴天 现场版 Live", author: "周杰伦", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "晴天 钢琴教学", author: "周杰伦", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "晴天 MV", author: "某某", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "周杰伦 晴天 MV", author: "", duration: 900, for: track))
    #expect(MusicMVResolver.accepts(title: "周杰伦 晴天 MV", author: "", duration: 250, for: track))
}

@Test func strictMVMatchKeepsVersionWordsInTheSongTitle() {
    let track = song("Live Forever", "Oasis")
    #expect(MusicMVResolver.accepts(title: "Oasis - Live Forever Official MV", author: "Oasis", duration: 245, for: track))
    #expect(!MusicMVResolver.accepts(title: "Oasis - Live Forever (Live)", author: "Oasis", duration: 245, for: track))
}

@Test func parsesBilibiliAndPlatformAnswers() {
    let reply: [String: JSONValue] = ["data": .object(["result": .array([.object([
        "bvid": .string("BV1xx"), "title": .string("<em class=\"keyword\">晴天</em> MV"), "author": .string("周杰伦"), "duration": .string("4:05")])])])]
    let hits = MusicMVResolver.parseBilibili(reply)
    #expect(hits.first?.bvid == "BV1xx")
    #expect(hits.first?.duration == 245)
    #expect(MusicMVResolver.clock("1:02:03") == 3723)
    let brs: [String: JSONValue] = ["240": .string("http://v.example/a.mp4"), "1080": .string("http://v.example/b.mp4"), "480": .string("")]
    #expect(MusicMVResolver.bestNetease(brs)?.absoluteString == "https://v.example/b.mp4")
    let kg: JSONValue = .object(["mvdata": .object(["sd": .object(["downurl": .string("http://v.example/c.mp4")])])])
    #expect(MusicMVResolver.kugouURL(kg)?.lastPathComponent == "c.mp4")
}

// MARK: - #T587: NetEase search fallback and playback-failure cascade

private final class MVStubTransport: MusicTransport, @unchecked Sendable {
    let handler: @Sendable (URLRequest) async throws -> MusicHTTPResponse
    init(_ handler: @escaping @Sendable (URLRequest) async throws -> MusicHTTPResponse) { self.handler = handler }
    func send(_ request: URLRequest, limit: Int) async throws -> MusicHTTPResponse { try await handler(request) }
}

private func mvJSON(_ text: String) -> MusicHTTPResponse { MusicHTTPResponse(status: 200, body: Data(text.utf8)) }

/// Answers the NetEase search, detail and MV calls for 小熊/金志文; every other platform comes up empty.
private func mvStub() -> MVStubTransport {
    MVStubTransport { request in
        let url = request.url?.absoluteString ?? ""
        if url.contains("music.163.com/api/search/get") {
            return mvJSON(#"{"result":{"songs":[{"id":123,"name":"小熊","artists":[{"name":"金志文"}],"duration":225000}]}}"#)
        }
        if url.contains("music.163.com/api/song/detail") { return mvJSON(#"{"songs":[{"mvid":456}]}"#) }
        if url.contains("music.163.com/api/mv/detail") { return mvJSON(#"{"data":{"name":"小熊","brs":{"480":"http://v.example/xiaoxiong.mp4"}}}"#) }
        if url.contains("musicu.fcg") { return mvJSON(#"{"req":{"data":{"track_info":{"mv":{"vid":""}}}}}"#) }
        if url.contains("search.kuwo.cn") {
            return mvJSON("{'abslist':[{'MVFLAG':'1','MKVRID':'MV_9','SONGNAME':'小熊','ARTIST':'金志文','DURATION':'225'}]}")
        }
        if url.contains("antiserver.kuwo.cn") { return MusicHTTPResponse(status: 200, body: Data("http://v.example/kuwo.mp4".utf8)) }
        if url.contains("kugou.com") { return mvJSON(#"{"data":{"info":[]}}"#) }
        return mvJSON("{}")
    }
}

@Test func neteaseSearchFindsTheMVForASongWithoutANeteaseID() async {
    // The track comes from QQ's catalog, so it carries no NetEase id: the search fallback has to find it.
    let resolver = MusicMVResolver(transport: mvStub(), bilibiliSearch: { _ in [] })
    let found = await resolver.resolve(song("小熊", "金志文", duration: 225))
    #expect(found == .direct(URL(string: "https://v.example/xiaoxiong.mp4")!, platform: .netease))
}

@Test func resolveExcludingMovesPastATriedSource() async {
    let resolver = MusicMVResolver(transport: mvStub(), bilibiliSearch: { _ in [] })
    let track = song("小熊", "金志文", duration: 225)
    let first = await resolver.resolve(track)
    #expect(first == .direct(URL(string: "https://v.example/xiaoxiong.mp4")!, platform: .netease))
    let second = await resolver.resolve(track, excluding: [first!])
    #expect(second == .direct(URL(string: "https://v.example/kuwo.mp4")!, platform: .kuwo))
    let third = await resolver.resolve(track, excluding: [first!, second!])
    #expect(third == nil)
}

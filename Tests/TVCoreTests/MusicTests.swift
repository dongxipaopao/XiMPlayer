import Foundation
import Testing
@testable import TVCore

// MARK: - Fixtures

/// Answers requests from a closure, recording the byte limits asked for.
private final class FakeTransport: MusicTransport, @unchecked Sendable {
    let handler: @Sendable (URLRequest) async throws -> MusicHTTPResponse
    private let lock = NSLock()
    private var _limits: [Int] = []
    private var _requests: [URLRequest] = []
    var limits: [Int] { lock.withLock { _limits } }
    var requests: [URLRequest] { lock.withLock { _requests } }
    init(_ handler: @escaping @Sendable (URLRequest) async throws -> MusicHTTPResponse) { self.handler = handler }
    func send(_ request: URLRequest, limit: Int) async throws -> MusicHTTPResponse {
        lock.withLock { _limits.append(limit); _requests.append(request) }
        var response = try await handler(request)
        if response.body.count > limit { response.body = response.body.prefix(limit); response.truncated = true }
        return response
    }
}

private struct FakeProvider: MusicStreamProvider {
    let id: MusicProviderID
    let platforms: Set<MusicPlatform>
    let handler: @Sendable (String) async throws -> ResolvedMusicStream
    func resolve(_ songID: String, platform: MusicPlatform, quality: MusicAudioQuality) async throws -> ResolvedMusicStream { try await handler(songID) }
}

/// Records which quality each channel was asked for.
private final class QualityLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _qualities: [MusicAudioQuality] = []
    func record(_ quality: MusicAudioQuality) { lock.withLock { _qualities.append(quality) } }
    var qualities: [MusicAudioQuality] { lock.withLock { _qualities } }
}

private struct QualityProvider: MusicStreamProvider {
    let id: MusicProviderID
    let platforms: Set<MusicPlatform>
    let log: QualityLog
    let handler: @Sendable (MusicAudioQuality) async throws -> ResolvedMusicStream
    func resolve(_ songID: String, platform: MusicPlatform, quality: MusicAudioQuality) async throws -> ResolvedMusicStream {
        log.record(quality)
        return try await handler(quality)
    }
}

/// A FLAC file's first bytes: "fLaC" and a STREAMINFO block.
private func flacHeader(rate: Int = 44100, depth: Int = 16, seconds: Double) -> Data {
    var bytes: [UInt8] = Array("fLaC".utf8) + [0x80, 0x00, 0x00, 0x22]
    bytes += [0x10, 0x00, 0x10, 0x00, 0, 0, 0, 0, 0, 0]
    let samples = UInt64((seconds * Double(rate)).rounded())
    let packed = UInt64(rate) << 44 | UInt64(1) << 41 | UInt64(depth - 1) << 36 | samples
    bytes += (0..<8).reversed().map { UInt8(truncatingIfNeeded: packed >> (UInt64($0) * 8)) }
    bytes += [UInt8](repeating: 0, count: 16)
    return Data(bytes) + Data(count: 4096)
}

/// A constant-bit-rate MP3 frame header at 320 kbps, 44.1 kHz.
private func mp3Header() -> Data { Data([0xFF, 0xFB, 0xE0, 0xC4]) + Data(count: 4096) }

/// Audio served by URL: /flac/<depth>/<rate>/<seconds> or /mp3/<seconds>.
private func audioTransport() -> FakeTransport {
    FakeTransport { request in
        let parts = request.url!.pathComponents.dropFirst()
        switch parts.first {
        case "flac":
            let values = parts.dropFirst().map { Double($0)! }
            let body = flacHeader(rate: Int(values[1]), depth: Int(values[0]), seconds: values[2])
            return MusicHTTPResponse(status: 206, headers: ["content-range": "bytes 0-\(body.count - 1)/31646511"], body: body)
        case "mp3":
            let seconds = Double(parts.dropFirst().first!)!
            let total = Int(seconds * 40_000)
            return MusicHTTPResponse(status: 206, headers: ["content-range": "bytes 0-4099/\(total)"], body: mp3Header())
        case "limited":
            return MusicHTTPResponse(status: 429, body: Data())
        default:
            return MusicHTTPResponse(status: 404, body: Data())
        }
    }
}

private func stream(_ path: String, claimed: String? = nil) -> ResolvedMusicStream {
    ResolvedMusicStream(url: URL(string: "https://audio.test" + path)!, claimedQuality: claimed)
}

private func qqTrack(_ title: String, _ artists: [String], duration: Double?, id: String = "mid1", album: String? = nil) -> MusicTrack {
    MusicTrack(platform: .qq, songID: id, title: title, artists: artists, album: album, duration: duration)
}
private func neteaseTrack(_ title: String, _ artists: [String], duration: Double?, id: String = "1", album: String? = nil) -> MusicTrack {
    MusicTrack(platform: .netease, songID: id, title: title, artists: artists, album: album, duration: duration)
}

private func resolver(_ providers: [any MusicStreamProvider], health: MusicHealth = MusicHealth(file: nil), budget: TimeInterval = 15) -> MusicResolver {
    MusicResolver(routes: .test, providers: providers, prober: MusicProber(transport: audioTransport(), inspector: nil), health: health, budget: budget)
}

// MARK: - Identity and matching

@Test func versionTagsComeFromBracketsAndDashSuffixes() {
    #expect(MusicMatching.tags(in: "七里香 (Live)") == [.live])
    #expect(MusicMatching.tags(in: "Live Forever").isEmpty)
    #expect(MusicMatching.tags(in: "Love Story (Taylor’s Version)") == [.rerecorded])
    #expect(MusicMatching.tags(in: "七里香 (女声版)") == [.cover])
    #expect(MusicMatching.tags(in: "江南 - DJ版") == [.remix])
    #expect(MusicMatching.tags(in: "晴天（伴奏）") == [.instrumental])
    #expect(MusicMatching.tags(in: "Adjustment (Remastered 2015)").isEmpty)
    #expect(MusicMatching.baseTitle("七里香 (Live)") == MusicMatching.baseTitle("七里香"))
    #expect(MusicMatching.normalize("Ｌｏｖｅ Ｓｔｏｒｙ") == "lovestory")
    #expect(MusicMatching.tags(inQuery: "七里香 live") == [.live])
    #expect(MusicMatching.tags(inQuery: "olive").isEmpty)
}

@Test func catalogsMergeOnlyTheSameRecording() {
    let qq = qqTrack("江南", ["林俊杰"], duration: 267, album: "第二天堂")
    let same = neteaseTrack("江南", ["林俊杰"], duration: 267.946, id: "108914", album: "第二天堂")
    let live = neteaseTrack("江南 (Live)", ["林俊杰"], duration: 268.04, id: "108779")
    let otherArtist = neteaseTrack("江南", ["某人"], duration: 267, id: "5")
    let longer = neteaseTrack("江南", ["林俊杰"], duration: 290, id: "6")
    let merged = MusicMatching.merge([[qq], [same, live, otherArtist, longer]])
    #expect(merged.count == 4)
    #expect(merged[0].ids == [.qq: "mid1", .netease: "108914"])
    #expect(merged[0].evidence.contains { $0.hasPrefix("duration") })
    // Without a duration on one side, only the same album joins them.
    let noDuration = neteaseTrack("江南", ["林俊杰"], duration: nil, id: "7", album: "第二天堂")
    let noAlbum = neteaseTrack("江南", ["林俊杰"], duration: nil, id: "8", album: "精选")
    #expect(MusicMatching.sameRecording(qq, noDuration)?.contains("album") == true)
    #expect(MusicMatching.sameRecording(qq, noAlbum) == nil)
    // Taylor's Version never joins the original.
    #expect(MusicMatching.sameRecording(qqTrack("Love Story", ["Taylor Swift"], duration: 235),
                                        neteaseTrack("Love Story (Taylor's Version)", ["Taylor Swift"], duration: 236)) == nil)
    // The same ID twice is one entry.
    #expect(MusicMatching.merge([[qq], [qq]]).count == 1)
}

@Test func rankingPrefersTheOriginalAndOnlyClearQueriesPlayDirectly() {
    let original = qqTrack("七里香", ["周杰伦"], duration: 299, id: "a")
    let cover = qqTrack("七里香 (女声版)", ["吉拉朵"], duration: 261, id: "b")
    let live = qqTrack("七里香 (Live)", ["周杰伦"], duration: 302, id: "c")
    let otherSong = qqTrack("七里香", ["马嘉祺"], duration: 280, id: "d")
    let tracks = [live, cover, otherSong, original]

    let named = MusicMatching.rank(tracks, query: "七里香 周杰伦")
    #expect(named.first?.id == original.id)
    #expect(MusicMatching.directHit(named, query: "七里香 周杰伦")?.id == original.id)

    // Two artists have a song of that title: the viewer chooses.
    let titleOnly = MusicMatching.rank(tracks, query: "七里香")
    #expect(titleOnly.first.map { $0.tags.isEmpty } == true)
    #expect(MusicMatching.directHit(titleOnly, query: "七里香") == nil)

    let wantsLive = MusicMatching.rank(tracks, query: "七里香 周杰伦 live")
    #expect(wantsLive.first?.id == live.id)
    #expect(MusicMatching.directHit(wantsLive, query: "七里香 周杰伦 live")?.id == live.id)

    // A unique title plays directly; the same recording on a compilation is no rival.
    let compilation = qqTrack("倒强", ["五月天"], duration: 271, id: "y", album: "精选")
    let unique = MusicMatching.rank([qqTrack("倒强", ["五月天"], duration: 270, id: "x"), compilation], query: "倒强")
    #expect(MusicMatching.directHit(unique, query: "倒强")?.id == "qq:x")
    // Seen 2026-10-13 with QQ down: NetEase's "七里香周杰伦" by 魏国栋 is not what "七里香 周杰伦" means.
    let lookalike = [neteaseTrack("七里香周杰伦", ["魏国栋"], duration: 113, id: "w"), neteaseTrack("七里香", ["Xai小爱"], duration: 317, id: "x")]
    #expect(MusicMatching.directHit(MusicMatching.rank(lookalike, query: "七里香 周杰伦"), query: "七里香 周杰伦") == nil)
    // A partial title never plays directly.
    #expect(MusicMatching.directHit(MusicMatching.rank([original], query: "七里"), query: "七里") == nil)
}

@Test func unnamedVersionsAndCompilationsDoNotBlockTheOriginal() {
    // Seen in NetEase results (2026-10-13): unnamed "…版" edits and language versions.
    #expect(MusicMatching.tags(in: "稻香(治愈版)") == [.alternate])
    #expect(MusicMatching.tags(in: "十年 (国语版)") == [.alternate])
    #expect(MusicMatching.tags(in: "江南(粤语版)") == [.alternate])
    #expect(MusicMatching.tags(in: "晴天 (DJ阿lo版)") == [.remix])
    #expect(MusicMatching.tags(in: "十年 (OT: 明年今日)").isEmpty)
    // The original on its album and three compilations, and one unmarked remix album cut.
    let entries = [("第二天堂", 267.9), ("他是…JJ林俊杰", 267.0), ("SOT电remix专辑", 125.0), ("精选", 268.0), ("海蝶", 268.2)]
        .enumerated().map { neteaseTrack("江南", ["林俊杰"], duration: $0.element.1, id: String($0.offset), album: $0.element.0) }
    let ranked = MusicMatching.rank(entries, query: "江南 林俊杰")
    #expect(MusicMatching.directHit(ranked, query: "江南 林俊杰")?.album == "第二天堂")
    // One original against one other cut of the same length class: too close to call.
    let split = [neteaseTrack("江南", ["林俊杰"], duration: 268, id: "a"), neteaseTrack("江南", ["林俊杰"], duration: 125, id: "b")]
    #expect(MusicMatching.directHit(split, query: "江南 林俊杰") == nil)
}

// MARK: - Catalog and provider answers

@Test func catalogAnswersParse() throws {
    let qq = try JSONDecoder().decode(JSONValue.self, from: Data("""
    {"code":0,"req":{"code":0,"data":{"body":{"item_song":[
      {"mid":"004Z8Ihr0JIu5s","name":"七里香","title":"七里香","singer":[{"name":"周杰伦","mid":"0025NhlN2yWrP4"}],
       "album":{"mid":"003DFRzD192KKD","name":"七里香"},"interval":299,"time_public":"2004-08-03","genre":1,"language":0},
      {"mid":"002ZKnKQ34rbZu","name":"七里香","title":"七里香 (Live)","singer":[{"name":"周杰伦"}],"album":{"mid":"","name":"无与伦比"},"interval":302,
       "time_public":"","genre":66,"language":7},
      {"name":"no mid"}]}}}}
    """.utf8))
    let tracks = try QQMusicCatalog.parse(qq)
    #expect(tracks.count == 2)
    #expect(tracks[0].id == "qq:004Z8Ihr0JIu5s" && tracks[0].duration == 299 && tracks[0].artists == ["周杰伦"])
    #expect(tracks[0].artwork?.absoluteString == "https://y.gtimg.cn/music/photo_new/T002R300x300M000003DFRzD192KKD.jpg")
    #expect(tracks[1].tags == [.live] && tracks[1].artwork == nil)
    // Year, genre and language for the search filters (#649); codes QQ doesn't name are left out.
    #expect(tracks[0].year == 2004 && tracks[0].genre == .pop && tracks[0].language == .mandarin)
    #expect(tracks[1].year == nil && tracks[1].genre == nil && tracks[1].language == nil)
    #expect(throws: MusicProviderError.self) { try QQMusicCatalog.parse(try JSONDecoder().decode(JSONValue.self, from: Data(#"{"code":0,"req":{"code":2001}}"#.utf8))) }

    let gd = try JSONDecoder().decode(JSONValue.self, from: Data(#"[{"id":"108914","name":"江南","artist":["林俊杰"],"album":"第二天堂"},{"id":108779,"name":"江南 (Live)","artist":["林俊杰"],"album":""}]"#.utf8))
    let netease = try NeteaseMusicCatalog.parse(gd)
    #expect(netease.map(\.id) == ["netease:108914", "netease:108779"])
    #expect(netease[0].duration == nil && netease[1].album == nil)
    let details = NeteaseMusicCatalog.parseDetails(try JSONDecoder().decode(JSONValue.self, from: Data(
        #"{"code":200,"songs":[{"id":108914,"duration":267946,"album":{"picUrl":"https://p1.music.126.net/a.jpg"}}]}"#.utf8)))
    #expect(details["108914"]?.duration == 267.946)
    #expect(details["108914"]?.artwork?.absoluteString == "https://p1.music.126.net/a.jpg?param=300y300")
    // NetEase's own legacy search answer: numeric ids, artists and duration in place.
    let direct = try NeteaseMusicCatalog.parseDirect(try JSONDecoder().decode(JSONValue.self, from: Data(
        #"{"code":200,"result":{"songs":[{"id":108914,"name":"江南","artists":[{"name":"林俊杰"}],"album":{"name":"第二天堂"},"duration":267946}]}}"#.utf8)))
    #expect(direct.map(\.id) == ["netease:108914"])
    #expect(direct[0].artists == ["林俊杰"] && direct[0].album == "第二天堂" && direct[0].duration == 267.946)
    #expect(throws: MusicProviderError.self) { try NeteaseMusicCatalog.parseDirect(try JSONDecoder().decode(JSONValue.self, from: Data(#"{"code":-460}"#.utf8))) }
}

@Test func aChannelScriptsAnswerBecomesAStreamOrANamedFailure() throws {
    func json(_ text: String) throws -> [String: JSONValue] { try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)) }
    let ok = try CloudMusicProvider.stream(json(#"{"url":"http://ws.stream.example.com/F000.flac?vkey=x","claimed":"931kbps","upstream":"a:b","header":{"Referer":"https://r.example/"}}"#))
    #expect(ok.url.host() == "ws.stream.example.com" && ok.claimedQuality == "931kbps" && ok.upstream == "a:b" && ok.headers == ["Referer": "https://r.example/"])
    #expect(throws: MusicProviderError.upstreamRisk) { try CloudMusicProvider.stream(json(#"{"error":"upstreamRisk"}"#)) }
    #expect(throws: MusicProviderError.noResource) { try CloudMusicProvider.stream(json(#"{"error":"noResource"}"#)) }
    #expect(throws: MusicProviderError.rateLimited(until: nil)) { try CloudMusicProvider.stream(json(#"{"error":"rateLimited"}"#)) }
    #expect(throws: MusicProviderError.authRequired) { try CloudMusicProvider.stream(json(#"{"error":"authRequired"}"#)) }
    #expect(throws: MusicProviderError.timeout) { try CloudMusicProvider.stream(json(#"{"error":"timeout"}"#)) }
    #expect(throws: MusicProviderError.invalidResponse("code 500")) { try CloudMusicProvider.stream(json(#"{"error":"invalidResponse","detail":"code 500"}"#)) }
    #expect(throws: MusicProviderError.invalidResponse("somethingNew")) { try CloudMusicProvider.stream(json(#"{"error":"somethingNew"}"#)) }
    // No address, or one that is not a web address, is no audio.
    #expect(throws: MusicProviderError.noResource) { try CloudMusicProvider.stream(json(#"{"url":""}"#)) }
    #expect(throws: MusicProviderError.noResource) { try CloudMusicProvider.stream(json(#"{"url":"file:///etc/hosts"}"#)) }
}

@Test func theSubscriptionNamesTheChannelsAndTheirOrder() throws {
    let json = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
    {"api":"/v1/js/music.0123456789abcdef.js","primaries":2,
     "channels":[{"id":"one","name":"One","names":{"en":"One"},"details":{"en":"QQ Music"},"platforms":["qq"]},
                 {"id":"two","name":"Two","platforms":["kuwo","netease","ext","nowhere"],"budget":30,"credit":{"en":"Source: Two"},"key":{"en":"Two key"}},
                 {"id":"none","platforms":[]},{"name":"no id","platforms":["qq"]}],
     "order":[["kuwo","two"],["qq","one"],["netease","two"],["qq","two"],["migu","ghost"],["qq"]],
     "notes":[{"en":"A note."},{}]}
    """#.utf8))
    let listing = try #require(CloudMusic.Listing(json: json))
    #expect(listing.channels.map(\.id.rawValue) == ["one", "two"])
    let two = try #require(listing.channel(MusicProviderID(rawValue: "two")))
    #expect(two.platforms == [.kuwo, .netease] && two.budget == 30 && two.fallbackName == "Two")
    // A route is kept only for a listed channel and a catalog it plays.
    #expect(listing.routes.order.map { $0.platform.rawValue + ":" + $0.provider.rawValue } == ["kuwo:two", "qq:one", "netease:two"])
    #expect(listing.routes.isPrimary(MusicCandidate(platform: .qq, songID: "1", provider: MusicProviderID(rawValue: "one"))))
    #expect(!listing.routes.isPrimary(MusicCandidate(platform: .netease, songID: "1", provider: two.id)))
    #expect(CloudMusic.Listing(json: .object(["api": .string("/x.js"), "channels": .array([])])) == nil)
    #expect(CloudMusic.Listing(json: nil) == nil)

    // A channel is told apart from the listener's own scripts, and saved choices keep their plain names.
    let saved = try JSONEncoder().encode([MusicProviderID.lx, two.id])
    #expect(String(decoding: saved, as: UTF8.self) == #"["lx","two"]"#)
    #expect(try JSONDecoder().decode([MusicProviderID].self, from: saved) == [.lx, two.id])
}

@Test func gdRequestsEncodeTheQueryAndShareOneBudget() async throws {
    let health = MusicHealth(file: nil)
    let transport = FakeTransport { request in
        if request.url!.host() == "music.163.com" { return MusicHTTPResponse(status: 200, body: Data(#"{"songs":[]}"#.utf8)) }
        return MusicHTTPResponse(status: 200, body: Data(#"[{"id":"1","name":"A+B","artist":["C"]}]"#.utf8))
    }
    let catalog = NeteaseMusicCatalog(transport: transport, health: health)
    _ = try await catalog.search("A+B 林俊杰", page: 1)
    let query = transport.requests[0].url!.query(percentEncoded: true) ?? ""
    #expect(query.contains("name=A%2BB%20%E6%9E%97"))
    #expect(transport.requests[0].value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Mozilla/5.0") == true)
    #expect(await health.remaining("gdstudio") == 49)
}

// MARK: - Probing

@Test func probeReadsTheRealFormatWithinTheByteLimit() async throws {
    // The server ignores Range and starts sending 20 MB: the probe stops at 64 KiB (R28).
    let transport = FakeTransport { _ in
        MusicHTTPResponse(status: 200, headers: ["content-length": "20000000", "content-type": "audio/x-ogg"],
                          body: flacHeader(rate: 48000, depth: 24, seconds: 223.33) + Data(count: 1_000_000))
    }
    let prober = MusicProber(transport: transport, inspector: nil)
    let result = try await prober.probe(stream("/a.mp3"), expected: 223.33)
    #expect(transport.limits.allSatisfy { $0 <= 64 * 1024 })
    #expect(transport.requests[0].value(forHTTPHeaderField: "Range") == "bytes=0-65535")
    #expect(result.format == MusicAudioFormat(codec: .flac, sampleRate: 48000, bitDepth: 24))
    #expect(result.format.label == "FLAC · 24-bit / 48 kHz")
    #expect(abs((result.duration ?? 0) - 223.33) < 0.01)
    #expect(result.byteLength == 20_000_000 && result.completeness == .complete && result.evidence == [.header])

    let mp3 = try await MusicProber(transport: audioTransport(), inspector: nil).probe(stream("/mp3/200"), expected: 200)
    #expect(mp3.format.codec == .mp3 && mp3.format.bitrate == 320 && !mp3.format.isLossless)
    #expect(abs((mp3.duration ?? 0) - 200) < 0.5)
    #expect(mp3.format.label == "MP3 · 44.1 kHz · 320 kbps")

    await #expect(throws: MusicProviderError.unsupportedFormat("unrecognized audio header")) {
        try await MusicProber(transport: FakeTransport { _ in MusicHTTPResponse(status: 200, body: Data("<html>".utf8)) }, inspector: nil)
            .probe(stream("/x"), expected: nil)
    }
    await #expect(throws: MusicProviderError.noResource) {
        try await MusicProber(transport: audioTransport(), inspector: nil).probe(stream("/gone"), expected: nil)
    }
}

@Test func completenessNeedsBothLengths() {
    #expect(MusicProber.completeness(duration: 60, expected: 223.45) == .preview)
    #expect(MusicProber.completeness(duration: 30, expected: 223.45) == .preview)
    #expect(MusicProber.completeness(duration: 219, expected: 223.45) == .complete)
    // A short song is not a preview, and an unknown length is never called complete.
    #expect(MusicProber.completeness(duration: 48, expected: 48.5) == .complete)
    #expect(MusicProber.completeness(duration: 60, expected: nil) == .unknown)
    #expect(MusicProber.completeness(duration: nil, expected: 200) == .unknown)
}

// MARK: - Selection

@Test func firstCompleteLosslessStreamWins() async throws {
    let track = qqTrack("晴天", ["周杰伦"], duration: 269.75, id: "0039MnYb0qxYhV")
    let vkeys = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in stream("/flac/24/44100/269.75") }
    let hyw = FakeProvider(id: .hyw, platforms: [.qq]) { _ in Issue.record("fallback asked"); return stream("/flac/16/44100/269.75") }
    let selection = try await resolver([vkeys, hyw]).select(track, preference: .losslessPreferred)
    #expect(selection.candidate.provider == .vkeys && !selection.degraded)
    #expect(selection.probe.format.label == "FLAC · 24-bit / 44.1 kHz")
    #expect(selection.untried.map(\.provider) == [.hyw])
}

@Test func previewsAndFalseQualityLabelsAreRejected() async throws {
    let track = qqTrack("稻香", ["周杰伦"], duration: 223.45, id: "003aAYrm3GE0Ac")
    // A 60-second sample reported as a success.
    let preview = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in stream("/flac/16/44100/60", claimed: "flac") }
    // "flac" claimed, MP3 served.
    let mislabelled = FakeProvider(id: .hyw, platforms: [.qq]) { _ in stream("/mp3/223.45", claimed: "flac") }
    let selection = try await resolver([preview, mislabelled]).select(track, preference: .losslessPreferred)
    #expect(selection.candidate.provider == .hyw)
    #expect(selection.degraded && selection.probe.format.codec == .mp3)
    #expect(selection.attempts.contains { if case .failed(.preview(let s)) = $0.outcome { abs(s - 60) < 0.01 } else { false } })

    await #expect(throws: MusicProviderError.notLossless) {
        try await resolver([preview, mislabelled]).select(track, preference: .losslessOnly)
    }
    await #expect(throws: MusicProviderError.preview(60)) {
        try await resolver([preview]).select(track, preference: .losslessPreferred)
    }
}

/// Several sources behind one channel, as the LX Music sources are: the first that isn't skipped gives its address.
private struct SourcesProvider: MusicStreamAlternatives {
    let id = MusicProviderID.lx
    let platforms: Set<MusicPlatform> = [.qq]
    /// Each source's name (its `upstream`) and the path of the address it gives.
    let sources: [(name: String, path: String)]
    func resolve(_ songID: String, platform: MusicPlatform, quality: MusicAudioQuality) async throws -> ResolvedMusicStream {
        try await resolve(songID, platform: platform, track: nil, quality: quality, skipping: [])
    }
    func resolve(_ songID: String, platform: MusicPlatform, track: MusicTrack?, quality: MusicAudioQuality,
                 skipping: Set<String>) async throws -> ResolvedMusicStream {
        guard let source = sources.first(where: { !skipping.contains($0.name) }) else { throw MusicProviderError.noResource }
        return ResolvedMusicStream(url: URL(string: "https://audio.test" + source.path)!, upstream: source.name)
    }
}

@Test func lxSourcesAreAskedInTurnUntilOnePlays() async throws {
    // Jay Chou's songs are only on QQ Music, so only the LX sources can find them. The first source's server is
    // down, the second gives a 30-second preview, the third the song.
    let track = qqTrack("晴天", ["周杰伦"], duration: 269.4, id: "0039MnYb0qxYhV")
    let lx = SourcesProvider(sources: [("lx:down", "/gone"), ("lx:trial", "/mp3/30"), ("lx:full", "/mp3/269.4")])
    let selection = try await resolver([lx]).select(track, preference: .high)
    // The combined channel is named after the script that played.
    #expect(selection.candidate.provider == MusicProviderID(rawValue: "lx:full") && selection.stream.upstream == "lx:full")

    // None plays: the reason is the last address turned down, not that no source answered.
    let none = SourcesProvider(sources: [("lx:down", "/gone"), ("lx:trial", "/mp3/30")])
    await #expect(throws: MusicProviderError.preview(30)) {
        try await resolver([none]).select(track, preference: .high)
    }
}

@Test func lossyPreferencesAskChannelsForLossyAudioAndNeverCallItDegraded() async throws {
    let track = qqTrack("晴天", ["周杰伦"], duration: 269.75, id: "q")
    let log = QualityLog()
    let flac = QualityProvider(id: .vkeys, platforms: [.qq], log: log) { _ in stream("/flac/16/44100/269.75") }
    let mp3 = QualityProvider(id: .hyw, platforms: [.qq], log: log) { _ in stream("/mp3/269.75") }
    // A lossless answer is not the wanted kind: the fallback gets its turn, and its MP3 wins.
    let high = try await resolver([flac, mp3]).select(track, preference: .high)
    #expect(high.candidate.provider == .hyw && high.probe.format.codec == .mp3 && !high.degraded)
    #expect(log.qualities == [.high, .high])

    // A channel that only has lossless still plays it rather than failing.
    let standard = try await resolver([flac]).select(track, preference: .standard)
    #expect(standard.candidate.provider == .vkeys && standard.probe.format.isLossless && !standard.degraded)
    #expect(log.qualities.last == .standard)
}

@Test func channelsAskForTheChosenTier() {
    #expect(MusicQualityPreference.high.requested == .high && MusicQualityPreference.standard.requested == .standard)
    #expect(MusicQualityPreference.losslessPreferred.wantsLossless && !MusicQualityPreference.high.wantsLossless)
}

@Test func lossyFirstPlaysWithoutWaitingForLossless() async throws {
    var track = qqTrack("十年", ["陈奕迅"], duration: 205.4, id: "q")
    track.ids[.netease] = "66842"
    let vkeys = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in stream("/mp3/205.4") }
    let gd = FakeProvider(id: .gdstudio, platforms: [.netease]) { _ in
        try await Task.sleep(for: .milliseconds(100))
        return stream("/flac/16/44100/205.42")
    }
    // Start-up first: the first complete stream plays, marked as below the quality asked, rather than waiting on a better one.
    let selection = try await resolver([vkeys, gd]).select(track, preference: .losslessPreferred)
    #expect(selection.candidate.provider == .vkeys && selection.degraded)
    // A different, longer version is refused rather than played in its place.
    let live = FakeProvider(id: .gdstudio, platforms: [.netease]) { _ in stream("/flac/16/44100/260") }
    let fallback = try await resolver([vkeys, live]).select(track, preference: .losslessPreferred)
    #expect(fallback.candidate.provider == .vkeys && fallback.degraded)
}

@Test func blockedPrimaryFallsBackAndCoolsDown() async throws {
    let health = MusicHealth(file: nil)
    let track = qqTrack("七里香", ["周杰伦"], duration: 299.2, id: "004Z8Ihr0JIu5s")
    let blocked = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in throw MusicProviderError.upstreamRisk }
    let hyw = FakeProvider(id: .hyw, platforms: [.qq]) { _ in stream("/flac/16/44100/299.2") }
    let first = try await resolver([blocked, hyw], health: health).select(track, preference: .losslessPreferred)
    #expect(first.candidate.provider == .hyw)
    #expect(await health.failing(MusicHealth.key("vkeys", .qq, .resolve)))
    // While VKeys cools down, HYW is asked first and VKeys not at all.
    let second = try await resolver([blocked, hyw], health: health).select(track, preference: .losslessPreferred)
    #expect(second.attempts.map(\.candidate.provider) == [.hyw])

    // Both fail: the clearest reason is reported.
    let down = FakeProvider(id: .hyw, platforms: [.qq]) { _ in throw MusicProviderError.invalidResponse("HYW code 500") }
    await #expect(throws: MusicProviderError.upstreamRisk) {
        try await resolver([blocked, down]).select(track, preference: .losslessPreferred)
    }
}

@Test func aFailedQQSongIsLookedUpOnNetEase() async throws {
    let track = qqTrack("倒强", ["五月天"], duration: 271.2, id: "qqmid")
    let blocked = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in throw MusicProviderError.upstreamRisk }
    let gd = FakeProvider(id: .gdstudio, platforms: [.netease]) { id in
        #expect(id == "386175")
        return stream("/flac/16/44100/271.3")
    }
    let netease = FakeCatalog(platform: .netease) { query in
        #expect(query == "倒强 五月天")
        // A live cut first: never joined. Then the same recording.
        return [neteaseTrack("倒强 (Live)", ["五月天"], duration: 300, id: "9"), neteaseTrack("倒强", ["五月天"], duration: 271.0, id: "386175")]
    }
    let resolver = MusicResolver(routes: .test, providers: [blocked, gd], prober: MusicProber(transport: audioTransport(), inspector: nil),
                                 health: MusicHealth(file: nil), companions: MusicCompanionFinder(catalogs: [netease]))
    let selection = try await resolver.select(track, preference: .losslessPreferred)
    #expect(selection.candidate.provider == .gdstudio && selection.track.ids[.netease] == "386175")
    #expect(selection.attempts.map(\.candidate.provider) == [.vkeys, .gdstudio])
    // No same recording on NetEase: the original failure stands.
    let nothing = MusicResolver(routes: .test, providers: [blocked, gd], prober: MusicProber(transport: audioTransport(), inspector: nil), health: MusicHealth(file: nil),
                                companions: MusicCompanionFinder(catalogs: [FakeCatalog(platform: .netease) { _ in [neteaseTrack("倒强", ["别人"], duration: 271, id: "1")] }]))
    await #expect(throws: MusicProviderError.upstreamRisk) { try await nothing.select(track, preference: .losslessPreferred) }
}

@Test func anExtensionSongFindsItsLyricsThroughACatalog() async throws {
    // #1058: a music extension's song lists only its .ext id, so no lyrics catalog was ever asked.
    let track = MusicTrack(platform: .ext, songID: "listenify:42", title: "无悔当下", artists: ["梦涵"], duration: 233)
    struct Lyrics: MusicLyricsSource {
        let platform = MusicPlatform.netease
        func lyrics(songID: String) async throws -> MusicLyrics? {
            songID == "2646486144" ? MusicLyrics.parse("[00:01.00]无悔当下", platform: .netease) : nil
        }
    }
    let netease = FakeCatalog(platform: .netease) { query in
        #expect(query == "无悔当下 梦涵")
        return [neteaseTrack("无悔当下", ["别人"], duration: 233, id: "1"), neteaseTrack("无悔当下", ["梦涵"], duration: 233.4, id: "2646486144")]
    }
    let loader = MusicLyricsLoader(sources: [Lyrics()], companions: MusicCompanionFinder(catalogs: [netease]))
    #expect(await loader.lyrics(for: track, playing: .ext)?.lines.first?.text == "无悔当下")
    // A track a lyrics catalog already lists is not searched for.
    let listed = MusicLyricsLoader(sources: [Lyrics()], companions: MusicCompanionFinder(catalogs: [FakeCatalog(platform: .netease) { _ in
        Issue.record("searched a listed track"); return []
    }]))
    #expect(await listed.lyrics(for: neteaseTrack("无悔当下", ["梦涵"], duration: 233, id: "2646486144"), playing: .netease) != nil)
}

@Test func theBudgetBoundsSlowChannels() async throws {
    let track = qqTrack("夜曲", ["周杰伦"], duration: 226.83, id: "001zMQr71F1Qo8")
    let slow = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in
        try await Task.sleep(for: .seconds(30))
        return stream("/flac/16/44100/226.83")
    }
    let start = Date()
    await #expect(throws: MusicProviderError.timeout) {
        try await resolver([slow], budget: 1).select(track, preference: .losslessPreferred)
    }
    #expect(Date().timeIntervalSince(start) < 3)
}

@Test func cancellingASelectionBlamesNoChannel() async throws {
    let health = MusicHealth(file: nil)
    let track = qqTrack("青花瓷", ["周杰伦"], duration: 239.35, id: "002qU5aY3Qu24y")
    let slow = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in
        try await Task.sleep(for: .seconds(5))
        return stream("/flac/16/44100/239.35")
    }
    let task = Task { try await resolver([slow], health: health).select(track, preference: .losslessPreferred) }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    _ = await task.result
    #expect(!(await health.failing(MusicHealth.key("vkeys", .qq, .resolve))))
    for _ in 0..<3 { await health.record(MusicHealth.key("vkeys", .qq, .resolve), error: .cancelled) }
    #expect(!(await health.failing(MusicHealth.key("vkeys", .qq, .resolve))))
}

@Test func expiredAddressesResolveAgainOnce() async throws {
    let track = qqTrack("那天下雨了", ["周杰伦"], duration: 223.33, id: "0044SaFh0apuR2")
    let counter = Counter()
    let vkeys = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in
        stream("/flac/24/48000/223.33?n=\(counter.next())")
    }
    let resolver = resolver([vkeys])
    let cache = MusicStreamCache()
    let first = try await resolver.select(track, preference: .losslessPreferred, cache: cache)
    // Within one playback the address is reused...
    let again = try await resolver.select(track, preference: .losslessPreferred, cache: cache)
    #expect(again.stream.url == first.stream.url)
    // ...until it fails, when the same channel is asked again.
    let refreshed = try await resolver.refresh(first.candidate, track: track, preference: .losslessPreferred, cache: cache)
    #expect(refreshed.stream.url != first.stream.url)
    #expect(MusicRecovery.canResume(from: first.probe, to: refreshed.probe))
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@Test func recoveryRefreshesThenSwitchesThenStops() {
    let a = MusicCandidate(platform: .qq, songID: "x", provider: .vkeys)
    let b = MusicCandidate(platform: .netease, songID: "1", provider: .gdstudio)
    var recovery = MusicRecovery()
    #expect(recovery.next(failed: a, untried: [b]) == .refresh(a))
    #expect(recovery.next(failed: a, untried: [b]) == .switchTo(b))
    #expect(recovery.next(failed: b, untried: []) == .giveUp)
    var single = MusicRecovery()
    #expect(single.next(failed: a, untried: []) == .refresh(a))
    #expect(single.next(failed: a, untried: []) == .giveUp)

    let short = MusicProbeResult(format: MusicAudioFormat(codec: .flac), duration: 223.3, evidence: [.header])
    var other = short; other.duration = 260
    var unknown = short; unknown.duration = nil
    #expect(MusicRecovery.canResume(from: short, to: short))
    #expect(!MusicRecovery.canResume(from: short, to: other))
    #expect(!MusicRecovery.canResume(from: short, to: unknown))
}

@Test func theNextSongIsPreparedNearTheEndAndUsedOnlyWhileFresh() {
    #expect(!MusicPreparedSelection.isDue(position: 3, duration: 240))
    #expect(MusicPreparedSelection.isDue(position: 100, duration: 240))
    #expect(MusicPreparedSelection.isDue(position: 200, duration: 240))
    #expect(MusicPreparedSelection.isDue(position: 216, duration: 240))
    #expect(MusicPreparedSelection.isDue(position: 230, duration: nil))
    #expect(!MusicPreparedSelection.isDue(position: .nan, duration: 240))

    let track = MusicTrack(platform: .qq, songID: "n", title: "晴天", artists: ["周杰伦"], duration: 269)
    let probe = MusicProbeResult(format: MusicAudioFormat(codec: .flac), duration: 269, evidence: [.header])
    let now = Date()
    func prepared(expires: Date?) -> MusicPreparedSelection {
        let stream = ResolvedMusicStream(url: URL(string: "https://example.com/a.flac")!, expiresAt: expires)
        let selection = MusicPlaybackSelection(track: track, candidate: MusicCandidate(platform: .qq, songID: "n", provider: .vkeys),
                                               stream: stream, probe: probe, degraded: false, attempts: [], untried: [])
        return MusicPreparedSelection(trackID: track.id, selection: selection, cache: MusicStreamCache(), preparedAt: now)
    }
    let ready = prepared(expires: nil)
    #expect(ready.usable(for: track.id, now: now.addingTimeInterval(30)))
    #expect(!ready.usable(for: "other", now: now))
    // Paused near the end for minutes: the song is searched for again.
    #expect(!ready.usable(for: track.id, now: now.addingTimeInterval(MusicPreparedSelection.lifetime + 1)))
    // An address about to expire is not used.
    #expect(!prepared(expires: now.addingTimeInterval(40)).usable(for: track.id, now: now.addingTimeInterval(20)))
}

// MARK: - Health and budgets

@Test func gdBudgetAllowsFiftyRequestsPerFiveMinutes() async throws {
    let health = MusicHealth(file: nil), now = Date()
    for second in 0..<50 { try await health.admit("gdstudio", now: now.addingTimeInterval(Double(second))) }
    do {
        try await health.admit("gdstudio", now: now.addingTimeInterval(60))
        Issue.record("51st request admitted")
    } catch {
        #expect(error == .ownThrottle(until: now.addingTimeInterval(300)))
    }
    // The window slides: the first request leaves it after five minutes.
    try await health.admit("gdstudio", now: now.addingTimeInterval(300.5))
    // Other services are not limited here.
    for _ in 0..<100 { try await health.admit("vkeys", now: now) }
}

@Test func cooldownsFollowTheKindOfFailure() async {
    let health = MusicHealth(file: nil), now = Date()
    let key = MusicHealth.key("gdstudio", .netease, .resolve)
    // A song a channel lacks, or this device being offline, never cools it down.
    for _ in 0..<5 {
        await health.record(key, error: .noResource, now: now)
        await health.record(key, error: .network("offline"), now: now)
        await health.record(key, error: .preview(60), now: now)
    }
    #expect(await health.coolingUntil(key, now: now) == nil)
    // Retry-After is honoured.
    await health.record(key, error: .rateLimited(until: now.addingTimeInterval(600)), now: now)
    #expect(await health.coolingUntil(key, now: now) == now.addingTimeInterval(600))
    #expect(await health.coolingUntil(key, now: now.addingTimeInterval(601)) == nil)
    // One timeout is noted; two in a row start a cooldown; a success clears it.
    let other = MusicHealth.key("vkeys", .qq, .resolve)
    await health.record(other, error: .timeout, now: now)
    #expect(await health.coolingUntil(other, now: now) == nil)
    await health.record(other, error: .timeout, now: now)
    #expect(await health.coolingUntil(other, now: now) != nil)
    await health.record(other, error: nil, now: now)
    #expect(await health.coolingUntil(other, now: now) == nil)
    // Search failures say nothing about playback.
    await health.record(MusicHealth.key("qq", .qq, .search), error: .upstreamRisk, now: now)
    #expect(await health.coolingUntil(MusicHealth.key("vkeys", .qq, .resolve), now: now) == nil)
    let response = MusicHTTPResponse(status: 429, headers: ["retry-after": "120"], body: Data())
    #expect(response.retryAfter(now: now) == now.addingTimeInterval(120))
}

// MARK: - Search

private struct FakeCatalog: MusicCatalogSource {
    let platform: MusicPlatform
    let handler: @Sendable (String) async throws -> [MusicTrack]
    func search(_ query: String, page: Int) async throws -> [MusicTrack] { try await handler(query) }
}

@MainActor @Test func aLateAnswerNeverReplacesNewerResults() async throws {
    let qq = FakeCatalog(platform: .qq) { query in
        // The first query's answer arrives after the second query's.
        try? await Task.sleep(for: .milliseconds(query == "晴天" ? 400 : 10))
        return [qqTrack(query, ["周杰伦"], duration: 200, id: query)]
    }
    let netease = FakeCatalog(platform: .netease) { _ in throw MusicProviderError.rateLimited(until: nil) }
    let model = MusicSearchModel(catalogs: [qq, netease], health: MusicHealth(file: nil))
    model.search("晴天", immediately: true)
    try await Task.sleep(for: .milliseconds(50))
    model.search("稻香 周杰伦", immediately: true)
    try await Task.sleep(for: .milliseconds(500))
    try await settle(model)
    #expect(model.results.map(\.title) == ["稻香 周杰伦"])
    #expect(!model.busy)
    // One catalog failing is reported, but the search still has results.
    #expect(model.failures[.netease] != nil && !model.failed && !model.empty)
}

@MainActor @Test func searchFindsTheDirectHitAcrossCatalogs() async throws {
    let qq = FakeCatalog(platform: .qq) { _ in [qqTrack("江南", ["林俊杰"], duration: 267, id: "q", album: "第二天堂")] }
    let netease = FakeCatalog(platform: .netease) { _ in
        [neteaseTrack("江南", ["林俊杰"], duration: 267.9, id: "108914"), neteaseTrack("江南 (Live)", ["林俊杰"], duration: 268, id: "108779")]
    }
    let model = MusicSearchModel(catalogs: [qq, netease], health: MusicHealth(file: nil))
    model.search("江南 林俊杰")
    try await Task.sleep(for: .milliseconds(400))
    try await settle(model)
    #expect(model.results.count == 2)
    #expect(model.results.first?.ids == [.qq: "q", .netease: "108914"])
    #expect(model.directHit?.id == "qq:q")
    let empty = MusicSearchModel(catalogs: [FakeCatalog(platform: .qq) { _ in [] }], health: MusicHealth(file: nil))
    empty.search("zzzz", immediately: true)
    try await settle(empty)
    #expect(empty.empty && !empty.failed)
}

@Test func musicPlaysAgainAfterAnInterruptionOnlyWhenTheSystemPausedIt() {
    let start = Date(timeIntervalSince1970: 1_000)
    // Playing when the alarm rings: plays again when the system allows it and nothing else started it meanwhile.
    var playing = MusicInterruption()
    playing.began(playing: true, now: start)
    let answer1 = playing.ended(shouldResume: true, paused: true)
    #expect(answer1)
    let answer2 = playing.ended(shouldResume: true, paused: true)
    #expect(!answer2)
    // The player's own pause can arrive just before the notice.
    var late = MusicInterruption()
    late.systemPaused(now: start)
    late.began(playing: false, now: start.addingTimeInterval(0.2))
    let answer3 = late.ended(shouldResume: true, paused: true)
    #expect(answer3)
    // Paused by the viewer, stopped long before, not allowed by the system, or already playing: stays as it is.
    var viewer = MusicInterruption()
    viewer.systemPaused(now: start); viewer.viewerPaused()
    viewer.began(playing: false, now: start.addingTimeInterval(0.2))
    let answer4 = viewer.ended(shouldResume: true, paused: true)
    #expect(!answer4)
    var unplugged = MusicInterruption()
    unplugged.systemPaused(now: start)
    unplugged.began(playing: false, now: start.addingTimeInterval(600))
    let answer5 = unplugged.ended(shouldResume: true, paused: true)
    #expect(!answer5)
    var refused = MusicInterruption()
    refused.began(playing: true, now: start)
    let answer6 = refused.ended(shouldResume: false, paused: true)
    #expect(!answer6)
    var resumed = MusicInterruption()
    resumed.began(playing: true, now: start)
    let answer7 = resumed.ended(shouldResume: true, paused: false)
    #expect(!answer7)
    var pausedMeanwhile = MusicInterruption()
    pausedMeanwhile.began(playing: true, now: start)
    pausedMeanwhile.viewerPaused()
    let answer8 = pausedMeanwhile.ended(shouldResume: true, paused: true)
    #expect(!answer8)
}

/// Waits for a search to finish, up to 5 seconds: fixed sleeps were too short with the whole suite running.
@MainActor func settle(_ model: MusicSearchModel) async throws {
    try await Task.sleep(for: .milliseconds(20))
    for _ in 0..<250 where model.busy { try await Task.sleep(for: .milliseconds(20)) }
}

/// #979: with no subscription listing music channels, a song the LX Music sources can't play says what is missing,
/// not the last source's timeout.
@Test func noListedChannelsSayWhatIsMissing() async throws {
    let slow = FakeProvider(id: .lx, platforms: [.qq]) { _ in throw MusicProviderError.timeout }
    var unlisted = resolver([slow]); unlisted.channelsListed = false
    await #expect(throws: MusicProviderError.noChannels) {
        _ = try await unlisted.select(qqTrack("晴天", ["周杰伦"], duration: 269), preference: .high)
    }
    var nothing = resolver([]); nothing.channelsListed = false
    await #expect(throws: MusicProviderError.noChannels) {
        _ = try await nothing.select(qqTrack("晴天", ["周杰伦"], duration: 269), preference: .high)
    }
    // #1206: the queue tells "LX Music sources had nothing" from "no channel at all".
    #expect(unlisted.hasChannels && !nothing.hasChannels)
    // A listed channel that times out still says so.
    await #expect(throws: MusicProviderError.timeout) {
        _ = try await resolver([slow]).select(qqTrack("晴天", ["周杰伦"], duration: 269), preference: .high)
    }
    // An LX Music source that plays is enough on its own.
    let lx = FakeProvider(id: .lx, platforms: [.qq]) { _ in stream("/mp3/269") }
    var playing = resolver([lx]); playing.channelsListed = false
    let selection = try await playing.select(qqTrack("晴天", ["周杰伦"], duration: 269), preference: .high)
    #expect(selection.candidate.provider == .lx)
}

/// #1309: LX sources out of requests made a queue skip three songs and stop on "no music channels". The limit is the
/// reason, with when it ends, even when it was the other catalog's channel that ran out.
@Test func channelsOutOfRequestsSayWhenTheyAnswerAgain() async throws {
    let until = Date().addingTimeInterval(20)
    let track = qqTrack("倒强", ["五月天"], duration: 271.2, id: "qqmid")
    let limited = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in throw MusicProviderError.rateLimited(until: until) }
    var direct = resolver([limited]); direct.channelsListed = false
    await #expect(throws: MusicProviderError.rateLimited(until: until)) { try await direct.select(track, preference: .high) }

    let slow = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in throw MusicProviderError.timeout }
    let gd = FakeProvider(id: .gdstudio, platforms: [.netease]) { _ in throw MusicProviderError.rateLimited(until: until) }
    let netease = FakeCatalog(platform: .netease) { _ in [neteaseTrack("倒强", ["五月天"], duration: 271.0, id: "386175")] }
    var wider = MusicResolver(routes: .test, providers: [slow, gd], prober: MusicProber(transport: audioTransport(), inspector: nil),
                              health: MusicHealth(file: nil), companions: MusicCompanionFinder(catalogs: [netease]))
    wider.channelsListed = false
    await #expect(throws: MusicProviderError.rateLimited(until: until)) { try await wider.select(track, preference: .high) }
}

/// #1374: an LX source that keeps failing for a catalog is asked after the others until it cools down, and its first
/// answer puts it back in the listener's order.
@Test func failingLXSourcesAreAskedLast() async throws {
    let health = MusicHealth(file: nil)
    func source(_ name: String) -> LXSource { LXSource(info: LXSourceInfo(name: name), sources: ["tx": ["128k"]], origin: nil) }
    let first = source("first"), second = source("second"), third = source("third")
    let provider = try #require(LXMusicProvider(sources: [first, second, third], health: health))
    #expect(await provider.ordered(for: .qq).map(\.info.name) == ["first", "second", "third"])
    let key = LXMusicProvider.healthKey(first, .qq)
    await health.record(key, error: .timeout)
    #expect(await provider.ordered(for: .qq).map(\.info.name) == ["first", "second", "third"])
    await health.record(key, error: .timeout)
    #expect(await provider.ordered(for: .qq).map(\.info.name) == ["second", "third", "first"])
    // Only for that catalog, and shown on the source's page.
    #expect(await provider.ordered(for: .netease).map(\.info.name) == ["first", "second", "third"])
    #expect(await health.coolingUntil(prefix: LXMusicProvider.upstream(first) + "|") != nil)
    #expect(await health.coolingUntil(prefix: LXMusicProvider.upstream(second) + "|") == nil)
    await health.record(key, error: nil)
    #expect(await provider.ordered(for: .qq).map(\.info.name) == ["first", "second", "third"])
}

/// Starting a song asks the LX Music sources as one channel (a dead first script must not cost a wait per catalog).
/// After it answers, the channels page names the script that played and lists the others to switch to.
@Test func lxStartsAsOneChannelThenNamesTheScript() async throws {
    let track = neteaseTrack("倒带", ["五月天"], duration: 271, id: "n-lx-split")
    let played = ResolvedMusicStream(url: URL(string: "https://audio.test/mp3/271")!, upstream: "lx:墨澜聚合音源")
    let all = FakeProvider(id: .lx, platforms: [.netease]) { _ in played }
    let molan = FakeProvider(id: .lx(script: "墨澜聚合音源"), platforms: [.netease]) { _ in stream("/mp3/271") }
    let anni = FakeProvider(id: .lx(script: "安妮独家音源"), platforms: [.netease]) { _ in stream("/mp3/272") }
    let both = resolver([all, molan, anni])
    // Only the combined channel is asked at start-up; the scripts are listed, never asked.
    #expect(both.candidates(for: track).filter { $0.provider.lxScript != nil }.isEmpty)
    let scripts = both.scriptCandidates(for: track)
    #expect(scripts.map(\.provider) == [.lx(script: "墨澜聚合音源"), .lx(script: "安妮独家音源")])
    let selection = try await both.select(track, preference: .high)
    #expect(selection.candidate.provider == .lx(script: "墨澜聚合音源"))
    #expect(selection.attempts.count == 1)
    #expect(selection.untried.contains { $0.provider == .lx(script: "安妮独家音源") })
    // Switching to a script plays that script alone.
    let switched = try await both.refresh(scripts[1], track: track, preference: .high, cache: MusicStreamCache())
    #expect(switched.stream.url.path() == "/mp3/272")
}

@Test func downloadWaitsOutARateLimitThenFails() {
    let now = Date()
    // A rate limit waits as long as the channel said...
    #expect(MusicDownloadLibrary.rateLimitWait(MusicProviderError.rateLimited(until: now.addingTimeInterval(120)), retries: 0, now: now) == now.addingTimeInterval(120))
    // ...a minute when it did not say...
    #expect(MusicDownloadLibrary.rateLimitWait(MusicProviderError.rateLimited(until: nil), retries: 0, now: now) == now.addingTimeInterval(60))
    // ...only a few times per song, and never for another kind of error.
    #expect(MusicDownloadLibrary.rateLimitWait(MusicProviderError.rateLimited(until: nil), retries: MusicDownloadLibrary.limitRetriesAllowed, now: now) == nil)
    #expect(MusicDownloadLibrary.rateLimitWait(MusicProviderError.noResource, retries: 0, now: now) == nil)
}

@Test func cachingSharesTheChannelsEvenlyWithoutPriority() {
    let netease = MusicCandidate(platform: .netease, songID: "1", provider: MusicProviderID(rawValue: "netease"))
    let qq = MusicCandidate(platform: .qq, songID: "2", provider: MusicProviderID(rawValue: "qq"))
    let kuwo = MusicCandidate(platform: .kuwo, songID: "3", provider: MusicProviderID(rawValue: "kuwo"))
    let all = [netease, qq, kuwo]
    // One lane each: a channel already running a download is left to it, the others run in parallel.
    #expect(MusicDownloadLibrary.pickChannel(candidates: all, loads: [:], cooled: [:]) == netease)
    #expect(MusicDownloadLibrary.pickChannel(candidates: all, loads: ["netease": 1], cooled: [:]) == qq)
    #expect(MusicDownloadLibrary.pickChannel(candidates: all, loads: ["netease": 1, "qq": 1], cooled: [:]) == kuwo)
    // A rate-limited channel's songs go to the others until its pause ends; all pausing, nothing starts.
    let soon = Date().addingTimeInterval(60)
    #expect(MusicDownloadLibrary.pickChannel(candidates: all, loads: ["netease": 1], cooled: ["qq": soon]) == kuwo)
    #expect(MusicDownloadLibrary.pickChannel(candidates: all, loads: [:], cooled: ["netease": soon, "qq": soon, "kuwo": soon]) == nil)
}

@Test func aChannelPacesItsOwnRequests() async throws {
    // Two to six seconds between two requests to one service; the jitter's ends clamp.
    #expect(MusicHealth.pacingGap(0) == 2)
    #expect(MusicHealth.pacingGap(0.5) == 4)
    #expect(MusicHealth.pacingGap(1) == 6)
    #expect(MusicHealth.pacingGap(-1) == 2 && MusicHealth.pacingGap(2) == 6)
    // The second ask of the same service waits out the gap; a service without a budget never waits.
    let health = MusicHealth(file: nil)
    try await health.admit("gdstudio")
    let start = Date()
    try await health.admit("gdstudio")
    #expect(Date().timeIntervalSince(start) >= 2)
}

@Test func musicListingComesOnlyFromSubscriptions() throws {
    // Music is built into the app like video; only a subscription supplies a channel listing.
    CloudSources.current = nil
    #expect(CloudSources.music == nil)

    // A plain subscription without yingxiaMusic lists nothing.
    let plain = try Subscription.parse(Data(#"{"sites":[{"key":"p","name":"P","type":3,"api":"https://x/p.js"}]}"#.utf8), origin: URL(string: "https://plain.example/tvbox.json")!)
    CloudSources.current = plain
    #expect(CloudSources.music == nil)

    // A subscription with its own yingxiaMusic lists its channels.
    let withMusic = try Subscription.parse(Data(#"""
    {"yingxia":{"version":1},"sites":[{"key":"s","name":"S","type":3,"api":"https://x/s.js"}],
     "yingxiaMusic":{"api":"https://music.example/m.js","channels":[{"id":"sub","name":"Sub","platforms":["qq"]}]}}
    """#.utf8), origin: URL(string: "https://sub.example/tvbox.json")!)
    CloudSources.current = withMusic
    #expect(CloudSources.music?.api == "https://music.example/m.js")
    CloudSources.current = nil
}

@Test func bundledDujiaV8SeedsOnceRunsAndStaysRemoved() async throws {
    // The 独家音源 v8 script ships inside the app and really starts in the LX runtime.
    let script = try #require(LXSourceLibrary.bundledScript)
    #expect(LXSourceInfo(script: script).name == "独家音源")
    let library = LXSourceLibrary(folder: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory),
                                  defaults: UserDefaults(suiteName: "b40-" + UUID().uuidString)!)
    #expect(await library.ensureBundled())
    let seeded = try #require(library.sources.first)
    #expect(seeded.id == LXSourceLibrary.bundledID)
    #expect(seeded.enabled)
    #expect(!seeded.sources.isEmpty)  // the script ran and declared the catalogs it plays
    #expect(await library.ensureBundled() == false)

    // Turning it off or removing it is the listener's choice; no launch or update brings it back.
    library.setEnabled(seeded.id, false)
    #expect(await library.ensureBundled() == false)
    #expect(library.sources.first?.enabled == false)
    library.remove(seeded.id)
    #expect(library.sources.isEmpty)
    #expect(await library.ensureBundled() == false)
    #expect(library.sources.isEmpty)
}

@MainActor @Test func aChosenPlatformSearchesOnlyItsCatalog() async throws {
    actor Calls { private(set) var list: [String] = []; func add(_ name: String) { list.append(name) } }
    let calls = Calls()
    let qq = FakeCatalog(platform: .qq) { _ in await calls.add("qq"); return [qqTrack("晴天", ["周杰伦"], duration: 269, id: "q")] }
    let netease = FakeCatalog(platform: .netease) { _ in await calls.add("netease"); return [neteaseTrack("晴天", ["周杰伦"], duration: 269, id: "n")] }
    let model = MusicSearchModel(catalogs: [qq, netease], health: MusicHealth(file: nil))
    model.search("晴天", immediately: true)
    try await settle(model)
    #expect(await calls.list.sorted() == ["netease", "qq"])
    #expect(model.results.first?.ids == [.qq: "q", .netease: "n"])
    model.setPlatform(.qq)
    try await settle(model)
    #expect(model.results.map(\.id) == ["qq:q"])
    let asked = await calls.list
    #expect(asked.filter { $0 == "qq" }.count == 2 && asked.filter { $0 == "netease" }.count == 1)
    // Back to all platforms: the first search's cached answers return without asking again.
    model.setPlatform(nil)
    try await settle(model)
    #expect(await calls.list.count == 3)
    #expect(model.results.first?.ids == [.qq: "q", .netease: "n"])
}

@MainActor @Test func theChosenPlatformFailingFailsTheSearch() async throws {
    let qq = FakeCatalog(platform: .qq) { _ in throw MusicProviderError.rateLimited(until: nil) }
    let netease = FakeCatalog(platform: .netease) { _ in [neteaseTrack("晴天", ["周杰伦"], duration: 269, id: "n")] }
    let model = MusicSearchModel(catalogs: [qq, netease], health: MusicHealth(file: nil))
    model.setPlatform(.netease)
    model.search("晴天", immediately: true)
    try await settle(model)
    #expect(model.results.map(\.id) == ["netease:n"] && !model.failed && !model.empty)
    model.setPlatform(.qq)
    try await settle(model)
    #expect(model.failed && model.failures[.qq] == .rateLimited(until: nil) && model.results.isEmpty)
}

/// A source that answers "rate limited" never holds the song at 0:00: the next channel or script is asked at once,
/// without waiting out the limit, and the limited one is only asked again after the others.
@Test func aRateLimitedChannelFailsOverToTheNextAtOnce() async throws {
    let track = qqTrack("说好一辈子", ["张云雷"], duration: 287.0, id: "qqmid")
    let limited = FakeProvider(id: .vkeys, platforms: [.qq]) { _ in throw MusicProviderError.rateLimited(until: Date().addingTimeInterval(600)) }
    let hyw = FakeProvider(id: .hyw, platforms: [.qq]) { _ in stream("/mp3/287") }
    let health = MusicHealth(file: nil)
    let start = Date()
    let selection = try await MusicPacing.$foreground.withValue(true) {
        try await resolver([limited, hyw], health: health).select(track, preference: .high)
    }
    #expect(selection.candidate.provider == .hyw)
    #expect(Date().timeIntervalSince(start) < 2)
    // The next song asks the other channel first; the limited one waits for its cooldown.
    let again = try await resolver([limited, hyw], health: health).select(track, preference: .high)
    #expect(again.attempts.map(\.candidate.provider) == [.hyw])
}

@Test func aScriptWhoseAddressIsRateLimitedPassesTheSongToTheNextScript() async throws {
    let track = qqTrack("说好一辈子", ["张云雷"], duration: 287.0, id: "qqmid")
    let lx = SourcesProvider(sources: [("lx:limited", "/limited/1"), ("lx:full", "/mp3/287")])
    let start = Date()
    let selection = try await MusicPacing.$foreground.withValue(true) { try await resolver([lx]).select(track, preference: .high) }
    #expect(selection.stream.upstream == "lx:full")
    #expect(Date().timeIntervalSince(start) < 2)
}

@Test func neteasePlaylistHydrates1693InCatalogOrderWithoutTruncating() async throws {
    let ids = Array(1...1693)
    let transport = FakeTransport { request in
        let url = try #require(request.url)
        #expect(url.host == "music.163.com")
        func record(_ id: Int) -> [String: Any] { ["id": id, "name": "Track \(id)"] }
        let payload: [String: Any]
        if url.path.contains("playlist/detail") {
            payload = ["code": 200, "playlist": ["id": 42, "name": "Long list", "trackCount": ids.count,
                       "trackIds": ids.map { ["id": $0] }, "tracks": [record(20), record(1)]]]
        } else {
            let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ids" }?.value)
            let batch = try JSONDecoder().decode([Int].self, from: Data(query.utf8))
            #expect(batch.count <= 200)
            payload = ["code": 200, "songs": batch.reversed().map(record)]
        }
        return MusicHTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: payload))
    }
    let result = try await NeteaseMusicCatalog(transport: transport).fullPlaylist(id: "42")
    #expect(result.collection.trackCount == 1693)
    #expect(result.tracks.compactMap { $0.ids[.netease] } == ids.map { String($0) })
    #expect(transport.requests.count == 10)
}

@Test func neteasePlaylistRejectsAProviderTruncatedIDListWithoutGuessing() async throws {
    let transport = FakeTransport { _ in
        let json = #"{"code":200,"playlist":{"id":42,"name":"Missing","trackCount":1693,"trackIds":[{"id":1}],"tracks":[{"id":1,"name":"Track"}]}}"#
        return MusicHTTPResponse(status: 200, body: Data(json.utf8))
    }
    await #expect(throws: MusicProviderError.invalidResponse("NetEase playlist ID list incomplete")) {
        try await NeteaseMusicCatalog(transport: transport).fullPlaylist(id: "42")
    }
    #expect(transport.requests.count == 1)
}

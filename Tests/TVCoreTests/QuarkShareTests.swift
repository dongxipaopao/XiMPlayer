import Foundation
import Testing
@testable import TVCore

/// Quark/UC share playback gaps: a UC share whose container can't play as stored (or whose original is
/// refused) falls back to the drive's transcoded preview, an unsigned UC share still lists as a guest,
/// script sources get the UC cookie in their blank fields, and a generic source's share link is played
/// through `QuarkShare` instead of web detection.
@Suite(.serialized) struct QuarkShareTests {
    private func ucGuest() -> QuarkFiles { QuarkFiles(.uc, guest: true, session: UCShareStub.session, account: { "" }) }

    @Test func ucShareContainerThatCannotPlayAsStoredUsesTranscodedPreview() async throws {
        // A container neither AVPlayer nor Remux opens as stored (an MKV or RMVB would play as the original).
        UCShareStub.reset(fileName: "movie.3gp", downloadSucceeds: true)
        let url = try await QuarkShare.play("https://drive.uc.cn/s/abc123?pwd=ab12", drive: ucGuest())
        // No download of the original was even asked for, and no sign-in cookie went with any request.
        #expect(UCShareStub.calls == ["/1/clouddrive/share/sharepage/token",
                                      "/1/clouddrive/share/sharepage/detail",
                                      "/1/clouddrive/file/v2/play"])
        #expect(UCShareStub.cookies.allSatisfy { $0 == nil })
        // The preview request names the share it belongs to.
        #expect(UCShareStub.playBody["pwd_id"] as? String == "abc123")
        #expect(UCShareStub.playBody["fid"] as? String == "f1")
        #expect(UCShareStub.playBody["fid_token"] as? String == "tok1")
        #expect(UCShareStub.playBody["stoken"] as? String == "st1")
        // Marked as a transcoded copy, so the player says so; the original never is.
        #expect(CloudStreams.isDriveCopy(url))
        CloudStreams.stop(url)
        #expect(!CloudStreams.isDriveCopy(url))
    }

    @Test func ucShareOriginalRefusedFallsBackToTranscodedPreview() async throws {
        UCShareStub.reset(fileName: "movie.mp4", downloadSucceeds: false)
        let url = try await QuarkShare.play("https://fast.uc.cn/s/abc123", drive: ucGuest())
        #expect(UCShareStub.calls == ["/1/clouddrive/share/sharepage/token",
                                      "/1/clouddrive/share/sharepage/detail",
                                      "/1/clouddrive/file/download",
                                      "/1/clouddrive/file/v2/play"])
        #expect(CloudStreams.isDriveCopy(url))
        CloudStreams.stop(url)
    }

    @Test func ucShareOriginalPlaysAsOriginal() async throws {
        UCShareStub.reset(fileName: "movie.mp4", downloadSucceeds: true)
        let url = try await QuarkShare.play("https://drive.uc.cn/s/abc123", drive: ucGuest())
        #expect(UCShareStub.calls == ["/1/clouddrive/share/sharepage/token",
                                      "/1/clouddrive/share/sharepage/detail",
                                      "/1/clouddrive/file/download"])
        #expect(url.scheme == CloudStreams.scheme)
        #expect(!CloudStreams.isDriveCopy(url))
        CloudStreams.stop(url)
    }

    @Test func unsignedUCShareStillListsAsGuest() async throws {
        UCShareStub.reset(fileName: "第1集.mp4", downloadSucceeds: true)
        let share = try #require(QuarkShare.address("https://drive.uc.cn/s/abc123"))
        let videos = try await QuarkShare.videos(of: share, drive: ucGuest())
        #expect(videos.map(\.name) == ["第1集.mp4"])
        #expect(UCShareStub.cookies.allSatisfy { $0 == nil })
        // The drive chosen by default: guest when unsigned, the account (its cookie used automatically)
        // when signed in; a Quark share always lists as a guest.
        #expect(QuarkShare.listingDrive(for: share, signedIn: false).guest)
        #expect(!QuarkShare.listingDrive(for: share, signedIn: true).guest)
        #expect(QuarkShare.playDrive(for: share, signedIn: false).guest)
        #expect(!QuarkShare.playDrive(for: share, signedIn: true).guest)
        #expect(QuarkShare.listingDrive(for: share, signedIn: false).service == .uc)
        let quark = try #require(QuarkShare.address("https://pan.quark.cn/s/abc123"))
        #expect(QuarkShare.listingDrive(for: quark, signedIn: true).guest)
        #expect(!QuarkShare.playDrive(for: quark, signedIn: true).guest)
        #expect(QuarkShare.playDrive(for: quark, signedIn: false).guest)
        #expect(QuarkShare.playDrive(for: quark, signedIn: false).service == .quark)
        var accounts = CloudDriveAccounts()
        #expect(!QuarkShare.signedIn(uc: true, accounts: accounts))
        accounts.ucCookie = " __pus=uc "
        #expect(QuarkShare.signedIn(uc: true, accounts: accounts))
        #expect(!QuarkShare.signedIn(uc: false, accounts: accounts))
    }

    @Test func scriptSourcesGetDriveCookiesInBlankFieldsOnly() throws {
        var accounts = CloudDriveAccounts()
        accounts.quarkCookie = "__pus=quark"
        accounts.ucCookie = "__pus=uc"
        let ext = #"{"quark_cookie":"","quarkCookie":"mine","uc_cookie":"  ","ucCookie":"","other":""}"#
        let filled = ScriptRuntime.withDriveSignIn(ext, accounts: accounts)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(filled.utf8))
        #expect(fields == ["quark_cookie": "__pus=quark", "quarkCookie": "mine",
                           "uc_cookie": "__pus=uc", "ucCookie": "__pus=uc", "other": ""])
        // No sign-in saved: the ext is handed over as the source wrote it.
        #expect(ScriptRuntime.withDriveSignIn(ext, accounts: CloudDriveAccounts()) == ext)
        // Only one drive signed in: only its fields fill.
        var ucOnly = CloudDriveAccounts(); ucOnly.ucCookie = "__pus=uc"
        let ucFields = try JSONDecoder().decode([String: String].self,
                                                from: Data(ScriptRuntime.withDriveSignIn(ext, accounts: ucOnly).utf8))
        #expect(ucFields["quark_cookie"] == "" && ucFields["uc_cookie"] == "__pus=uc")
        // Not a JSON object, or no cookie field named: unchanged.
        #expect(ScriptRuntime.withDriveSignIn("rule.js", accounts: accounts) == "rule.js")
        #expect(ScriptRuntime.withDriveSignIn(#"{"token":""}"#, accounts: accounts) == #"{"token":""}"#)
    }

    @Test func genericSourceShareLinksPlayThroughQuarkShare() async throws {
        #expect(CatalogClient.shareAddress(" https://pan.quark.cn/s/abc123?pwd=x ") == "https://pan.quark.cn/s/abc123?pwd=x")
        #expect(CatalogClient.shareAddress("https://drive.uc.cn/s/abc123") != nil)
        #expect(CatalogClient.shareAddress("https://fast.uc.cn/s/abc123") != nil)
        #expect(CatalogClient.shareAddress("https://uc.cn.evil.example/s/abc123") == nil)
        #expect(CatalogClient.shareAddress("https://example.com/watch/1") == nil)

        let base = URL(string: "https://example.com/config.json")!
        let sub = try Subscription.parse(Data(#"{"sites":[{"key":"a","type":4,"api":"/never-asked"}]}"#.utf8), origin: base)
        var client = CatalogClient(site: sub.sites[0], origin: base)
        // The episode's own address is a share: the source is not asked, the plan carries the share.
        let episode = Episode(id: "1", name: "第1集", address: "https://drive.uc.cn/s/abc123?pwd=ab12", flag: "UC")
        let plan = try await client.preparePlayback(episode)
        #expect(plan.choices.map(\.address) == [episode.address])
        #expect(!plan.requiresWebDetection)
        // Resolving plays it through QuarkShare (the seam here), never web detection.
        let played = SharePlayBox()
        client.sharePlayer = { share in played.record(share); return URL(string: "https://cdn.example.com/movie.mp4")! }
        let channel = try await client.resolvePlayback(plan, choice: plan.choices[0])
        #expect(played.shares == [episode.address])
        #expect(channel.url.absoluteString == "https://cdn.example.com/movie.mp4" && channel.group == "UC")
        // A share the source hands back as its play result is intercepted the same way.
        let handedBack = PlaybackPlan(choices: [PlaybackChoice(id: 0, name: "第1集", address: "https://pan.quark.cn/s/xyz789")],
                                      headers: [:], group: "夸克", requiresWebDetection: true)
        _ = try await client.resolvePlayback(handedBack, choice: handedBack.choices[0])
        #expect(played.shares.last == "https://pan.quark.cn/s/xyz789")
        // Needing a sign-in says which drive, instead of a bare failure.
        client.sharePlayer = { _ in throw CloudFilesError.signInRequired("UC") }
        do {
            _ = try await client.resolvePlayback(plan, choice: plan.choices[0])
            Issue.record("Expected the UC sign-in message")
        } catch { #expect(error.localizedDescription.contains("UC")) }
    }

    @Test func telegramShareLinesAreNotInterceptedByCatalog() async throws {
        let base = URL(string: "https://example.com/config.json")!
        let sub = try Subscription.parse(
            Data(#"{"sites":[{"key":"builtin.telegram.chan","type":3,"api":"csp_Telegram"}]}"#.utf8), origin: base)
        var client = CatalogClient(site: sub.sites[0], origin: base)
        let played = SharePlayBox()
        client.sharePlayer = { share in played.record(share); return URL(string: "https://cdn.example.com/movie.mp4")! }
        // Telegram resolves its own share lines before they reach resolvePlayback; a share address that
        // somehow does is left to the ordinary path, not taken over.
        let plan = PlaybackPlan(choices: [PlaybackChoice(id: 0, name: "第1集", address: "https://pan.quark.cn/s/abc123")],
                                headers: [:], group: "夸克", requiresWebDetection: false)
        let channel = try await client.resolvePlayback(plan, choice: plan.choices[0])
        #expect(played.shares.isEmpty)
        #expect(channel.url.absoluteString == "https://pan.quark.cn/s/abc123")
    }

    @Test func ucShareListsSongTracks() async throws {
        // A music album share: its FLAC tracks list as episodes, as videos do.
        UCShareStub.reset(fileName: "01. Vertigo.flac", downloadSucceeds: true)
        let share = try #require(QuarkShare.address("https://drive.uc.cn/s/abc123"))
        let tracks = try await QuarkShare.videos(of: share, drive: ucGuest())
        #expect(tracks.map(\.name) == ["01. Vertigo.flac"])
    }

    @Test func zipShareAddressNamesThePackedEntry() {
        let share = QuarkShare.address("https://pan.quark.cn/s/942b8f2fbaf7?fid=zipfid&zip=179")
        #expect(share?.fid == "zipfid")
        #expect(share?.zip == 179)
        let plain = QuarkShare.address("https://pan.quark.cn/s/942b8f2fbaf7")
        #expect(plain?.zip == nil)
        #expect(QuarkShare.fileAddress(plain!, fid: "zipfid", zip: 3)
            == "https://pan.quark.cn/s/942b8f2fbaf7?fid=zipfid&zip=3")
    }

    @Test func zipCentralDirectoryListsPackedEpisodes() {
        // A season pack's tail: two central-directory records and the end record,
        // as 持械入宋第十二季's `12.zip` answers (folder entry, mp4s, __MACOSX).
        func record(name: String, method: Int, compressed: Int, size: Int, local: Int) -> Data {
            var data = Data([0x50, 0x4B, 0x01, 0x02])
            data += Data(count: 6)
            data += Data([UInt8(method & 0xFF), UInt8(method >> 8)])
            data += Data(count: 8)
            for value in [compressed, size] {
                data += Data([UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF),
                              UInt8(value >> 16 & 0xFF), UInt8(value >> 24 & 0xFF)])
            }
            let nameBytes = Data(name.utf8)
            data += Data([UInt8(nameBytes.count & 0xFF), UInt8(nameBytes.count >> 8)])
            data += Data(count: 4)
            data += Data(count: 8)
            data += Data([UInt8(local & 0xFF), UInt8(local >> 8 & 0xFF),
                          UInt8(local >> 16 & 0xFF), UInt8(local >> 24 & 0xFF)])
            data += nameBytes
            return data
        }
        let directory = record(name: "12/", method: 0, compressed: 0, size: 0, local: 0)
            + record(name: "12/第1集.mp4", method: 8, compressed: 900, size: 1000, local: 65)
            + record(name: "__MACOSX/12/._第1集.mp4", method: 8, compressed: 159, size: 261, local: 1000)
        var end = Data([0x50, 0x4B, 0x05, 0x06])
        end += Data(count: 6)
        end += Data([3, 0])
        for value in [directory.count, 5000] {
            end += Data([UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF),
                         UInt8(value >> 16 & 0xFF), UInt8(value >> 24 & 0xFF)])
        }
        end += Data(count: 2)
        let tail = directory + end
        let base: Int64 = 5000
        let found = ZipShare.centralDirectory(in: tail, base: base)
        #expect(found?.offset == 5000)
        #expect(found?.count == 3)
        let entries = ZipShare.parse(tail, base: base, offset: 5000, count: 3)
        #expect(entries.map(\.name) == ["第1集.mp4", "._第1集.mp4"])
        #expect(entries.first?.index == 1)
        #expect(entries.first?.method == 8)
        #expect(entries.first?.size == 1000)
        #expect(entries.first?.localOffset == 65)
    }
}

/// What the share-player seam was asked to play.
private final class SharePlayBox: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var shares: [String] { lock.withLock { recorded } }
    func record(_ share: String) { lock.withLock { recorded.append(share) } }
}

/// A UC share at pc-api.uc.cn holding one video; its original download succeeds or is refused.
private final class UCShareStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var log: [String] = []
    nonisolated(unsafe) private static var cookieLog: [String?] = []
    nonisolated(unsafe) private static var lastPlayBody: [String: Any] = [:]
    nonisolated(unsafe) private static var fileName = "movie.mp4"
    nonisolated(unsafe) private static var downloadSucceeds = true
    static var calls: [String] { lock.withLock { log } }
    static var cookies: [String?] { lock.withLock { cookieLog } }
    static var playBody: [String: Any] { lock.withLock { lastPlayBody } }
    static func reset(fileName: String, downloadSucceeds: Bool) {
        lock.withLock { log = []; cookieLog = []; lastPlayBody = [:]; Self.fileName = fileName; Self.downloadSucceeds = downloadSucceeds }
    }
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCShareStub.self]
        return URLSession(configuration: configuration)
    }()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "pc-api.uc.cn" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let client else { return }
        let (name, succeeds) = Self.lock.withLock { () -> (String, Bool) in
            Self.log.append(url.path)
            Self.cookieLog.append(request.value(forHTTPHeaderField: "Cookie"))
            if url.path == "/1/clouddrive/file/v2/play" { Self.lastPlayBody = Self.body(request) }
            return (Self.fileName, Self.downloadSucceeds)
        }
        let answer: [String: Any]
        switch url.path {
        case "/1/clouddrive/share/sharepage/token":
            answer = ["status": 200, "code": 0, "data": ["stoken": "st1"]]
        case "/1/clouddrive/share/sharepage/detail":
            answer = ["status": 200, "code": 0, "metadata": ["_total": 1], "data": ["list": [
                ["fid": "f1", "share_fid_token": "tok1", "file_name": name, "dir": false, "size": 1000],
            ]]]
        case "/1/clouddrive/file/download" where succeeds:
            answer = ["status": 200, "code": 0, "data": [["download_url": "https://cdn.uc.test/movie.mp4", "size": 1000]]]
        case "/1/clouddrive/file/download":
            answer = ["status": 400, "code": 23018, "message": "download file size limit"]
        case "/1/clouddrive/file/v2/play":
            answer = ["status": 200, "code": 0, "data": ["video_list": [
                ["resolution": "normal", "accessable": true, "video_info": ["url": "https://video-play.uc.test/a.mp4", "size": 1000]],
            ]]]
        default:
            answer = ["status": 404, "code": 404, "message": "not found"]
        }
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                             headerFields: ["Content-Type": "application/json"])!,
                           cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer))
        client.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    /// A POST's JSON body, which URLSession hands a protocol as a stream.
    private static func body(_ request: URLRequest) -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(buffer, count: count) }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

import CryptoKit
import Foundation

/// Baidu Netdisk through the web API its own pages use (`pan.baidu.com/api/…`), signed in with the cookies (BDUSS,
/// STOKEN) saved under Cloud Drive Accounts, the same sign-in plugins get. Files and folders are known by their
/// path, as the drive itself names them. Videos play as the drive's own HLS copy (`/api/streaming`): Baidu slows
/// down downloads of the original for accounts without a membership, but streams its copy at full speed, in the
/// best quality the account may play. Everything else, and a video with no copy, plays from the original file.
actor BaiduFiles {
    static let shared = BaiduFiles()
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
    /// The User-Agent Baidu's download links are handed to (its own clients'; as AList/OpenList send).
    static let downloadAgent = "pan.baidu.com"
    /// The hosts a download may carry the account's cookies to (its CDN hosts answer the signed address on their
    /// own): anywhere else, or anywhere on plain HTTP, the Cookie header is dropped at the redirect (T578).
    static let downloadHosts = ["baidu.com", "baidupcs.com", "bcebos.com"]
    static let api = "https://pan.baidu.com/api"
    /// The web app's id, which every web API call names.
    static let appID = "250528"
    /// Files per listing request; the web page asks for 100 at a time, the API serves up to 1,000.
    static let pageSize = 1000
    /// The qualities of the drive's HLS copy, best first; an account gets those its membership allows.
    static let qualities = ["M3U8_AUTO_1080", "M3U8_AUTO_720", "M3U8_AUTO_480"]
    /// The longest an account without a membership is asked to wait before the copy plays (`adTime`).
    static let longestWait = 30

    private let session: URLSession
    /// The session share links use: it hands every redirect back so `send` can follow it with the jar updated.
    private let shareSession: URLSession
    private let account: @Sendable () -> String
    private let wait: @Sendable (Int) async throws -> Void
    /// The saved cookie the jar was built from; signing in again starts a new jar.
    private var signedIn = ""
    private var jar = CookieJar()

    init(session: URLSession? = nil, account: (@Sendable () -> String)? = nil,
         wait: (@Sendable (Int) async throws -> Void)? = nil) {
        self.shareSession = session ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForRequest = 20
            return URLSession(configuration: configuration, delegate: BaiduNoRedirect(), delegateQueue: nil)
        }()
        self.session = session ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForRequest = 20
            return URLSession(configuration: configuration)
        }()
        self.account = account ?? { ((try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()).baiduCookie ?? "" }
        self.wait = wait ?? { try await Task.sleep(for: .seconds($0)) }
    }

    private var name: String { L10n.text("Baidu Netdisk") }

    func list(_ folder: String) async throws -> [CloudFile] {
        var files: [CloudFile] = []
        for page in 1...50 {
            let answer = try await json("/list", [("dir", folder), ("order", "name"), ("desc", "0"), ("showempty", "0"),
                                                  ("page", "\(page)"), ("num", "\(Self.pageSize)")])
            let items = answer["list"] as? [[String: Any]] ?? []
            files += items.compactMap(Self.file)
            if items.count < Self.pageSize { break }
        }
        return files
    }

    /// Deletes the file or folder at `path` (to Baidu's recycle bin).
    func delete(_ path: String) async throws {
        let tokenAnswer = try await json("/gettemplatevariable", [("fields", "[\"bdstoken\"]")])
        let token = ((tokenAnswer["result"] as? [String: Any])?["bdstoken"] as? String) ?? ""
        let list = String(decoding: try JSONSerialization.data(withJSONObject: [path], options: [.withoutEscapingSlashes]), as: UTF8.self)
        var components = URLComponents(string: "https://pan.baidu.com/api/filemanager")!
        components.queryItems = [("opera", "delete"), ("async", "2"), ("onnest", "fail"), ("channel", "chunlei"),
                                 ("web", "1"), ("app_id", Self.appID), ("bdstoken", token)].map { URLQueryItem(name: $0.0, value: $0.1) }
        let saved = account().trimmingCharacters(in: .whitespacesAndNewlines)
        guard saved.contains("BDUSS") else { throw CloudFilesError.signInRequired(name) }
        if saved != signedIn { signedIn = saved; jar = CookieJar(saved) }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = Data(("filelist=" + (list.addingPercentEncoding(withAllowedCharacters: allowed) ?? list)).utf8)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse { jar.update(http) }
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = Self.number(answer["errno"]) ?? -1
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 0, (200..<300).contains(status) { return }
        if Self.signedOut(code) { throw CloudFilesError.signInRequired(name) }
        throw Self.failure(code, message: answer["errmsg"] as? String ?? answer["show_msg"] as? String, drive: name, status: status)
    }

    /// Files and folders anywhere in the drive whose names hold `keywords`. Baidu says only whether more follow.
    func search(_ keywords: String, page: Int, size: Int) async throws -> (files: [CloudFile], total: Int) {
        let answer = try await json("/search", [("key", keywords), ("dir", "/"), ("recursion", "1"), ("page", "\(page)"), ("num", "\(size)")])
        let files = (answer["list"] as? [[String: Any]] ?? []).compactMap(Self.file)
        let more = Self.number(answer["has_more"]) == 1
        return (files, (page - 1) * size + files.count + (more ? 1 : 0))
    }

    /// A listing row: `server_filename`, `path`, `isdir`, `size` and `server_mtime` (seconds).
    static func file(_ item: [String: Any]) -> CloudFile? {
        guard let path = item["path"] as? String, !path.isEmpty else { return nil }
        let name = (item["server_filename"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (path as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        let modified = (number(item["server_mtime"]) ?? number(item["local_mtime"])).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        let folder = number(item["isdir"]) == 1
        return CloudFile(id: path, name: name, isFolder: folder, size: folder ? 0 : number(item["size"]) ?? 0, modified: modified)
    }

    /// A video plays as the drive's HLS copy when it has one; otherwise, and for songs, the original file.
    func stream(_ path: String, name: String) async throws -> URL {
        if CloudFile.kind(of: name) == .video {
            do {
                let copy = try await playlist(path)
                return CloudStreams.registerPlaylist(copy, headers: headers)
            } catch let error as CloudFilesError {
                throw error
            } catch {
                Diagnostics.shared.record(.info, "files", "baidu no HLS copy, trying the original: \(error.localizedDescription)")
                guard CloudFile.playsOriginal(name) else { throw error }
            }
        }
        guard CloudFile.playsOriginal(name) else { throw CloudFilesError.unsupportedFormat((name as NSString).pathExtension) }
        let source = try await original(path, name: name)
        return CloudStreams.register(source) { [self] in try? await original(path, name: name) }
    }

    /// The address of the best HLS copy of the video at `path` this account may play. Baidu answers a playlist
    /// when it's ready; an account without a membership is first asked to wait (errno 133, `adTime` seconds) and
    /// then asks again with the `adToken` it was given, as Baidu's own player does.
    func playlist(_ path: String) async throws -> URL {
        var token: String?
        var last: Error = TVError.unsupported(L10n.text("%@ hasn't prepared a version of this video that Apple devices can play.", name))
        for quality in Self.qualities {
            for _ in 0..<2 {
                var query = [("path", path), ("type", quality)]
                if let token { query.append(("adToken", token)) }
                let url = address("/streaming", query)
                let (data, status) = try await fetch(url)
                if Self.isPlaylist(data) {
                    Diagnostics.shared.record(.info, "files", "baidu HLS copy \(quality)")
                    return url
                }
                let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                let code = Self.number(answer["errno"]) ?? -1
                Diagnostics.shared.record(.info, "files", "baidu streaming \(quality) status=\(status) errno=\(code)")
                if Self.signedOut(code) { throw CloudFilesError.signInRequired(name) }
                // Asked to wait first; asked once per quality, so a token that never works doesn't loop.
                if code == 133, let offered = answer["adToken"] as? String, !offered.isEmpty, token != offered {
                    token = offered
                    try await wait(min(max(Int(Self.number(answer["adTime"]) ?? 0), 0), Self.longestWait))
                    continue
                }
                last = Self.failure(code, message: answer["errmsg"] as? String ?? answer["show_msg"] as? String, drive: name, status: status)
                break
            }
        }
        throw last
    }

    /// The original file's download link, which Baidu hands to its own clients' User-Agent.
    func original(_ path: String, name: String) async throws -> CloudStreams.Source {
        let target = String(decoding: try JSONSerialization.data(withJSONObject: [path], options: [.withoutEscapingSlashes]), as: UTF8.self)
        let answer = try await json("/filemetas", [("target", target), ("dlink", "1"), ("origin", "dlna")], web: "5")
        guard let item = (answer["info"] as? [[String: Any]])?.first, let address = item["dlink"] as? String,
              let url = URL(string: address), let size = Self.number(item["size"]), size > 0 else {
            throw TVError.unsupported(L10n.text("%@ didn't return a link for this file. Try again.", self.name))
        }
        return CloudStreams.Source(url: url, headers: ["Cookie": jar.header, "User-Agent": Self.downloadAgent], length: Int(size), name: name,
                                   cookieHosts: Self.downloadHosts)
    }

    static func isPlaylist(_ data: Data) -> Bool {
        String(decoding: data.prefix(64), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U")
    }

    /// -6 is "not signed in"; 9019 "need verify" and 31045 "access token invalid" mean the login stopped working.
    static func signedOut(_ code: Int64) -> Bool { code == -6 || code == 9019 || code == 31045 }

    static func failure(_ code: Int64, message: String?, drive: String, status: Int) -> Error {
        switch code {
        // The file is gone, or isn't a video Baidu can make a copy of.
        case -9, 31066: TVError.unsupported(L10n.text("%@ says: %@", drive, L10n.text("This file no longer exists.")))
        // A copy is still being made.
        case 31341, 31346: TVError.unsupported(L10n.text("%@ hasn't prepared a version of this video that Apple devices can play.", drive))
        default:
            if let message, !message.isEmpty { TVError.unsupported(L10n.text("%@ says: %@", drive, message)) }
            else if (200..<300).contains(status) { TVError.unsupported(L10n.text("%@ hasn't prepared a version of this video that Apple devices can play.", drive)) }
            else { TVError.http(status) }
        }
    }

    /// The API and its CDN want the account's cookies, a browser's User-Agent and the drive's page as referrer.
    private var headers: [String: String] { ["Cookie": jar.header, "User-Agent": Self.userAgent, "Referer": "https://pan.baidu.com/disk/home"] }

    /// `path` of the web API with `query` and the parameters every call of the web app carries.
    private func address(_ path: String, _ query: [(String, String)], web: String = "1") -> URL {
        let all = query + [("app_id", Self.appID), ("channel", "chunlei"), ("clienttype", "0"), ("web", web)]
        // Paths may hold `+`, `&` and `=`, which a query keeps only percent-encoded.
        let kept = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/"))
        let encoded = all.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: kept) ?? $0.1)" }.joined(separator: "&")
        return URL(string: Self.api + path + "?" + encoded)!
    }

    private func fetch(_ url: URL) async throws -> (Data, Int) {
        let saved = account().trimmingCharacters(in: .whitespacesAndNewlines)
        guard saved.contains("BDUSS") else { throw CloudFilesError.signInRequired(name) }
        if saved != signedIn { signedIn = saved; jar = CookieJar(saved) }
        var request = URLRequest(url: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse { jar.update(http) }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func json(_ path: String, _ query: [(String, String)], web: String = "1") async throws -> [String: Any] {
        let (data, status) = try await fetch(address(path, query, web: web))
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = Self.number(answer["errno"]) ?? -1
        if code == 0, (200..<300).contains(status) { return answer }
        let message = answer["errmsg"] as? String ?? answer["show_msg"] as? String
        Diagnostics.shared.record(.warning, "files", "baidu \(path) status=\(status) errno=\(code) \(message ?? "")")
        if status == 401 || (status == 403 && code == -1) || Self.signedOut(code) { throw CloudFilesError.signInRequired(name) }
        throw Self.failure(code, message: message, drive: name, status: status)
    }

    /// Baidu sends numbers as JSON numbers or as text.
    static func number(_ value: Any?) -> Int64? {
        if let value = value as? NSNumber { return value.int64Value }
        return (value as? String).flatMap { Int64($0) }
    }
}


extension BaiduFiles {
    struct SharedVideo {
        let fsID: String
        let name: String
        var path = ""
        var size: Int64 = 0
        /// The folder the file sits in, as the share names it: a multi-title collection
        /// (短剧合集) keeps one folder per title, each holding its own 第1集…第N集.
        var folder: String {
            let parent = (path as NSString).deletingLastPathComponent
            return (parent as NSString).lastPathComponent
        }
        /// The entry inside this file when it is a `.zip` archive holding the episodes.
        var zipEntry: Int?
        var archive: Bool { name.lowercased().hasSuffix(".zip") }
    }

    /// Opens a share link and plays its first video from the share itself, with nothing saved to the signed-in
    /// account's drive: the share page's own player asks `/share/streaming` for an HLS playlist, signed with the
    /// `sign` and `timestamp` the verified page carries. The account's cookies ride along as the page's own do.
    /// Every video in a share, three folder levels deep, episode order. Lists as a guest when the
    /// viewer has no Baidu sign-in, so a Telegram post's Baidu line shows its episodes either way.
    func shareVideos(from link: BaiduShareLink) async throws -> [SharedVideo] {
        let opened = try await openShare(link)
        let listed = try await shareVideos(root: opened.html, shareID: opened.sid, shareUK: opened.uk, sekey: opened.sekey)
        // Episodes packed in a `.zip` instead of loose videos: list the archive's
        // directory through its signed download link, as a Quark share does.
        guard listed.allSatisfy({ $0.archive }), let archive = listed.first,
              let source = try? await shareDirectSource(archive, link: link, shareID: opened.sid,
                                                        shareUK: opened.uk, sekey: opened.sekey),
              let entries = try? await ZipShare.entries(url: source.url, headers: source.headers, size: archive.size)
        else { return listed }
        let videos = entries.filter { (CloudFile.kind(of: $0.name) == .video || CloudFile.isAudioTrack($0.name)) && !$0.name.hasPrefix("__MACOSX/")
            && !($0.name as NSString).lastPathComponent.hasPrefix("._") }
        guard !videos.isEmpty else { return listed }
        return videos.map { entry in
            SharedVideo(fsID: archive.fsID, name: entry.name, path: archive.path, size: entry.size, zipEntry: entry.index)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The share page verified and its ids read: the extraction code is posted when the first load
    /// is the code page, then the page is loaded again for its embedded file list.
    private func openShare(_ link: BaiduShareLink) async throws -> (html: String, sid: String, uk: String, sekey: String) {
        // BDCLND belongs to one share: a saved cookie's, or the last share's, value
        // must not ride into this share (the reference script strips it and takes the
        // fresh randsk from verify). With it gone the first load is the code page,
        // verify runs, and this share's own BDCLND is set for the reload.
        jar.remove("BDCLND")
        let page = try await loadSharePage(link)
        var html = page.html
        var sekey = ""
        if !Self.hasFileList(html) {
            let randsk = try await verify(link, surl: page.surl)
            sekey = randsk.removingPercentEncoding ?? randsk
            html = try await loadSharePage(link).html
        } else if let saved = jar["BDCLND"] {
            sekey = saved.removingPercentEncoding ?? saved
        }
        guard let sid = Self.shareValue("shareid", in: page.html) ?? Self.shareValue("shareid", in: html),
              let uk = Self.shareValue("share_uk", in: page.html) ?? Self.shareValue("share_uk", in: html) else {
            throw TVError.unsupported(L10n.text("Baidu Netdisk didn't return the share's file list. The link may have expired."))
        }
        return (html, sid, uk, sekey)
    }

    func shareStream(from link: BaiduShareLink) async throws -> URL {
        let opened = try await openShare(link)
        let html = opened.html, sid = opened.sid, uk = opened.uk, sekey = opened.sekey
        let videos = try await shareVideos(root: html, shareID: sid, shareUK: uk, sekey: sekey)
        // An episode address names its file (`fid=`); a bare share link plays the first video.
        let wanted = link.fid.flatMap { fid in videos.first { $0.fsID == fid } }
        guard let video = wanted ?? videos.first(where: { !$0.path.isEmpty }) else {
            Diagnostics.shared.record(.warning, "files", "baidu share: no playable video found in the share (listed \(videos.count))")
            throw TVError.unsupported(L10n.text("This Baidu share has no video Yingxia can play."))
        }
        if video.archive {
            let source = try await shareDirectSource(video, link: link, shareID: sid, shareUK: uk, sekey: sekey)
            let entries = try await ZipShare.entries(url: source.url, headers: source.headers, size: video.size)
            let packed = entries.filter { (CloudFile.kind(of: $0.name) == .video || CloudFile.isAudioTrack($0.name)) && !$0.name.hasPrefix("__MACOSX/")
                && !($0.name as NSString).lastPathComponent.hasPrefix("._") }
            guard let entry = link.zip.flatMap({ index in entries.first { $0.index == index } }) ?? packed.first else {
                throw TVError.unsupported(L10n.text("This share's archive holds no video to play."))
            }
            return try await ZipShare.extract(entry, url: source.url, headers: source.headers,
                                              cacheKey: "\(link.code)-\(video.fsID)-\(entry.index)")
        }
        // The Android client's signed share listing answers the original file's own address with nothing saved to
        // the drive: how the pan sources (wogg/mogg) play a Baidu share. The page's sign/timestamp streaming stays
        // as the fallback for when the client API refuses (T566).
        let sekeyFinal = sekey
        do {
            let source = try await shareDirectSource(video, link: link, shareID: sid, shareUK: uk, sekey: sekeyFinal)
            Diagnostics.shared.record(.info, "files", "baidu share: direct link ok, playing the original without saving")
            return CloudStreams.register(source) { [self] in
                try? await shareDirectSource(video, link: link, shareID: sid, shareUK: uk, sekey: sekeyFinal)
            }
        } catch CloudFilesError.signInRequired(let name) { throw CloudFilesError.signInRequired(name) }
        catch {
            Diagnostics.shared.record(.info, "files", "baidu share: direct link failed (\(error.localizedDescription)), trying the share page's streaming")
        }
        // A song plays only as the file itself (the direct link above); the share page's
        // streaming below is a video transcode and must never answer for it.
        if CloudFile.isAudioTrack(video.name) {
            throw TVError.unsupported(L10n.text("Baidu Netdisk didn't let this share play without saving it. Try again later."))
        }
        guard let sign = Self.shareValue("sign", in: html), let stamp = Self.shareValue("timestamp", in: html) else {
            Diagnostics.shared.record(.warning, "files", "baidu share: the share page carries no sign/timestamp (page \(html.count) chars, file list \(Self.hasFileList(html)), videos \(videos.count)), so it can't play without saving")
            throw TVError.unsupported(L10n.text("Baidu Netdisk didn't let this share play without saving it. Try again later."))
        }
        let referer = "https://pan.baidu.com/s/" + link.code
        var last: Error = TVError.unsupported(L10n.text("Baidu Netdisk didn't let this share play without saving it. Try again later."))
        for quality in Self.qualities {
            let query: [(String, String)] = [("channel", "chunlei"), ("uk", uk), ("fid", video.fsID), ("sign", sign), ("timestamp", stamp),
                                             ("shareid", sid), ("type", quality), ("vip", "0"), ("path", video.path),
                                             ("app_id", Self.appID), ("clienttype", "0"), ("web", "1")]
            guard let url = URL(string: "https://pan.baidu.com/share/streaming?" + Self.query(query)) else { throw TVError.invalidURL }
            let (data, response) = try await send(url, referer: referer)
            if Self.isPlaylist(data) {
                Diagnostics.shared.record(.info, "files", "baidu share streams \(quality)")
                var playHeaders = headers
                playHeaders["Referer"] = referer
                playHeaders["Cookie"] = jar.header
                return CloudStreams.registerPlaylist(url, headers: playHeaders)
            }
            let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let code = Self.number(answer["errno"]) ?? -1
            Diagnostics.shared.record(.info, "files", "baidu share streaming \(quality) status=\(response.statusCode) errno=\(code)")
            if Self.signedOut(code) { throw CloudFilesError.signInRequired(name) }
            if code == 105 || code == 118 {
                throw TVError.unsupported(L10n.text("Baidu Netdisk asks for a verification code for this share. Open the link in a browser first, then try again."))
            }
            last = Self.failure(code, message: answer["errmsg"] as? String ?? answer["show_msg"] as? String, drive: name, status: response.statusCode)
        }
        throw last
    }

    /// Opens a `pan.baidu.com/s/…` share link and saves its first playable video into the signed-in
    /// account's drive, returning the path of the saved copy (ready for `stream`/`original`). A share is
    /// a folder of someone else's files, so it has to be saved before this account's APIs can stream it.
    /// Already-saved copies are reused, so opening the same line twice never makes duplicates (#2811).
    func saveFirstVideo(from link: BaiduShareLink) async throws -> (path: String, name: String) {
        jar.remove("BDCLND") // one share's permission cookie never rides into another
        // A fresh page seeds BAIDUID/csrfToken; its redirect reveals the `surl` verify needs.
        let page = try await loadSharePage(link)
        var shareID = Self.shareValue("shareid", in: page.html)
        var shareUK = Self.shareValue("share_uk", in: page.html)
        var html = page.html

        // The first load is the extraction-code page: it has the ids but no file list, and the
        // permission cookies are missing. Verify the code, then load the page again to list files.
        var sekey = ""
        if !Self.hasFileList(html) {
            let randsk = try await verify(link, surl: page.surl)
            sekey = randsk.removingPercentEncoding ?? randsk
            html = try await loadSharePage(link).html
        } else if let saved = jar["BDCLND"] {
            sekey = saved.removingPercentEncoding ?? saved
        }
        if shareID == nil { shareID = Self.shareValue("shareid", in: html) }
        if shareUK == nil { shareUK = Self.shareValue("share_uk", in: html) }
        guard let sid = shareID, let uk = shareUK else {
            throw TVError.unsupported(L10n.text("Baidu Netdisk didn't return the share's file list. The link may have expired."))
        }

        // Files embedded in the verified page are the share's root; a nested folder is read by /share/list.
        let videos = try await shareVideos(root: html, shareID: sid, shareUK: uk, sekey: sekey)
        guard let video = videos.first(where: { !$0.archive }) else {
            throw TVError.unsupported(L10n.text("This Baidu share has no video Yingxia can play."))
        }

        // Transfers land in a fixed folder; reuse a copy saved from an earlier tap.
        let destination = "/我的资源"
        let target = "\(destination)/\(video.name)"
        if let existing = try? await list(destination), existing.contains(where: { !$0.isFolder && $0.name == video.name }) {
            Diagnostics.shared.record(.info, "files", "baidu share: reusing the saved copy")
            return (target, video.name)
        }

        let saved = try await transfer(video: video, shareID: sid, shareUK: uk, sekey: sekey, to: destination)
        Diagnostics.shared.record(.info, "files", "baidu share: saved to the drive")
        return (saved.isEmpty ? target : saved, video.name)
    }

    /// The share page, loaded through the account's cookies. Baidu redirects `/s/<code>?pwd=…` to
    /// `/share/init`; the final URL and the page may carry the ids and the embedded file list.
    private func loadSharePage(_ link: BaiduShareLink) async throws -> (html: String, surl: String) {
        var components = URLComponents()
        components.scheme = "https"; components.host = "pan.baidu.com"; components.path = "/s/" + link.code
        components.queryItems = [URLQueryItem(name: "pwd", value: link.password)]
        guard let page = components.url else { throw TVError.invalidURL }
        let (data, response) = try await send(page, referer: page.absoluteString)
        let html = String(data: data, encoding: .utf8) ?? ""
        // The redirect's `surl` is the page's to say, but it only goes back into Baidu's own addresses when it looks
        // like one; anything else keeps the code's own.
        let redirected = response.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "surl" }?.value }
        return (html, redirected.flatMap { BaiduShareLink.isToken($0) ? $0 : nil } ?? link.surl)
    }

    /// POST the extraction code. Baidu returns `randsk` and sets BDCLND; the drive's own pages then
    /// read the share's files. errno 105 means a captcha is needed, which can't be solved in the app.
    private func verify(_ link: BaiduShareLink, surl: String) async throws -> String {
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        guard let url = URL(string: "https://pan.baidu.com/share/verify?" + Self.query([("t", "\(stamp)"), ("bioc", "1"), ("surl", surl)])) else {
            throw TVError.invalidURL
        }
        let body = form([("pwd", link.password), ("vcode", ""), ("vcode_str", "")])
        let referer = "https://pan.baidu.com/share/init?" + Self.query([("surl", surl), ("pwd", link.password)])
        let (data, _) = try await send(url, method: "POST", body: body, referer: referer,
                                       extraHeaders: ["X-Requested-With": "XMLHttpRequest"])
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = Self.number(answer["errno"]) ?? -1
        if code == 0, let randsk = answer["randsk"] as? String, !randsk.isEmpty { return randsk }
        if code == 105 {
            throw TVError.unsupported(L10n.text("Baidu Netdisk asks for a verification code for this share. Open the link in a browser first, then try again."))
        }
        throw TVError.unsupported(L10n.text("Baidu Netdisk didn't accept this share's extraction code."))
    }

    /// Every playable video in a share: the root list plus its folders, searched up to three levels deep and in
    /// natural name order, because shares often wrap episodes in a "show / season" folder tree (T565).
    private func shareVideos(root html: String, shareID: String, shareUK: String, sekey: String) async throws -> [SharedVideo] {
        var found = Self.videos(in: html)
        var archives = Self.archives(in: html)
        var folders = Self.folders(in: html)
        // The verified page sometimes carries no embedded list (a format change, or the code page
        // again): ask /share/list for the root itself instead of reporting an empty share.
        if found.isEmpty, folders.isEmpty {
            for root in ["", "/"] {
                guard let items = try? await listShareItems(folder: root, shareID: shareID, shareUK: shareUK, sekey: sekey),
                      !items.isEmpty else { continue }
                found = Self.videos(fromItems: items)
                archives = Self.archives(fromItems: items)
                folders = Self.folders(fromItems: items)
                break
            }
        }
        var depth = 0
        // A short-drama collection holds ten titles of 40–88 episodes in one share
        // (550-odd files): the old 200 cap cut it mid-way and, sorted by file name
        // alone, every title's 第1集 clustered at the top. Keep them all, grouped
        // by their folder (the title), episodes in natural order inside it.
        while !folders.isEmpty, depth < 6, found.count < 5000 {
            var next: [String] = []
            for folder in folders {
                let items = try await listShareItems(folder: folder, shareID: shareID, shareUK: shareUK, sekey: sekey)
                found += Self.videos(fromItems: items)
                archives += Self.archives(fromItems: items)
                next += Self.folders(fromItems: items)
            }
            folders = next; depth += 1
        }
        if found.isEmpty { found = archives }
        return Array(found.sorted {
            let byFolder = $0.folder.localizedStandardCompare($1.folder)
            return byFolder != .orderedSame ? byFolder == .orderedAscending
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.prefix(5000))
    }

    /// `.zip` archives in a folder listing: a season packed into one file.
    private static func archives(fromItems items: [[String: Any]]) -> [SharedVideo] {
        items.compactMap { item in
            guard number(item["isdir"]) != 1,
                  let name = item["server_filename"] as? String, name.lowercased().hasSuffix(".zip"),
                  let fsID = number(item["fs_id"]) else { return nil }
            return SharedVideo(fsID: String(fsID), name: name, path: item["path"] as? String ?? "",
                               size: number(item["size"]) ?? 0)
        }
    }

    private static func archives(in html: String) -> [SharedVideo] {
        guard let array = jsonArray(after: "\"file_list\":", in: html) else { return [] }
        return archives(fromItems: array)
    }

    /// The signed-in account's numeric id, which the Android client's request signature mixes in.
    private func userID() async throws -> String {
        guard let url = URL(string: "https://mbd.baidu.com/userx/v1/info/get?appname=baiduboxapp&fields=%5B%22uid%22%5D&lang=zh-cn") else { throw TVError.invalidURL }
        let (data, _) = try await send(url)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let fields = (answer["data"] as? [String: Any])?["fields"] as? [String: Any]
        // The reference script signs with "default_uid" when the account id won't
        // read, rather than refusing to play at all.
        return (fields?["uid"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
            ?? Self.number(fields?["uid"]).map({ String($0) }) ?? "default_uid"
    }

    private static func sha1(_ text: String) -> String {
        Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The Android client asks `share/list` with `origin=dlna` and a request signed from the account's BDUSS; the
    /// answer's `dlink` plays the shared file itself, with nothing saved to the drive (T566).
    private func shareDirectSource(_ video: SharedVideo, link: BaiduShareLink, shareID sid: String, shareUK uk: String,
                                   sekey: String) async throws -> CloudStreams.Source {
        guard let bduss = jar["BDUSS"], !bduss.isEmpty else { throw CloudFilesError.signInRequired(name) }
        let uid = try await userID()
        let devuid = "73CED981D0F186D12BC18CAE1684FFD5|VSRCQTF6W"
        let agent = "netdisk;P2SP;2.2.91.136;android-android;"
        // As the reference TG script asks: app version 12.0.0 in the signature and
        // the query, the fresh BDCLND on the request, and on errno -9 one fresh
        // verify and a second ask before giving up.
        func ask(_ sekey: String) async throws -> [String: Any] {
            let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
            let rand = Self.sha1(Self.sha1(bduss) + uid + "ebrcUYiuxaZv2XGu7KIYKxUrqfnOfpDF" + stamp + devuid
                                 + "12.0.0ae5821440fab5e1a61a025f014bd8972")
            let query: [(String, String)] = [("shareid", sid), ("uk", uk), ("fid", video.fsID), ("sekey", sekey),
                                             ("origin", "dlna"), ("devuid", devuid), ("clienttype", "1"),
                                             ("channel", "android_12_zhao_bd-netdisk_1024266h"), ("version", "12.0.0"),
                                             ("time", stamp), ("rand", rand)]
            guard let url = URL(string: "https://pan.baidu.com/share/list?" + Self.query(query)) else { throw TVError.invalidURL }
            let (data, _) = try await send(url, referer: "https://pan.baidu.com/", extraHeaders: ["User-Agent": agent])
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }
        var answer = try await ask(sekey)
        if Self.number(answer["errno"]) == -9, !link.password.isEmpty {
            Diagnostics.shared.record(.info, "files", "baidu share: dlink errno -9, verifying again and retrying")
            let randsk = try await verify(link, surl: link.surl)
            answer = try await ask(randsk.removingPercentEncoding ?? randsk)
        }
        let items = (answer["list"] as? [[String: Any]]) ?? (answer["info"] as? [[String: Any]]) ?? []
        // The single-file answer sometimes carries only the dlink; a named file must
        // be this episode, never another one from the collection.
        let item = items.first { Self.number($0["fs_id"]).map(String.init) == video.fsID }
            ?? (items.count == 1 && Self.number(items[0]["fs_id"]) == nil ? items[0] : nil)
        guard Self.number(answer["errno"]) == 0, let item,
              let dlink = item["dlink"] as? String, !dlink.isEmpty else {
            let code = Self.number(answer["errno"]) ?? -1
            Diagnostics.shared.record(.warning, "files", "baidu share: dlink errno=\(code) items=\(items.count)")
            throw Self.failure(code, message: answer["errmsg"] as? String ?? answer["show_msg"] as? String, drive: name, status: 200)
        }
        // Only the devuid separator is escaped: iOS re-encodes a bare `|` by
        // re-encoding the whole address, turning the signature's %2F/%3D into
        // %252F/%253D and breaking it (the reference script's playback fix).
        guard let address = URL(string: dlink.replacingOccurrences(of: "|", with: "%7C")) else { throw TVError.invalidURL }
        // The signed link plays with UA/Referer alone; the account cookie is only
        // for asking, as the reference script plays it. Carrying the cookie to the
        // CDN is what answered signed-in playback with the sign-in page.
        return CloudStreams.Source(url: address, headers: ["User-Agent": agent, "Referer": "https://pan.baidu.com/"],
                                   length: Int(video.size), name: video.name)
    }

    /// List a folder of the share. The parameters mirror the ones the drive's own share page sends.
    private func listShareItems(folder: String, shareID: String, shareUK: String, sekey: String) async throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        for page in 1...20 {
            let query: [(String, String)] = [("is_from_web", "true"), ("sekey", sekey), ("uk", shareUK),
                                             ("shareid", shareID), ("order", "name"), ("desc", "0"),
                                             ("showempty", "0"), ("view_mode", "1"), ("web", "1"),
                                             ("dir", folder), ("page", "\(page)"), ("num", "1000")]
            guard let url = URL(string: "https://pan.baidu.com/share/list?" + Self.query(query)) else { throw TVError.invalidURL }
            let (data, _) = try await send(url, extraHeaders: ["X-Requested-With": "XMLHttpRequest"])
            let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let code = Self.number(answer["errno"]) ?? -1
            guard code == 0 else {
                if Self.signedOut(code) { throw CloudFilesError.signInRequired(name) }
                throw TVError.unsupported(L10n.text("Baidu Netdisk didn't return this share's files."))
            }
            let rows = answer["list"] as? [[String: Any]] ?? []
            items += rows
            if rows.count < 1000 { break }
        }
        return items
    }

    /// Videos in a folder listing — only files Baidu marks as video (`category: 1`).
    private static func videos(fromItems items: [[String: Any]]) -> [SharedVideo] {
        items.compactMap { item in
            guard number(item["isdir"]) != 1, number(item["category"]) == 1 || CloudFile.kind(of: item["server_filename"] as? String ?? "") == .video || CloudFile.isAudioTrack(item["server_filename"] as? String ?? ""),
                  let name = item["server_filename"] as? String, let fsID = number(item["fs_id"]) else { return nil }
            return SharedVideo(fsID: String(fsID), name: name, path: item["path"] as? String ?? "",
                               size: number(item["size"]) ?? 0)
        }
    }

    /// The paths of the folders in a folder listing.
    private static func folders(fromItems items: [[String: Any]]) -> [String] {
        items.compactMap { item in
            guard number(item["isdir"]) == 1, let path = item["path"] as? String, !path.isEmpty else { return nil }
            return path
        }
    }

    /// Save a shared video into the account's own drive. `ondup=newcopy` keeps an already-saved file
    /// untouched; `type=1` tells Baidu the destination is the "我的资源" folder.
    private func transfer(video: SharedVideo, shareID: String, shareUK: String, sekey: String, to folder: String) async throws -> String {
        let params: [(String, String)] = [("ondup", "newcopy"), ("async", "1"), ("shareid", shareID),
                                          ("from", shareUK), ("sekey", sekey)]
        guard let url = URL(string: "https://pan.baidu.com/share/transfer?" + Self.query(params)) else { throw TVError.invalidURL }
        let body = form([("fsidlist", "[\(video.fsID)]"), ("path", folder),
                         ("type", folder == "/我的资源" ? "1" : "")])
        let (data, _) = try await send(url, method: "POST", body: body, extraHeaders: ["X-Requested-With": "XMLHttpRequest"])
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = Self.number(answer["errno"]) ?? -1
        if code == 0 {
            let saved = (answer["extra"] as? [String: Any])?["list"] as? [[String: Any]]
            if let path = saved?.first?["to"] as? String, !path.isEmpty { return path }
            return ""
        }
        if Self.signedOut(code) { throw CloudFilesError.signInRequired(name) }
        let message = answer["show_msg"] as? String ?? answer["errmsg"] as? String
        throw TVError.unsupported(L10n.text("Baidu couldn't save this share to your drive: %@", message ?? L10n.text("try again later")))
    }

    /// Form-encode a request body.
    private func form(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return pairs.filter { !$0.1.isEmpty }.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.1)" }
                    .joined(separator: "&")
    }

    /// Percent-encode query values the way the drive's pages do. Values such as `sekey` and folder
    /// paths hold `/`, `+`, `=` and Chinese characters, all of which must be encoded to survive.
    private static func query(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return pairs.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.1)" }
                    .joined(separator: "&")
    }

    /// Read a scalar out of the page's `locals` blob (`"shareid":22100766350` or `"share_uk":"…"`).
    private static func shareValue(_ key: String, in html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\"\(key)\"\\s*:\\s*\"?([^\",}]+)\"?"),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }
        let value = String(html[range]).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// The verified page embeds its root file list as `"file_list":[…]`.
    private static func hasFileList(_ html: String) -> Bool { html.contains("\"file_list\":") }

    /// Videos in the embedded root file list — only files Baidu marks as video (`category: 1`).
    private static func videos(in html: String) -> [SharedVideo] {
        guard let array = jsonArray(after: "\"file_list\":", in: html) else { return [] }
        return array.compactMap { item in
            guard number(item["isdir"]) != 1, number(item["category"]) == 1 || CloudFile.kind(of: item["server_filename"] as? String ?? "") == .video || CloudFile.isAudioTrack(item["server_filename"] as? String ?? ""),
                  let name = item["server_filename"] as? String, let fsID = number(item["fs_id"]) else { return nil }
            return SharedVideo(fsID: String(fsID), name: name, path: item["path"] as? String ?? "",
                               size: number(item["size"]) ?? 0)
        }
    }

    /// The paths of the folders in the embedded root list.
    private static func folders(in html: String) -> [String] {
        guard let array = jsonArray(after: "\"file_list\":", in: html) else { return [] }
        return folders(fromItems: array)
    }

    /// Parse the JSON array that follows `marker` in a page, balancing brackets and respecting strings.
    private static func jsonArray(after marker: String, in html: String) -> [[String: Any]]? {
        guard let markerRange = html.range(of: marker),
              let open = html[markerRange.upperBound...].firstIndex(of: "[") else { return nil }
        var depth = 0, inString = false, escaped = false
        var end: String.Index?
        for index in html[open...].indices {
            let character = html[index]
            if inString {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                continue
            }
            if character == "\"" { inString = true }
            else if character == "[" { depth += 1 }
            else if character == "]" {
                depth -= 1
                if depth == 0 { end = html.index(after: index); break }
            }
        }
        guard let stop = end, let data = String(html[open..<stop]).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    /// A request with the account's cookies and a caller-chosen method, body and headers. Redirects are followed here
    /// rather than by URLSession: a share page's 302 sets the permission cookies (BAIDUID/BDCLND) the next hop needs,
    /// so the jar is updated between hops and the next request is rebuilt with it.
    private func send(_ url: URL, method: String = "GET", body: String? = nil,
                      referer: String? = nil, extraHeaders: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        // A share page lists and verifies as a guest (BAIDUID/BDCLND from the page itself); the saved
        // account's cookies ride along when there are any, and only the direct-link path needs BDUSS.
        let saved = account().trimmingCharacters(in: .whitespacesAndNewlines)
        if saved.contains("BDUSS"), saved != signedIn {
            signedIn = saved; jar = CookieJar(saved); jar.remove("BDCLND")
        }
        var fields = headers
        if let referer = referer { fields["Referer"] = referer }
        for (key, value) in extraHeaders { fields[key] = value }
        func build(_ target: URL, _ httpMethod: String, _ httpBody: String?, _ cookie: String) -> URLRequest {
            var value = URLRequest(url: target)
            value.httpMethod = httpMethod
            for (field, header) in fields { value.setValue(field == "Cookie" ? cookie : header, forHTTPHeaderField: field) }
            if let httpBody {
                value.httpBody = httpBody.data(using: .utf8)
                value.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
            return value
        }
        var request = build(url, method, body, jar.header)
        var visited = Set([url.absoluteString])
        for _ in 0..<8 {
            let (data, response) = try await shareSession.data(for: request)
            let http = response as? HTTPURLResponse ?? HTTPURLResponse(url: url, statusCode: 0, httpVersion: nil, headerFields: nil)!
            jar.update(http)
            guard (300..<400).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: http.url ?? request.url) else { return (data, http) }
            guard visited.insert(next.absoluteString).inserted else { return (data, http) }
            let nextMethod = http.statusCode == 302 || http.statusCode == 303 ? "GET" : method
            request = build(next, nextMethod, nextMethod == "GET" ? nil : body, jar.header)
        }
        throw TVError.http(302)
    }
}

/// A Baidu share link (`pan.baidu.com/s/<code>`, with a `?pwd=` extraction code) as posted by a
/// Telegram channel. Baidu's verify API takes the code without its first character (`surl`).
struct BaiduShareLink {
    let code: String
    let password: String
    /// The single file picked from the share, when the address names one (our own `fid=`).
    var fid: String?
    /// The entry picked inside a `.zip` share file.
    var zip: Int?
    var surl: String { code.count > 1 ? String(code.dropFirst()) : code }

    init?(url: URL) {
        let host = url.host()?.lowercased() ?? ""
        guard host == "pan.baidu.com" || host == "yun.baidu.com" || host.hasSuffix(".pan.baidu.com") else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 2, parts[0] == "s", Self.isToken(parts[1]) else { return nil }
        let password = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pwd" }?.value ?? ""
        // A channel's post is anyone's text: only codes shaped like Baidu's go into its addresses.
        guard password.isEmpty || (password.count <= 16 && Self.isToken(password)) else { return nil }
        code = parts[1]
        self.password = password
        fid = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "fid" }?.value
        zip = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "zip" }?.value.flatMap(Int.init)
    }

    /// The address of one video inside the share: the share's own address plus the file.
    func fileAddress(fsID: String, zip: Int? = nil) -> String {
        var components = URLComponents()
        components.scheme = "https"; components.host = "pan.baidu.com"; components.path = "/s/" + code
        var items = [URLQueryItem(name: "fid", value: fsID)]
        if let zip { items.append(URLQueryItem(name: "zip", value: String(zip))) }
        if !password.isEmpty { items.append(URLQueryItem(name: "pwd", value: password)) }
        components.queryItems = items
        return components.url?.absoluteString ?? ""
    }

    /// Letters, digits, `-` and `_`, as Baidu's share codes and extraction codes are.
    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 64 && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
    }
}

/// Refuses the session's automatic redirect so `send` can follow each hop itself: it needs to fold
/// the hop's Set-Cookie into the jar before building the next request with that jar.
final class BaiduNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}


import Foundation

/// Quark and UC Drive through their web API, signed in with the account saved under Cloud Drive
/// Accounts. Every API answer refreshes the `__puus` cookie, and the CDN refuses a download
/// (HTTP 412) without the latest one, so the cookies live here, not only in the saved account.
actor QuarkFiles {
    enum Service { case quark, uc }
    static let quark = QuarkFiles(.quark)
    static let uc = QuarkFiles(.uc)
    /// Quark with no sign-in: reads a public share and its preview link, which need no account.
    static let quarkGuest = QuarkFiles(.quark, guest: true)
    /// UC with no sign-in: a public UC share lists and previews without an account, as a Quark share does.
    static let ucGuest = QuarkFiles(.uc, guest: true)
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
    /// UC's desktop client, as the reference TG script asks UC with: its guest share download
    /// answers the original at full speed, where a browser UA with an account cookie gets the
    /// membership wall / a throttled link.
    static let ucUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch"
    var agent: String { service == .uc ? Self.ucUserAgent : Self.userAgent }

    nonisolated let service: Service
    nonisolated let guest: Bool
    private let session: URLSession
    private let account: @Sendable () -> String
    /// The saved cookie the jar was built from; signing in again starts a new jar.
    private var signedIn = ""
    private var jar = CookieJar()
    /// The transfer folder's id once found, so saving doesn't re-list the root every tap.
    var cachedTransferFolder: String?

    init(_ service: Service, guest: Bool = false, session: URLSession? = nil, account: (@Sendable () -> String)? = nil) {
        self.service = service
        self.guest = guest
        self.session = session ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForRequest = 20
            return URLSession(configuration: configuration)
        }()
        self.account = account ?? {
            let accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
            return service == .quark ? accounts.quarkCookie : accounts.ucCookie
        }
    }

    var name: String { service == .quark ? L10n.text("Quark") : "UC" }
    private var api: String { service == .quark ? (guest ? "https://drive-h.quark.cn/1/clouddrive" : "https://drive-pc.quark.cn/1/clouddrive") : "https://pc-api.uc.cn/1/clouddrive" }
    var query: String { service == .quark ? "pr=ucpro&fr=pc&uc_param_str=" : "pr=UCBrowser&fr=pc" }
    private var referer: String { service == .quark ? "https://pan.quark.cn/" : "https://drive.uc.cn" }

    func list(_ folder: String) async throws -> [CloudFile] {
        var files: [CloudFile] = []
        for page in 1...50 {
            let answer = try await call("/file/sort?\(query)&pdir_fid=\(folder)&_page=\(page)&_size=100&_fetch_total=1&_fetch_sub_dirs=0&_sort=file_type:asc,file_name:asc")
            let items = ((answer["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
            files += items.compactMap(Self.file)
            let total = ((answer["metadata"] as? [String: Any])?["_total"] as? Int) ?? files.count
            if items.isEmpty || files.count >= total { break }
        }
        return files
    }

    /// Deletes a file or folder (to the drive's recycle bin).
    func delete(_ id: String) async throws {
        _ = try await call("/file/delete?\(query)", body: ["action_type": 2, "filelist": [id], "exclude_fids": [String]()])
    }

    /// Files and folders anywhere in the drive whose names hold `keywords`, newest first.
    func search(_ keywords: String, page: Int, size: Int) async throws -> (files: [CloudFile], total: Int) {
        let words = keywords.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) ?? keywords
        let answer = try await call("/file/search?\(query)&q=\(words)&_page=\(page)&_size=\(size)&_fetch_total=1&_sort=file_type:desc,updated_at:desc")
        let files = (((answer["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []).compactMap(Self.file)
        return (files, ((answer["metadata"] as? [String: Any])?["_total"] as? NSNumber)?.intValue ?? files.count)
    }

    static func file(_ item: [String: Any]) -> CloudFile? {
        guard let id = item["fid"] as? String, let name = item["file_name"] as? String else { return nil }
        let updated = (item["updated_at"] as? NSNumber)?.doubleValue
        return CloudFile(id: id, name: name, isFolder: item["dir"] as? Bool ?? false, size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                         modified: updated.map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    /// The original when it plays as stored (MKV and the like through `Remux`), else the drive's transcoded
    /// copy, which is smaller and lower in quality. That copy also stands in for a video the drive won't hand
    /// over as it is: free accounts may not download large files ("download file size limit"), but may play it.
    func stream(_ id: String, name: String) async throws -> URL {
        if CloudFile.playsOriginal(name) {
            do {
                let source = try await original(id, name: name)
                return CloudStreams.register(source, parallel: service == .uc ? DriveThreads.uc.count : nil) {
                    [self] in try? await original(id, name: name)
                }
            } catch TVError.unsupported(let reason) where CloudFile.kind(of: name) == .video {
                Diagnostics.shared.record(.info, "files", "\(service) original refused: \(reason)")
                // The drive's TV sign-in plays the original without membership (Yingxia's
                // QuarkTV route, both drives); only then the transcoded copy.
                let tvService: DriveTVService = service == .uc ? .uc : .quark
                if let tv = try? await DriveTV.shared(tvService).original(id, name: name) {
                    return CloudStreams.register(tv, parallel: service == .uc ? DriveThreads.uc.count : nil) {
                        try? await DriveTV.shared(tvService).original(id, name: name)
                    }
                }
                Diagnostics.shared.record(.info, "files", "\(service) using the transcoded copy")
            }
        }
        guard CloudFile.kind(of: name) == .video else { throw CloudFilesError.unsupportedFormat((name as NSString).pathExtension) }
        return try await transcodedStream(id, name: name)
    }

    /// The drive's transcoded copy as a playable address, marked as a copy (`CloudStreams.markCopy`) so the
    /// player can say a transcoded version is playing. `share` names the share a file belongs to when it isn't
    /// in the viewer's own drive (a UC share file that can't play as it is stored).
    func transcodedStream(_ id: String, name: String, share: QuarkShare.Address? = nil, fileToken: String? = nil,
                          stoken: String? = nil) async throws -> URL {
        let copy = try await transcoded(id, name: name, share: share, fileToken: fileToken, stoken: stoken)
        Diagnostics.shared.record(.info, "files", "\(service) transcoded copy \(copy.source.length) bytes playlist=\(copy.playlist)")
        // Most transcoded copies are HLS (`format: m3u8`): a playlist of segments, not the bytes of one file.
        if copy.playlist { return CloudStreams.markCopy(CloudStreams.registerPlaylist(copy.source.url, headers: copy.source.headers)) }
        return CloudStreams.markCopy(CloudStreams.register(copy.source) { [self] in
            try? await transcoded(id, name: name, share: share, fileToken: fileToken, stoken: stoken).source
        })
    }

    func original(_ id: String, name: String) async throws -> CloudStreams.Source {
        // UC's own drive plays through the same chain as a UC share (the reference TG
        // script's): the desktop client's UA, `speedup_session`, and playback headers
        // of UA + the download address itself as Referer, no account cookie. Asked
        // the browser way, UC answers its own files with the membership-wall clip
        // or a throttled link instead of the original.
        var body: [String: Any] = ["fids": [id]]
        if service == .uc { body["speedup_session"] = "" }
        let answer = try await call("/file/download?\(query)", body: body)
        guard let item = (answer["data"] as? [[String: Any]])?.first, let address = item["download_url"] as? String,
              let url = URL(string: address), let size = (item["size"] as? NSNumber)?.intValue, size > 0 else {
            throw TVError.unsupported(L10n.text("%@ didn't return a link for this file. Try again.", name))
        }
        let headers = service == .uc ? shareHeaders(url) : cdnHeaders
        if service == .uc {
            // Never play the wall: when the link serves a fraction of the file's real
            // size, refuse it so `stream` falls to the TV token, then the transcoded
            // copy. The real size comes from the file's own info; a probe or info
            // call that fails proves nothing and never blocks playback.
            let real = await fileSize(id)
            if real > 0, Int64(size) < real / 2 {
                Diagnostics.shared.record(.warning, "files", "uc own download is \(size) of \(real) bytes: membership wall, not the video")
                throw TVError.unsupported(Self.membershipMessage())
            }
            if real > 0, let total = await probedLength(url, headers: headers), total < real / 2 {
                Diagnostics.shared.record(.warning, "files", "uc own CDN serves \(total) of \(real) bytes: membership wall, not the video")
                throw TVError.unsupported(Self.membershipMessage())
            }
        }
        return CloudStreams.Source(url: url, headers: headers, length: size, name: name)
    }

    /// A file's real size from its info, or 0 when the drive won't say.
    private func fileSize(_ id: String) async -> Int64 {
        guard let answer = try? await call("/file/info?\(query)&fid=\(id)"),
              let size = ((answer["data"] as? [String: Any])?["size"] as? NSNumber)?.int64Value else { return 0 }
        return size
    }

    /// The best transcoded copy this account may play: free accounts get the lower resolutions. A share file
    /// carries its share's id, token and file token, as its download link does, so the preview is the share's.
    func transcoded(_ id: String, name: String, share: QuarkShare.Address? = nil, fileToken: String? = nil,
                    stoken: String? = nil) async throws -> (source: CloudStreams.Source, playlist: Bool) {
        var body: [String: Any] = ["fid": id, "resolutions": "normal,low,high,super,2k,4k", "supports": "fmp4,m3u8"]
        if let share {
            body["pwd_id"] = share.id
            if let stoken { body["stoken"] = stoken }
            if let fileToken { body["fid_token"] = fileToken }
        }
        let answer = try await call("/file/v2/play?\(query)", body: body)
        let videos = ((answer["data"] as? [String: Any])?["video_list"] as? [[String: Any]]) ?? []
        let ranks = ["4k", "2k", "super", "high", "normal", "low"]
        let playable = videos.compactMap { video -> (rank: Int, url: URL, size: Int, playlist: Bool)? in
            guard video["accessable"] as? Bool != false, let info = video["video_info"] as? [String: Any],
                  let address = info["url"] as? String, let url = URL(string: address),
                  let size = (info["size"] as? NSNumber)?.intValue, size > 0 else { return nil }
            let format = ((info["format"] ?? info["file_format"]) as? String)?.lowercased()
            return (ranks.firstIndex(of: video["resolution"] as? String ?? "") ?? ranks.count, url, size,
                    format == "m3u8" || url.pathExtension.lowercased() == "m3u8")
        }
        guard let best = playable.min(by: { $0.rank < $1.rank }) else {
            throw TVError.unsupported(L10n.text("%@ hasn't prepared a version of this video that Apple devices can play.", self.name))
        }
        return (CloudStreams.Source(url: best.url, headers: cdnHeaders, length: best.size,
                                    name: (name as NSString).deletingPathExtension + (best.playlist ? ".m3u8" : ".mp4")), best.playlist)
    }

    var cdnHeaders: [String: String] { ["Cookie": jar.header, "User-Agent": agent, "Referer": referer] }

    func call(_ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        let saved = guest ? "" : account().trimmingCharacters(in: .whitespacesAndNewlines)
        if !guest {
            guard !saved.isEmpty else { throw CloudFilesError.signInRequired(name) }
            if saved != signedIn { signedIn = saved; jar = CookieJar(saved) }
        }
        var request = URLRequest(url: URL(string: api + path)!)
        if !guest, !jar.header.isEmpty { request.setValue(jar.header, forHTTPHeaderField: "Cookie") }
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        if !guest, let http = response as? HTTPURLResponse { jar.update(http) }
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (answer["code"] as? Int) == 0, (200..<300).contains(status) { return answer }
        let message = answer["message"] as? String ?? ""
        Diagnostics.shared.record(.warning, "files", "\(service) \(path.prefix(while: { $0 != "?" })) status=\(status) code=\(answer["code"] ?? "-") \(message)")
        if status == 401 || (answer["code"] as? Int) == 31001 || message.lowercased().contains("login") {
            throw CloudFilesError.signInRequired(name)
        }
        if !message.isEmpty { throw TVError.unsupported(L10n.text("%@ says: %@", name, message)) }
        throw TVError.http(status)
    }
}

/// Cookies as one `Cookie` header, kept up to date with what responses set.
struct CookieJar: Sendable {
    private var names: [String] = []
    private var values: [String: String] = [:]
    init(_ header: String = "") {
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, !pair[0].isEmpty { set(pair[0], pair[1]) }
        }
    }
    var header: String { names.map { "\($0)=\(values[$0]!)" }.joined(separator: "; ") }
    subscript(name: String) -> String? { values[name] }
    mutating func remove(_ name: String) {
        names.removeAll { $0 == name }
        values[name] = nil
    }
    mutating func set(_ name: String, _ value: String) {
        if values[name] == nil { names.append(name) }
        values[name] = value
    }
    mutating func update(_ response: HTTPURLResponse) {
        guard let url = response.url else { return }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields { if let key = key as? String, let value = value as? String { fields[key] = value } }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) { set(cookie.name, cookie.value) }
    }
}

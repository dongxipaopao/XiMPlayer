import Foundation

/// A Quark or UC share link played from the share itself where it can be: with the drive's TV sign-in (`QuarkTV`)
/// the original comes first (the TV interface asked for the share file, else for a copy saved into the viewer's
/// drive), then the share's preview links, and only lastly a saved copy played through the web sign-in. Saved
/// copies go in one folder (`transferFolderName`) so they can be found and cleared, and are deleted after 24 hours.
public enum QuarkShare {
    public static let transferFolderName = "XiMPlayer转存"
    static let host = "pan.quark.cn"
    static let ucHost = "drive.uc.cn"
    /// The addresses UC Drive shares are posted under.
    static let ucHosts: Set<String> = ["drive.uc.cn", "fast.uc.cn"]

    /// What a share address names: its id and the pass code when the link carries one.
    struct Address: Equatable {
        let id: String
        let passcode: String
        /// The single file picked from the share, when the address names one.
        var fid: String?
        /// A UC Drive share (`drive.uc.cn/s/…`), saved and played through the UC account.
        var uc = false
    }

    /// `https://pan.quark.cn/s/<id>` (optionally `?pwd=…`, `#/list/share`, or our own `fid=` for one file).
    static func address(_ text: String) -> Address? {
        guard let components = URLComponents(string: text), let linkHost = components.host?.lowercased(),
              linkHost == host || ucHosts.contains(linkHost) else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "s", !parts[1].isEmpty, parts[1].allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        let items = components.queryItems ?? []
        return Address(id: parts[1], passcode: items.first { $0.name == "pwd" }?.value ?? "", fid: items.first { $0.name == "fid" }?.value, uc: linkHost != host)
    }

    /// The address of one video inside a share: the share's own address plus the file.
    static func fileAddress(_ share: Address, fid: String) -> String {
        var components = URLComponents()
        components.scheme = "https"; components.host = share.uc ? ucHost : host; components.path = "/s/" + share.id
        var items = [URLQueryItem(name: "fid", value: fid)]
        if !share.passcode.isEmpty { items.append(URLQueryItem(name: "pwd", value: share.passcode)) }
        components.queryItems = items
        return components.url?.absoluteString ?? ""
    }

    struct ShareFile: Equatable {
        let fid: String
        let token: String
        let name: String
        let isFolder: Bool
        let size: Int64
    }

    /// Every video in a share (one level of folders deep), in natural name order, capped so a huge share stays a list.
    static func videos(of share: Address, drive: QuarkFiles? = nil, limit: Int = 200) async throws -> [ShareFile] {
        let drive = drive ?? (share.uc ? QuarkFiles.uc : QuarkFiles.quarkGuest)
        let stoken = try await drive.shareToken(share)
        var found: [ShareFile] = []
        var folders: [String] = ["0"]
        var depth = 0
        while !folders.isEmpty, depth < 3, found.count < limit {
            var next: [String] = []
            for folder in folders {
                for file in try await drive.shareList(share, stoken: stoken, folder: folder) {
                    if file.isFolder { next.append(file.fid) } else if CloudFile.kind(of: file.name) == .video { found.append(file) }
                }
            }
            folders = next; depth += 1
        }
        return Array(found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.prefix(limit))
    }

    /// Plays one video of a share. With the drive's TV sign-in the original is tried first, for every share link
    /// that reaches here (a Telegram channel's included), not only for files already in the viewer's drive: the TV
    /// interface is asked for the share file itself, and when it won't serve a file that isn't in the drive, the
    /// video is saved into the transfer folder and the TV interface serves that copy. Only when the TV route fails
    /// (or there is no TV sign-in) do the share's preview links and the older save-and-play chain run.
    static func play(_ text: String, drive injected: QuarkFiles? = nil, tv injectedTV: QuarkTV? = nil) async throws -> URL {
        guard let share = address(text) else { throw TVError.invalidURL }
        let service: QuarkTV.Service = share.uc ? .uc : .quark
        let tv = injectedTV ?? QuarkTV.shared(service)
        let tvSignedIn = await tv.signedIn
        let drive = injected ?? (share.uc ? QuarkFiles.uc : QuarkFiles.quark)
        let account = injected ?? (share.uc ? QuarkFiles.uc : QuarkFiles.quark)
        let found: (file: ShareFile, stoken: String)
        do {
            found = try await target(of: share, drive: drive)
        } catch CloudFilesError.signInRequired(let name) {
            // Signed in only as the TV app (no web cookie, or an expired one): a public share still lists without
            // an account, and the TV route below needs no cookie unless it has to save a copy first.
            guard tvSignedIn, injected == nil else { throw CloudFilesError.signInRequired(name) }
            Diagnostics.shared.record(.info, "files", "\(service) share: no web sign-in, listing the share without an account for the TV route")
            found = try await target(of: share, drive: share.uc ? QuarkFiles.ucGuest : QuarkFiles.quarkGuest)
        }
        let file = found.file, stoken = found.stoken
        if tvSignedIn, CloudFile.playsOriginal(file.name) {
            if let url = try await playTVOriginal(file, share: share, stoken: stoken, account: account, tv: tv) {
                return url
            }
            Diagnostics.shared.record(.info, "files", "\(service) share: TV original not served, falling back to the share's own links")
        }
        // A UC share plays straight from the share, with nothing saved to the viewer's drive.
        if share.uc { return try await drive.playShared(file, share: share, stoken: stoken) }
        // A Quark share plays from the share's own preview link, with no sign-in and nothing saved to a drive.
        // Every level below must use THIS stoken: a file's share_fid_token is only valid with the stoken it was listed
        // under, so asking the share for a fresh stoken here made Quark answer 41020 (token check failed).
        if let url = try await drive.playPreview(file, share: share, stoken: stoken) {
            Diagnostics.shared.record(.info, "files", "quark share: level 1 preview link ok")
            return url
        }
        Diagnostics.shared.record(.info, "files", "quark share: level 1 preview not offered (format or no link), trying the share's transcoded preview")
        // The original preview wasn't offered: the share's own transcoded preview (about 810p HLS) also plays with
        // no sign-in and nothing saved to a drive, so try it before involving an account.
        if let url = await drive.playSharePreview(file, share: share, stoken: stoken) {
            Diagnostics.shared.record(.info, "files", "quark share: level 1.5 transcoded preview ok (about 810p)")
            return url
        }
        Diagnostics.shared.record(.info, "files", "quark share: no transcoded preview, trying the account's direct link")
        // No no-save preview at all: the signed-in account asks the share for its download link (still no save).
        do { return try await account.playShared(file, share: share, stoken: stoken) }
        catch CloudFilesError.signInRequired(let name) { throw CloudFilesError.signInRequired(name) }
        catch {
            Diagnostics.shared.record(.info, "files", "quark share: level 2 direct link failed (\(error.localizedDescription)), falling back to saving a copy")
            // Last resort, only after both direct ways failed: save the video to the signed-in Quark drive and play that copy.
            do {
                let saved = try await account.save(file, share: share, stoken: stoken)
                return try await account.stream(saved, name: file.name)
            } catch {
                // A token check failure (41020) means the stoken and the file token drifted apart: list the share again
                // under one fresh stoken and try the save once more.
                guard "\(error)".contains("41020") || error.localizedDescription.contains("token") else { throw error }
                Diagnostics.shared.record(.info, "files", "quark share: save refused the token, refreshing the share token and retrying once")
                let fresh = try await account.shareToken(share)
                var again: ShareFile?
                var folders: [String] = ["0"]
                var depth = 0
                while again == nil, !folders.isEmpty, depth < 3 {
                    var next: [String] = []
                    for folder in folders {
                        for item in try await account.shareList(share, stoken: fresh, folder: folder) {
                            if item.isFolder { next.append(item.fid) } else if item.fid == file.fid { again = item }
                        }
                    }
                    folders = next; depth += 1
                }
                guard let retry = again else { throw error }
                let saved = try await account.save(retry, share: share, stoken: fresh)
                return try await account.stream(saved, name: retry.name)
            }
        }
    }

    /// The one video a share address names (its `fid`, else the first video), with the stoken it was listed under.
    private static func target(of share: Address, drive: QuarkFiles) async throws -> (file: ShareFile, stoken: String) {
        let stoken = try await drive.shareToken(share)
        var target: ShareFile?
        var folders: [String] = ["0"]
        var depth = 0
        while target == nil, !folders.isEmpty, depth < 3 {
            var next: [String] = []
            for folder in folders {
                for file in try await drive.shareList(share, stoken: stoken, folder: folder) {
                    if file.isFolder { next.append(file.fid) }
                    else if let wanted = share.fid { if file.fid == wanted { target = file } }
                    else if target == nil, CloudFile.kind(of: file.name) == .video { target = file }
                }
            }
            folders = next; depth += 1
        }
        guard let file = target else { throw TVError.unsupported(L10n.text("This Quark share has no playable video.")) }
        return (file, stoken)
    }

    /// The share file's original through the TV sign-in: asked of the TV interface by the share's own file id first,
    /// and when that isn't served (the file isn't in the viewer's drive), of a copy saved into the transfer folder,
    /// which the TV interface serves as the viewer's own file. nil when neither works, so the caller falls back to
    /// the share's preview links; a copy saved along the way is deleted by the usual 24-hour clean-up.
    private static func playTVOriginal(_ file: ShareFile, share: Address, stoken: String, account: QuarkFiles, tv: QuarkTV) async throws -> URL? {
        let service: QuarkTV.Service = share.uc ? .uc : .quark
        do {
            let source = try await tv.original(file.fid, name: file.name)
            Diagnostics.shared.record(.info, "files", "\(service) share: route=tv-share-direct")
            return CloudStreams.register(source) { try? await tv.original(file.fid, name: file.name) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Diagnostics.shared.record(.info, "files", "\(service) share: TV interface won't serve the share file (\(QuarkTV.describe(error))), saving a copy for it")
        }
        do {
            let saved = try await account.save(file, share: share, stoken: stoken)
            let source = try await tv.original(saved, name: file.name)
            Diagnostics.shared.record(.info, "files", "\(service) share: route=tv-share-saved")
            return CloudStreams.register(source) { try? await tv.original(saved, name: file.name) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Diagnostics.shared.record(.warning, "files", "\(service) share: saved-copy TV original failed: \(QuarkTV.describe(error))")
            return nil
        }
    }
}

extension QuarkShare {
    /// Clears the saved videos from the transfer folder of the signed-in Quark drive.
    public static func clearTransfers() async throws -> Int { try await QuarkFiles.quark.clearTransfers() }
    /// Deletes the copies this app saved to the signed-in Quark or UC drive more than 24 hours ago (run at launch and before each save).
    public static func purgeExpiredTransfers() async {
        _ = try? await QuarkFiles.quark.purgeExpiredTransfers()
        _ = try? await QuarkFiles.uc.purgeExpiredTransfers()
    }
}

extension QuarkFiles {
    func shareToken(_ share: QuarkShare.Address) async throws -> String {
        let answer = try await call("/share/sharepage/token?\(query)", body: ["pwd_id": share.id, "passcode": share.passcode])
        guard let token = (answer["data"] as? [String: Any])?["stoken"] as? String, !token.isEmpty else {
            throw TVError.unsupported(L10n.text("This Quark share is no longer available."))
        }
        return token
    }

    func shareList(_ share: QuarkShare.Address, stoken: String, folder: String) async throws -> [QuarkShare.ShareFile] {
        let token = stoken.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? stoken
        var files: [QuarkShare.ShareFile] = []
        for page in 1...20 {
            let answer = try await call("/share/sharepage/detail?\(query)&pwd_id=\(share.id)&stoken=\(token)&pdir_fid=\(folder)&force=0&_page=\(page)&_size=100&_fetch_banner=0&_fetch_share=0&_fetch_total=1&_sort=file_type:asc,file_name:asc")
            let items = ((answer["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
            files += items.compactMap { item in
                guard let fid = item["fid"] as? String, let name = item["file_name"] as? String else { return nil }
                return QuarkShare.ShareFile(fid: fid, token: item["share_fid_token"] as? String ?? "", name: name,
                                            isFolder: item["dir"] as? Bool ?? false, size: (item["size"] as? NSNumber)?.int64Value ?? 0)
            }
            let total = ((answer["metadata"] as? [String: Any])?["_total"] as? Int) ?? files.count
            if items.isEmpty || files.count >= total { break }
        }
        return files
    }

    /// The share's own transcoded preview (about 810p HLS), which plays with no sign-in and nothing saved to a
    /// drive. nil when the share offers no transcoded preview for the file.
    func playSharePreview(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async -> URL? {
        var parts = URLComponents(string: "https://drive.quark.cn/1/clouddrive/share/sharepage/video_preview")!
        parts.queryItems = [("pwd_id", share.id), ("stoken", stoken), ("fid", file.fid), ("fid_token", file.token), ("pr", "ucpro"), ("fr", "pc")]
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        request.timeoutInterval = 20
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], (answer["code"] as? Int) == 0,
              let info = (answer["data"] as? [String: Any])?["play_info"] as? [String: Any],
              let link = info["url"] as? String, !link.isEmpty, let playlist = URL(string: link) else { return nil }
        return CloudStreams.registerPlaylist(playlist, headers: ["User-Agent": Self.userAgent])
    }

    /// The share's preview link for the original file. It needs no account and nothing lands in any drive; the CDN
    /// only wants an ordinary browser user agent. nil when the share doesn't offer one.
    func playPreview(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async throws -> URL? {
        // Formats the device can't play as the file itself fall through to the later steps (the saved copy is transcoded).
        guard file.size > 0, CloudFile.playsOriginal(file.name) else { return nil }
        guard let first = await previewLink(file, share: share, stoken: stoken), let url = URL(string: first) else { return nil }
        let source = CloudStreams.Source(url: url, headers: ["User-Agent": Self.userAgent], length: Int(file.size), name: file.name)
        return CloudStreams.register(source) { [self] in
            guard let fresh = await previewLink(file, share: share, stoken: stoken), let next = URL(string: fresh) else { return nil }
            return CloudStreams.Source(url: next, headers: ["User-Agent": Self.userAgent], length: Int(file.size), name: file.name)
        }
    }

    private func previewLink(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async -> String? {
        var parts = URLComponents(string: "https://drive.quark.cn/1/clouddrive/share/sharepage/rich_text/preview")!
        parts.queryItems = [("fid", file.fid), ("fid_token", file.token), ("fr", "h5"), ("pr", "ucpro"), ("pwd_id", share.id), ("stoken", stoken)]
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://vt.quark.cn/", forHTTPHeaderField: "Referer")
        request.setValue("https://vt.quark.cn", forHTTPHeaderField: "Origin")
        request.setValue("null", forHTTPHeaderField: "x-clouddrive-st")
        request.timeoutInterval = 20
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], (answer["code"] as? Int) == 0,
              let link = (answer["data"] as? [String: Any])?["download_url"] as? String, !link.isEmpty else { return nil }
        return link
    }

    /// A share file's own download link, asked of the share rather than of a saved copy, so nothing lands in the
    /// viewer's drive. The link plays as the file itself.
    func playShared(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async throws -> URL {
        let answer = try await call("/file/download?\(query)", body: ["fids": [file.fid], "fids_token": [file.token], "pwd_id": share.id, "stoken": stoken])
        guard let item = (answer["data"] as? [[String: Any]])?.first, let address = item["download_url"] as? String,
              let url = URL(string: address) else {
            throw TVError.unsupported(L10n.text("UC didn't return a link for this shared video."))
        }
        let size = (item["size"] as? NSNumber)?.intValue ?? Int(file.size)
        guard size > 0, CloudFile.playsOriginal(file.name) else { throw CloudFilesError.unsupportedFormat((file.name as NSString).pathExtension) }
        let source = CloudStreams.Source(url: url, headers: cdnHeaders, length: size, name: file.name)
        return CloudStreams.register(source) { [self] in await sharedSource(file, share: share, stoken: stoken, size: size) }
    }

    /// The share file's link asked for again, for the stream's refreshes. The refresh closure is concurrent, so the
    /// JSON answer must stay inside the actor and only the Sendable source crosses it (T532).
    private func sharedSource(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String, size: Int) async -> CloudStreams.Source? {
        guard let answer = try? await call("/file/download?\(query)", body: ["fids": [file.fid], "fids_token": [file.token], "pwd_id": share.id, "stoken": stoken]),
              let item = (answer["data"] as? [[String: Any]])?.first, let address = item["download_url"] as? String,
              let fresh = URL(string: address) else { return nil }
        return CloudStreams.Source(url: fresh, headers: cdnHeaders, length: size, name: file.name)
    }

    /// The transfer folder's id, made when the drive has none yet.
    func transferFolder() async throws -> String {
        if let folder = try await list("0").first(where: { $0.isFolder && $0.name == QuarkShare.transferFolderName }) { return folder.id }
        let answer = try await call("/file?\(query)", body: ["pdir_fid": "0", "file_name": QuarkShare.transferFolderName, "dir_path": "", "dir_init_lock": false])
        guard let fid = (answer["data"] as? [String: Any])?["fid"] as? String, !fid.isEmpty else {
            throw TVError.unsupported(L10n.text("Quark couldn't make the transfer folder."))
        }
        return fid
    }

    /// The copies this app saved, with when (fid to seconds since 1970), so the 24-hour clean-up deletes only those.
    /// Each drive's saved copies are ledgered apart: a UC copy's id means nothing in the Quark drive.
    private var ledgerKey: String { service == .quark ? "quark.transferLedger" : "uc.transferLedger" }
    static let transferLifetime: TimeInterval = 24 * 3600
    nonisolated static func recordTransfer(_ fid: String, key: String) {
        var ledger = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        ledger[fid] = Date().timeIntervalSince1970
        UserDefaults.standard.set(ledger, forKey: key)
    }

    /// Deletes the copies this app saved more than 24 hours ago. Files the viewer put in the folder themselves are
    /// never in the ledger, so they stay. Returns how many were removed.
    @discardableResult
    func purgeExpiredTransfers() async throws -> Int {
        let ledger = UserDefaults.standard.dictionary(forKey: Self.ledgerKey) as? [String: Double] ?? [:]
        let cutoff = Date().timeIntervalSince1970 - Self.transferLifetime
        let due = ledger.filter { $0.value <= cutoff }.map(\.key)
        guard !due.isEmpty else { return 0 }
        _ = try await call("/file/delete?\(query)", body: ["action_type": 2, "filelist": due, "exclude_fids": [String]()])
        var rest = ledger
        for fid in due { rest[fid] = nil }
        UserDefaults.standard.set(rest, forKey: Self.ledgerKey)
        Diagnostics.shared.record(.info, "files", "quark transfer clean-up: deleted \(due.count) copies older than 24h")
        return due.count
    }

    /// Saves one share file into the transfer folder (reusing a copy already there) and returns the copy's id.
    func save(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async throws -> String {
        _ = try? await purgeExpiredTransfers()
        let folder = try await transferFolder()
        if let existing = try await list(folder).first(where: { !$0.isFolder && $0.name == file.name && ($0.size == file.size || file.size == 0) }) { return existing.id }
        let answer = try await call("/share/sharepage/save?\(query)", body: [
            "fid_list": [file.fid], "fid_token_list": [file.token], "to_pdir_fid": folder,
            "pwd_id": share.id, "stoken": stoken, "pdir_fid": "0", "scene": "link"])
        guard let task = (answer["data"] as? [String: Any])?["task_id"] as? String, !task.isEmpty else {
            throw TVError.unsupported(L10n.text("Quark didn't start saving this video."))
        }
        for attempt in 0..<40 {
            let state = try await call("/task?\(query)&task_id=\(task)&retry_index=\(attempt)")
            let data = state["data"] as? [String: Any]
            switch (data?["status"] as? NSNumber)?.intValue ?? 0 {
            case 2:
                if let fid = ((data?["save_as"] as? [String: Any])?["save_as_top_fids"] as? [String])?.first { Self.recordTransfer(fid, key: ledgerKey); return fid }
                if let copy = try await list(folder).first(where: { !$0.isFolder && $0.name == file.name }) { Self.recordTransfer(copy.id, key: ledgerKey); return copy.id }
                throw TVError.unsupported(L10n.text("Quark didn't start saving this video."))
            case 3, 4, 5:
                throw TVError.unsupported((data?["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? L10n.text("Quark couldn't save this video to your drive (is there space left?)."))
            default:
                try await Task.sleep(nanoseconds: 700_000_000)
            }
        }
        throw TVError.unsupported(L10n.text("Quark took too long to save this video."))
    }

    /// Clears the transfer folder's contents (the folder stays). Returns how many items were removed.
    func clearTransfers() async throws -> Int {
        guard let folder = try await list("0").first(where: { $0.isFolder && $0.name == QuarkShare.transferFolderName }) else { return 0 }
        let items = try await list(folder.id)
        guard !items.isEmpty else { return 0 }
        _ = try await call("/file/delete?\(query)", body: ["action_type": 2, "filelist": items.map(\.id), "exclude_fids": [String]()])
        UserDefaults.standard.removeObject(forKey: Self.ledgerKey)
        return items.count
    }
}

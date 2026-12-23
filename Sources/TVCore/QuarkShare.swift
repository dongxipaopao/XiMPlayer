import Compression
import Foundation

/// A Quark share link played by saving the one video into the viewer's own Quark drive, then playing that copy.
/// The saved copies go in one folder (`transferFolderName`) so they can be found and cleared: playing a share
/// uses the viewer's drive space until they clear it.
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
        /// The entry picked inside a `.zip` share file (`fid=` names the archive), when the
        /// share holds its episodes packed in an archive instead of as loose videos.
        var zip: Int?
        /// A UC Drive share (`drive.uc.cn/s/…`), played through the UC account when signed in, else as a guest.
        var uc = false
    }

    /// `https://pan.quark.cn/s/<id>` (optionally `?pwd=…`, `#/list/share`, or our own `fid=` for one file).
    static func address(_ text: String) -> Address? {
        guard let components = URLComponents(string: text), let linkHost = components.host?.lowercased(),
              linkHost == host || ucHosts.contains(linkHost) else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "s", !parts[1].isEmpty, parts[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        let items = components.queryItems ?? []
        return Address(id: parts[1], passcode: items.first { $0.name == "pwd" }?.value ?? "", fid: items.first { $0.name == "fid" }?.value, zip: items.first { $0.name == "zip" }?.value.flatMap(Int.init), uc: linkHost != host)
    }

    /// A share address as an episode-list line: canonical host, the share id
    /// and passcode only. The address as posted often carries a fragment
    /// (`#/list/share`), and `#` is the episode separator — a UC link stored
    /// as posted split into a broken episode and a stray one, so it never
    /// reached the UC play route and its loading never named UC.
    static func lineAddress(_ text: String) -> String? {
        guard let share = address(text) else { return nil }
        var components = URLComponents()
        components.scheme = "https"; components.host = share.uc ? ucHost : host; components.path = "/s/" + share.id
        var items: [URLQueryItem] = []
        if let fid = share.fid { items.append(URLQueryItem(name: "fid", value: fid)) }
        if let zip = share.zip { items.append(URLQueryItem(name: "zip", value: String(zip))) }
        if !share.passcode.isEmpty { items.append(URLQueryItem(name: "pwd", value: share.passcode)) }
        if !items.isEmpty { components.queryItems = items }
        return components.url?.absoluteString
    }

    /// The address of one video inside a share: the share's own address plus the file.
    static func fileAddress(_ share: Address, fid: String, zip: Int? = nil) -> String {
        var components = URLComponents()
        components.scheme = "https"; components.host = share.uc ? ucHost : host; components.path = "/s/" + share.id
        var items = [URLQueryItem(name: "fid", value: fid)]
        if let zip { items.append(URLQueryItem(name: "zip", value: String(zip))) }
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
        /// The folder the file was listed under, when the listing walked into one:
        /// a multi-title collection keeps one folder per title.
        var folder = ""
        /// Parent folder id the file was listed under ("0" = share root).
        var parent = "0"
        /// The drive itself marks it video (`obj_category`/`category`/`file_type`), as tg.js
        /// reads it: shares whose files carry no video extension still list.
        var markedVideo = false
        /// The entry inside this file when it is a `.zip` archive holding the episodes:
        /// `fid` names the archive, this names the video packed in it.
        var zipEntry: Int?
        /// The file itself is a `.zip` archive (its episodes are packed inside).
        var archive: Bool { name.lowercased().hasSuffix(".zip") }
    }

    /// Whether the viewer is signed in to the share's drive, so its saved cookie is used automatically.
    static func signedIn(uc: Bool, accounts: CloudDriveAccounts? = nil) -> Bool {
        let accounts = accounts ?? (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        let cookie = uc ? accounts.ucCookie : accounts.quarkCookie
        return !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The drive that lists a share: a Quark share lists as a guest, a UC share with the viewer's UC sign-in
    /// when there is one and as a guest when there isn't, so an unsigned UC share still expands.
    static func listingDrive(for share: Address, signedIn: Bool) -> QuarkFiles {
        // UC lists as a guest even when signed in: the reference script never logs in, and a
        // stoken issued to the free account makes the download link it unlocks throttled
        // (~190 KB/s) even when the link itself is asked for as a guest.
        share.uc ? QuarkFiles.ucGuest : QuarkFiles.quarkGuest
    }

    /// The drive that plays a share: Quark always starts as a guest — its preview links need no
    /// account and a stale cookie must not break them; the signed-in cookie is only the fallback
    /// for the original link and saving a copy. UC keeps its account-first route.
    static func playDrive(for share: Address, signedIn: Bool) -> QuarkFiles {
        // UC plays as a guest end to end (token, list, download), as the reference script
        // does; the account only enters through the TV-token fallback in `play`.
        if share.uc { return QuarkFiles.ucGuest }
        return QuarkFiles.quarkGuest
    }

    /// Every video in a share (one level of folders deep), in natural name order, capped so a huge share stays a list.
    /// The last listing of a share (stoken + files), so tapping an episode on the detail
    /// page doesn't re-ask the token and re-walk every folder before playing.
    private static let listingCache = ListingCache()
    final class ListingCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (stoken: String, files: [ShareFile], at: Date)] = [:]
        func get(_ key: String) -> (String, [ShareFile])? {
            lock.lock(); defer { lock.unlock() }
            guard let entry = entries[key], Date().timeIntervalSince(entry.at) < 600 else { return nil }
            return (entry.stoken, entry.files)
        }
        func put(_ key: String, stoken: String, files: [ShareFile]) {
            lock.lock(); defer { lock.unlock() }
            entries[key] = (stoken, files, Date())
            if entries.count > 24 { entries.removeValue(forKey: entries.keys.first!) }
        }
    }
    static func cacheKey(_ share: Address) -> String { (share.uc ? "uc:" : "quark:") + share.id }

    /// Share episode -> the copy saved in the viewer's drive, so a replay (or the next
    /// tap) plays the TV original at once instead of saving again.
    private static let savedCopyKey = "quark.savedCopies"
    static func savedCopy(_ key: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: savedCopyKey) as? [String: String])?[key]
    }
    static func rememberSavedCopy(_ key: String, fid: String) {
        var map = UserDefaults.standard.dictionary(forKey: savedCopyKey) as? [String: String] ?? [:]
        map[key] = fid
        if map.count > 300 { map.removeValue(forKey: map.keys.first!) }
        UserDefaults.standard.set(map, forKey: savedCopyKey)
    }

    static func videos(of share: Address, drive: QuarkFiles? = nil, limit: Int = 5000) async throws -> [ShareFile] {
        // R32: listing gets the same fallback play has always had. A guest token
        // refused under the detail page's search concurrency used to settle the
        // share as a one-episode placeholder forever, while the same post opened
        // from the Telegram source (no competing search) expanded fine.
        do {
            return try await listedVideos(of: share, drive: drive ?? listingDrive(for: share, signedIn: signedIn(uc: share.uc)), limit: limit)
        } catch {
            guard drive == nil, !share.uc, signedIn(uc: false) else { throw error }
            Diagnostics.shared.record(.info, "files", "quark share: guest listing refused (\(error.localizedDescription)), listing with the account")
            return try await listedVideos(of: share, drive: QuarkFiles.quark, limit: limit)
        }
    }

    private static func listedVideos(of share: Address, drive: QuarkFiles, limit: Int) async throws -> [ShareFile] {
        let stoken = try await drive.shareToken(share)
        var found: [ShareFile] = []
        var archives: [ShareFile] = []
        var folders: [(fid: String, token: String, name: String)] = [("0", "", "")]
        var depth = 0
        // A short-drama collection holds ten titles of 40–88 episodes in one share:
        // keep them all (the old 200 cap cut it mid-way), grouped by their folder
        // (the title), episodes in natural order inside it.
        while !folders.isEmpty, depth < 6, found.count < limit {
            var next: [(fid: String, token: String, name: String)] = []
            for folder in folders {
                for file in try await drive.shareList(share, stoken: stoken, folder: folder.fid, folderToken: folder.token) {
                    if file.isFolder { next.append((file.fid, file.token, file.name)) }
                    else if file.markedVideo || CloudFile.kind(of: file.name) == .video || CloudFile.isAudioTrack(file.name) {
                        var video = file; video.folder = folder.name; video.parent = folder.fid; found.append(video)
                    } else if file.archive, file.size > 0 {
                        var archive = file; archive.folder = folder.name; archive.parent = folder.fid; archives.append(archive)
                    }
                }
            }
            folders = next; depth += 1
        }
        // No loose videos, but the episodes may be packed in a `.zip` (持械入宋第十二季's
        // share is one folder holding `12.zip` with 143 mp4s inside): read the archive's
        // directory over a range request and list the videos packed in it, so the detail
        // page shows a playlist instead of a bare 「夸克」 placeholder. When the directory
        // can't be read, the archive itself stands as the episode (tapping it retries).
        if found.isEmpty, !archives.isEmpty {
            for archive in archives.prefix(2) {
                if let entries = try? await drive.zipVideoEntries(archive, share: share, stoken: stoken),
                   !entries.isEmpty {
                    found = entries.map { entry in
                        ShareFile(fid: archive.fid, token: archive.token, name: entry.name,
                                  isFolder: false, size: entry.size, folder: archive.folder,
                                  markedVideo: true, zipEntry: entry.index)
                    }
                    break
                }
            }
            if found.isEmpty { found = archives }
        }
        let listed = Array(found.sorted {
            let byFolder = $0.folder.localizedStandardCompare($1.folder)
            return byFolder != .orderedSame ? byFolder == .orderedAscending
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.prefix(limit))
        listingCache.put(cacheKey(share), stoken: stoken, files: listed)
        return listed
    }

    /// Saves one video of a share into the transfer folder and gives the local address that plays it.
    static func play(_ text: String, drive: QuarkFiles? = nil) async throws -> URL {
        guard let share = address(text) else { throw TVError.invalidURL }
        var drive = drive ?? playDrive(for: share, signedIn: signedIn(uc: share.uc))
        // The detail page just listed this share: play the tapped episode straight from
        // that listing instead of asking a fresh token and walking the folders again.
        if let wanted = share.fid,
           let (cachedToken, files) = listingCache.get(cacheKey(share)),
           let file = files.first(where: { $0.fid == wanted && $0.zipEntry == share.zip }) {
            return try await play(file, share: share, stoken: cachedToken, parent: file.parent, drive: drive)
        }
        let stoken: String
        do { stoken = try await drive.shareToken(share) }
        catch {
            // Guest first, always: only when the guest token itself is refused does a
            // signed-in account list the share instead.
            guard !share.uc, signedIn(uc: false) else { throw error }
            Diagnostics.shared.record(.info, "files", "quark share: guest token refused (\(error.localizedDescription)), listing with the account")
            drive = QuarkFiles.quark
            stoken = try await drive.shareToken(share)
        }
        var target: ShareFile?
        var targetParent = "0"
        var folders: [(fid: String, token: String)] = [("0", "")]
        var depth = 0
        while target == nil, !folders.isEmpty, depth < 6 {
            var next: [(fid: String, token: String)] = []
            for folder in folders {
                for file in try await drive.shareList(share, stoken: stoken, folder: folder.fid, folderToken: folder.token) {
                    if file.isFolder { next.append((file.fid, file.token)) }
                    else if let wanted = share.fid { if file.fid == wanted { target = file; targetParent = folder.fid } }
                    else if target == nil, file.markedVideo || CloudFile.kind(of: file.name) == .video || CloudFile.isAudioTrack(file.name) || file.archive { target = file; targetParent = folder.fid }
                }
            }
            folders = next; depth += 1
        }
        guard let file = target else { throw TVError.unsupported(L10n.text("This Quark share has no playable video.")) }
        return try await play(file, share: share, stoken: stoken, parent: targetParent, drive: drive)
    }

    private static func play(_ file: ShareFile, share: Address, stoken: String, parent targetParent: String,
                             drive: QuarkFiles) async throws -> URL {
        // The episodes are packed in a `.zip`: pull the picked entry's compressed bytes
        // over a range request, inflate it into the cache and play that file.
        if file.archive {
            return try await drive.playZipEntry(file, share: share, stoken: stoken, entry: share.zip)
        }
        // A song (a music channel's FLAC/MP3 album) plays as the file itself through the
        // preview/download links below; the video-preview and transcoded routes are for
        // pictures and must never answer for it.
        let audio = CloudFile.isAudioTrack(file.name)
        // A UC share plays straight from the share, with nothing saved to the viewer's drive: the original
        // when it plays as stored, else the drive's transcoded preview (`/file/v2/play`), marked as a copy.
        if share.uc {
            if CloudFile.playsOriginal(file.name) || file.markedVideo {
                // The account's own share download first (R11 order, device-confirmed
                // playable): the full-speed route the known-good scripts use after a
                // UC sign-in. R13 put the TV link first and it throttled to 63 KB/s.
                if signedIn(uc: true) {
                    do {
                        let url = try await QuarkFiles.uc.playShared(file, share: share, stoken: stoken)
                        Diagnostics.shared.record(.info, "files", "uc share: account original ok")
                        return url
                    } catch {
                        Diagnostics.shared.record(.info, "files", "uc share: account original failed (\(error.localizedDescription)), trying guest preview")
                    }
                }
                // Guest rich preview: the original at full size with no sign-in (measured).
                if let url = try await QuarkFiles.ucGuest.playPreview(file, share: share, stoken: stoken, parent: targetParent) {
                    Diagnostics.shared.record(.info, "files", "uc share: guest rich preview original ok")
                    return url
                }
                do {
                    let url = try await QuarkFiles.ucGuest.playShared(file, share: share, stoken: stoken)
                    Diagnostics.shared.record(.info, "files", "uc share: guest original ok")
                    return url
                } catch {
                    Diagnostics.shared.record(.info, "files", "uc share: guest original failed (\(error.localizedDescription)), refreshing the share file and retrying as guest")
                    // As tg.js does (cpRefreshShareFile): a stale stoken/share_fid_token pair
                    // is answered with the membership wall; ask for a fresh token, re-list
                    // the file's folder under it, and download again — still no account.
                    // Two fresh-token cycles, searching the whole share for the file (its
                    // folder may hold over a page, or the parent id may have moved).
                    for cycle in 1...2 {
                        do {
                            let fresh = try await QuarkFiles.ucGuest.shareToken(share)
                            var again = try await QuarkFiles.ucGuest.shareList(share, stoken: fresh, folder: targetParent)
                                .first(where: { $0.fid == file.fid })
                            if again == nil {
                                again = try await videos(of: share, drive: QuarkFiles.ucGuest)
                                    .first(where: { $0.fid == file.fid })
                                // videos() listed under its own token; re-ask so token and
                                // file token are the pair tg.js downloads with.
                                if again != nil {
                                    let pair = try await QuarkFiles.ucGuest.shareToken(share)
                                    if let relisted = try? await QuarkFiles.ucGuest.shareList(share, stoken: pair, folder: targetParent),
                                       let found = relisted.first(where: { $0.fid == file.fid }) {
                                        let url = try await QuarkFiles.ucGuest.playShared(found, share: share, stoken: pair)
                                        Diagnostics.shared.record(.info, "files", "uc share: guest original ok after refresh cycle \(cycle)")
                                        return url
                                    }
                                }
                            }
                            if let again {
                                let url = try await QuarkFiles.ucGuest.playShared(again, share: share, stoken: fresh)
                                Diagnostics.shared.record(.info, "files", "uc share: guest original ok after refresh cycle \(cycle)")
                                return url
                            }
                        } catch {
                            Diagnostics.shared.record(.info, "files", "uc share: guest refresh cycle \(cycle) failed (\(error.localizedDescription))")
                        }
                        try? await Task.sleep(for: .milliseconds(600))
                    }
                }
                // TV sign-in last: its CDN link (dl-*.pds.yun.cn, the UC/Quark drive CDN —
                // yun.cn carries no "uc" in the name) measured 63 KB/s on device in R13,
                // unplayable, while the account/guest routes above played in R11. So TV
                // only stands in when those refuse (membership wall): ask the TV interface
                // for the share file itself (same fid, no save), then a copy saved by an
                // earlier tap, only then save now and play in the same tap.
                if UcTvToken.isSaved {
                    if let tv = try? await UcTvToken.download(file.fid, name: file.name, expectedSize: file.size) {
                        Diagnostics.shared.record(.info, "files", "uc share: tv original direct (no save)")
                        let fid = file.fid
                        return CloudStreams.register(tv, parallel: DriveThreads.uc.count) {
                            try? await UcTvToken.download(fid, name: file.name, expectedSize: file.size)
                        }
                    }
                    if signedIn(uc: true) {
                        do {
                            let key = "uc:\(share.id):\(file.fid)"
                            var saved = Self.savedCopy(key)
                            if let cached = saved,
                               let tv = try? await UcTvToken.download(cached, name: file.name, expectedSize: file.size) {
                                Diagnostics.shared.record(.info, "files", "uc share: tv original from saved copy")
                                return CloudStreams.register(tv, parallel: DriveThreads.uc.count) {
                                    try? await UcTvToken.download(cached, name: file.name, expectedSize: file.size)
                                }
                            }
                            // The file token is only valid with the stoken it was listed
                            // under (guest listing here): re-list its folder under the
                            // account stoken so save gets a matched pair, else UC refuses
                            // the save and the episode ends at the membership message.
                            var saveFile = file; var saveToken = stoken
                            if let accountStoken = try? await QuarkFiles.uc.shareToken(share),
                               let relisted = try? await QuarkFiles.uc.shareList(share, stoken: accountStoken, folder: targetParent)
                                   .first(where: { $0.fid == file.fid }) {
                                saveFile = relisted; saveToken = accountStoken
                            }
                            do {
                                saved = try await QuarkFiles.uc.save(saveFile, share: share, stoken: saveToken)
                            } catch {
                                Diagnostics.shared.record(.info, "files", "uc share: save with account pair failed (\(error.localizedDescription)), retrying guest pair")
                                saved = try await QuarkFiles.uc.save(file, share: share, stoken: stoken)
                            }
                            Self.rememberSavedCopy(key, fid: saved!)
                            if let tv = try await UcTvToken.download(saved!, name: file.name, expectedSize: file.size) {
                                Diagnostics.shared.record(.info, "files", "uc share: tv original after save, same tap")
                                let fid = saved!
                                return CloudStreams.register(tv, parallel: DriveThreads.uc.count) {
                                    try? await UcTvToken.download(fid, name: file.name, expectedSize: file.size)
                                }
                            }
                        } catch {
                            Diagnostics.shared.record(.info, "files", "uc share: tv route failed (\(error.localizedDescription)), trying account / guest routes")
                        }
                    }
                }
                // Last resort is the transcoded preview — never the wall clip: playShared
                // already refuses it, and nothing below hands it to the player. A song has
                // no transcoded preview; its answer is the membership message.
                if audio { throw TVError.unsupported(QuarkFiles.membershipMessage()) }
                let transcoder = signedIn(uc: true) ? QuarkFiles.uc : drive
                do { return try await transcoder.transcodedStream(file.fid, name: file.name, share: share, fileToken: file.token, stoken: stoken) }
                catch {
                    Diagnostics.shared.record(.warning, "files", "uc share: every route failed, transcoded preview: \(error.localizedDescription)")
                    throw TVError.unsupported(QuarkFiles.membershipMessage())
                }
            }
            Diagnostics.shared.record(.info, "files", "uc share: container can't play as stored, using the transcoded preview")
            let transcoder = signedIn(uc: true) ? QuarkFiles.uc : drive
            return try await transcoder.transcodedStream(file.fid, name: file.name, share: share, fileToken: file.token, stoken: stoken)
        }
        // A Quark share plays from the share's own preview link, with no sign-in and nothing saved to a drive.
        // Every level below must use THIS stoken: a file's share_fid_token is only valid with the stoken it was listed
        // under, so asking the share for a fresh stoken here made Quark answer 41020 (token check failed).
        if let url = try await drive.playPreview(file, share: share, stoken: stoken, parent: targetParent) {
            Diagnostics.shared.record(.info, "files", "quark share: level 1 preview link ok")
            return url
        }
        Diagnostics.shared.record(.info, "files", "quark share: level 1 preview not offered, trying guest video preview / download")
        // Still no account: the share's video preview (direct link first) and the guest download link,
        // the routes the reference guest parser uses before any cookie is involved.
        let guestPreview = audio ? (direct: nil, playlist: nil) : await drive.playVideoPreview(file, share: share, stoken: stoken, parent: targetParent)
        if let url = guestPreview.direct {
            Diagnostics.shared.record(.info, "files", "quark share: guest video preview direct link ok")
            return url
        }
        if let url = try? await drive.playShared(file, share: share, stoken: stoken, parent: targetParent) {
            Diagnostics.shared.record(.info, "files", "quark share: guest download link ok")
            return url
        }
        if let url = guestPreview.playlist {
            Diagnostics.shared.record(.info, "files", "quark share: guest video preview playlist ok")
            return url
        }
        // The original preview wasn't offered: the share's own transcoded preview (about 810p HLS) also plays with
        // no sign-in and nothing saved to a drive, so try it before involving an account.
        if !audio, let url = await drive.playSharePreview(file, share: share, stoken: stoken) {
            Diagnostics.shared.record(.info, "files", "quark share: level 1.5 transcoded preview ok (about 810p)")
            return url
        }
        // Still guest: the share's transcoded stream through /file/v2/play, the route UC
        // shares already play by, before any account is involved.
        if !audio, let url = try? await drive.transcodedStream(file.fid, name: file.name, share: share, fileToken: file.token, stoken: stoken) {
            Diagnostics.shared.record(.info, "files", "quark share: guest transcoded stream ok")
            return url
        }
        Diagnostics.shared.record(.info, "files", "quark share: guest routes exhausted, trying the account's direct link")
        // Every guest route ran. Signed out, that is the answer — not a login demand:
        // signing in only adds the save-a-copy route, so say so as an option.
        guard signedIn(uc: false) else {
            throw TVError.unsupported(L10n.text("Every no-sign-in route for this Quark share was tried and none would play. Signing in to Quark under Cloud Drive Accounts adds one more: saving the video to your drive and playing that copy."))
        }
        // No no-save preview at all: the signed-in account asks the share for its download link (still no save).
        let account = QuarkFiles.quark
        do { return try await account.playShared(file, share: share, stoken: stoken, parent: targetParent) }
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
                var folders: [(fid: String, token: String)] = [("0", "")]
                var depth = 0
                while again == nil, !folders.isEmpty, depth < 3 {
                    var next: [(fid: String, token: String)] = []
                    for folder in folders {
                        for item in try await account.shareList(share, stoken: fresh, folder: folder.fid, folderToken: folder.token) {
                            if item.isFolder { next.append((item.fid, item.token)) } else if item.fid == file.fid { again = item }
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
}

extension QuarkShare {
    /// Clears the saved videos from the transfer folder of the signed-in Quark drive.
    public static func clearTransfers() async throws -> Int { try await QuarkFiles.quark.clearTransfers() }
    /// Clears the transfer folder of every drive that saves copies there (Quark, UC).
    /// Only that folder's contents go; a drive not signed in is skipped, a failure is
    /// reported so the caller can retry next time instead of stamping the cleanup done.
    public static func clearAllTransfers() async -> (cleared: Int, failed: Bool, attempted: Bool) {
        var cleared = 0, failed = false, attempted = false
        for (drive, uc) in [(QuarkFiles.quark, false), (QuarkFiles.uc, true)] where signedIn(uc: uc) {
            attempted = true
            do { cleared += try await drive.clearTransfers() }
            catch {
                failed = true
                Diagnostics.shared.record(.warning, "files", "transfer cleanup \(uc ? "uc" : "quark") failed: \(error.localizedDescription)")
            }
        }
        return (cleared, failed, attempted)
    }
    /// Deletes the copies this app saved to the signed-in Quark drive more than 24 hours ago (run at launch and before each save).
    public static func purgeExpiredTransfers() async { _ = try? await QuarkFiles.quark.purgeExpiredTransfers() }
}

extension QuarkFiles {
    func shareToken(_ share: QuarkShare.Address) async throws -> String {
        let answer = try await call("/share/sharepage/token?\(query)", body: ["pwd_id": share.id, "passcode": share.passcode])
        guard let token = (answer["data"] as? [String: Any])?["stoken"] as? String, !token.isEmpty else {
            throw TVError.unsupported(L10n.text("This Quark share is no longer available."))
        }
        return token
    }

    func shareList(_ share: QuarkShare.Address, stoken: String, folder: String, folderToken: String = "") async throws -> [QuarkShare.ShareFile] {
        let token = stoken.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? stoken
        var files: [QuarkShare.ShareFile] = []
        for page in 1...20 {
            // Quark lists through drive-h with ver=2, as tg.js does; drive-pc answers some
            // guest shares with an empty list, leaving the detail page with no episodes.
            let path = service == .uc
                ? "/share/sharepage/detail?\(query)&pwd_id=\(share.id)&stoken=\(token)&pdir_fid=\(folder)&force=0&_page=\(page)&_size=100&_fetch_total=1&_sort=file_type:asc,file_name:asc"
                : "/share/sharepage/detail?\(query)&ver=2&pwd_id=\(share.id)&stoken=\(token)&pdir_fid=\(folder)&force=0&_page=\(page)&_size=200&_fetch_total=1&_sort=file_type:asc,file_name:asc"
            let answer = try await call(path)
            let items = ((answer["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
            files += items.compactMap { item in
                guard let fid = item["fid"] as? String, let name = item["file_name"] as? String else { return nil }
                var file = QuarkShare.ShareFile(fid: fid, token: item["share_fid_token"] as? String ?? "", name: name,
                                            isFolder: (item["dir"] as? Bool) ?? ((item["dir"] as? NSNumber)?.intValue == 1),
                                            size: (item["size"] as? NSNumber)?.int64Value ?? 0)
                file.markedVideo = (item["obj_category"] as? String) == "video"
                    || (item["category"] as? NSNumber)?.intValue == 1 || (item["category"] as? String) == "1"
                    || ((item["file_type"] as? String)?.contains("video") ?? false)
                return file
            }
            let total = ((answer["metadata"] as? [String: Any])?["_total"] as? Int) ?? files.count
            if items.isEmpty || files.count >= total { break }
        }
        return files
    }

    /// The archive file's own download address and the headers its CDN wants: Quark's
    /// guest rich-preview link first (no account, range reads allowed), the share
    /// download link as the fallback; UC the other way round, as it plays.
    func archiveSource(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async throws -> (url: URL, headers: [String: String]) {
        if service == .quark, let link = await previewLink(file, share: share, stoken: stoken), let url = URL(string: link) {
            return (url, ["User-Agent": Self.userAgent])
        }
        var body: [String: Any] = ["fids": [file.fid], "fids_token": [file.token], "pwd_id": share.id,
                                   "stoken": service == .uc ? Self.urlSafeToken(stoken) : stoken]
        if service == .uc { body["speedup_session"] = "" }
        let answer = try await call("/file/download?\(query)", body: body)
        let items = (answer["data"] as? [[String: Any]]) ?? []
        if let item = items.first(where: { ($0["fid"] as? String) == file.fid }) ?? (items.count == 1 ? items.first : nil),
           let address = item["download_url"] as? String, let url = URL(string: address) {
            return (url, shareHeaders(url))
        }
        if service == .uc, let link = await previewLink(file, share: share, stoken: stoken), let url = URL(string: link) {
            return (url, ["User-Agent": Self.userAgent])
        }
        throw TVError.unsupported(L10n.text("This share's archive couldn't be opened. Try again, or play another line."))
    }

    /// The videos packed in a `.zip` share file, from its central directory alone:
    /// one range read of the archive's tail, no episode bytes fetched.
    func zipVideoEntries(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async throws -> [ZipShare.Entry] {
        let source = try await archiveSource(file, share: share, stoken: stoken)
        let entries = try await ZipShare.entries(url: source.url, headers: source.headers, size: file.size)
        return entries.filter { (CloudFile.kind(of: $0.name) == .video || CloudFile.isAudioTrack($0.name)) && !$0.name.hasPrefix("__MACOSX/")
            && !($0.name as NSString).lastPathComponent.hasPrefix("._") }
    }

    /// One video packed in a `.zip` share file: its compressed bytes are range-read,
    /// inflated into the cache (reused on the next play) and played as a local file.
    func playZipEntry(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String, entry picked: Int?) async throws -> URL {
        let source = try await archiveSource(file, share: share, stoken: stoken)
        let entries = try await ZipShare.entries(url: source.url, headers: source.headers, size: file.size)
        let videos = entries.filter { (CloudFile.kind(of: $0.name) == .video || CloudFile.isAudioTrack($0.name)) && !$0.name.hasPrefix("__MACOSX/")
            && !($0.name as NSString).lastPathComponent.hasPrefix("._") }
        guard let entry = picked.flatMap({ index in entries.first { $0.index == index } }) ?? videos.first else {
            throw TVError.unsupported(L10n.text("This share's archive holds no video to play."))
        }
        Diagnostics.shared.record(.info, "files", "zip share: playing \(entry.name) (\(entry.size) bytes) from \(file.name)")
        return try await ZipShare.extract(entry, url: source.url, headers: source.headers,
                                          cacheKey: "\(share.id)-\(file.fid)-\(entry.index)")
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
        // A transcoded preview, not the file itself: marked so the player can say so.
        return CloudStreams.markCopy(CloudStreams.registerPlaylist(playlist, headers: ["User-Agent": Self.userAgent]))
    }


    /// A fresh stoken and the file re-listed under it: the pair captured when playback
    /// started expires with the CDN link, so a refresh that reuses them is refused
    /// ("link expired") and playback stops until the episode is reopened.
    func refreshedShareFile(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, parent: String) async -> (QuarkShare.ShareFile, String)? {
        guard let fresh = try? await shareToken(share),
              let relisted = try? await shareList(share, stoken: fresh, folder: parent),
              let again = relisted.first(where: { $0.fid == file.fid }) else { return nil }
        return (again, fresh)
    }

    /// The share's video preview as a guest, tried on each host/fr the reference parser uses: a direct
    /// (non-playlist) link when offered, else the playlist. No account, nothing saved.
    func playVideoPreview(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String, parent: String = "0") async -> (direct: URL?, playlist: URL?) {
        guard file.size > 0, CloudFile.playsOriginal(file.name) else { return (nil, nil) }
        var playlist: URL?
        for (base, fr, site) in [("https://drive.quark.cn/1/clouddrive", "h5", "https://vt.quark.cn"),
                                  ("https://drive.quark.cn/1/clouddrive", "pc", "https://pan.quark.cn"),
                                  ("https://drive-h.quark.cn/1/clouddrive", "h5", "https://pan.quark.cn")] {
            var parts = URLComponents(string: base + "/share/sharepage/video/preview")!
            parts.queryItems = [("fid", file.fid), ("fid_token", file.token), ("fr", fr), ("pr", "ucpro"),
                                ("pwd_id", share.id), ("stoken", stoken),
                                ("resolution", "low,normal,high,super,2k,4k"), ("supports", "fmp4,m3u8,dolby_vision")]
                .map { URLQueryItem(name: $0.0, value: $0.1) }
            guard let url = parts.url else { continue }
            var request = URLRequest(url: url)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(site + "/", forHTTPHeaderField: "Referer")
            request.setValue(site, forHTTPHeaderField: "Origin")
            request.setValue("null", forHTTPHeaderField: "x-clouddrive-st")
            request.timeoutInterval = 15
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (answer["code"] as? Int) == 0 else { continue }
            for link in Self.links(in: answer["data"]) {
                guard link.contains("drive.quark.cn") || link.contains("dl-c-"), let found = URL(string: link) else { continue }
                if link.lowercased().contains(".m3u8") {
                    if playlist == nil { playlist = CloudStreams.markCopy(CloudStreams.registerPlaylist(found, headers: ["User-Agent": Self.userAgent])) }
                } else {
                    let source = CloudStreams.Source(url: found, headers: ["User-Agent": Self.userAgent], length: Int(file.size), name: file.name)
                    return (CloudStreams.register(source) { [self] in
                        if let fresh = await videoPreviewDirect(file, share: share, stoken: stoken) {
                            return CloudStreams.Source(url: fresh, headers: ["User-Agent": Self.userAgent], length: Int(file.size), name: file.name)
                        }
                        guard let (again, token) = await refreshedShareFile(file, share: share, parent: parent),
                              let fresh = await videoPreviewDirect(again, share: share, stoken: token) else { return nil }
                        return CloudStreams.Source(url: fresh, headers: ["User-Agent": Self.userAgent], length: Int(file.size), name: file.name)
                    }, playlist)
                }
            }
        }
        return (nil, playlist)
    }

    /// Just the direct link from the guest video preview, for the stream's refreshes.
    private func videoPreviewDirect(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async -> URL? {
        // Re-asking the preview registers nothing new here: the direct CDN link is read from the answer.
        for (base, fr, site) in [("https://drive.quark.cn/1/clouddrive", "h5", "https://vt.quark.cn"),
                                  ("https://drive.quark.cn/1/clouddrive", "pc", "https://pan.quark.cn"),
                                  ("https://drive-h.quark.cn/1/clouddrive", "h5", "https://pan.quark.cn")] {
            var parts = URLComponents(string: base + "/share/sharepage/video/preview")!
            parts.queryItems = [("fid", file.fid), ("fid_token", file.token), ("fr", fr), ("pr", "ucpro"),
                                ("pwd_id", share.id), ("stoken", stoken),
                                ("resolution", "low,normal,high,super,2k,4k"), ("supports", "fmp4,m3u8,dolby_vision")]
                .map { URLQueryItem(name: $0.0, value: $0.1) }
            guard let url = parts.url else { continue }
            var request = URLRequest(url: url)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(site + "/", forHTTPHeaderField: "Referer")
            request.setValue(site, forHTTPHeaderField: "Origin")
            request.setValue("null", forHTTPHeaderField: "x-clouddrive-st")
            request.timeoutInterval = 15
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (answer["code"] as? Int) == 0 else { continue }
            for link in Self.links(in: answer["data"]) where (link.contains("drive.quark.cn") || link.contains("dl-c-")) && !link.lowercased().contains(".m3u8") {
                if let found = URL(string: link) { return found }
            }
        }
        return nil
    }

    private static func links(in value: Any?) -> [String] {
        switch value {
        case let text as String: return text.hasPrefix("http") ? [text] : []
        case let list as [Any]: return list.flatMap { links(in: $0) }
        case let dict as [String: Any]: return dict.values.flatMap { links(in: $0) }
        default: return []
        }
    }

    /// The share's preview link for the original file. It needs no account and nothing lands in any drive; the CDN
    /// only wants an ordinary browser user agent. nil when the share doesn't offer one.
    func playPreview(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String, parent: String = "0") async throws -> URL? {
        // Formats the device can't play as the file itself fall through to the later steps (the saved copy is transcoded).
        guard file.size > 0, CloudFile.playsOriginal(file.name) || file.markedVideo else { return nil }
        guard let first = await previewLink(file, share: share, stoken: stoken), let url = URL(string: first) else { return nil }
        let uc = service == .uc
        let headers = uc ? shareHeaders(url) : ["User-Agent": Self.userAgent]
        if uc {
            if await probedLink(url, headers: headers).refused { return nil }
        }
        let source = CloudStreams.Source(url: url, headers: headers, length: Int(file.size), name: file.name)
        return CloudStreams.register(source, parallel: uc ? DriveThreads.uc.count : nil) { [self] in
            if let fresh = await previewLink(file, share: share, stoken: stoken), let next = URL(string: fresh) {
                return CloudStreams.Source(url: next, headers: uc ? ["User-Agent": Self.ucUserAgent, "Referer": next.absoluteString + "\\", "Accept-Encoding": "identity"] : headers, length: Int(file.size), name: file.name)
            }
            guard let (again, token) = await refreshedShareFile(file, share: share, parent: parent),
                  let fresh = await previewLink(again, share: share, stoken: token), let next = URL(string: fresh) else { return nil }
            return CloudStreams.Source(url: next, headers: uc ? ["User-Agent": Self.ucUserAgent, "Referer": next.absoluteString + "\\", "Accept-Encoding": "identity"] : headers, length: Int(file.size), name: file.name)
        }
    }

    private func previewLink(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String) async -> String? {
        // UC's guest file/download and file/v2/play now refuse outright ("require login
        // [pc web guest only allows single image]", measured 2026-12-19), but its
        // rich_text/preview still hands a guest the original file's download_url at full
        // size — the same endpoint Quark shares play by, on UC's pc-api host.
        let uc = service == .uc
        var parts = URLComponents(string: uc
            ? "https://pc-api.uc.cn/1/clouddrive/share/sharepage/rich_text/preview"
            : "https://drive.quark.cn/1/clouddrive/share/sharepage/rich_text/preview")!
        parts.queryItems = [("fid", file.fid), ("fid_token", file.token), ("fr", uc ? "pc" : "h5"),
                            ("pr", uc ? "UCBrowser" : "ucpro"), ("pwd_id", share.id), ("stoken", stoken)]
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue(uc ? "https://drive.uc.cn" : "https://vt.quark.cn/", forHTTPHeaderField: "Referer")
        if !uc {
            request.setValue("https://vt.quark.cn", forHTTPHeaderField: "Origin")
            request.setValue("null", forHTTPHeaderField: "x-clouddrive-st")
        }
        request.timeoutInterval = 20
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], (answer["code"] as? Int) == 0,
              let link = (answer["data"] as? [String: Any])?["download_url"] as? String, !link.isEmpty else { return nil }
        if let size = ((answer["data"] as? [String: Any])?["size"] as? NSNumber)?.int64Value,
           file.size > 0, size > 0, size < file.size / 2 { return nil }
        return link
    }

    /// The membership wall, naming the UC step that's missing: the account, or its TV token.
    static func membershipMessage() -> String {
        if !QuarkShare.signedIn(uc: true) {
            return L10n.text("This UC share needs a membership to play as it is. Sign in to UC under Cloud Drive Accounts (account first, then the TV token) and try again, or play another source.")
        }
        if !UcTvToken.isSaved {
            return L10n.text("You're signed in to UC, but the TV token (step 2) is missing, so this share asks for a membership. Get the TV token under Settings, Cloud Drive Accounts, UC, then play again, or choose another source.")
        }
        return L10n.text("This UC share still asks for a membership with the TV sign-in saved. The saved TV sign-in may be stale (older versions bound it to the wrong device): get the UC TV token again under Settings, Cloud Drive Accounts, UC, then play again, or choose another source.")
    }

    /// A share file's own download link, asked of the share rather than of a saved copy, so nothing lands in the
    /// viewer's drive. The link plays as the file itself.
    /// Playback headers for a share download link. UC's CDN wants the desktop client's UA
    /// and the download address itself (plus a backslash) as Referer, as the reference
    /// script sends; anything else is throttled to a trickle.
    /// tg.js sends the stoken url-safe (+/ -> -_) in download/save bodies.
    static func urlSafeToken(_ token: String) -> String {
        token.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    func shareHeaders(_ url: URL) -> [String: String] {
        service == .uc
            ? ["User-Agent": Self.ucUserAgent, "Referer": url.absoluteString + "\\", "Accept-Encoding": "identity"]
            : cdnHeaders
    }

    func playShared(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String, parent: String = "0") async throws -> URL {
        var body: [String: Any] = ["fids": [file.fid], "fids_token": [file.token], "pwd_id": share.id,
                                   "stoken": service == .uc ? Self.urlSafeToken(stoken) : stoken]
        if service == .uc { body["speedup_session"] = "" }
        let answer = try await call("/file/download?\(query)", body: body)
        let items = (answer["data"] as? [[String: Any]]) ?? []
        guard let item = items.first(where: { ($0["fid"] as? String) == file.fid }) ?? (items.count == 1 ? items.first : nil),
              let address = item["download_url"] as? String, let url = URL(string: address) else {
            throw TVError.unsupported(L10n.text("UC didn't return a link for this shared video."))
        }
        var size = (item["size"] as? NSNumber)?.intValue ?? Int(file.size)
        guard CloudFile.playsOriginal(file.name) else { throw CloudFilesError.unsupportedFormat((file.name as NSString).pathExtension) }
        // A share the account may not play answers with a short membership-wall video
        // ("请使用UC浏览器播放或开通UC网盘会员") instead of refusing: its size gives it away,
        // a fraction of the real file. Never hand that to the player as the episode.
        if file.size > 0, Int64(size) < file.size / 2 {
            Diagnostics.shared.record(.warning, "files", "share download is \(size) of \(file.size) bytes: membership wall, not the video")
            throw TVError.unsupported(Self.membershipMessage())
        }
        // The wall can also claim the real size in JSON while serving a short clip: ask the
        // CDN for the first bytes and compare its Content-Range total with the file's size.
        // A probe that itself fails proves nothing and never blocks playback.
        // Probe always: it catches the wall and supplies the length when the JSON omits
        // it (a zero-length source is a black screen, not a video).
        let probe = await probedLink(url, headers: shareHeaders(url))
        let probed = probe.length
        if service == .uc, probe.refused {
            throw TVError.unsupported(L10n.text("UC's normal original link was refused by its CDN."))
        }
        if let total = probed {
            if file.size > 0, total < file.size / 2 {
                Diagnostics.shared.record(.warning, "files", "share CDN serves \(total) of \(file.size) bytes: membership wall, not the video")
                throw TVError.unsupported(Self.membershipMessage())
            }
            if size <= 0 { size = Int(total) }
        }
        guard size > 0 else { throw TVError.unsupported(L10n.text("UC didn't return a link for this shared video.")) }
        let length = size
        let source = CloudStreams.Source(url: url, headers: shareHeaders(url), length: length, name: file.name)
        return CloudStreams.register(source, parallel: service == .uc ? DriveThreads.uc.count : nil) {
            [self] in await sharedSource(file, share: share, stoken: stoken, size: length, parent: parent)
        }
    }

    /// The total length the CDN claims for a download link, from a range probe that also reads
    /// the bytes: a link the CDN refuses (or never answers) is reported through `refused`, so the
    /// caller can fall to the next route (guest preview, then the TV-token original — the route
    /// spiders call UC原画（无限）, which plays while this normal link fails) instead of handing
    /// the player a dead address. A slow answer with bytes still counts as alive.
    func probedLength(_ url: URL, headers: [String: String]) async -> Int64? {
        await probedLink(url, headers: headers).length
    }

    func probedLink(_ url: URL, headers: [String: String]) async -> (length: Int64?, refused: Bool) {
        var request = URLRequest(url: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        request.timeoutInterval = 6
        let probeSession = URLSession(configuration: .ephemeral)
        guard let (data, response) = try? await probeSession.data(for: request),
              let http = response as? HTTPURLResponse else { return (nil, true) }
        if [401, 403, 404, 410, 412].contains(http.statusCode) || data.isEmpty {
            Diagnostics.shared.record(.warning, "files", "share CDN probe status=\(http.statusCode) bytes=\(data.count) host=\(url.host() ?? "-")")
            return (nil, true)
        }
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last.flatMap({ Int64($0) }) { return (total, false) }
        return (http.expectedContentLength > 0 && http.statusCode == 200 ? http.expectedContentLength : nil, false)
    }

    /// The share file's link asked for again, for the stream's refreshes. The refresh closure is concurrent, so the
    /// JSON answer must stay inside the actor and only the Sendable source crosses it (T532).
    private func sharedSource(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String, size: Int, parent: String = "0") async -> CloudStreams.Source? {
        if let source = await sharedSourceOnce(file, share: share, stoken: stoken, size: size) { return source }
        guard let (again, token) = await refreshedShareFile(file, share: share, parent: parent) else { return nil }
        return await sharedSourceOnce(again, share: share, stoken: token, size: size)
    }

    private func sharedSourceOnce(_ file: QuarkShare.ShareFile, share: QuarkShare.Address, stoken: String, size: Int) async -> CloudStreams.Source? {
        var body: [String: Any] = ["fids": [file.fid], "fids_token": [file.token], "pwd_id": share.id,
                                   "stoken": service == .uc ? Self.urlSafeToken(stoken) : stoken]
        if service == .uc { body["speedup_session"] = "" }
        guard let answer = try? await call("/file/download?\(query)", body: body),
              let item = (answer["data"] as? [[String: Any]])?.first, let address = item["download_url"] as? String,
              let fresh = URL(string: address) else { return nil }
        return CloudStreams.Source(url: fresh, headers: shareHeaders(fresh), length: size, name: file.name)
    }

    /// The transfer folder's id, made when the drive has none yet.
    func transferFolder() async throws -> String {
        if let cachedTransferFolder { return cachedTransferFolder }
        if let folder = try await list("0").first(where: { $0.isFolder && $0.name == QuarkShare.transferFolderName }) {
            cachedTransferFolder = folder.id; return folder.id
        }
        let answer = try await call("/file?\(query)", body: ["pdir_fid": "0", "file_name": QuarkShare.transferFolderName, "dir_path": "", "dir_init_lock": false])
        guard let fid = (answer["data"] as? [String: Any])?["fid"] as? String, !fid.isEmpty else {
            throw TVError.unsupported(L10n.text("%@ couldn't make the transfer folder.", name))
        }
        cachedTransferFolder = fid
        return fid
    }

    /// The copies this app saved, with when (fid to seconds since 1970), so the 24-hour clean-up deletes only those.
    private static let ledgerKey = "quark.transferLedger"
    static let transferLifetime: TimeInterval = 24 * 3600
    nonisolated static func recordTransfer(_ fid: String) {
        var ledger = UserDefaults.standard.dictionary(forKey: ledgerKey) as? [String: Double] ?? [:]
        ledger[fid] = Date().timeIntervalSince1970
        UserDefaults.standard.set(ledger, forKey: ledgerKey)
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
        // Expired-copy clean-up only when something is actually due: it cost two extra
        // round trips on every tap before playback could start.
        let ledger = UserDefaults.standard.dictionary(forKey: Self.ledgerKey) as? [String: Double] ?? [:]
        if ledger.values.contains(where: { $0 <= Date().timeIntervalSince1970 - Self.transferLifetime }) {
            _ = try? await purgeExpiredTransfers()
        }
        let folder = try await transferFolder()
        if let existing = try await list(folder).first(where: { !$0.isFolder && $0.name == file.name && ($0.size == file.size || file.size == 0) }) { return existing.id }
        let answer = try await call("/share/sharepage/save?\(query)", body: [
            "fid_list": [file.fid], "fid_token_list": [file.token], "to_pdir_fid": folder,
            "pwd_id": share.id, "stoken": stoken, "pdir_fid": "0", "scene": "link"])
        guard let task = (answer["data"] as? [String: Any])?["task_id"] as? String, !task.isEmpty else {
            throw TVError.unsupported(L10n.text("%@ didn't start saving this video.", name))
        }
        for attempt in 0..<120 {
            let state = try await call("/task?\(query)&task_id=\(task)&retry_index=\(attempt)")
            let data = state["data"] as? [String: Any]
            switch (data?["status"] as? NSNumber)?.intValue ?? 0 {
            case 2:
                if let fid = ((data?["save_as"] as? [String: Any])?["save_as_top_fids"] as? [String])?.first { Self.recordTransfer(fid); return fid }
                if let copy = try await list(folder).first(where: { !$0.isFolder && $0.name == file.name }) { Self.recordTransfer(copy.id); return copy.id }
                throw TVError.unsupported(L10n.text("%@ didn't start saving this video.", name))
            case 3, 4, 5:
                throw TVError.unsupported((data?["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? L10n.text("%@ couldn't save this video to your drive (is there space left?).", name))
            default:
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        throw TVError.unsupported(L10n.text("%@ took too long to save this video.", name))
    }

    /// Clears the transfer folder's contents (the folder stays, nothing outside it is touched).
    /// Returns how many items were removed. Deleted in batches so `progress` can report
    /// (done, total); a failed batch does not stop the rest, and the throw at the end says how
    /// many went and why the first batch failed (`CloudFilesError.clearFailed`).
    func clearTransfers(progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> Int {
        guard let folder = CloudFiles.transferFolder(in: try await list("0")) else { return 0 }
        let items = CloudFiles.clearableItems(try await list(folder.id), in: folder,
                                              drive: service == .uc ? .uc : .quark)
        guard !items.isEmpty else { return 0 }
        await progress(0, items.count)
        var cleared = 0, failure: String?
        for start in stride(from: 0, to: items.count, by: 50) {
            let batch = Array(items[start..<min(start + 50, items.count)])
            do {
                _ = try await call("/file/delete?\(query)",
                                   body: ["action_type": 2, "filelist": batch.map(\.id), "exclude_fids": [String]()])
                cleared += batch.count
            } catch { if failure == nil { failure = error.localizedDescription } }
            await progress(min(start + batch.count, items.count), items.count)
        }
        if let failure, cleared < items.count {
            throw CloudFilesError.clearFailed(cleared: cleared, total: items.count, reason: failure)
        }
        UserDefaults.standard.removeObject(forKey: Self.ledgerKey)
        return cleared
    }
}

/// Every two days the transfer folders are emptied on their own, so saved copies never fill
/// a drive: only the `XiMPlayer转存` folders' contents, never anything else. A drive not
/// signed in, or a cleanup that fails, is skipped silently and retried at the next launch
/// (the stamp only moves when every signed-in drive cleared).
public enum TransferCleanup {
    public static let enabledKey = "transferCleanup.enabled"
    public static let lastKey = "transferCleanup.lastCleared"
    public static let interval: TimeInterval = 2 * 24 * 3600

    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
    public static var lastCleared: Date? {
        get { UserDefaults.standard.object(forKey: lastKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: lastKey) }
    }
    public static func isDue(now: Date = Date()) -> Bool {
        guard isEnabled else { return false }
        guard let last = lastCleared else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    /// At launch: clears when due. Silent either way.
    public static func runIfDue(now: Date = Date()) async {
        guard isDue(now: now) else { return }
        await clear(now: now)
    }

    /// Clears now (the settings button, or `runIfDue`); stamps the time only when every
    /// signed-in drive cleared. Returns how many items went.
    @discardableResult
    public static func clear(now: Date = Date()) async -> Int {
        let result = await QuarkShare.clearAllTransfers()
        if result.attempted, !result.failed { lastCleared = now }
        if result.cleared > 0 {
            Diagnostics.shared.record(.info, "files", "transfer cleanup cleared \(result.cleared) items")
        }
        return result.cleared
    }
}

/// A `.zip` archive sitting in a drive share, read over range requests: the central
/// directory from the archive's tail lists the packed videos, and one entry's
/// compressed bytes inflate into the cache to play. Shares that pack a whole season
/// into one zip (持械入宋第十二季: `12.zip`, 143 mp4s) otherwise show no playlist.
enum ZipShare {
    struct Entry: Equatable {
        let index: Int
        let name: String
        let method: Int
        let compressedSize: Int64
        let size: Int64
        let localOffset: Int64
    }

    /// Every entry in the archive, from its central directory. The tail read covers
    /// the directory of a season pack; a bigger directory is fetched on its own.
    static func entries(url: URL, headers: [String: String], size: Int64) async throws -> [Entry] {
        guard size > 22 else { throw TVError.unsupported(L10n.text("This share's archive couldn't be opened. Try again, or play another line.")) }
        let tail = min(size, 1 << 18)
        var data = try await range(url, headers: headers, from: size - tail, count: tail)
        var base = size - Int64(data.count)
        guard let directory = centralDirectory(in: data, base: base) else {
            throw TVError.unsupported(L10n.text("This share's archive couldn't be opened. Try again, or play another line."))
        }
        if directory.offset < base {
            data = try await range(url, headers: headers, from: directory.offset, count: directory.size)
            base = directory.offset
        }
        return parse(data, base: base, offset: directory.offset, count: directory.count)
    }

    /// The central directory's place, from the end-of-central-directory record.
    static func centralDirectory(in data: Data, base: Int64) -> (offset: Int64, size: Int64, count: Int)? {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { at >= 0 && at + 1 < bytes.count ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : 0 }
        func u32(_ at: Int) -> Int64 { Int64(u16(at)) | Int64(u16(at + 2)) << 16 }
        var position = bytes.count - 22
        while position >= max(0, bytes.count - 65_557) {
            if u32(position) == 0x0605_4b50 {
                let count = u16(position + 10), size = u32(position + 12), offset = u32(position + 16)
                // Zip64 archives (over 4 GiB or 65535 entries) are not read here.
                guard count > 0, count < 0xFFFF, size > 0, size < 0xFFFF_FFFF, offset < 0xFFFF_FFFF else { return nil }
                return (offset, size, count)
            }
            position -= 1
        }
        return nil
    }

    static func parse(_ data: Data, base: Int64, offset: Int64, count: Int) -> [Entry] {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { at >= 0 && at + 1 < bytes.count ? Int(bytes[at]) | Int(bytes[at + 1]) << 8 : 0 }
        func u32(_ at: Int) -> Int64 { Int64(u16(at)) | Int64(u16(at + 2)) << 16 }
        var cursor = Int(offset - base)
        var found: [Entry] = []
        for index in 0..<count {
            guard cursor >= 0, cursor + 46 <= bytes.count, u32(cursor) == 0x0201_4b50 else { break }
            let method = u16(cursor + 10), compressed = u32(cursor + 20), size = u32(cursor + 24)
            let nameLength = u16(cursor + 28), extra = u16(cursor + 30), comment = u16(cursor + 32)
            let local = u32(cursor + 42)
            let nameBytes = Array(bytes[min(bytes.count, cursor + 46)..<min(bytes.count, cursor + 46 + nameLength)])
            let name = String(bytes: nameBytes, encoding: .utf8)
                ?? String(bytes: nameBytes, encoding: .init(rawValue: 0x8000_0421)) // GBK
                ?? String(decoding: nameBytes, as: UTF8.self)
            cursor += 46 + nameLength + extra + comment
            guard !name.hasSuffix("/"), size > 0, compressed > 0,
                  size < 0xFFFF_FFFF, compressed < 0xFFFF_FFFF, local < 0xFFFF_FFFF else { continue }
            found.append(Entry(index: index, name: (name as NSString).lastPathComponent, method: method,
                               compressedSize: compressed, size: size, localOffset: local))
        }
        return found
    }

    /// Inflate one entry into the cache and give its file. A copy already there at
    /// the entry's size plays again without another download.
    static func extract(_ entry: Entry, url: URL, headers: [String: String], cacheKey: String) async throws -> URL {
        guard entry.method == 0 || entry.method == 8, entry.size <= 512 << 20 else {
            throw TVError.unsupported(L10n.text("This episode is packed in a way that can't be opened here. Play another line."))
        }
        let folder = URL.cachesDirectory.appending(path: "ximplayer-zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: cacheKey + "-" + entry.name)
        if let held = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber,
           held.int64Value == entry.size {
            return file
        }
        // The local header repeats the name and may carry a longer extra field than
        // the central directory's, so the data's start is read from the archive.
        let head = try await range(url, headers: headers, from: entry.localOffset, count: 30)
        let headBytes = [UInt8](head)
        func u16(_ at: Int) -> Int { at + 1 < headBytes.count ? Int(headBytes[at]) | Int(headBytes[at + 1]) << 8 : 0 }
        guard headBytes.count >= 30, headBytes[0] == 0x50, headBytes[1] == 0x4B, headBytes[2] == 3, headBytes[3] == 4 else {
            throw TVError.unsupported(L10n.text("This share's archive couldn't be opened. Try again, or play another line."))
        }
        let start = entry.localOffset + 30 + Int64(u16(26)) + Int64(u16(28))
        let packed = try await range(url, headers: headers, from: start, count: entry.compressedSize, parallel: true)
        guard Int64(packed.count) == entry.compressedSize else {
            throw TVError.unsupported(L10n.text("This episode didn't finish downloading from the archive. Try again."))
        }
        let opened: Data
        if entry.method == 0 {
            opened = packed
        } else {
            var output = Data(count: Int(entry.size))
            let written = output.withUnsafeMutableBytes { target in
                packed.withUnsafeBytes { source in
                    compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, Int(entry.size),
                                              source.bindMemory(to: UInt8.self).baseAddress!, packed.count,
                                              nil, COMPRESSION_ZLIB)
                }
            }
            guard written == Int(entry.size) else {
                throw TVError.unsupported(L10n.text("This episode couldn't be unpacked from the archive. Try again, or play another line."))
            }
            opened = output
        }
        try opened.write(to: file, options: .atomic)
        return file
    }

    /// Bytes at a place in the archive. A big entry is pulled in parallel pieces,
    /// as a drive caps each connection; the directory and headers go in one read,
    /// retried once — a guest CDN link sometimes stalls its first answer.
    static func range(_ url: URL, headers: [String: String], from: Int64, count: Int64, parallel: Bool = false) async throws -> Data {
        if parallel, count > 8 << 20 {
            let pieces = 4
            let piece = (count + Int64(pieces) - 1) / Int64(pieces)
            return try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for index in 0..<pieces {
                    let start = from + Int64(index) * piece
                    let length = min(piece, from + count - start)
                    if length <= 0 { continue }
                    group.addTask { (index, try await range(url, headers: headers, from: start, count: length)) }
                }
                var parts: [Int: Data] = [:]
                for try await (index, data) in group { parts[index] = data }
                var joined = Data()
                for index in 0..<pieces { if let part = parts[index] { joined += part } }
                return joined
            }
        }
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                var request = URLRequest(url: url)
                for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
                request.setValue("bytes=\(from)-\(from + count - 1)", forHTTPHeaderField: "Range")
                request.timeoutInterval = 60
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 206 { return data }
                if status == 200, Int64(data.count) >= from + count {
                    return data.subdata(in: Int(from)..<Int(from + count))
                }
                throw TVError.unsupported(L10n.text("This share's archive couldn't be opened. Try again, or play another line."))
            } catch {
                lastError = error
                if attempt == 0 { try? await Task.sleep(for: .milliseconds(600)) }
            }
        }
        throw lastError ?? TVError.unsupported(L10n.text("This share's archive couldn't be opened. Try again, or play another line."))
    }
}

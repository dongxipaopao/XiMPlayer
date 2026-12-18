import CryptoKit
import Foundation

/// A Xunlei Drive share (`pan.xunlei.com/s/<id>?pwd=…`). Listing works as a guest: a captcha token
/// signed the Android app's way (the algorithm chain AList's thunder driver documents) opens
/// `/drive/v1/share`, and folders drill down through `/drive/v1/share/detail`, three levels deep.
/// Playing needs the viewer's own Xunlei sign-in (Cloud Drive Accounts) — no membership: the file is
/// restored into their drive and its original link plays; only Xunlei's own 1080p+ cloud playback is
/// a membership feature, which this doesn't use.
public enum XunleiShare {
    static let clientID = "Xp6vsxz_7IYVw2BB"
    static let clientSecret = "Xp6vsy4tN9toTVdMSpomVdXpRmES"
    static let clientVersion = "8.31.0.9726"
    static let packageName = "com.xunlei.downloadprovider"
    static let algorithms = ["9uJNVj/wLmdwKrJaVj/omlQ", "Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf", "Eb+L7Ce+Ej48u", "jKY0",
                             "ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd", "wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK",
                             "gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O", "5IiCoM9B1/788ntB",
                             "P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf", "+oK0AN"]
    static var agent: String {
        "ANDROID-\(packageName)/\(clientVersion) netWorkType/5G appid/40 deviceName/Xiaomi_M2004j7ac "
            + "deviceModel/M2004J7AC OSVersion/12 protocolVersion/301 platformVersion/10 sdkVersion/512000 "
            + "Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)"
    }

    struct Address {
        let id: String
        let passcode: String
        var fid: String?
    }

    static func address(_ text: String) -> Address? {
        guard let components = URLComponents(string: text), let host = components.host?.lowercased(),
              host == "pan.xunlei.com" else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "s", !parts[1].isEmpty else { return nil }
        let items = components.queryItems ?? []
        return Address(id: parts[1], passcode: items.first { $0.name == "pwd" }?.value ?? "",
                       fid: items.first { $0.name == "fid" }?.value)
    }

    static func fileAddress(_ share: Address, fid: String) -> String {
        var components = URLComponents()
        components.scheme = "https"; components.host = "pan.xunlei.com"; components.path = "/s/" + share.id
        var items = [URLQueryItem(name: "fid", value: fid)]
        if !share.passcode.isEmpty { items.append(URLQueryItem(name: "pwd", value: share.passcode)) }
        components.queryItems = items
        return components.url?.absoluteString ?? ""
    }

    struct Episode {
        let name: String
        let address: String
    }

    private struct File {
        let id: String
        let name: String
        let isFolder: Bool
    }

    /// Every video in the share, three folder levels deep; nil when the share can't be listed.
    static func episodes(_ text: String) async -> [Episode]? {
        guard let share = address(text) else { return nil }
        let client = Client(account: signedInAccount())
        guard let root = try? await client.shareList(share, parentID: nil) else { return nil }
        var found: [File] = []
        var folders = root.files.filter(\.isFolder)
        found += root.files.filter { !$0.isFolder && CloudFile.kind(of: $0.name) == .video }
        var depth = 0
        while !folders.isEmpty, depth < 3, found.count < 200 {
            var next: [File] = []
            for folder in folders {
                guard let listed = try? await client.shareDetail(share, parentID: folder.id,
                                                                 passCodeToken: root.passCodeToken) else { continue }
                found += listed.filter { !$0.isFolder && CloudFile.kind(of: $0.name) == .video }
                next += listed.filter(\.isFolder)
            }
            folders = next; depth += 1
        }
        guard !found.isEmpty else { return nil }
        return found.prefix(200).map { Episode(name: $0.name, address: fileAddress(share, fid: $0.id)) }
    }

    /// Whether the share still lists: true when it answers with files, false when it answers
    /// empty. Throws whatever the listing threw, so the caller can tell a refusal from a
    /// network failure (`DriveShareProbe`).
    static func probe(_ text: String) async throws -> Bool {
        guard let share = address(text) else { return false }
        let root = try await Client(account: signedInAccount()).shareList(share, parentID: nil)
        return !root.files.isEmpty
    }

    /// Plays one episode: restore it into the signed-in drive, then its original link.
    static func play(_ text: String) async throws -> URL {
        guard let share = address(text) else { throw TVError.invalidURL }
        guard var account = signedInAccount(), let refresh = account.refreshToken, !refresh.isEmpty else {
            throw TVError.unsupported(L10n.text("Sign in to Xunlei under Cloud Drive Accounts first, then play this line again. No membership is needed."))
        }
        let client = Client(account: account)
        // The access token lives about two hours; refresh it when it has run out.
        if (account.expireTime ?? 0) < Date().timeIntervalSince1970 * 1000 {
            account = try await client.refresh(account)
            save(account)
        }
        let root = try await client.shareList(share, parentID: nil)
        let fid: String
        if let wanted = share.fid { fid = wanted }
        else if let first = await episodes(text)?.first, let parsed = address(first.address)?.fid { fid = parsed }
        else { throw TVError.unsupported(L10n.text("This Xunlei share has no playable video.")) }
        let restored = try await client.restore(share, fileID: fid, passCodeToken: root.passCodeToken, account: account)
        let link = try await client.fileLink(restored, account: account)
        guard link.size > 0 else { return link.url }
        let source = CloudStreams.Source(url: link.url, headers: ["User-Agent": agent], length: link.size, name: link.name)
        return CloudStreams.register(source, parallel: DriveThreads.xunlei.count) { nil }
    }

    /// The signed-in account with a fresh access token, or the sign-in prompt.
    private static func authorizedAccount() async throws -> XunleiAccount {
        guard var account = signedInAccount(), let refresh = account.refreshToken, !refresh.isEmpty else {
            throw CloudFilesError.signInRequired(L10n.text("Xunlei"))
        }
        if (account.expireTime ?? 0) < Date().timeIntervalSince1970 * 1000 {
            account = try await Client(account: account).refresh(account)
            save(account)
        }
        return account
    }

    /// A folder of the signed-in drive ("" is its top), for Cloud Files browsing and clearing space.
    static func list(_ folder: String) async throws -> [CloudFile] {
        let account = try await authorizedAccount()
        return try await Client(account: account).ownFiles(parentID: folder, account: account)
    }

    /// Deletes a file or folder from the signed-in drive: to the recycle bin, then out of it,
    /// so the space actually comes back for the next save.
    static func delete(_ id: String) async throws {
        let account = try await authorizedAccount()
        try await Client(account: account).delete(id, account: account)
    }

    /// Plays a file of the signed-in drive by its original link.
    static func stream(_ id: String, name: String) async throws -> URL {
        guard CloudFile.playsOriginal(name) else { throw CloudFilesError.unsupportedFormat((name as NSString).pathExtension) }
        let source = try await source(id, name: name)
        return CloudStreams.register(source, parallel: DriveThreads.xunlei.count) { nil }
    }

    static func source(_ id: String, name: String) async throws -> CloudStreams.Source {
        let account = try await authorizedAccount()
        let link = try await Client(account: account).fileLink(id, account: account)
        return CloudStreams.Source(url: link.url, headers: ["User-Agent": agent], length: link.size, name: name)
    }

    private static func signedInAccount() -> XunleiAccount? {
        ((try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()).xunlei
    }

    private static func save(_ account: XunleiAccount) {
        var accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        accounts.xunlei = account
        try? accounts.save()
    }

    /// The drive API as the Android app speaks it: captcha token per action, account token when signed in.
    private struct Client {
        let account: XunleiAccount?
        var deviceID: String { account?.deviceId ?? "ximplayer-guest-device" }
        var userID: String { account?.userId ?? "0" }

        func captchaToken(action: String, failure: ((String) -> String)? = nil) async throws -> String {
            let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
            var sign = clientID + clientVersion + packageName + deviceID + timestamp
            for algorithm in algorithms {
                sign = Insecure.MD5.hash(data: Data((sign + algorithm).utf8)).map { String(format: "%02x", $0) }.joined()
            }
            let body: [String: Any] = ["action": action, "captcha_token": "", "client_id": clientID,
                                       "device_id": deviceID,
                                       "meta": ["client_version": clientVersion, "package_name": packageName,
                                                "user_id": userID, "timestamp": timestamp, "captcha_sign": "1." + sign],
                                       "redirect_uri": "xlaccsdk01://xunlei.com/callback?state=harbor"]
            let answer = try await request("https://xluser-ssl.xunlei.com/v1/shield/captcha/init", method: "POST", body: body, failure: failure)
            guard let token = answer["captcha_token"] as? String, !token.isEmpty else {
                throw TVError.unsupported(failure?("captcha") ?? L10n.text("Xunlei didn't return this share's file list. Try again."))
            }
            return token
        }

        func shareList(_ share: Address, parentID: String?) async throws -> (files: [File], passCodeToken: String) {
            var query = [("share_id", share.id), ("pass_code", share.passcode), ("limit", "100"),
                         ("thumbnail_size", "SIZE_SMALL")]
            if let parentID { query.append(("parent_id", parentID)) }
            let answer = try await drive("/drive/v1/share", query: query)
            return (Self.files(answer), answer["pass_code_token"] as? String ?? "")
        }

        func shareDetail(_ share: Address, parentID: String, passCodeToken: String) async throws -> [File] {
            let query = [("share_id", share.id), ("pass_code", share.passcode), ("limit", "100"),
                         ("parent_id", parentID), ("pass_code_token", passCodeToken), ("thumbnail_size", "SIZE_SMALL")]
            return Self.files(try await drive("/drive/v1/share/detail", query: query))
        }

        func restore(_ share: Address, fileID: String, passCodeToken: String, account: XunleiAccount) async throws -> String {
            // The body the reference clients send (ancestor_ids/specify_parent_id included).
            // Restore is an async task: it answers a restore_task_id to poll, not file ids —
            // reading only file_ids made every task answer read as "drive full".
            let failure: (String) -> String = { L10n.text("Xunlei couldn't save this share to your drive (%@). Try again.", $0) }
            let body: [String: Any] = ["parent_id": "", "share_id": share.id,
                                       "pass_code_token": passCodeToken, "ancestor_ids": [String](),
                                       "specify_parent_id": true, "file_ids": [fileID]]
            let answer = try await drive("/drive/v1/share/restore", method: "POST", body: body, account: account, failure: failure)
            if let id = Self.restoredID(answer, for: fileID) { return id }
            guard let task = answer["restore_task_id"] as? String, !task.isEmpty else {
                throw TVError.unsupported(failure(Self.errorText(answer) ?? "no restore_task_id"))
            }
            for _ in 0..<30 {
                try await Task.sleep(for: .seconds(1))
                let state = try await drive("/drive/v1/tasks/\(task)", account: account, failure: failure)
                if let id = Self.restoredID(state, for: fileID) { return id }
                let progress = (state["progress"] as? NSNumber)?.intValue ?? Int(state["progress"] as? String ?? "") ?? -1
                let phase = ((state["status"] as? String ?? "") + " " + (state["phase"] as? String ?? "")).uppercased()
                if progress == 100 || phase.contains("COMPLETE") || phase.contains("SUCCESS") {
                    throw TVError.unsupported(failure(Self.errorText(state) ?? "task done, no file id"))
                }
                if phase.contains("FAIL") || phase.contains("ERROR") {
                    throw TVError.unsupported(failure(Self.errorText(state) ?? phase))
                }
            }
            throw TVError.unsupported(L10n.text("Xunlei's save task didn't finish in time. Try playing again in a moment."))
        }

        /// The saved copy's id from a restore/task answer, in whichever shape it came:
        /// file_ids, files, file_id, or params.trace_file_ids (a JSON string mapping the
        /// share's file id to the saved copy's, or a plain array).
        private static func restoredID(_ answer: [String: Any], for fileID: String) -> String? {
            if let ids = answer["file_ids"] as? [String], let first = ids.first, !first.isEmpty { return first }
            if let files = answer["files"] as? [[String: Any]], let id = files.first?["id"] as? String, !id.isEmpty { return id }
            if let id = answer["file_id"] as? String, !id.isEmpty { return id }
            let params = answer["params"] as? [String: Any] ?? [:]
            if let ids = params["file_ids"] as? [String], let first = ids.first, !first.isEmpty { return first }
            var trace = params["trace_file_ids"]
            if let text = trace as? String, let data = text.data(using: .utf8) {
                trace = try? JSONSerialization.jsonObject(with: data)
            }
            if let map = trace as? [String: Any] {
                if let id = map[fileID] as? String, !id.isEmpty { return id }
                if let id = map.values.compactMap({ $0 as? String }).first(where: { !$0.isEmpty }) { return id }
            }
            if let ids = trace as? [String], let first = ids.first, !first.isEmpty { return first }
            return nil
        }

        /// The drive's own error wording (error_description/message/error_code/error), so a
        /// refusal says what it actually was instead of a guessed "drive full".
        private static func errorText(_ answer: [String: Any]) -> String? {
            for key in ["error_description", "message", "error_code", "error"] {
                if let text = answer[key] as? String, !text.isEmpty { return text }
                if let number = answer[key] as? NSNumber { return number.stringValue }
            }
            return nil
        }

        func fileLink(_ fileID: String, account: XunleiAccount) async throws -> (url: URL, size: Int, name: String) {
            let answer = try await drive("/drive/v1/files/\(fileID)", query: [("space", "")], account: account,
                                         failure: { L10n.text("Xunlei didn't return a link for this file (%@). Try again.", $0) })
            let links = answer["links"] as? [String: Any]
            let octet = links?["application/octet-stream"] as? [String: Any]
            let address = octet?["url"] as? String ?? answer["web_content_link"] as? String ?? ""
            guard let url = URL(string: address), url.scheme?.hasPrefix("http") == true else {
                throw TVError.unsupported(L10n.text("Xunlei didn't return a link for this file. Try again."))
            }
            return (url, (answer["size"] as? NSNumber)?.intValue ?? 0, answer["name"] as? String ?? "video.mp4")
        }

        func ownFiles(parentID: String, account: XunleiAccount) async throws -> [CloudFile] {
            var files: [CloudFile] = []
            var seenIDs = Set<String>()
            var seenTokens = Set<String>()
            var pageToken = ""
            let plainDate = ISO8601DateFormatter()
            let fractionalDate = ISO8601DateFormatter()
            fractionalDate.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            for _ in 0..<50 {
                // The parameters AList's thunder driver lists with, page_token included from the
                // first page: without them a folder's next_page_token can repeat the same page.
                let query = [("parent_id", parentID), ("limit", "100"), ("thumbnail_size", "SIZE_SMALL"),
                             ("with_audit", "true"), ("space", ""), ("__type", "drive"),
                             ("refresh", "true"), ("__sync", "true"), ("page_token", pageToken),
                             ("filters", "{\"phase\":{\"eq\":\"PHASE_TYPE_COMPLETE\"},\"trashed\":{\"eq\":false}}")]
                let answer = try await drive("/drive/v1/files", query: query, account: account,
                                             failure: { L10n.text("Xunlei couldn't list this folder (%@). Try again.", $0) })
                let items = answer["files"] as? [[String: Any]] ?? []
                var added = 0
                for item in items {
                    guard let id = item["id"] as? String, !id.isEmpty,
                          let name = item["name"] as? String, !name.isEmpty,
                          seenIDs.insert(id).inserted else { continue }
                    let folder = (item["kind"] as? String) == "drive#folder"
                    let size = (item["size"] as? NSNumber)?.int64Value ?? Int64(item["size"] as? String ?? "") ?? 0
                    let modified = (item["modified_time"] as? String).flatMap { plainDate.date(from: $0) ?? fractionalDate.date(from: $0) }
                    files.append(CloudFile(id: id, name: name, isFolder: folder,
                                           size: folder ? 0 : max(0, size), modified: modified))
                    added += 1
                }
                pageToken = answer["next_page_token"] as? String ?? ""
                // Stop on an empty page, no next token, a token already used, or a page that
                // added nothing new: each of those repeats forever otherwise, piling duplicate
                // ids into the list until SwiftUI crashes on them.
                if items.isEmpty || added == 0 || pageToken.isEmpty || !seenTokens.insert(pageToken).inserted { break }
                if files.count >= CloudFiles.listLimit { break }
            }
            return files
        }

        func delete(_ id: String, account: XunleiAccount) async throws {
            // AList's thunder driver trashes with PATCH /files/{id}/trash and an empty body; the
            // browser driver batches with POST /files:batchTrash. POST /files/trash (R3/R4) is
            // not an endpoint at all: the drive answered "unimplemented" and nothing deleted.
            let failure: (String) -> String = { L10n.text("Xunlei couldn't delete this file (%@). Try again.", $0) }
            do {
                _ = try await drive("/drive/v1/files/\(id)/trash", method: "PATCH", body: [:], account: account, failure: failure)
            } catch {
                _ = try await drive("/drive/v1/files:batchTrash", method: "POST",
                                    body: ["ids": [id], "space": ""], account: account, failure: failure)
            }
            // Out of the recycle bin too, or a full drive stays full. If this half is refused the
            // file is still out of its folder, so don't fail the delete over it.
            _ = try? await drive("/drive/v1/files:batchDelete", method: "POST",
                                 body: ["ids": [id], "space": ""], account: account, failure: failure)
        }

        func refresh(_ account: XunleiAccount) async throws -> XunleiAccount {
            let body: [String: Any] = ["grant_type": "refresh_token", "refresh_token": account.refreshToken ?? "",
                                       "client_id": clientID, "client_secret": clientSecret]
            let answer = try await request("https://xluser-ssl.xunlei.com/v1/auth/token", method: "POST", body: body)
            guard let access = answer["access_token"] as? String, !access.isEmpty else {
                throw TVError.unsupported(L10n.text("Sign in to Xunlei under Cloud Drive Accounts first, then play this line again. No membership is needed."))
            }
            var updated = account
            updated.accessToken = access
            if let refresh = answer["refresh_token"] as? String, !refresh.isEmpty { updated.refreshToken = refresh }
            if let user = answer["user_id"] as? String { updated.userId = user }
            let lifetime = (answer["expires_in"] as? NSNumber)?.doubleValue ?? 7200
            updated.expireTime = (Date().timeIntervalSince1970 + lifetime) * 1000
            return updated
        }

        private func drive(_ path: String, query: [(String, String)] = [], method: String = "GET",
                           body: [String: Any]? = nil, account: XunleiAccount? = nil,
                           failure: ((String) -> String)? = nil) async throws -> [String: Any] {
            var components = URLComponents()
            components.scheme = "https"; components.host = "api-pan.xunlei.com"; components.path = path
            if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
            guard let url = components.url else { throw TVError.invalidURL }
            var headers = ["x-captcha-token": try await captchaToken(action: "\(method):\(path)", failure: failure)]
            if let account, let access = account.accessToken, !access.isEmpty {
                headers["Authorization"] = "Bearer " + access
            }
            return try await request(url.absoluteString, method: method, body: body, headers: headers, failure: failure)
        }

        private func request(_ address: String, method: String, body: [String: Any]? = nil,
                             headers: [String: String] = [:],
                             failure: ((String) -> String)? = nil) async throws -> [String: Any] {
            guard let url = URL(string: address) else { throw TVError.invalidURL }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
            request.setValue(deviceID, forHTTPHeaderField: "x-device-id")
            request.setValue(clientID, forHTTPHeaderField: "x-client-id")
            request.setValue(clientVersion, forHTTPHeaderField: "x-client-version")
            for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
            if let body {
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let error = Self.errorText(answer)
            if let error, !error.isEmpty, answer["files"] == nil, answer["file_ids"] == nil,
               answer["restore_task_id"] == nil, answer["params"] == nil {
                Diagnostics.shared.record(.warning, "files", "xunlei \(method) \(url.path) status=\(status) error=\(error)")
                // The caller's own wording: a failed delete must not read as a share listing.
                throw TVError.unsupported(failure?(error) ?? L10n.text("Xunlei didn't return this share's file list (%@). Try again.", error))
            }
            return answer
        }

        private static func files(_ answer: [String: Any]) -> [File] {
            (answer["files"] as? [[String: Any]] ?? []).compactMap { item in
                guard let id = item["id"] as? String, let name = item["name"] as? String else { return nil }
                return File(id: id, name: name, isFolder: (item["kind"] as? String) == "drive#folder")
            }
        }
    }
}

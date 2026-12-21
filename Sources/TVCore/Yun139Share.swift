import CommonCrypto
import Compression
import CryptoKit
import Foundation

/// China Mobile's 139 cloud drive (移动云盘/和彩云) share links, played anonymously straight from the share. The
/// share web app's own API lists its folders and already hands every video a transcoded HLS address (`presentURL`,
/// about 1080p H.264), so nothing is saved to any drive and no account or VPN is needed (T577). The signed address
/// lives about eight hours, so every play asks the listing again for a fresh one.
public enum Yun139Share {
    static let host = "yun.139.com"
    static let api = "https://share-kd-njs.yun.139.com/yun-share"
    /// The AES-128-CBC key the share web app encrypts its request bodies with; it ships in the app's own JavaScript.
    static let cipherKey = "PVGDwmcvfs1uV3d1"
    /// Videos per folder listing request.
    static let pageSize = 200

    /// What a share address names: its link id, the pass code when it carries one, and the file picked from it.
    public struct Address: Equatable, Sendable {
        public let id: String
        public let passcode: String
        /// The picked file's content id and its folder chain (`pCaID`), in our own file addresses.
        public var coID: String?
        public var folder: String?
        /// The file's full catalog path (`path` in the listing); the original-download
        /// request names the file by this path, not by its bare content id.
        public var path: String?
    }

    /// A video inside a share.
    public struct ShareFile: Equatable, Sendable {
        public let coID: String
        public let name: String
        public let size: Int64
        /// The folder chain (`pCaID`) the file was listed under; re-listing it hands a fresh play address.
        public let folder: String
        /// The transcoded HLS address, when the drive has made one for this file (it can be missing on huge files).
        public let presentURL: String?
        /// The listing's own catalog path for this file (`caID/coID` chain); empty when it handed none.
        public var path: String = ""
        /// The folder's display name, for grouping a multi-folder share's episodes.
        public var folderName: String = ""
    }

    /// Two spellings: the share's own address carries the id in the fragment (`…/shareweb/#/w/i/<linkID>`), and our
    /// line and file addresses carry it in a `link` query item instead. A `#` can never appear in one of ours: TVBox's
    /// play lists separate episodes with `#`, so a fragment address split in two on the way to the player — one half
    /// asked for web detection, the other "had no playable link" (T584).
    public static func address(_ text: String) -> Address? {
        guard let components = URLComponents(string: text), components.host?.lowercased() == host else { return nil }
        let items = components.queryItems ?? []
        let id: String
        if let link = items.first(where: { $0.name == "link" })?.value, !link.isEmpty {
            id = link
        } else {
            let parts = (components.fragment ?? "").split(separator: "/").map(String.init)
            guard parts.count >= 3, parts[0] == "w", parts[1] == "i", !parts[2].isEmpty,
                  parts[2].allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            id = parts[2]
        }
        return Address(id: id, passcode: items.first { $0.name == "pwd" }?.value ?? "",
                       coID: items.first { $0.name == "coID" }?.value, folder: items.first { $0.name == "pCaID" }?.value,
                       path: items.first { $0.name == "path" }?.value)
    }

    /// A share address with the id in the query, safe to store in an episode list; nil when the text is not a 139 share.
    public static func lineAddress(_ text: String) -> String? {
        guard let share = address(text) else { return nil }
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = "/shareweb/"
        var items = [URLQueryItem(name: "link", value: share.id)]
        if !share.passcode.isEmpty { items.append(URLQueryItem(name: "pwd", value: share.passcode)) }
        components.queryItems = items
        return components.url?.absoluteString
    }

    /// The address of one video inside a share: the share's line address plus the file and its folder chain.
    public static func fileAddress(_ share: Address, file: ShareFile) -> String {
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = "/shareweb/"
        var items = [URLQueryItem(name: "link", value: share.id),
                     URLQueryItem(name: "coID", value: file.coID), URLQueryItem(name: "pCaID", value: file.folder)]
        if !file.path.isEmpty { items.append(URLQueryItem(name: "path", value: file.path)) }
        if !share.passcode.isEmpty { items.append(URLQueryItem(name: "pwd", value: share.passcode)) }
        components.queryItems = items
        return components.url?.absoluteString ?? ""
    }

    /// Every video in a share, folders walked six levels deep, grouped by folder then in
    /// natural name order. A folder listing pages 200 entries at a time (folders and files
    /// together), so a share holding more than one page of episodes lists them all.
    public static func videos(of share: Address, limit: Int = 1000) async throws -> [ShareFile] {
        let client = Client()
        await client.check(share)
        var found: [ShareFile] = []
        var seenFiles: Set<String> = []
        var visited: Set<String> = ["root"]
        var folders: [(id: String, name: String)] = [("root", "")]
        var depth = 0
        while !folders.isEmpty, depth < 6, found.count < limit {
            var next: [(id: String, name: String)] = []
            for folder in folders {
                let listing = try await client.list(share, folder: folder.id, folderName: folder.name)
                for child in listing.folders where visited.insert(child.id).inserted { next.append(child) }
                for file in listing.files where seenFiles.insert(file.coID).inserted { found.append(file) }
            }
            folders = next; depth += 1
        }
        let sorted = found.sorted {
            let byFolder = $0.folderName.localizedStandardCompare($1.folderName)
            return byFolder == .orderedSame
                ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : byFolder == .orderedAscending
        }
        return Array(sorted.prefix(limit))
    }

    /// A fresh HLS address for the share's video (the picked one, or the first). The listing is asked again on
    /// every play so the signed address is new; a file the drive never transcoded says so instead of failing oddly.
    public static func play(_ share: Address) async throws -> URL {
        let client = Client()
        await client.check(share)
        if let coID = share.coID, let folder = share.folder {
            let listing = try await client.list(share, folder: folder)
            guard var file = listing.files.first(where: { $0.coID == coID }) else {
                throw TVError.unsupported(L10n.text("This 139 cloud drive share no longer has this file. Pick another episode."))
            }
            if file.path.isEmpty, let path = share.path { file.path = path }
            return try await stream(of: file, share: share, client: client)
        }
        var visited: Set<String> = ["root"]
        var folders: [(id: String, name: String)] = [("root", "")]
        var depth = 0
        var untranscoded: ShareFile?
        while !folders.isEmpty, depth < 6 {
            var next: [(id: String, name: String)] = []
            for folder in folders {
                let listing = try await client.list(share, folder: folder.id, folderName: folder.name)
                if let file = listing.files.first { return try await stream(of: file, share: share, client: client) }
                if untranscoded == nil { untranscoded = listing.files.first }
                for child in listing.folders where visited.insert(child.id).inserted { next.append(child) }
            }
            folders = next; depth += 1
        }
        // Videos exist but the drive transcoded none (typical for a very large file): say that, not "no video".
        if let file = untranscoded { return try await stream(of: file, share: share, client: client) }
        throw TVError.unsupported(L10n.text("This 139 cloud drive share has no video that plays online."))
    }

    private static func stream(of file: ShareFile, share: Address, client: Client) async throws -> URL {
        // Original quality first: the signed download of the file itself, named by its
        // catalog path. The transcoded present stream below is only the fallback.
        if file.size > 0, CloudFile.playsOriginal(file.name),
           let original = await client.original(share, file: file) {
            return register(original, file: file, share: share)
        }
        let info = await client.contentInfo(share, file: file)
        if file.size > 0, CloudFile.playsOriginal(file.name), let path = info.path, path != file.path {
            var named = file; named.path = path
            if let original = await client.original(share, file: named) {
                return register(original, file: named, share: share)
            }
        }
        // A song plays only as the file itself (the original above); the present/transcoded
        // addresses below are video streams and must never answer for it.
        if CloudFile.isAudioTrack(file.name) {
            throw TVError.unsupported(L10n.text("139 cloud drive has no online stream for this file. Pick another episode or try later."))
        }
        if let address = info.present, let url = URL(string: address) {
            Diagnostics.shared.record(.info, "files", "139 share: content present ok")
            return url
        }
        guard let address = file.presentURL, let url = URL(string: address) else {
            throw TVError.unsupported(L10n.text("139 cloud drive has no online stream for this file. Pick another episode or try later."))
        }
        Diagnostics.shared.record(.info, "files", "139 share: transcoded stream ok")
        return url
    }

    private static func register(_ original: URL, file: ShareFile, share: Address) -> URL {
        Diagnostics.shared.record(.info, "files", "139 share: guest original ok")
        let headers = ["Referer": "https://" + host + "/shareweb/"]
        let source = CloudStreams.Source(url: original, headers: headers, length: Int(file.size), name: file.name)
        return CloudStreams.register(source, parallel: 12) {
            let fresh = Client()
            await fresh.check(share)
            guard let url = await fresh.original(share, file: file) else { return nil }
            return CloudStreams.Source(url: url, headers: headers, length: Int(file.size), name: file.name)
        }
    }

    /// One folder's listing: the folder chains below it (`pCaID` values) and its videos.
    struct Listing {
        let folders: [(id: String, name: String)]
        let files: [ShareFile]
    }

    /// The share web app's API: request bodies are AES-128-CBC encrypted (base64 of iv + ciphertext) and answers
    /// come back the same way or as plain JSON.
    final class Client: @unchecked Sendable {
        private let session: URLSession = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 20
            return URLSession(configuration: configuration)
        }()

        /// The link's own facts; a pass-coded share says so here, before any listing is asked for.
        func check(_ share: Address) async {
            // Advisory only: guest route lists directly; no-data here must not block play.
            guard let answer = try? await post("/richlifeApp/devapp/IOutLink/getOutLinkGeneral",
                                        ["getOutLinkGeneralReq": ["linkID": share.id, "isPasswd": 1, "account": ""]]),
                  let data = answer["data"] as? [String: Any] else { return }
            _ = data["isPasswd"]
        }

        /// One folder of the share, every page of it: `folder` is "root" for the top level,
        /// else the catalog id the listing itself handed (`caID`). Pages hold 200 entries,
        /// folders and files together; a full page means another follows.
        func list(_ share: Address, folder: String, folderName: String = "") async throws -> Listing {
            var folders: [(id: String, name: String)] = []
            var files: [ShareFile] = []
            for page in 1...50 {
                let request: [String: Any] = ["account": "", "linkID": share.id, "passwd": share.passcode,
                                              "caSrt": 0, "coSrt": 0, "srtDr": 1, "bNum": page, "pCaID": folder, "eNum": Yun139Share.pageSize]
                let answer = try await post("/richlifeApp/devapp/IOutLink/getOutLinkInfoV6", ["getOutLinkInfoReq": request, "commonAccountInfo": ["account": "", "accountType": 1]])
                guard let data = answer["data"] as? [String: Any] else {
                    let message = answer["message"] as? String ?? answer["desc"] as? String ?? ""
                    Diagnostics.shared.record(.info, "files", "139 share: listing \(folder.prefix(20)) refused: \(message)")
                    throw TVError.unsupported(L10n.text("139 cloud drive didn't return this share's files. The link may have expired."))
                }
                let parsed = Yun139Share.parseListing(data, folder: folder, folderName: folderName)
                folders += parsed.folders
                files += parsed.files
                if parsed.rawCount < Yun139Share.pageSize { break }
            }
            return Listing(folders: folders, files: files)
        }

        /// The file's own facts: its best transcoded address and its catalog path
        /// (`parentCatalogId/coID`), the name the original-download request wants.
        func contentInfo(_ share: Address, file: ShareFile) async -> (present: String?, path: String?) {
            let payload: [String: Any] = ["getContentInfoFromOutLinkReq": ["contentId": file.coID, "linkID": share.id, "account": ""],
                                          "commonAccountInfo": ["account": "", "accountType": 1]]
            guard let answer = try? await post("/richlifeApp/devapp/IOutLink/getContentInfoFromOutLink", payload),
                  let data = answer["data"] as? [String: Any],
                  let info = data["contentInfo"] as? [String: Any] else { return (nil, nil) }
            var present: String?
            for key in ["presentUURL", "presentHURL", "presentURL", "presentLURL"] {
                if let url = info[key] as? String, url.hasPrefix("http") { present = url; break }
            }
            let parent = info["parentCatalogId"] as? String ?? info["parentCatalogID"] as? String
            let id = info["contentID"] as? String ?? info["contentId"] as? String
            let path = parent.flatMap { parent in id == file.coID && !parent.isEmpty ? parent + "/" + file.coID : nil }
            return (present, path)
        }
        func original(_ share: Address, file: ShareFile) async -> URL? {
            // The download request names the file by catalog path. The listing's own
            // `path` is that name; the folder chain is the fallback spelling.
            var paths: [String] = []
            for candidate in [file.path, file.folder + "/" + file.coID] where !candidate.isEmpty && !paths.contains(candidate) {
                paths.append(candidate)
            }
            for path in paths {
                let shapes: [[String: Any]] = [
                    ["linkID": share.id, "coIDLst": ["items": [path]], "caIDLst": ["items": [String]()]],
                    ["dlFromOutLinkReqV3": ["linkID": share.id, "account": "", "coIDLst": ["item": [path]]]],
                ]
                for shape in shapes { if let url = await download(shape) { return url } }
            }
            let bare: [String: Any] = ["dlFromOutLinkReq": ["account": "", "linkID": share.id, "passwd": share.passcode, "coIDLst": [file.coID], "caIDLst": [String]()]]
            return await download(bare)
        }
        private func download(_ shape: [String: Any]) async -> URL? {
            guard let answer = try? await post("/richlifeApp/devapp/IOutLink/dlFromOutLinkV3", shape, signed: true) else { return nil }
            // The signed original rides `extInfo.cdnDownloadUrl`; any other address in
            // the answer (a thumbnail, a preview) must not win over it.
            if let data = answer["data"] as? [String: Any] {
                let ext = data["extInfo"] as? [String: Any]
                let item = (ext?["item"] as? [[String: Any]])?.first { $0["key"] as? String == "cdnDownloadUrl" }?["value"] as? String
                for candidate in [ext?["cdnDownloadUrl"] as? String, item,
                                  data["downloadURL"] as? String, data["downloadUrl"] as? String,
                                  data["redrUrl"] as? String, data["url"] as? String] {
                    if let candidate, candidate.hasPrefix("http"), !candidate.contains(".m3u8"),
                       let url = URL(string: candidate) { return url }
                }
            }
            func find(_ value: Any?) -> String? {
                switch value {
                case let text as String: return text.hasPrefix("http") ? text : nil
                case let list as [Any]: return list.compactMap(find).first
                case let dict as [String: Any]:
                    for key in ["dlURL", "downloadURL", "downloadUrl", "url"] {
                        if let found = find(dict[key]) { return found }
                    }
                    return dict.values.compactMap(find).first
                default: return nil
                }
            }
            guard let address = find(answer["data"]), let url = URL(string: address),
                  !address.contains(".m3u8") else { return nil }
            return url
        }

        /// POST an encrypted body and decode the answer, encrypted or plain.
        private func post(_ path: String, _ object: [String: Any], signed: Bool = false) async throws -> [String: Any] {
            guard let body = Yun139Share.encryptBody(object), let url = URL(string: Yun139Share.api + path) else { throw TVError.invalidURL }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
            request.setValue("1", forHTTPHeaderField: "hcy-cool-flag")
            request.setValue("https://yun.139.com/shareweb/", forHTTPHeaderField: "Referer")
            request.setValue("||3|12.27.0|chrome|131.0.0.0|5c7c68368f048245e1ce47f1c0f8f2d0||windows 10|1536X695|zh-CN|||", forHTTPHeaderField: "x-deviceinfo")
            if signed {
                for (key, value) in [("X-Requested-With","XMLHttpRequest"),("CMS-DEVICE","default"),("x-yun-channel-source","10230043"),("x-huawei-channelSrc","10230043"),("x-yun-svc-type","1"),("x-SvcType","1"),("x-m4c-caller","PC"),("x-m4c-src","10002"),("x-inner-ntwk","2"),("mcloud-route","001"),("mcloud-version","12.27.0"),("mcloud-channel","1000101"),("mcloud-client","1001000021"),("INNER-HCY-ROUTER-HTTPS","1"),("x-yun-module-type","100"),("x-yun-api-version","v1"),("x-yun-app-channel","10230043"),("x-yun-client-info","||9|12.27.0|chrome|131.0.0.0|visitor||windows 10||zh-CN|||Y2hyb21l||")] { request.setValue(value, forHTTPHeaderField: key) }
                request.setValue(Yun139Share.sign(payload: object), forHTTPHeaderField: "mcloud-sign")
            }
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw TVError.http(status) }
            let text = String(decoding: data, as: UTF8.self)
            if let plain = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return plain }
            guard let decrypted = Yun139Share.decryptBody(text),
                  let answer = (try? JSONSerialization.jsonObject(with: Data(decrypted.utf8))) as? [String: Any] else {
                throw TVError.unsupported(L10n.text("139 cloud drive didn't answer. Try again later."))
            }
            return answer
        }
    }

    /// One listing page's folders and playable files. A folder is entered by its `caID`
    /// (its `path` is a display chain, not the id the next listing wants); a file the
    /// drive marks as video (`coType` 3) lists even when its name carries no extension
    /// the player knows. `rawCount` is the page's whole entry count, folders included,
    /// which is what tells whether another page follows.
    static func parseListing(_ data: [String: Any], folder: String, folderName: String)
        -> (folders: [(id: String, name: String)], files: [ShareFile], rawCount: Int) {
        let rawFolders = data["caLst"] as? [[String: Any]] ?? []
        let rawFiles = data["coLst"] as? [[String: Any]] ?? []
        let folders = rawFolders.compactMap { item -> (id: String, name: String)? in
            guard let id = item["caID"] as? String, !id.isEmpty else { return nil }
            return (id, item["caName"] as? String ?? item["catalogName"] as? String ?? "")
        }
        let files = rawFiles.compactMap { item -> ShareFile? in
            guard let coID = item["coID"] as? String, let name = item["coName"] as? String,
                  (item["coType"] as? Int) == 3 || CloudFile.kind(of: name) == .video || CloudFile.isAudioTrack(name)
            else { return nil }
            let size = (item["coSize"] as? Int64) ?? (item["coSize"] as? Int).map(Int64.init) ?? 0
            return ShareFile(coID: coID, name: name, size: size, folder: folder,
                             presentURL: item["presentURL"] as? String,
                             path: item["path"] as? String ?? "", folderName: folderName)
        }
        return (folders, files, rawFolders.count + rawFiles.count)
    }

    /// base64(iv + AES-128-CBC-PKCS7(JSON)) of the compact request body.
    static func encryptBody(_ object: [String: Any]) -> String? {
        guard let plain = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        var iv = Data((0..<kCCBlockSizeAES128).map { _ in UInt8.random(in: 0...255) })
        guard let encrypted = crypt(plain, operation: kCCEncrypt, iv: iv) else { return nil }
        return (iv + encrypted).base64EncodedString()
    }

    /// The reverse of `encryptBody`; nil when the text isn't an encrypted body.
    static func decryptBody(_ text: String) -> String? {
        guard let blob = Data(base64Encoded: text), blob.count > kCCBlockSizeAES128 else { return nil }
        let iv = blob.prefix(kCCBlockSizeAES128)
        guard let plain = crypt(blob.dropFirst(kCCBlockSizeAES128), operation: kCCDecrypt, iv: iv) else { return nil }
        if plain.count > 2, plain[0] == 0x1f, plain[1] == 0x8b, let inflated = gunzip(plain) {
            return String(decoding: inflated, as: UTF8.self)
        }
        return String(decoding: plain, as: UTF8.self)
    }

    static func gunzip(_ data: Data) -> Data? {
        var out = Data(); var src = [UInt8](data.dropFirst(10))
        // strip gzip trailer
        if src.count > 8 { src = Array(src.dropLast(8)) }
        var dst = [UInt8](repeating: 0, count: max(data.count * 8, 65536))
        let n = compression_decode_buffer(&dst, dst.count, &src, src.count, nil, COMPRESSION_ZLIB)
        guard n > 0 else { return nil }
        out.append(dst, count: n); return out
    }
    private static func crypt(_ data: Data, operation: Int, iv: Data) -> Data? {
        let key = Data(cipherKey.utf8)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let capacity = output.count
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { bytes in
                key.withUnsafeBytes { key in
                    iv.withUnsafeBytes { iv in
                        CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                key.baseAddress, kCCKeySizeAES128, iv.baseAddress, bytes.baseAddress, data.count,
                                out.baseAddress, capacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(moved)
    }

    /// The web app's `mcloud-sign` header: md5(base64(sorted(encodeURIComponent(body)))) then
    /// md5(that + md5(time + ":" + random)), uppercased, sent as "time,random,sign".
    static func sign(payload: [String: Any], date: Date = Date()) -> String {
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let stamp = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"; formatter.timeZone = TimeZone.current
            return formatter.string(from: date)
        }()
        let random = String((0..<16).compactMap { _ in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".randomElement() })
        // JSON.stringify of a string wraps it in quotes.
        let quoted = body
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))
        let escaped = quoted.addingPercentEncoding(withAllowedCharacters: allowed) ?? quoted
        let sorted = String(escaped.sorted())
        let first = md5(Data(sorted.utf8).base64EncodedString())
        let second = md5(first + md5(stamp + ":" + random)).uppercased()
        return stamp + "," + random + "," + second
    }

    private static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

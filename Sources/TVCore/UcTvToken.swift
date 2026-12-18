import CoreImage
import CryptoKit
import Foundation

/// UC's TV token: the second UC sign-in. The account cookie alone plays a share's original only
/// for members (free accounts get the membership-wall clip); UC's TV app plays the original for
/// any signed-in account, and its token is approved by scanning a code in UC Browser. This is
/// that flow, as the TVBox wex/wogg plugins run it: OAuth authorize on open-api-drive.uc.cn
/// gives a code image and a query token, polling yields a code, and the TV vendor's token
/// endpoint exchanges it for access + refresh tokens. The refresh token then mints access
/// tokens, and `/file?method=download` hands over the original link.
public struct UcTvAccount: Codable, Sendable, Equatable {
    public var refreshToken: String
    public var accessToken: String?
    public var deviceID: String
    public init(refreshToken: String, accessToken: String? = nil, deviceID: String) {
        self.refreshToken = refreshToken; self.accessToken = accessToken; self.deviceID = deviceID
    }
}

public enum UcTvToken {
    // The UC TV app's own client identity, as the reference plugins carry it.
    static let clientID = "5acf882d27b74502b7040b0c65519aa7"
    static let signKey = "l3srvtd7p42l0d0x1u8d7yc8ye9kki4d"
    static let appVersion = "1.6.8"
    static let channel = "UCTVOFFICIALWEB"
    static let api = "https://open-api-drive.uc.cn"
    static let tokenAPI = "http://api.extscreen.com/ucdrive/token"
    static let agent = "Mozilla/5.0 (Linux; U; Android 12; zh-cn; V2238A Build/V417IR) AppleWebKit/533.1 (KHTML, like Gecko) Mobile Safari/533.1"

    /// Whether the second step is done: a TV token is saved.
    public static var isSaved: Bool { account() != nil }

    public static func account() -> UcTvAccount? {
        let accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        if let saved = accounts.ucTv, !saved.refreshToken.isEmpty { return saved }
        // A token pasted by hand (the whole exchange answer, as plugins keep it) counts too.
        guard let data = accounts.ucToken.data(using: .utf8),
              let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let inner = answer["data"] as? [String: Any],
              let refresh = inner["refresh_token"] as? String, !refresh.isEmpty else { return nil }
        return UcTvAccount(refreshToken: refresh, accessToken: inner["access_token"] as? String,
                           deviceID: Self.deviceID())
    }

    static func deviceID() -> String {
        let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        return Insecure.MD5.hash(data: Data(stamp.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// One scan-to-approve session: the code image to show, and what polling asks with.
    public struct Session: Sendable {
        public let image: Data
        /// What the code says, when it can be read: the authorize page UC Browser opens on
        /// this phone, so iPhone needn't scan its own screen.
        public let link: String?
        let reqID: String
        let queryToken: String
        let deviceID: String
    }

    public enum Poll: Sendable { case waiting, expired, done }

    public static func start() async throws -> Session {
        let device = deviceID()
        let reqID = UUID().uuidString.lowercased()
        let answer = try await request("/oauth/authorize", deviceID: device, reqID: reqID, accessToken: "",
                                       extra: [("auth_type", "code"), ("client_id", clientID), ("scope", "netdisk"),
                                               ("qrcode", "1"), ("qr_width", "460"), ("qr_height", "460")])
        let picture = (answer["qr_data"] as? String ?? "").filter { !$0.isWhitespace }
        guard (answer["status"] as? NSNumber)?.intValue == 0,
              let image = Data(base64Encoded: picture), !image.isEmpty,
              let queryToken = answer["query_token"] as? String, !queryToken.isEmpty else {
            throw TVError.unsupported(L10n.text("UC didn't return a TV token code (%@). Try again.",
                                                answer["error_info"] as? String ?? "status \(answer["status"] ?? "-")"))
        }
        return Session(image: image, link: decode(image), reqID: reqID, queryToken: queryToken, deviceID: device)
    }

    private static func decode(_ png: Data) -> String? {
        guard let image = CIImage(data: png),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { return nil }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }

    /// Asks whether UC Browser approved the code; on approval exchanges it and saves the token.
    public static func poll(_ session: Session) async throws -> Poll {
        let answer = try await request("/oauth/code", deviceID: session.deviceID, reqID: session.reqID, accessToken: "",
                                       extra: [("client_id", clientID), ("scope", "netdisk"),
                                               ("query_token", session.queryToken)])
        if (answer["status"] as? NSNumber)?.intValue == 0,
           let code = answer["code"] as? String, !code.isEmpty {
            try await exchange(code: code, deviceID: session.deviceID)
            return .done
        }
        let errno = (answer["errno"] as? NSNumber)?.intValue ?? 0
        let info = answer["error_info"] as? String ?? ""
        if errno == 11003 || info.contains("未确认") { return .waiting }
        if info.contains("过期") || info.contains("失效") || errno == 11002 { return .expired }
        if errno == 0 { return .waiting }
        throw TVError.unsupported(L10n.text("UC TV token approval failed (%@). Get a new code and try again.", info.isEmpty ? "errno \(errno)" : info))
    }

    /// The original link for a file in the viewer's own UC drive, through the TV app's API:
    /// no membership needed. Nil when no TV token is saved; throws when UC refuses.
    public static func download(_ fid: String, name: String, expectedSize: Int64 = 0) async throws -> CloudStreams.Source? {
        guard var saved = account() else { return nil }
        if saved.accessToken?.isEmpty != false {
            saved = try await refresh(saved)
        }
        do {
            return try await download(fid, name: name, account: saved, expectedSize: expectedSize)
        } catch let error as TVError {
            // An expired access token (errno 10001) refreshes once and retries.
            guard error.localizedDescription.contains("10001") else { throw error }
            saved = try await refresh(saved)
            return try await download(fid, name: name, account: saved, expectedSize: expectedSize)
        }
    }

    private static func download(_ fid: String, name: String, account: UcTvAccount, expectedSize: Int64 = 0) async throws -> CloudStreams.Source {
        let answer = try await request("/file", deviceID: account.deviceID, reqID: UUID().uuidString.lowercased(),
                                       accessToken: account.accessToken ?? "",
                                       extra: [("method", "download"), ("group_by", "source"), ("fid", fid),
                                               ("resolution", "low,normal,high,super,2k,4k"), ("support", "dolby_vision")])
        let data = answer["data"] as? [String: Any]
        guard (answer["status"] as? NSNumber)?.intValue == 0,
              let address = data?["download_url"] as? String, let url = URL(string: address) else {
            let errno = (answer["errno"] as? NSNumber)?.intValue ?? 0
            throw TVError.unsupported(L10n.text("UC TV didn't return this file's original link (%@).",
                                                errno == 10001 ? "10001" : (answer["error_info"] as? String ?? "errno \(errno)")))
        }
        let reported = (data?["size"] as? NSNumber)?.int64Value ?? 0
        // A wall clip is a fraction of the real file; a missing size falls back to the
        // share's, since a zero-length source plays as a black screen.
        if expectedSize > 0, reported > 0, reported < expectedSize / 2 {
            throw TVError.unsupported(L10n.text("UC TV returned a short clip instead of this file."))
        }
        let size = reported > 0 ? reported : expectedSize
        guard size > 0 else { throw TVError.unsupported(L10n.text("UC TV didn't return this file's size.")) }
        return CloudStreams.Source(url: url, headers: ["User-Agent": agent], length: Int(size), name: name)
    }

    private static func exchange(code: String, deviceID: String) async throws {
        let (saved, raw) = try await token(body: ["code": code], deviceID: deviceID)
        var accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        accounts.ucTv = saved
        // The whole answer too, the shape plugins keep as their UC token.
        accounts.ucToken = raw
        try accounts.save()
        Diagnostics.shared.record(.info, "cloud.signin", "uc tv token saved")
    }

    private static func refresh(_ saved: UcTvAccount) async throws -> UcTvAccount {
        let (fresh, raw) = try await token(body: ["refresh_token": saved.refreshToken], deviceID: saved.deviceID)
        var accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        accounts.ucTv = fresh
        accounts.ucToken = raw
        try? accounts.save()
        return fresh
    }

    private static func token(body extra: [String: String], deviceID: String) async throws -> (UcTvAccount, String) {
        var body: [String: Any] = [
            "req_id": UUID().uuidString.lowercased(), "app_ver": appVersion, "device_id": deviceID,
            "device_brand": "Xiaomi", "platform": "tv", "device_name": "22081212C", "device_model": "22081212C",
            "build_device": "star2qltechn", "build_product": "22081212C", "device_gpu": "Adreno (TM) 640",
            "activity_rect": "{}", "channel": channel,
        ]
        for (key, value) in extra { body[key] = value }
        var request = URLRequest(url: URL(string: tokenAPI)!)
        request.httpMethod = "POST"
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20
        let (data, _) = try await URLSession.shared.data(for: request)
        let raw = String(decoding: data, as: UTF8.self)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let inner = answer["data"] as? [String: Any]
        guard let access = inner?["access_token"] as? String, !access.isEmpty,
              let refresh = inner?["refresh_token"] as? String, !refresh.isEmpty else {
            let info = inner?["error_info"] as? String ?? answer["message"] as? String ?? ""
            throw TVError.unsupported(L10n.text("UC TV token exchange failed (%@). Get a new code and try again.", info))
        }
        return (UcTvAccount(refreshToken: refresh, accessToken: access, deviceID: deviceID), raw)
    }

    private static func request(_ path: String, deviceID: String, reqID: String, accessToken: String,
                                extra: [(String, String)]) async throws -> [String: Any] {
        var parts = URLComponents(string: api + path)!
        parts.queryItems = ([("req_id", reqID), ("access_token", accessToken), ("app_ver", appVersion),
                             ("device_id", deviceID), ("device_brand", "Xiaomi"), ("platform", "tv"),
                             ("device_name", "22081212C"), ("device_model", "22081212C"),
                             ("build_device", "star2qltechn"), ("build_product", "22081212C"),
                             ("device_gpu", "Adreno (TM) 640"), ("activity_rect", "{}"), ("channel", channel)]
                            + extra).map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = parts.url else { throw TVError.invalidURL }
        let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let sign = SHA256.hash(data: Data("GET&\(path)&\(stamp)&\(signKey)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        var request = URLRequest(url: url)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue(stamp, forHTTPHeaderField: "x-pan-tm")
        request.setValue(sign, forHTTPHeaderField: "x-pan-token")
        request.setValue(clientID, forHTTPHeaderField: "x-pan-client-id")
        request.timeoutInterval = 20
        let (data, _) = try await URLSession.shared.data(for: request)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

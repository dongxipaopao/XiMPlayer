import CoreImage
import CryptoKit
import Foundation

/// Quark / UC signed in as the drive's own TV app, for original-quality playback.
///
/// Borrowed from upstream Yingxia's approach (jo32/tvbox-silicon `QuarkTV`, read 2026-12-20):
/// the web API refuses a free account the original of a large video (size limit / membership
/// wall clip), while the TV interface (`open-api-drive.quark.cn` / `open-api-drive.uc.cn`,
/// `/file?method=download`) hands the same account the stored file by the same fid. Sign-in is
/// separate from the web cookie: the drive's phone app approves a code (`/oauth/authorize`
/// gives a `login_url` page, `/oauth/code` is polled), and the TV app's partner service
/// (`api.extscreen.com/<drive>drive/token`, https) swaps the code — and later the refresh
/// token — for tokens bound to the device id the code was asked for with. Requests carry
/// `x-pan-tm` (ms), `x-pan-token` = SHA-256("<method>&<path>&<time>&<sign key>"),
/// `x-pan-client-id`, and `req_id` = MD5(device id + time). A rejected access token
/// (errno 10001 / 11001) is refreshed once; refresh is single-flight because the partner
/// rotates the refresh token, so a second refresh with the old one would sign the device out.
public enum DriveTVService: String, Codable, Sendable, CaseIterable { case quark, uc }

public actor DriveTV {
    public static let quark = DriveTV(.quark)
    public static let uc = DriveTV(.uc)
    public static func shared(_ service: DriveTVService) -> DriveTV { service == .quark ? quark : uc }

    struct Client: Sendable {
        let api: String, clientID: String, signKey: String, appVersion: String, channel: String, tokenAPI: String
    }
    static func client(_ service: DriveTVService) -> Client {
        switch service {
        case .quark:
            Client(api: "https://open-api-drive.quark.cn", clientID: "d3194e61504e493eb6222857bccfed94",
                   signKey: "kw2dvtd7p4t3pjl2d9ed9yc8yej8kw2d", appVersion: "1.8.2.2", channel: "GENERAL",
                   tokenAPI: "https://api.extscreen.com/quarkdrive/token")
        case .uc:
            Client(api: "https://open-api-drive.uc.cn", clientID: "5acf882d27b74502b7040b0c65519aa7",
                   signKey: "l3srvtd7p42l0d0x1u8d7yc8ye9kki4d", appVersion: "1.7.2.2", channel: "UCTVOFFICIALWEB",
                   tokenAPI: "https://api.extscreen.com/ucdrive/token")
        }
    }
    static let agent = "Mozilla/5.0 (Linux; U; Android 13; zh-cn; M2004J7AC Build/UKQ1.231108.001) AppleWebKit/533.1 (KHTML, like Gecko) Mobile Safari/533.1"
    static let deviceFields: [(String, String)] = [
        ("device_brand", "Xiaomi"), ("platform", "tv"), ("device_name", "M2004J7AC"), ("device_model", "M2004J7AC"),
        ("build_device", "M2004J7AC"), ("build_product", "M2004J7AC"), ("device_gpu", "Adreno (TM) 550"),
        ("activity_rect", "{}"),
    ]
    static let rejectedToken: Set<Int> = [10001, 11001]
    static let codeLifetime: TimeInterval = 300

    let service: DriveTVService
    private let client: Client
    private var refreshing: Task<(UcTvAccount, String), Error>?

    init(_ service: DriveTVService) {
        self.service = service
        client = Self.client(service)
    }

    private var name: String { service == .quark ? L10n.text("Quark") : "UC" }

    // MARK: Saved sign-in (in Cloud Drive Accounts, beside the web cookie)

    public static func savedAccount(_ service: DriveTVService) -> UcTvAccount? {
        let accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        let saved = service == .quark ? accounts.quarkTv : accounts.ucTv
        if let saved, !saved.refreshToken.isEmpty { return saved }
        // A UC token pasted by hand (the whole exchange answer, as plugins keep it) counts too.
        guard service == .uc, let data = accounts.ucToken.data(using: .utf8),
              let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let inner = answer["data"] as? [String: Any],
              let refresh = inner["refresh_token"] as? String, !refresh.isEmpty else { return nil }
        return UcTvAccount(refreshToken: refresh, accessToken: inner["access_token"] as? String,
                           deviceID: Self.newDeviceID())
    }
    public static func isSignedIn(_ service: DriveTVService) -> Bool { savedAccount(service) != nil }

    private func store(_ account: UcTvAccount?, replacing: String? = nil, raw: String? = nil) {
        var accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        let current = service == .quark ? accounts.quarkTv : accounts.ucTv
        // A sign-out or a newer sign-in since this refresh began wins.
        if let replacing, current?.refreshToken != replacing { return }
        if service == .quark { accounts.quarkTv = account } else {
            accounts.ucTv = account
            if let raw { accounts.ucToken = raw } // the shape plugins keep as their UC token
        }
        try? accounts.save()
    }
    public static func signOut(_ service: DriveTVService) {
        var accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        if service == .quark { accounts.quarkTv = nil } else { accounts.ucTv = nil; accounts.ucToken = "" }
        try? accounts.save()
    }

    // MARK: Sign-in code

    public struct Session: Sendable {
        /// QR image of the approve page, rendered locally from `link`.
        public let image: Data
        /// The page the drive's phone app opens to approve (what the QR holds).
        public let link: String?
        let queryToken: String
        let deviceID: String
        let started: Date
    }
    public enum Poll: Sendable { case waiting, expired, done }

    public func start() async throws -> Session {
        let deviceID = Self.newDeviceID()
        let (answer, status) = try await send(Self.request(client, path: "/oauth/authorize", query: [
            ("auth_type", "code"), ("client_id", client.clientID), ("scope", "netdisk"), ("qrcode", "0"),
        ], accessToken: "", deviceID: deviceID))
        guard Self.failure(answer, status: status) == nil,
              let page = answer["login_url"] as? String, page.hasPrefix("https://"),
              let token = answer["query_token"] as? String, !token.isEmpty,
              let image = Self.qrImage(page) else {
            Diagnostics.shared.record(.warning, "cloud.signin",
                                      "\(service) tv code refused status=\(status) errno=\(answer["errno"] ?? "-")")
            throw TVError.unsupported(L10n.text("Couldn't get a sign-in code. Try again."))
        }
        return Session(image: image, link: page, queryToken: token, deviceID: deviceID, started: Date())
    }

    public func poll(_ session: Session) async throws -> Poll {
        if Date().timeIntervalSince(session.started) > Self.codeLifetime { return .expired }
        let (answer, status) = try await send(Self.request(client, path: "/oauth/code", query: [
            ("client_id", client.clientID), ("scope", "netdisk"), ("query_token", session.queryToken),
        ], accessToken: "", deviceID: session.deviceID))
        if let failure = Self.failure(answer, status: status) {
            if failure.errno == 11003 { return .waiting } // 用户未确认授权
            Diagnostics.shared.record(.warning, "cloud.signin",
                                      "\(service) tv code ended errno=\(failure.errno) \(failure.message)")
            return .expired
        }
        guard let code = answer["code"] as? String, !code.isEmpty else { return .waiting }
        let (account, raw) = try await exchange(grant: ("code", code), deviceID: session.deviceID, keeping: nil)
        store(account, raw: raw)
        Diagnostics.shared.record(.info, "cloud.signin", "\(service) tv signed in")
        return .done
    }

    static func qrImage(_ text: String) -> Data? {
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(Data(text.utf8), forKey: "inputMessage")
        filter?.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter?.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImagePNG(cg)
    }

    // MARK: Original file

    /// The stored file itself through the TV interface; nil when no TV sign-in is saved.
    /// `expectedSize` guards against a wall clip standing in for the video.
    public func original(_ fid: String, name: String, expectedSize: Int64 = 0) async throws -> CloudStreams.Source? {
        guard Self.savedAccount(service) != nil else { return nil }
        let answer = try await call("/file", [("method", "download"), ("group_by", "source"), ("fid", fid),
                                              ("resolution", "low,normal,high,super,2k,4k"), ("support", "dolby_vision")])
        let data = (answer["data"] as? [String: Any]) ?? (answer["data"] as? [[String: Any]])?.first
        guard let address = data?["download_url"] as? String, let url = URL(string: address),
              url.scheme == "https" || url.scheme == "http" else {
            throw TVError.unsupported(L10n.text("%@ TV didn't return this file's original link.", self.name))
        }
        var size = (data?["size"] as? NSNumber)?.int64Value ?? 0
        if size <= 0 { size = try await probeLength(url) }
        if expectedSize > 0, size > 0, size < expectedSize / 2 {
            throw TVError.unsupported(L10n.text("%@ TV returned a short clip instead of this file.", self.name))
        }
        guard size > 0 else {
            throw TVError.unsupported(L10n.text("%@ TV didn't return this file's size.", self.name))
        }
        Diagnostics.shared.record(.info, "files", "\(service) route=tv-original \(size) bytes")
        return CloudStreams.Source(url: url, headers: ["User-Agent": Self.agent], length: Int(size), name: name)
    }

    /// Size from the first byte's Content-Range, headers only (a server ignoring the range
    /// would otherwise send the whole file).
    private func probeLength(_ url: URL) async throws -> Int64 {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(Self.agent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        bytes.task.cancel()
        if let http = response as? HTTPURLResponse,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = range.lastIndex(of: "/"),
           let total = Int64(range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces)), total > 0 {
            return total
        }
        if response.expectedContentLength > 0 { return response.expectedContentLength }
        return 0
    }

    // MARK: Requests

    private func call(_ path: String, _ query: [(String, String)]) async throws -> [String: Any] {
        guard var account = Self.savedAccount(service) else { throw CloudFilesError.signInRequired(name) }
        if (account.accessToken?.isEmpty ?? true) || (account.expires.map { $0 < Date().addingTimeInterval(300) } ?? false) {
            account = try await refreshed(account)
        }
        var (answer, status) = try await send(Self.request(client, path: path, query: query,
                                                           accessToken: account.accessToken ?? "",
                                                           deviceID: account.deviceID))
        if Self.tokenRejected(answer) {
            account = try await refreshed(account)
            (answer, status) = try await send(Self.request(client, path: path, query: query,
                                                           accessToken: account.accessToken ?? "",
                                                           deviceID: account.deviceID))
        }
        guard let failure = Self.failure(answer, status: status) else { return answer }
        Diagnostics.shared.record(.warning, "files",
                                  "\(service) tv \(path) status=\(status) errno=\(failure.errno) \(failure.message)")
        if Self.tokenRejected(answer) { throw CloudFilesError.signInRequired(name) }
        if !failure.message.isEmpty { throw TVError.unsupported(L10n.text("%@ says: %@", name, failure.message)) }
        throw TVError.http(status)
    }

    private func refreshed(_ account: UcTvAccount) async throws -> UcTvAccount {
        if let refreshing {
            do { return try await refreshing.value.0 }
            catch is DriveTVRefusal { throw CloudFilesError.signInRequired(name) }
        }
        // Another request already refreshed: its tokens are the ones to use.
        if let current = Self.savedAccount(service), !(current.accessToken?.isEmpty ?? true),
           current.refreshToken != account.refreshToken || current.accessToken != account.accessToken {
            return current
        }
        let task = Task { try await self.exchange(grant: ("refresh_token", account.refreshToken),
                                                  deviceID: account.deviceID, keeping: account.refreshToken) }
        refreshing = task
        defer { refreshing = nil }
        do {
            let (fresh, raw) = try await task.value
            store(fresh, replacing: account.refreshToken, raw: raw)
            Diagnostics.shared.record(.info, "files", "\(service) tv token refreshed")
            return fresh
        } catch is DriveTVRefusal {
            store(nil, replacing: account.refreshToken)
            Diagnostics.shared.record(.warning, "files", "\(service) tv sign-in ended: the refresh was refused")
            throw CloudFilesError.signInRequired(name)
        }
    }

    /// Partner token swap. Throws `DriveTVRefusal` when it answered without tokens.
    private func exchange(grant: (String, String), deviceID: String, keeping: String?) async throws -> (UcTvAccount, String) {
        let stamp = Self.milliseconds()
        var body: [String: Any] = ["req_id": Self.requestID(deviceID: deviceID, time: stamp),
                                   "app_ver": client.appVersion, "device_id": deviceID, "channel": client.channel]
        for (key, value) in Self.deviceFields { body[key] = value }
        body[grant.0] = grant.1
        var request = URLRequest(url: URL(string: client.tokenAPI)!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue(Self.agent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let (data, response) = try await URLSession.shared.data(for: request)
        let raw = String(decoding: data, as: UTF8.self)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let fields = answer["data"] as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (answer["code"] as? NSNumber)?.intValue == 200,
              (fields["errno"] as? NSNumber)?.intValue ?? 0 == 0,
              let access = fields["access_token"] as? String, !access.isEmpty else {
            Diagnostics.shared.record(.warning, "files",
                                      "\(service) tv token refused status=\(status) code=\(answer["code"] ?? "-") errno=\(fields["errno"] ?? "-")")
            guard (200..<300).contains(status) else { throw TVError.http(status) }
            throw DriveTVRefusal()
        }
        let refresh = (fields["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? keeping ?? ""
        guard !refresh.isEmpty else { throw DriveTVRefusal() }
        let lifetime = (fields["expires_in"] as? NSNumber)?.doubleValue ?? 0
        return (UcTvAccount(refreshToken: refresh, accessToken: access, deviceID: deviceID,
                            expires: lifetime > 0 ? Date().addingTimeInterval(lifetime) : nil), raw)
    }

    static func request(_ client: Client, path: String, query: [(String, String)],
                        accessToken: String, deviceID: String) -> URLRequest {
        let stamp = milliseconds()
        let items = [("req_id", requestID(deviceID: deviceID, time: stamp)), ("access_token", accessToken),
                     ("app_ver", client.appVersion), ("device_id", deviceID)]
            + deviceFields + [("channel", client.channel)] + query
        var components = URLComponents(string: client.api + path)!
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        components.percentEncodedQuery = items
            .map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.1)" }
            .joined(separator: "&")
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue(stamp, forHTTPHeaderField: "x-pan-tm")
        request.setValue(hex(SHA256.hash(data: Data("GET&\(path)&\(stamp)&\(client.signKey)".utf8))),
                         forHTTPHeaderField: "x-pan-token")
        request.setValue(client.clientID, forHTTPHeaderField: "x-pan-client-id")
        return request
    }

    private func send(_ request: URLRequest) async throws -> ([String: Any], Int) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:],
                    (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let failure as URLError {
            throw URLError(failure.code) // the address holds the access token; keep it out of errors
        }
    }

    static func failure(_ answer: [String: Any], status: Int) -> (errno: Int, message: String)? {
        let errno = (answer["errno"] as? NSNumber)?.intValue ?? 0
        let code = (answer["status"] as? NSNumber)?.intValue ?? 0
        if errno == 0, code >= 0, code < 400, (200..<300).contains(status) { return nil }
        return (errno != 0 ? errno : (code != 0 ? code : status), (answer["error_info"] as? String) ?? "")
    }
    static func tokenRejected(_ answer: [String: Any]) -> Bool {
        if let errno = (answer["errno"] as? NSNumber)?.intValue, rejectedToken.contains(errno) { return true }
        let message = ((answer["error_info"] as? String) ?? "").lowercased()
        return message.contains("access token") || message.contains("access_token") || message.contains("token无效")
    }
    static func milliseconds() -> String { String(Int64(Date().timeIntervalSince1970 * 1000)) }
    static func requestID(deviceID: String, time: String) -> String {
        hex(Insecure.MD5.hash(data: Data((deviceID + time).utf8)))
    }
    static func newDeviceID() -> String { hex(Insecure.MD5.hash(data: Data(UUID().uuidString.utf8))) }
    static func hex<Digest: Sequence>(_ digest: Digest) -> String where Digest.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

struct DriveTVRefusal: Error {}

#if canImport(UIKit)
import UIKit
private func UIImagePNG(_ image: CGImage) -> Data? { UIImage(cgImage: image).pngData() }
#elseif canImport(AppKit)
import AppKit
private func UIImagePNG(_ image: CGImage) -> Data? {
    NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
}
#endif

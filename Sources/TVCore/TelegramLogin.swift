import Foundation
import Security

/// Browsing a channel whose public preview Telegram withholds (see
/// `TelegramSource.withheldError`) is only possible signed in, over MTProto:
/// resolve the username and read its history without joining. That needs the
/// viewer's own api_id/api_hash (applied for at my.telegram.org — another
/// app's credentials must never be baked in) and then a phone-number sign-in.
///
/// The settings are stored and validated here; the MTProto client itself
/// (TDLib, in the app target) registers a `TelegramSignedInBrowsing`
/// provider, and a withheld channel is then read through it. Without a
/// signed-in provider the error names the exact next step.
public struct TelegramLoginSettings: Equatable, Sendable {
    public var apiID: String
    public var apiHash: String
    public var phone: String

    public init(apiID: String = "", apiHash: String = "", phone: String = "") {
        self.apiID = apiID
        self.apiHash = apiHash
        self.phone = phone
    }

    static let apiIDKey = "telegram.login.apiID"
    static let phoneKey = "telegram.login.phone"

    /// The api_id as a number, when it is one (my.telegram.org issues digits).
    public var apiIDValue: Int? {
        let trimmed = apiID.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber), let value = Int(trimmed), value > 0 else { return nil }
        return value
    }

    /// An api_hash is 32 hex characters.
    public var apiHashValid: Bool {
        let trimmed = apiHash.trimmingCharacters(in: .whitespaces)
        return trimmed.count == 32 && trimmed.allSatisfy(\.isHexDigit)
    }

    /// The phone in international form (`+` and digits), as MTProto sign-in wants it.
    public var phoneValid: Bool {
        let trimmed = phone.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("+") else { return false }
        let digits = trimmed.dropFirst().filter { $0 != " " && $0 != "-" }
        return (7...15).contains(digits.count) && digits.allSatisfy(\.isNumber)
    }

    /// The api_id/api_hash pair on its own: enough for QR sign-in (scan
    /// with Telegram on another device) and for restoring a saved session,
    /// neither of which needs the phone number.
    public var apiConfigured: Bool { apiIDValue != nil && apiHashValid }

    /// Ready for a phone-number sign-in attempt.
    public var isConfigured: Bool { apiConfigured && phoneValid }

    /// What QR sign-in / session restore still needs.
    public var missingAPI: [String] {
        var out: [String] = []
        if apiIDValue == nil { out.append("api_id") }
        if !apiHashValid { out.append("api_hash") }
        return out
    }

    /// What is still missing, for the settings page's status line.
    public var missing: [String] {
        var out: [String] = []
        if apiIDValue == nil { out.append("api_id") }
        if !apiHashValid { out.append("api_hash") }
        if !phoneValid { out.append(L10n.text("phone number")) }
        return out
    }

    public static func load(defaults: UserDefaults = .standard) -> TelegramLoginSettings {
        TelegramLoginSettings(apiID: defaults.string(forKey: apiIDKey) ?? "",
                              apiHash: TelegramLoginKeychain.apiHash() ?? "",
                              phone: defaults.string(forKey: phoneKey) ?? "")
    }

    public func save(defaults: UserDefaults = .standard) {
        defaults.set(apiID.trimmingCharacters(in: .whitespaces), forKey: Self.apiIDKey)
        defaults.set(phone.trimmingCharacters(in: .whitespaces), forKey: Self.phoneKey)
        TelegramLoginKeychain.save(apiHash: apiHash.trimmingCharacters(in: .whitespaces))
    }

    public static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: apiIDKey)
        defaults.removeObject(forKey: phoneKey)
        TelegramLoginKeychain.save(apiHash: nil)
    }
}

/// How a withheld channel is handled, given the sign-in configuration.
public enum TelegramBrowseRoute: Equatable, Sendable {
    /// No usable api_id/api_hash yet: the viewer applies at
    /// my.telegram.org and fills Settings → Telegram Sign-in Browsing.
    case needsConfiguration(missing: [String])
    /// Configured: sign in (QR scan, or phone number + code) in Account →
    /// Telegram Sign-in Browsing, then withheld channels read through the provider.
    case configured
}

public extension TelegramLoginSettings {
    var route: TelegramBrowseRoute {
        apiConfigured ? .configured : .needsConfiguration(missing: missingAPI)
    }
}

/// The api_hash (and, later, the MTProto session) in the keychain, this
/// device only — never in defaults, backups or logs.
enum TelegramLoginKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.dongxipaopao.ximplayer.telegram-login",
         kSecAttrAccount as String: "api-hash"]
    }

    static func apiHash() -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(apiHash: String?) {
        SecItemDelete(query as CFDictionary)
        guard let apiHash, !apiHash.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(apiHash.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

// MARK: - Signed-in browsing provider

/// One channel post read signed in (MTProto), in the shape the channel
/// source lists and plays. `videoAddress` is the episode address a video
/// post plays by (`tgfile://<channel>/<message id>`); the provider turns it
/// into a playable loopback stream when played. Links are the post's
/// external lines (drive shares and the like), as in the public preview.
public struct TelegramSignedInPost: Equatable, Sendable {
    public struct Link: Equatable, Sendable {
        public let name: String
        public let url: String
        public init(name: String, url: String) { self.name = name; self.url = url }
    }
    public let id: Int
    public let title: String
    public let text: String
    public let date: String
    public let videoAddress: String?
    public let links: [Link]
    /// The file the post carries is a song, not a video: it plays in the music player.
    public let isAudio: Bool
    public init(id: Int, title: String, text: String, date: String, videoAddress: String?, links: [Link], isAudio: Bool = false) {
        self.id = id; self.title = title; self.text = text; self.date = date
        self.videoAddress = videoAddress; self.links = links; self.isAudio = isAudio
    }
}

/// The signed-in (MTProto) reader the app target registers: TDLib lives
/// there, not in TVCore, so the core only knows this seam. A channel whose
/// public preview is withheld is listed, searched, opened and played
/// through it once the viewer has signed in; nothing here joins a channel.
public protocol TelegramSignedInBrowsing: Sendable {
    /// Whether a signed-in session is ready right now (starts the client
    /// from the saved settings when it can, so a returning viewer does not
    /// have to open the account page first).
    func isReady() async -> Bool
    /// One page of the channel's posts, newest first, older than
    /// `beforeID` when given; `query` searches the channel's history
    /// instead, with the same cursor.
    func posts(channel: String, beforeID: Int?, query: String?) async throws -> [TelegramSignedInPost]
    /// One post by its message id, nil when it is gone.
    func post(channel: String, id: Int) async throws -> TelegramSignedInPost?
    /// A playable address for a post's video (`tgfile://…`): the file
    /// downloads through MTProto and plays while it downloads.
    func playVideo(address: String) async throws -> URL
}

/// Where the app registers its signed-in reader, once at launch.
public enum TelegramSignedIn {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var registered: (any TelegramSignedInBrowsing)?
    public static var provider: (any TelegramSignedInBrowsing)? {
        get { lock.withLock { registered } }
        set { lock.withLock { registered = newValue } }
    }
    /// The episode address a signed-in post's video plays by.
    public static func videoAddress(channel: String, messageID: Int) -> String {
        "tgfile://\(channel)/\(messageID)"
    }
    public static func isVideoAddress(_ address: String) -> Bool {
        address.lowercased().hasPrefix("tgfile://")
    }
}

// MARK: - Signed-in video streaming

/// A video downloading through MTProto, read range by range by the loopback
/// media server: `read` waits for the asked bytes to arrive, so playback
/// starts before the download finishes and a seek asks for its own range.
public struct TelegramStreamSource: Sendable {
    public let length: Int64
    public let fileExtension: String
    public let read: @Sendable (ClosedRange<Int64>) async throws -> Data
    public init(length: Int64, fileExtension: String,
                read: @escaping @Sendable (ClosedRange<Int64>) async throws -> Data) {
        self.length = length; self.fileExtension = fileExtension; self.read = read
    }
}

/// The streams the loopback server can serve, by the id in their address.
/// A registration lives for the launch; replaying a post registers afresh.
public enum TelegramStreams {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var sources: [String: TelegramStreamSource] = [:]
    public static func register(_ source: TelegramStreamSource) -> String {
        let id = UUID().uuidString.lowercased()
        lock.withLock {
            // Keep the table small: only the newest few streams stay playable.
            if sources.count >= 8 { sources.removeAll() }
            sources[id] = source
        }
        return id
    }
    public static func source(id: String) -> TelegramStreamSource? {
        lock.withLock { sources[id] }
    }
}

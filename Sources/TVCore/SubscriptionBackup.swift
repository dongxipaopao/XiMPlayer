import Foundation

/// One backup file: every subscription, in list order, the texts of file-based subscriptions, and the saved
/// sign-ins (cloud-drive cookies, AList servers, Bilibili and Douyin), so another device restores all of it
/// without signing in again (#T592). The file holds cookies and passwords; the export and restore screens say
/// so, and it never goes into logs or diagnostics. iOS and tvOS read and write the same format.
public struct SubscriptionBackup: Codable, Sendable {
    /// A subscription as the backup keeps it: the entry and its place in the list, like SyncedSubscription.
    public struct Entry: Codable, Equatable, Sendable {
        public var address: String
        public var name: String
        public var enabled: Bool
        public var rank: Int
        public init(address: String, name: String, enabled: Bool, rank: Int) {
            self.address = address; self.name = name; self.enabled = enabled; self.rank = rank
        }
    }

    public var app = "XiMPlayer"
    public var kind = "subscriptions-backup"
    public var version = 1
    public var created = Date()
    /// ios or tvOS, informational only: both platforms read either one's file.
    public var platform = ""
    public var subscriptions: [Entry] = []
    /// File-based subscriptions by file name, as ImportedFilesSync carries them.
    public var importedFiles: [String: String] = [:]
    public var cloudDriveAccounts: CloudDriveAccounts?
    public var alistServers: [AListServer]?
    public var bilibili: BilibiliAccount?
    public var douyin: DouyinAccount?

    public init() {}

    /// App names a backup may carry: XiMPlayer, and XiPlayer from before the rename — an old
    /// XiPlayer backup restores here exactly like a new one.
    static let acceptedApps: Set<String> = ["XiMPlayer", "XiPlayer"]

    /// Reads a backup file's text. Nil when it is not one (wrong kind, or not JSON at all).
    /// Older backups (XiPlayer, or missing fields added since) decode too: missing keys take
    /// their defaults instead of rejecting the whole file.
    public static func decode(_ text: String) -> SubscriptionBackup? {
        guard let data = text.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let app = object["app"] as? String, acceptedApps.contains(app),
              object["kind"] as? String == "subscriptions-backup" else { return nil }
        object["app"] = "XiMPlayer"
        if object["version"] == nil { object["version"] = 1 }
        if object["created"] == nil { object["created"] = ISO8601DateFormatter().string(from: Date()) }
        if object["platform"] == nil { object["platform"] = "" }
        if object["subscriptions"] == nil { object["subscriptions"] = [[String: Any]]() }
        if object["importedFiles"] == nil { object["importedFiles"] = [String: String]() }
        if var accounts = object["cloudDriveAccounts"] as? [String: Any] {
            for key in ["quarkCookie", "ucCookie", "ucToken", "token"] where accounts[key] == nil {
                accounts[key] = ""
            }
            object["cloudDriveAccounts"] = accounts
        }
        guard let filled = try? JSONSerialization.data(withJSONObject: object),
              let backup = try? decoder.decode(SubscriptionBackup.self, from: filled) else { return nil }
        return backup
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    /// Encoder matching encoded(): ISO dates survive the round trip.
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// XiMPlayer-backup-20261209-2105.json, in the device's own locale-independent ordering.
    public static func fileName(now: Date = Date()) -> String {
        let parts = ISO8601DateFormatter().string(from: now).split(separator: "T")
        let day = parts.first.map { $0.replacingOccurrences(of: "-", with: "") } ?? "backup"
        let time = parts.count > 1 ? parts[1].prefix(5).replacingOccurrences(of: ":", with: "") : ""
        return "XiMPlayer-backup-\(day)-\(time).json"
    }

    /// The restore merge (#T592: 合并，去重合并): the current list keeps its entries and their order, and
    /// addresses the device does not have are appended in the backup's rank order with the backup's name
    /// and on/off state. Nothing here is removed.
    public static func merged(current: [SubscriptionEntry], with backup: [Entry]) -> [SubscriptionEntry] {
        current + newEntries(current: current, backup: backup).map {
            SubscriptionEntry(address: $0.address, name: $0.name, enabled: $0.enabled)
        }
    }

    /// How many subscriptions a restore would add, for the confirmation.
    public func addedSubscriptions(current: [SubscriptionEntry]) -> Int {
        Self.newEntries(current: current, backup: subscriptions).count
    }

    private static func newEntries(current: [SubscriptionEntry], backup: [Entry]) -> [Entry] {
        var seen = Set(current.map(\.address))
        // A Telegram channel already here under another spelling (case, @name, t.me
        // address, trailing slash) is already here; within the backup, its first
        // ranked spelling stands. Nothing current is removed or reordered.
        var channels = Set(current.compactMap { TelegramSource.identity(ofAddress: $0.address) })
        return backup.sorted { ($0.rank, $0.address) < ($1.rank, $1.address) }
            .filter { entry in
                guard seen.insert(entry.address).inserted else { return false }
                guard let channel = TelegramSource.identity(ofAddress: entry.address) else { return true }
                return channels.insert(channel).inserted
            }
    }

    /// Whether any sign-in travels in the file: the export and restore screens lead with this.
    public var containsSignIns: Bool {
        if let accounts = cloudDriveAccounts, !accounts.isEmpty { return true }
        if let servers = alistServers, servers.contains(where: { !$0.password.isEmpty || !$0.username.isEmpty || !$0.folderPassword.isEmpty }) { return true }
        if bilibili?.signedIn == true || douyin?.signedIn == true { return true }
        return false
    }

    /// Sign-in coverage for the confirmation: which kinds the file actually holds.
    public var signInSummary: (drives: Bool, servers: Int, bilibili: Bool, douyin: Bool) {
        (cloudDriveAccounts?.isEmpty == false, alistServers?.count ?? 0, bilibili?.signedIn == true, douyin?.signedIn == true)
    }
}

extension CloudDriveAccounts {
    /// Any sign-in field with a value, for SubscriptionBackup.containsSignIns.
    public var isEmpty: Bool {
        quarkCookie.isEmpty && quarkServiceTicket?.isEmpty != false && ucCookie.isEmpty && ucToken.isEmpty && ucTv == nil && quarkTv == nil && token.isEmpty
            && baiduCookie?.isEmpty != false && pan115Cookie?.isEmpty != false && tianyiToken?.isEmpty != false
            && pan123Token?.isEmpty != false && guangya == nil && xunlei == nil && wexPreferences?.isEmpty != false
    }

    /// Merges a backup's sign-ins in: a field the backup holds replaces this device's, a field the backup
    /// does not hold stays (#T592: restoring must not sign a device out of what only it has). True when changed.
    @discardableResult
    public mutating func merge(from backup: CloudDriveAccounts) -> Bool {
        var changed = false
        func take(_ value: String, into field: inout String) { if !value.isEmpty, value != field { field = value; changed = true } }
        func take(_ value: String?, into field: inout String?) { if let value, !value.isEmpty, value != field { field = value; changed = true } }
        take(backup.quarkCookie, into: &quarkCookie)
        take(backup.quarkServiceTicket, into: &quarkServiceTicket)
        take(backup.ucCookie, into: &ucCookie)
        take(backup.ucToken, into: &ucToken)
        if let value = backup.ucTv, value != ucTv { ucTv = value; changed = true }
        if let value = backup.quarkTv, value != quarkTv { quarkTv = value; changed = true }
        take(backup.token, into: &token)
        take(backup.baiduCookie, into: &baiduCookie)
        take(backup.pan115Cookie, into: &pan115Cookie)
        take(backup.tianyiToken, into: &tianyiToken)
        take(backup.pan123Token, into: &pan123Token)
        if let value = backup.guangya, value != guangya { guangya = value; changed = true }
        if let value = backup.xunlei, value != xunlei { xunlei = value; changed = true }
        if let preferences = backup.wexPreferences, !preferences.isEmpty {
            let merged = (wexPreferences ?? [:]).merging(preferences) { _, fresh in fresh }
            if merged != wexPreferences { wexPreferences = merged; changed = true }
        }
        return changed
    }
}

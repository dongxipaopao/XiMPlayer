import Foundation
import Security

/// Browsing a channel whose public preview Telegram withholds (see
/// `TelegramSource.withheldError`) is only possible signed in, over MTProto:
/// resolve the username and read its history without joining. That needs the
/// viewer's own api_id/api_hash (applied for at my.telegram.org — another
/// app's credentials must never be baked in) and then a phone-number sign-in.
///
/// This is the configuration half of that route, landed ahead of the MTProto
/// client itself: the settings are stored and validated, and opening a
/// withheld channel routes through `route(settings:)` so the message the
/// viewer gets names the exact next step. It does not sign in yet, and
/// nothing here pretends otherwise — the settings page and the error both
/// say the sign-in browsing is not connected in this build.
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

    /// Ready for a sign-in attempt once the MTProto client lands.
    public var isConfigured: Bool { apiIDValue != nil && apiHashValid && phoneValid }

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
    /// No usable api_id/api_hash/phone yet: the viewer applies at
    /// my.telegram.org and fills Settings → Telegram Sign-in Browsing.
    case needsConfiguration(missing: [String])
    /// Configured, but the MTProto sign-in client is not in this build yet.
    case configuredPendingClient
}

public extension TelegramLoginSettings {
    var route: TelegramBrowseRoute {
        isConfigured ? .configuredPendingClient : .needsConfiguration(missing: missing)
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

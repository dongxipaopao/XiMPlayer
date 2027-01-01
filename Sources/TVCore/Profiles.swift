import CryptoKit
import Foundation
import Observation

/// One person's library on a shared device (#1456): their subscriptions, favorites, Continue Watching, followed shows,
/// search history and source choices. The main profile is the library the app always had; each other one keeps its
/// own in a defaults suite and a folder of its own, so switching shows nothing of another profile's.
public struct Profile: Codable, Hashable, Identifiable, Sendable {
    public static let mainID = "main"
    public static let main = Profile(id: mainID, name: "")
    public let id: String
    /// Empty shows the default title.
    public var name: String
    /// A four-digit password kept as a salted hash, never the digits; nil for no password. The main profile has none.
    public var pinHash: String?
    public var pinSalt: String?

    public init(id: String = UUID().uuidString, name: String) {
        self.id = id; self.name = name
    }

    public var hasPIN: Bool { !isMain && pinHash != nil && pinSalt != nil }
    public static func isValidPIN(_ pin: String) -> Bool { pin.count == 4 && pin.allSatisfy { $0.isASCII && $0.isNumber } }
    static func hash(_ pin: String, salt: String) -> String {
        SHA256.hash(data: Data((salt + ":" + pin).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public func accepts(_ pin: String) -> Bool { hasPIN && pinHash == Self.hash(pin, salt: pinSalt ?? "") }

    public var isMain: Bool { id == Self.mainID }
    /// Display name everywhere a profile is named (account list, switching, settings, Move to):
    /// a password-protected （加密） profile carries a 🔒 after its name. Display only — `name` is untouched.
    public var title: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? L10n.text(isMain ? "Main Profile" : "Profile") : trimmed
        return hasPIN ? base + " 🔒" : base
    }
}

/// The profiles on this device and the one open. The list itself lives in the main defaults; it is not synced.
@MainActor @Observable public final class Profiles {
    public static let shared = Profiles()
    nonisolated static let listKey = "profiles.v1"
    nonisolated static let currentKey = "profiles.current"

    /// The main profile first, then the others in the order they were added.
    public private(set) var all: [Profile]
    public private(set) var currentID: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let suitePrefix: String
    @ObservationIgnored private var suites: [String: UserDefaults] = [:]

    public init(defaults: UserDefaults = .standard, root: URL? = nil, suitePrefix: String = "com.tvbox.yingxia.profile.") {
        self.defaults = defaults; self.suitePrefix = suitePrefix
        #if os(tvOS)
        self.root = root ?? URL.cachesDirectory.appending(path: "Profiles", directoryHint: .isDirectory)
        #else
        self.root = root ?? URL.applicationSupportDirectory.appending(path: "Profiles", directoryHint: .isDirectory)
        #endif
        let saved = defaults.data(forKey: Self.listKey).flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        var seen = Set<String>()
        let others = saved.filter { !$0.isMain && !$0.id.isEmpty && seen.insert($0.id).inserted }
        let list = [saved.first(where: \.isMain) ?? .main] + others
        let current = defaults.string(forKey: Self.currentKey)
        all = list
        currentID = list.contains { $0.id == current } ? current ?? Profile.mainID : Profile.mainID
        // A profile with a password is never reopened by a launch: the app starts in the main profile.
        if let open = list.first(where: { $0.id == currentID }), open.hasPIN {
            currentID = Profile.mainID
            defaults.set(Profile.mainID, forKey: Self.currentKey)
        }
    }

    public var current: Profile { all.first { $0.id == currentID } ?? all[0] }
    /// Where the open profile keeps what isn't the store's: the search histories.
    public var currentDefaults: UserDefaults { defaults(for: current) }

    /// The main defaults for the main profile, else the profile's own suite.
    public func defaults(for profile: Profile) -> UserDefaults {
        guard !profile.isMain else { return defaults }
        if let suite = suites[profile.id] { return suite }
        // A suite name is only refused when it is the app's own or the global domain, which these never are.
        let suite = UserDefaults(suiteName: suitePrefix + profile.id) ?? defaults
        suites[profile.id] = suite
        return suite
    }

    /// The folder for the profile's files (subscription copies, Continue Watching); nil for the main profile, whose
    /// files stay where they always were.
    public func folder(for profile: Profile) -> URL? {
        profile.isMain ? nil : root.appending(path: profile.id, directoryHint: .isDirectory)
    }

    @discardableResult public func add(named name: String, pin: String? = nil) -> Profile {
        var profile = Profile(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        if let pin, Profile.isValidPIN(pin) { Self.apply(pin, to: &profile) }
        all.append(profile)
        save()
        return profile
    }

    private static func apply(_ pin: String?, to profile: inout Profile) {
        guard let pin, !profile.isMain, Profile.isValidPIN(pin) else { profile.pinHash = nil; profile.pinSalt = nil; return }
        let salt = UUID().uuidString
        profile.pinSalt = salt
        profile.pinHash = Profile.hash(pin, salt: salt)
    }

    /// Sets a four-digit password on a profile other than the main one; nil removes it. Anything but four digits is refused.
    @discardableResult public func setPIN(_ pin: String?, for profile: Profile) -> Bool {
        guard !profile.isMain, let index = all.firstIndex(where: { $0.id == profile.id }) else { return false }
        if let pin, !Profile.isValidPIN(pin) { return false }
        Self.apply(pin, to: &all[index])
        save()
        return true
    }

    public func rename(_ profile: Profile, to name: String) {
        guard let index = all.firstIndex(where: { $0.id == profile.id }) else { return }
        all[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        save()
    }

    /// Remembers the profile to open; the store opens its library.
    public func select(_ profile: Profile) {
        guard all.contains(where: { $0.id == profile.id }) else { return }
        currentID = profile.id
        defaults.set(profile.id, forKey: Self.currentKey)
    }

    /// Deletes a profile other than the main one and the one open, with everything it kept. Files it added that no
    /// other profile lists go too.
    public func remove(_ profile: Profile) {
        guard !profile.isMain, profile.id != currentID, all.contains(where: { $0.id == profile.id }) else { return }
        let addresses = subscriptionAddresses(of: profile)
        all.removeAll { $0.id == profile.id }
        save()
        for address in addresses where ImportedFiles.isImported(address) && !lists(address, besides: nil) {
            ImportedFiles.remove(address)
        }
        // The deleted account's video cache, covers and read-ahead go with it; no other profile's do.
        DownloadLibrary.shared.removeAll(forProfile: profile.id)
        MediaCache.shared.removeAll(forProfile: profile.id)
        StreamDiskCache.clearReadAhead(profileID: profile.id)
        defaults(for: profile).removePersistentDomain(forName: suitePrefix + profile.id)
        suites[profile.id] = nil
        if let folder = folder(for: profile) { try? FileManager.default.removeItem(at: folder) }
    }

    /// Whether a profile other than `profile` lists this subscription address: an imported file's copy is shared by
    /// name, so one profile removing it must not take it from another.
    public func lists(_ address: String, besides profile: Profile?) -> Bool {
        all.contains { $0.id != profile?.id && subscriptionAddresses(of: $0).contains(address) }
    }

    /// The addresses of the profile's subscriptions, as the store saved them.
    func subscriptionAddresses(of profile: Profile) -> [String] {
        let data = defaults(for: profile).data(forKey: "subscriptions")
        return (data.flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) } ?? []).map(\.address)
    }

    /// Adds the subscriptions of one profile that another does not list yet, switched as they were, at the end of its
    /// list. Their cached copies are fetched again when the profile opens. Returns how many were added.
    @discardableResult public func copySubscriptions(from source: Profile, to target: Profile) -> Int {
        guard source.id != target.id, all.contains(where: { $0.id == source.id }), all.contains(where: { $0.id == target.id }) else { return 0 }
        func entries(_ profile: Profile) -> [SubscriptionEntry] {
            defaults(for: profile).data(forKey: "subscriptions").flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) } ?? []
        }
        var kept = entries(target)
        let have = Set(kept.map(\.address))
        let added = entries(source).filter { !have.contains($0.address) }
        guard !added.isEmpty else { return 0 }
        kept += added
        defaults(for: target).set(try? JSONEncoder().encode(kept), forKey: "subscriptions")
        return added.count
    }

    /// Adds one subscription of `source` to `target`, at the end of its list, unless the same address is already there.
    /// The original stays where it is. Returns whether it was added.
    @discardableResult public func copySubscription(_ entry: SubscriptionEntry, from source: Profile, to target: Profile) -> Bool {
        guard source.id != target.id, all.contains(where: { $0.id == source.id }), all.contains(where: { $0.id == target.id }) else { return false }
        let store = defaults(for: target)
        var kept = store.data(forKey: "subscriptions").flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) } ?? []
        guard !kept.contains(where: { $0.address == entry.address }) else { return false }
        kept.append(entry)
        store.set(try? JSONEncoder().encode(kept), forKey: "subscriptions")
        return true
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(all), forKey: Self.listKey)
    }
}

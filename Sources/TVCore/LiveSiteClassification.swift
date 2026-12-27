import Foundation
import Observation

/// Which sources list with the live sources instead of on-demand (R29). A live
/// spider (the viewer's `live_all.py` and kin) is classified live by itself; any
/// source — or a whole subscription from Settings' source lists, where a lone
/// `.py` is one entry — can be moved there or back from its long-press menu.
///
/// The viewer's moves are one persisted list of signed identities (`+` live,
/// `-` on-demand), saved in the open profile's defaults and synced through
/// iCloud like the pins and hides (`Store.setUpCloudSync`), so the phone and
/// the TV agree. A site identity matches Discover's saved site identity, so the
/// same key in two subscriptions moves independently; an entry identity covers
/// a subscription that has not loaded yet and is applied to its sources (and
/// consumed) once its document arrives (`applyEntryOverride`).
@MainActor @Observable public final class LiveSiteClassification {
    private var overrides: [String]
    /// Bumps when a source moves, so an open list redraws it in its new place.
    public private(set) var revision = 0
    private let defaults: UserDefaults
    /// Called after the list changes here (not after `adopt`), for iCloud sync.
    @ObservationIgnored public var onChange: (@MainActor () -> Void)?
    private static let storageKey = "liveSiteClassification.v1"
    /// Where the first R29 build kept the moves, device-local and profile-blind.
    private static let legacyMovedKey = "discover.movedToLive"
    private static let legacyUnmovedKey = "discover.movedFromLive"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.stringArray(forKey: Self.storageKey) {
            overrides = saved
        } else if defaults === UserDefaults.standard {
            // The main profile inherits the moves the earlier build saved here.
            overrides = (defaults.stringArray(forKey: Self.legacyMovedKey) ?? []).map { "+" + $0 }
                + (defaults.stringArray(forKey: Self.legacyUnmovedKey) ?? []).map { "-" + $0 }
            if !overrides.isEmpty { defaults.set(overrides, forKey: Self.storageKey) }
        } else {
            overrides = []
        }
    }

    public nonisolated static func identity(_ site: Site, origin: URL?) -> String {
        site.origin(or: origin ?? URL(string: "about:blank")!).absoluteString + "|" + site.key
            + "\u{1}" + site.name + "\u{1}" + site.api
    }
    private nonisolated static func entryIdentity(_ address: String) -> String { "entry\u{1}" + address }

    /// The script itself says it is a live source: a Python spider named for live
    /// TV (`live_all.py`, 直播四合一), not a film source that happens to contain
    /// the letters. `alive`/`lively` do not count.
    public nonisolated static func isAutoLive(_ site: Site) -> Bool {
        if site.name.contains("直播") { return true }
        guard site.runtime == .python else { return false }
        let text = [site.name, site.key, site.api, site.raw["ext"]?.string ?? ""]
            .joined(separator: " ").lowercased()
        return saysLive(text)
    }

    /// A lone Python spider's address says live before it has loaded, so
    /// `live_all.py` lists under Live Sources from the moment it is added.
    public nonisolated static func isAutoLiveAddress(_ address: String) -> Bool {
        guard let url = URL(string: address), url.path.lowercased().hasSuffix(".py") else { return false }
        return saysLive(url.path.lowercased())
    }

    private nonisolated static func saysLive(_ text: String) -> Bool {
        if text.contains("直播") { return true }
        let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return words.contains("live") || words.contains("livetv")
    }

    private func override(for identity: String) -> Bool? {
        if overrides.contains("+" + identity) { return true }
        if overrides.contains("-" + identity) { return false }
        return nil
    }

    /// Applies signed identities in one change: one save, one revision, one sync.
    private func apply(_ changes: [(identity: String, live: Bool?)]) {
        var next = overrides
        for change in changes {
            next.removeAll { $0 == "+" + change.identity || $0 == "-" + change.identity }
            if let live = change.live { next.append((live ? "+" : "-") + change.identity) }
        }
        guard next != overrides else { return }
        overrides = next
        defaults.set(overrides, forKey: Self.storageKey)
        revision += 1
        onChange?()
    }

    // MARK: One source

    public func isLive(_ site: Site, origin: URL?) -> Bool {
        override(for: Self.identity(site, origin: origin)) ?? Self.isAutoLive(site)
    }

    /// Moves the source to the live list, or back to on-demand when it is there.
    public func toggle(_ site: Site, origin: URL?) {
        apply([(Self.identity(site, origin: origin), !isLive(site, origin: origin))])
    }

    // MARK: One subscription (Settings' source lists)

    /// Whether the long-press menu offers 移动到直播 / 移回点播 for this entry: it
    /// holds sources that can move, or it is a lone `.py` not loaded yet. A live
    /// playlist and a Telegram subscription have no such move.
    public func canMoveSubscription(address: String, document: Subscription?) -> Bool {
        // An Xtream/Stalker account lists under Live Sources in Settings
        // as itself (R74); there is no move back to on-demand to offer.
        if SubscriptionCategory.isIPTV(address: address, document: document) { return false }
        if let document, !document.sites.isEmpty { return !document.sites.allSatisfy(\.isTelegram) }
        return URL(string: address)?.path.lowercased().hasSuffix(".py") == true
    }

    /// Whether the whole subscription lists as live: every source it holds is
    /// live-classified, or, before it loads, the viewer's move or its address
    /// says so. Settings' category and the menu's wording both read this.
    public func isLiveSubscription(address: String, document: Subscription?) -> Bool {
        if let document, !document.sites.isEmpty {
            return !document.sites.allSatisfy(\.isTelegram)
                && document.sites.allSatisfy { isLive($0, origin: document.origin) }
        }
        return override(for: Self.entryIdentity(address))
            ?? (SubscriptionCategory.of(address: address, document: document) == .live)
    }

    /// Moves every source the subscription holds, or the entry itself while it
    /// has not loaded. The entry then leaves its Settings category for the
    /// other one, and Discover lists its sources the same way.
    public func toggleSubscription(address: String, document: Subscription?) {
        let target = !isLiveSubscription(address: address, document: document)
        if let document, !document.sites.isEmpty {
            var changes: [(identity: String, live: Bool?)] =
                document.sites.map { (Self.identity($0, origin: document.origin), target) }
            changes.append((Self.entryIdentity(address), nil))
            apply(changes)
        } else {
            apply([(Self.entryIdentity(address), target)])
        }
    }

    /// A move made before the subscription loaded lands on its sources when
    /// they arrive, and the entry identity is spent: from then on the sources
    /// themselves carry the choice, so moving one in Discover stays moved.
    public func applyEntryOverride(address: String, document: Subscription) {
        guard !document.sites.isEmpty, let target = override(for: Self.entryIdentity(address)) else { return }
        var changes: [(identity: String, live: Bool?)] =
            document.sites.map { (Self.identity($0, origin: document.origin), target) }
        changes.append((Self.entryIdentity(address), nil))
        apply(changes)
    }

    // MARK: Keeping the list

    /// Identities saved under a subscription's old address, moved to its new one (#982).
    public func moveOrigin(from old: URL, to new: URL) {
        let next = overrides.map { signed -> String in
            let sign = signed.prefix(1), identity = String(signed.dropFirst())
            if identity.hasPrefix(old.absoluteString + "|") {
                return String(sign) + new.absoluteString + String(identity.dropFirst(old.absoluteString.count))
            }
            if identity == Self.entryIdentity(old.absoluteString) {
                return String(sign) + Self.entryIdentity(new.absoluteString)
            }
            return signed
        }
        guard next != overrides else { return }
        overrides = next
        defaults.set(overrides, forKey: Self.storageKey)
        revision += 1
        onChange?()
    }

    /// The saved signed identities, in order, as iCloud sync compares them.
    public var savedKeys: [String] { overrides }
    /// The list merged with other devices'.
    public func adopt(_ keys: [String]) {
        guard keys != overrides else { return }
        overrides = keys
        defaults.set(overrides, forKey: Self.storageKey)
        revision += 1
    }
}

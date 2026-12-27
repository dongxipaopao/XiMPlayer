import Foundation

/// The kinds Settings › Subscriptions and Sources groups its subscriptions into (T541). A subscription belongs to exactly one.
public enum SubscriptionCategory: String, CaseIterable, Identifiable, Sendable {
    case tvbox, catPaw, python, telegram, live
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .tvbox: L10n.text("TVBox")
        case .catPaw: L10n.text("CatPawOpen")
        case .python: L10n.text("Python")
        case .telegram: L10n.text("Telegram")
        case .live: L10n.text("Live Sources")
        }
    }
    public var symbol: String {
        switch self {
        case .tvbox: "tv.fill"
        case .catPaw: "pawprint.fill"
        case .python: "chevron.left.forwardslash.chevron.right"
        case .telegram: "paperplane.fill"
        case .live: "dot.radiowaves.left.and.right"
        }
    }

    /// Telegram: every source is a Telegram channel. CatPawOpen: the subscription is a CatPawOpen bundle. Live: live
    /// playlists and no sources, every source a live spider (`live_all.py` and kin, R29) — a subscription mixing a
    /// live spider with on-demand sources stays with those, and Discover still lists the spider with the live sources —
    /// or an Xtream/Stalker account (R74): its one catalog source made it read as TVBox, but it is a live source
    /// first, so it lists under Live Sources in Settings however its movies/series switches are set (its titles
    /// still list with the on-demand sources in Discover, and its channels with the live ones).
    /// Python: every source is a Python script. Everything else, mixed subscriptions included, is TVBox. A subscription
    /// not loaded yet (or off, or failed before its first copy) is told by its address, and moves by its content once
    /// it loads. The viewer's own moves override this; see `LiveSiteClassification` and `Store.category(of:)`.
    public static func of(address: String, document: Subscription?) -> SubscriptionCategory {
        if isIPTV(address: address, document: document) { return .live }
        guard let document else { return byAddress(address) }
        if document.sites.isEmpty { return document.lives.isEmpty ? byAddress(address) : .live }
        if document.sites.allSatisfy(\.isTelegram) { return .telegram }
        if document.sites.allSatisfy(\.isCatPawOpen) { return .catPaw }
        if document.sites.allSatisfy({ LiveSiteClassification.isAutoLive($0) }) { return .live }
        if document.sites.allSatisfy({ $0.runtime == .python }) { return .python }
        return .tvbox
    }

    /// The category with live classification left out: where a subscription the viewer moved
    /// back to on-demand lands (a live spider returns to Python, not to Live by its name).
    public static func base(address: String, document: Subscription?) -> SubscriptionCategory {
        // An Xtream/Stalker account's base is Live too (R74): there is no
        // on-demand category for it to be moved back to in Settings.
        if isIPTV(address: address, document: document) { return .live }
        guard let document else {
            return LiveSiteClassification.isAutoLiveAddress(address) ? .python : byAddress(address)
        }
        if document.sites.isEmpty { return document.lives.isEmpty ? base(address: address, document: nil) : .live }
        if document.sites.allSatisfy(\.isTelegram) { return .telegram }
        if document.sites.allSatisfy(\.isCatPawOpen) { return .catPaw }
        if document.sites.allSatisfy({ $0.runtime == .python }) { return .python }
        return .tvbox
    }

    /// Whether this subscription is an Xtream/Stalker account: its loaded
    /// sources are the account's own, or its address is one (an
    /// `xtream://`/`stalker://` address, a `player_api.php`/`get.php`
    /// panel address, a portal address with a MAC).
    static func isIPTV(address: String, document: Subscription?) -> Bool {
        if let document, !document.sites.isEmpty, document.sites.allSatisfy(\.isIPTV) { return true }
        return URL(string: address).flatMap(IPTVSource.parse) != nil
    }

    static func byAddress(_ address: String) -> SubscriptionCategory {
        guard let url = URL(string: address) else { return .tvbox }
        if IPTVSource.parse(url) != nil { return .live }
        if TelegramSource.channel(url) != nil { return .telegram }
        let path = url.path.lowercased()
        if path.hasSuffix(".py") { return LiveSiteClassification.isAutoLiveAddress(address) ? .live : .python }
        if path.hasSuffix(".m3u") || path.hasSuffix(".m3u8") || path.hasSuffix(".txt") { return .live }
        return .tvbox
    }
}

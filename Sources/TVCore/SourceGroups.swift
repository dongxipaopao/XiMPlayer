import Foundation

public enum SourceLists {
    /// Sources the home row, the home picker, and the More count may use. A Telegram
    /// channel spelled several ways lists once, under its first spelling.
    public static func browsable(_ sites: [Site], jarURL: URL?, userHidden: (Site) -> Bool) -> [Site] {
        let eligible = sites.filter { !$0.hidden && $0.canBrowse(jarURL: jarURL) && !userHidden($0) }
        return SourceStrategy.arrange(TelegramSource.deduplicated(eligible)) { _ in true }
    }
}

public struct SourceGroup: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case pinned, builtIn, subscription(String)
        /// Public Telegram channels, gathered like the Python spiders.
        case telegram
        /// The sources the viewer hid, last on the page.
        case hidden
    }
    public var kind: Kind
    public var title: String
    public var sites: [Site]
    public var id: String {
        switch kind {
        case .pinned: "pinned"
        case .builtIn: "builtIn"
        case .subscription(let address): address
        case .hidden: "hidden"
        case .telegram: "telegram"
        }
    }
}

public enum SourceGroups {
    /// The chip that gathers the imported Python spiders; shown through `L10n`.
    public static let pythonGroupTitle = "Python Sources"
    public static let telegramGroupTitle = "Telegram"
    public static func make(entries: [SubscriptionEntry], documents: [String: Subscription], builtIns: [Site], builtInOrigin: URL, mergedSites: [Site], pinOrder: [Site], userHidden: (Site) -> Bool, includeHidden: Bool, jarURL: URL?) -> [SourceGroup] {
        let pinKeys = Set(pinOrder.map { $0.origin(or: builtInOrigin).absoluteString + "|" + $0.sourceKey })
        // A pinned Telegram channel is pinned under any spelling: its other spellings
        // do not also list in the Telegram group beside the pinned one.
        let pinChannels = Set(pinOrder.compactMap { TelegramSource.identity(of: $0) })
        func isPinned(_ site: Site, fallback: URL) -> Bool {
            pinKeys.contains(site.origin(or: fallback).absoluteString + "|" + site.sourceKey)
                || pinOrder.contains { $0.sourceKey == site.sourceKey && $0.origin(or: fallback) == site.origin(or: fallback) }
                || TelegramSource.identity(of: site).map { pinChannels.contains($0) } == true
        }
        // Index merged sites by subscription once: filtering the whole merged list
        // per subscription was O(subscriptions x sites) with many sources added.
        var byOrigin: [URL: [Site]] = [:]
        for site in mergedSites where !site.isBuiltIn {
            if let origin = site.provenance?.origin { byOrigin[origin, default: []].append(site) }
        }
        func eligible(_ site: Site) -> Bool {
            !site.hidden && site.canBrowse(jarURL: jarURL) && (includeHidden || !userHidden(site))
        }
        var groups: [SourceGroup] = []
        let pinnedSites = TelegramSource.deduplicated(pinOrder.filter(eligible))
        if !pinnedSites.isEmpty { groups.append(SourceGroup(kind: .pinned, title: "Pinned Group", sites: pinnedSites)) }
        let builtInSites = TelegramSource.deduplicated(
            builtIns.filter { eligible($0) && !$0.isTelegram && !$0.isPanSou && !isPinned($0, fallback: builtInOrigin) })
        // 「盘搜」 is the Telegram group's first channel by default; no subscription order moves it.
        var telegramSites = builtIns.filter { eligible($0) && $0.isPanSou && !isPinned($0, fallback: builtInOrigin) }
            + builtIns.filter { eligible($0) && $0.isTelegram && !isPinned($0, fallback: builtInOrigin) }
        if !builtInSites.isEmpty { groups.append(SourceGroup(kind: .builtIn, title: "Recommended", sites: builtInSites)) }
        // Lone Python spiders the viewer imported share one chip, "Python Sources", in the place of the first of them, each
        // spider an item inside it. (Its id is that first spider's address, which the chip's move actions use.)
        var pythonIndex: Int?
        let telegramIndex = groups.count
        for entry in entries where entry.enabled {
            guard let document = documents[entry.address] else { continue }
            let origin = document.origin
            let own = (byOrigin[origin] ?? []).filter { !isPinned($0, fallback: origin) && eligible($0) }
            var arranged = SourceStrategy.arrange(own, where: { _ in true })
            telegramSites += arranged.filter(\.isTelegram)
            arranged = arranged.filter { !$0.isTelegram }
            if document.isSingleSpider, document.sites.first?.runtime == .python {
                guard !arranged.isEmpty else { continue }
                if let index = pythonIndex { groups[index].sites += arranged }
                else { pythonIndex = groups.count; groups.append(SourceGroup(kind: .subscription(entry.address), title: pythonGroupTitle, sites: arranged)) }
            } else if !arranged.isEmpty {
                groups.append(SourceGroup(kind: .subscription(entry.address), title: entry.title, sites: arranged))
            }
        }
        // By channel, not by key: `builtin.telegram.Foo`, `@foo` and a t.me-address
        // entry are one channel, listed under whichever spelling came first.
        telegramSites = TelegramSource.deduplicated(telegramSites)
        if !telegramSites.isEmpty {
            let index = min(telegramIndex, groups.count)
            groups.insert(SourceGroup(kind: .telegram, title: telegramGroupTitle, sites: telegramSites), at: index)
        }
        // Hidden sources leave their groups and wait in one group at the end, where they can be unhidden.
        if !includeHidden {
            let hidden = TelegramSource.deduplicated(
                (builtIns + mergedSites.filter { !$0.isBuiltIn }).filter { !$0.hidden && $0.canBrowse(jarURL: jarURL) && userHidden($0) })
            if !hidden.isEmpty { groups.append(SourceGroup(kind: .hidden, title: "Hidden Sources", sites: hidden)) }
        }
        return groups
    }

    /// The Watch Now source row. Pinned and built-in sources keep the order they were given.
    /// Every other source follows the sources page: one subscription after another, in that page's order.
    /// Hidden sources stay in their group on the sources page and do not join this row.
    public static func homeRow(pinned: [Site], builtIn: [Site], groups: [SourceGroup]) -> [Site] {
        let placed = Set((pinned + builtIn).map(\.id))
        let directory = groups.filter { $0.kind != .hidden }.flatMap(\.sites)
        return pinned + builtIn + directory.filter { !placed.contains($0.id) }
    }
}

public enum SubscriptionOrder {
    /// The displayed addresses after `address` is dropped onto the header of `target`. Dropping onto an
    /// earlier header inserts before it, onto a later header inserts after it. Indexes are from before the removal.
    public static func moving(_ address: String, onto target: String, in displayed: [String]) -> [String] {
        guard address != target, let from = displayed.firstIndex(of: address), let to = displayed.firstIndex(of: target) else { return displayed }
        var next = displayed
        next.remove(at: from)
        // After the removal a later target sits at `to - 1`, so inserting at `to` lands after it.
        next.insert(address, at: to)
        return next
    }

    public static func applying(displayed: [String], to subscriptions: [SubscriptionEntry]) -> [SubscriptionEntry] {
        let shown = Set(displayed)
        var next = displayed.makeIterator()
        return subscriptions.map { entry in
            guard shown.contains(entry.address), let address = next.next(), let replacement = subscriptions.first(where: { $0.address == address }) else { return entry }
            return replacement
        }
    }
}

/// R29: a live spider (the viewer's `live_all.py` and kin) belongs with the live
/// sources, not among the on-demand Python spiders. A Python source whose name,
/// key or script address says live/直播 is classified live by itself; any source
/// can be moved there (or back) from its long-press menu, and the choice sticks
/// on this device. Identity matches Discover's saved site identity, so the same
/// key in two subscriptions moves independently.
public enum LiveSiteClassification {
    static let movedKey = "discover.movedToLive"
    static let unmovedKey = "discover.movedFromLive"

    public static func identity(_ site: Site, origin: URL?) -> String {
        site.origin(or: origin ?? URL(string: "about:blank")!).absoluteString + "|" + site.key
            + "\u{1}" + site.name + "\u{1}" + site.api
    }

    /// The script itself says it is a live source: a Python spider named for live
    /// TV (`live_all.py`, 直播四合一), not a film source that happens to contain
    /// the letters. `alive`/`lively` do not count.
    public static func isAutoLive(_ site: Site) -> Bool {
        if site.name.contains("直播") { return true }
        guard site.runtime == .python else { return false }
        let text = [site.name, site.key, site.api, site.raw["ext"]?.string ?? ""]
            .joined(separator: " ").lowercased()
        if text.contains("直播") { return true }
        let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return words.contains("live")
    }

    private static func set(_ key: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }
    private static func save(_ values: Set<String>, _ key: String) {
        UserDefaults.standard.set(values.sorted(), forKey: key)
    }

    public static func isLive(_ site: Site, origin: URL?) -> Bool {
        let id = identity(site, origin: origin)
        if set(movedKey).contains(id) { return true }
        if set(unmovedKey).contains(id) { return false }
        return isAutoLive(site)
    }

    /// Moves the source to the live list, or back to on-demand when it is there.
    public static func toggle(_ site: Site, origin: URL?) {
        let id = identity(site, origin: origin)
        var moved = set(movedKey), unmoved = set(unmovedKey)
        if isLive(site, origin: origin) {
            moved.remove(id)
            if isAutoLive(site) { unmoved.insert(id) }
        } else {
            unmoved.remove(id)
            moved.insert(id)
        }
        save(moved, movedKey); save(unmoved, unmovedKey)
    }
}

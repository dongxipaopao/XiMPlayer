import Foundation
import Testing
@testable import TVCore

private func source(_ key: String, hide: Bool = false) -> Site {
    var raw: [String: JSONValue] = ["key": .string(key), "searchable": .number(1)]
    if hide { raw["hide"] = .number(1) }
    return Site(key: key, name: key, type: 1, api: "https://api.example/" + key, raw: raw)
}

@Test func browsableSourcesSkipJsonHidesAndUserHides() {
    let sites = [source("a"), source("b", hide: true), source("c")]
    let listed = SourceLists.browsable(sites, jarURL: nil) { $0.key == "c" }
    #expect(listed.map(\.key) == ["a"])
}

@Test @MainActor func searchEligibilitySkipsUserHidesAndCacheDropsThem() {
    let sites = [source("a"), source("b"), source("c", hide: true)]
    let eligible = SearchModel.eligible(sites, jarURL: nil) { $0.key == "b" }
    #expect(eligible.map(\.key) == ["a", "c"])
    let results = sites.map { SearchSourceResult(site: $0, page: nil, error: nil) }
    #expect(SearchModel.visible(results) { $0.key == "b" }.map(\.site.key) == ["a", "c"])
}

private func entry(_ address: String, name: String, enabled: Bool) -> SubscriptionEntry {
    SubscriptionEntry(address: address, name: name, enabled: enabled)
}

private func document(_ origin: String, keys: [String]) throws -> Subscription {
    let sites = keys.map { #"{"key":"\#($0)","name":"\#($0)","type":1,"api":"https://api.example/\#($0)"}"# }.joined(separator: ",")
    return try Subscription.parse(Data(#"{"sites":[\#(sites)]}"#.utf8), origin: URL(string: origin)!)
}

@Test func groupsPutPinsAndBuiltInsAboveSubscriptions() throws {
    let first = try document("https://one.example/a.json", keys: ["show", "secret"])
    let second = try document("https://two.example/b.json", keys: ["other"])
    let entries = [
        entry("https://one.example/a.json", name: "One", enabled: true),
        entry("https://off.example/c.json", name: "Off", enabled: false),
        entry("https://two.example/b.json", name: "Two", enabled: true),
    ]
    let merged = try #require(Subscription.merge([first, second]))
    let secret = try #require(merged.sites.first { $0.key == "secret" })
    let documents = [
        "https://one.example/a.json": first,
        "https://two.example/b.json": second,
    ]
    let hidden = SourceGroups.make(entries: entries, documents: documents, builtIns: [], builtInOrigin: first.origin, mergedSites: merged.sites, pinOrder: [secret], userHidden: { $0.key == "other" }, includeHidden: false, jarURL: nil)
    // The hidden source leaves its subscription's group for the Hidden group at the end.
    #expect(hidden.map(\.id) == ["pinned", "https://one.example/a.json", "hidden"])
    #expect(hidden[0].sites.map(\.key) == ["secret"])
    #expect(hidden[1].sites.map(\.key) == ["show"])
    #expect(hidden[2].sites.map(\.key) == ["other"])
    let shown = SourceGroups.make(entries: entries, documents: documents, builtIns: [], builtInOrigin: first.origin, mergedSites: merged.sites, pinOrder: [secret], userHidden: { $0.key == "other" }, includeHidden: true, jarURL: nil)
    #expect(shown.map(\.id) == ["pinned", "https://one.example/a.json", "https://two.example/b.json"])
}

private func document(_ origin: String, sites: [(key: String, api: String)]) throws -> Subscription {
    let items = sites.map { #"{"key":"\#($0.key)","name":"\#($0.key)","type":1,"api":"\#($0.api)"}"# }.joined(separator: ",")
    return try Subscription.parse(Data(#"{"sites":[\#(items)]}"#.utf8), origin: URL(string: origin)!)
}

@Test func laterSubscriptionGroupHoldsItsMergedSites() throws {
    let first = try document("https://one.example/a.json", sites: [
        (key: "same", api: "https://api.example/same"),
        (key: "clash", api: "https://api.example/one"),
    ])
    let second = try document("https://two.example/b.json", sites: [
        (key: "copy", api: "https://api.example/same"),
        (key: "clash", api: "https://api.example/two"),
    ])
    let merged = try #require(Subscription.merge([first, second]))
    let entries = [
        entry("https://one.example/a.json", name: "One", enabled: true),
        entry("https://two.example/b.json", name: "Two", enabled: true),
    ]
    let documents = [
        "https://one.example/a.json": first,
        "https://two.example/b.json": second,
    ]
    let groups = SourceGroups.make(entries: entries, documents: documents, builtIns: [], builtInOrigin: first.origin, mergedSites: merged.sites, pinOrder: [], userHidden: { _ in false }, includeHidden: false, jarURL: nil)
    #expect(groups.map(\.id) == ["https://one.example/a.json", "https://two.example/b.json"])
    #expect(groups[0].sites.map(\.key).sorted() == ["clash", "same"])
    let later = groups[1]
    #expect(later.sites.count == 1)
    let renamed = try #require(later.sites.first)
    #expect(renamed.key == "clash@" + second.tag)
    #expect(renamed.sourceKey == "clash")
    #expect(!later.sites.contains { $0.key == "copy" })
    #expect(renamed.origin(or: first.origin) == second.origin)
}

@Test func homeRowKeepsPinsAndBuiltInsThenFollowsTheDirectory() {
    let pin = source("pin")
    let firstBuiltIn = source("built-a")
    let secondBuiltIn = source("built-b")
    let later = source("later")
    let earlier = source("earlier")
    let groups = [
        SourceGroup(kind: .pinned, title: "Pinned Group", sites: [pin]),
        SourceGroup(kind: .builtIn, title: "Recommended", sites: [secondBuiltIn, firstBuiltIn]),
        SourceGroup(kind: .subscription("two"), title: "Two", sites: [later, pin]),
        SourceGroup(kind: .subscription("one"), title: "One", sites: [earlier]),
        SourceGroup(kind: .hidden, title: "Hidden Sources", sites: [source("hidden-src")]),
    ]
    let row = SourceGroups.homeRow(pinned: [pin], builtIn: [firstBuiltIn, secondBuiltIn], groups: groups)
    #expect(row.map(\.key) == ["pin", "built-a", "built-b", "later", "earlier"])
}

@Test func droppingAGroupMovesItTowardTheTarget() {
    let displayed = ["jia", "yi", "bing"]
    #expect(SubscriptionOrder.moving("jia", onto: "bing", in: displayed) == ["yi", "bing", "jia"])
    #expect(SubscriptionOrder.moving("jia", onto: "yi", in: displayed) == ["yi", "jia", "bing"])
    #expect(SubscriptionOrder.moving("bing", onto: "jia", in: displayed) == ["bing", "jia", "yi"])
    #expect(SubscriptionOrder.moving("jia", onto: "jia", in: displayed) == displayed)
    #expect(SubscriptionOrder.moving("jia", onto: "missing", in: displayed) == displayed)
}

@Test func draggingAVisibleSubscriptionLeavesTheHiddenSlot() {
    let entries = [
        entry("jia", name: "Jia", enabled: true),
        entry("yi", name: "Yi", enabled: false),
        entry("bing", name: "Bing", enabled: true),
    ]
    let moved = SubscriptionOrder.applying(displayed: ["bing", "jia"], to: entries)
    #expect(moved.map(\.address) == ["bing", "yi", "jia"])
    #expect(moved.map(\.name) == ["Bing", "Yi", "Jia"])
}

@Test func importedPythonSpidersShareOneChip() throws {
    let script = Data("from base.spider import Spider\nclass Spider(Spider):\n    def getName(self):\n        return 'x'\n".utf8)
    let one = try document("https://one.example/a.json", keys: ["show"])
    let five = try #require(Subscription.singleSpider(script, origin: URL(string: "https://files.yingxia.invalid/0___555.py")!))
    let other = try #require(Subscription.singleSpider(script, origin: URL(string: "https://files.yingxia.invalid/other.py")!))
    // A Python spider is browsable only where the platform can run Python; elsewhere no group is made for it.
    guard five.sites[0].canBrowse(jarURL: nil) else { return }
    let two = try document("https://two.example/b.json", keys: ["later"])
    let documents = [one.origin.absoluteString: one, five.origin.absoluteString: five, other.origin.absoluteString: other, two.origin.absoluteString: two]
    let merged = try #require(Subscription.merge([one, five, other, two]))
    let entries = [one, five, two, other].map { entry($0.origin.absoluteString, name: "", enabled: true) }
    let groups = SourceGroups.make(entries: entries, documents: documents, builtIns: [], builtInOrigin: one.origin, mergedSites: merged.sites, pinOrder: [], userHidden: { _ in false }, includeHidden: false, jarURL: nil)
    // One "Python Sources" chip where the first spider stands, holding every spider; other subscriptions keep their chips.
    #expect(groups.map(\.title) == [entries[0].title, "Python Sources", entries[2].title])
    #expect(groups[1].id == five.origin.absoluteString)
    #expect(groups[1].sites.map(\.key).sorted() == ["0___555", "other"])
    #expect(groups.flatMap(\.sites).count == 4)
    // The sites keep their own subscription, so what is remembered per source and its subscription page still find it.
    #expect(Set(groups[1].sites.compactMap { $0.provenance?.origin }) == [five.origin, other.origin])
}

@Test @MainActor func telegramChannelsListAndSearchOnceAcrossSpellings() {
    func telegram(_ key: String, _ name: String, ext: JSONValue) -> Site {
        Site(key: key, name: name, type: 3, api: "csp_YingxiaTelegram",
             raw: ["key": .string(key), "name": .string(name), "type": .number(3),
                   "api": .string("csp_YingxiaTelegram"), "searchable": .number(1), "ext": ext])
    }
    let first = telegram("builtin.telegram.Kuyupan", "@Kuyupan", ext: .object(["channel": .string("Kuyupan")]))
    let again = telegram("tg_copy", "酷云盘", ext: .string("https://t.me/kuyupan/"))
    let other = telegram("builtin.telegram.ucquark", "@ucquark", ext: .object(["channel": .string("ucquark")]))
    let pansouCopy = Site(key: "pansou_copy", name: "盘搜", type: 3, api: "csp_YingxiaPanSou",
                          raw: ["key": .string("pansou_copy"), "searchable": .number(1)])
    let sites = [first, again, other, PanSouSource.site(), pansouCopy]
    let origin = URL(string: "https://example.com/config.json")!
    let groups = SourceGroups.make(entries: [], documents: [:], builtIns: sites,
                                   builtInOrigin: origin, mergedSites: sites, pinOrder: [again],
                                   userHidden: { _ in false }, includeHidden: false, jarURL: nil)
    // The pinned spelling stands; the channel does not list again in Telegram, and
    // 盘搜 lists once, first in its group.
    #expect(groups.first { $0.kind == .pinned }?.sites.map(\.key) == ["tg_copy"])
    #expect(groups.first { $0.kind == .telegram }?.sites.map(\.key)
            == [PanSouSource.key, "builtin.telegram.ucquark"])
    // Search asks each channel once, first eligible spelling.
    #expect(SearchModel.eligible(sites, jarURL: nil) { _ in false }.map(\.key)
            == ["builtin.telegram.Kuyupan", "builtin.telegram.ucquark", PanSouSource.key])
    #expect(SourceLists.browsable(sites, jarURL: nil) { _ in false }.map(\.key).sorted()
            == ["builtin.telegram.Kuyupan", "builtin.telegram.ucquark", PanSouSource.key].sorted())
}

@Test func livePythonSpiderClassifiesAsLive() {
    // R29: live_all.py belongs with the live sources by itself.
    let live = Site(key: "live_all", name: "live_all", type: 3,
                    api: "https://files.example.com/live_all.py", raw: [:])
    #expect(LiveSiteClassification.isAutoLive(live))
    let named = Site(key: "zb", name: "直播四合一", type: 3,
                     api: "https://example.com/zb.py", raw: [:])
    #expect(LiveSiteClassification.isAutoLive(named))
    // A film spider whose name merely contains the letters stays on-demand.
    let film = Site(key: "alive", name: "Alive Movies", type: 3,
                    api: "https://example.com/alive.py", raw: [:])
    #expect(!LiveSiteClassification.isAutoLive(film))
    let vod = Site(key: "vod", name: "影视", type: 3,
                   api: "https://example.com/vod.py", raw: [:])
    #expect(!LiveSiteClassification.isAutoLive(vod))
}

@Test func liveSpiderSubscriptionListsUnderLiveSources() throws {
    // R29: live_all.py is a Live Source in Settings too, loaded or not, and
    // moving it back lands in Python (its base), not Live by its name again.
    #expect(SubscriptionCategory.of(address: "https://example.com/py/live_all.py", document: nil) == .live)
    #expect(SubscriptionCategory.of(address: "https://example.com/py/vod.py", document: nil) == .python)
    #expect(SubscriptionCategory.base(address: "https://example.com/py/live_all.py", document: nil) == .python)
    let live = Subscription(origin: URL(string: "https://example.com/py/live_all.py")!, importedAt: Date(),
                            sites: [Site(key: "live_all", name: "live_all", type: 3,
                                         api: "https://example.com/py/live_all.py", raw: [:])],
                            lives: [], raw: [:])
    #expect(SubscriptionCategory.of(address: "https://example.com/py/live_all.py", document: live) == .live)
    #expect(SubscriptionCategory.base(address: "https://example.com/py/live_all.py", document: live) == .python)
    // A config mixing a live spider with on-demand Python stays Python as a whole.
    let mixed = Subscription(origin: URL(string: "https://example.com/py.json")!, importedAt: Date(),
                             sites: live.sites + [Site(key: "vod", name: "影视", type: 3,
                                                       api: "https://example.com/vod.py", raw: [:])],
                             lives: [], raw: [:])
    #expect(SubscriptionCategory.of(address: "https://example.com/py.json", document: mixed) == .python)
}

@Test @MainActor func liveMovesPersistAndApplyToUnloadedSubscriptions() throws {
    let defaults = try #require(UserDefaults(suiteName: "live-classification-\(UUID().uuidString)"))
    let address = "https://example.com/py/zb.py"
    let site = Site(key: "zb", name: "zb", type: 3, api: address, raw: [:])
    let document = Subscription(origin: URL(string: address)!, importedAt: Date(),
                                sites: [site], lives: [], raw: [:])
    let classification = LiveSiteClassification(defaults: defaults)
    // Not loaded yet: the menu still offers the move, and it sticks.
    #expect(classification.canMoveSubscription(address: address, document: nil))
    #expect(!classification.isLiveSubscription(address: address, document: nil))
    classification.toggleSubscription(address: address, document: nil)
    #expect(classification.isLiveSubscription(address: address, document: nil))
    // Once it loads, the move lands on the source itself (Discover reads that).
    classification.applyEntryOverride(address: address, document: document)
    #expect(classification.isLive(site, origin: document.origin))
    #expect(classification.isLiveSubscription(address: address, document: document))
    // A fresh instance on the same defaults (the other end, next launch) agrees.
    let reloaded = LiveSiteClassification(defaults: defaults)
    #expect(reloaded.isLive(site, origin: document.origin))
    // Moving the whole subscription back clears it everywhere.
    reloaded.toggleSubscription(address: address, document: document)
    #expect(!reloaded.isLive(site, origin: document.origin))
    #expect(!LiveSiteClassification(defaults: defaults).isLiveSubscription(address: address, document: document))
    // A live playlist has no such move.
    #expect(!reloaded.canMoveSubscription(address: "https://example.com/live.m3u", document: nil))
}

@Test func importedJavaScriptAndIPTVShareTheirChips() throws {
    // R63: added JS files gather under JS源 like py files under py源, and
    // every Xtream/Stalker on-demand source gathers under 点播源 in the
    // source switch instead of one chip per panel.
    let script = Data("var spider = { detail: function () {} }; __JS_SPIDER__ = spider;".utf8)
    let jsOne = try #require(Subscription.singleSpider(script, origin: URL(string: "https://files.yingxia.invalid/a.js")!))
    let jsTwo = try #require(Subscription.singleSpider(script, origin: URL(string: "https://files.yingxia.invalid/b.js")!))
    let xtream = try #require(IPTVSource.xtream(server: "panel.example.com:8080", username: "u", password: "p"))
    let stalker = try #require(IPTVSource.stalker(portal: "portal.example.com:8080", mac: "00:1A:79:12:34:56"))
    let documents = [jsOne, jsTwo, xtream.subscription(), stalker.subscription()]
    let merged = try #require(Subscription.merge(documents))
    let entries = documents.map { entry($0.origin.absoluteString, name: "", enabled: true) }
    let groups = SourceGroups.make(entries: entries,
                                   documents: Dictionary(uniqueKeysWithValues: documents.map { ($0.origin.absoluteString, $0) }),
                                   builtIns: [], builtInOrigin: jsOne.origin, mergedSites: merged.sites,
                                   pinOrder: [], userHidden: { _ in false }, includeHidden: false, jarURL: nil)
    // A JavaScript spider is browsable only where the platform can run it.
    if jsOne.sites[0].canBrowse(jarURL: nil) {
        #expect(groups.map(\.title) == ["JS Sources", "Sources"])
        #expect(groups[0].sites.count == 2)
    } else {
        #expect(groups.map(\.title) == ["Sources"])
    }
    #expect(groups.last?.sites.count == 2)
    #expect(groups.last?.sites.allSatisfy(\.isIPTV) == true)
}

import Foundation
import Testing
@testable import TVCore

/// 「盘搜」: PanSou answers in several shapes; all of them list as titles whose detail
/// offers each share link as its own drive line, and the channel sits first in Telegram.
struct PanSouSourceTests {
    private func json(_ text: String) -> JSONValue {
        try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    @Test func mergedByTypeGroupsSameTitleAcrossDrives() {
        let groups = PanSouSource.groups(from: json("""
        {"code":0,"data":{"merged_by_type":{
          "quark":[{"title":"繁花 全30集","url":"https://pan.quark.cn/s/abc123","datetime":"2026-12-01 10:00:00","source":"tgchan"}],
          "baidu":[{"note":"繁花 全30集","link":"https://pan.baidu.com/s/1xyz","password":"9527","date":"2026-12-02"}],
          "xunlei":[{"title":"繁花 全30集","share_url":"https://pan.xunlei.com/s/VP8abc?pwd=jnqn"}],
          "aliyun":[{"title":"另一部","url":"https://www.alipan.com/s/def456"}]
        }}}
        """), keyword: "繁花")
        #expect(groups.count == 2)
        let first = groups[0]
        #expect(first.title == "繁花 全30集")
        #expect(Set(first.driveKeys) == ["quark", "baidu", "xunlei"])
        #expect(first.links.first { $0.drive == "baidu" }?.url.contains("pwd=9527") == true)
        #expect(first.remarks.contains("夸克"))
        #expect(first.remarks.contains("tgchan"))
    }

    @Test func flatResultsAndBuriedAddressesParse() {
        let groups = PanSouSource.groups(from: json("""
        {"data":{"results":[
          {"name":"片名","url":"夸克：https://pan.quark.cn/s/abc123 提取码 ab12","cloud_type":"夸克"},
          {"title":"片名","share":"https://drive.uc.cn/s/xyz789","type":"uc"}
        ]}}
        """), keyword: "片名")
        #expect(groups.count == 1)
        #expect(Set(groups[0].driveKeys) == ["quark", "uc"])
        #expect(groups[0].links[0].url == "https://pan.quark.cn/s/abc123")
    }

    @Test func detailIDRoundTripsAndDetailHasOneLinePerDrive() {
        let groups = PanSouSource.groups(from: json("""
        {"data":{"merged_by_type":{
          "quark":[{"title":"片名","url":"https://pan.quark.cn/s/abc123"}],
          "baidu":[{"title":"片名","url":"https://pan.baidu.com/s/1xyz?pwd=9527"}]
        }}}
        """), keyword: "片名")
        let group = groups[0]
        let decoded = PanSouSource.decode(group.videoID)
        #expect(decoded?.title == "片名")
        #expect(decoded?.links.count == 2)
        let fields = PanSouSource.detailFields(title: group.title, links: decoded!.links, id: group.videoID)
        #expect(fields["vod_play_from"]?.string?.components(separatedBy: "$$$").count == 2)
        #expect(fields["vod_play_url"]?.string?.contains("pan.quark.cn") == true)
        #expect(fields["vod_play_url"]?.string?.contains("pan.baidu.com") == true)
    }

    @Test func panSouIsFirstInTelegramGroup() {
        let origin = URL(string: "https://example.com/config.json")!
        let telegram = TelegramSource.site("somechannel")
        let groups = SourceGroups.make(entries: [], documents: [:],
                                       builtIns: [telegram, PanSouSource.site()],
                                       builtInOrigin: origin, mergedSites: [], pinOrder: [],
                                       userHidden: { _ in false }, includeHidden: false, jarURL: nil)
        let group = groups.first { $0.kind == .telegram }
        #expect(group?.sites.first?.isPanSou == true)
        #expect(group?.sites.count == 2)
    }

    @Test func withCloudFilesInjectsPanSouOnce() {
        let origin = URL(string: "https://example.com/config.json")!
        let base = Subscription(origin: origin, importedAt: Date(), sites: [], lives: [], raw: [:])
        let once = base.withCloudFiles()
        #expect(once.sites.first?.isPanSou == true)
        #expect(once.withCloudFiles().sites.filter(\.isPanSou).count == 1)
        #expect(once.withCloudFiles().sites.filter(\.isTelegramSearch).count == 1)
    }

    @Test func withCloudFilesKeepsAConfigurationsOwnPanSouAndSearch() {
        let origin = URL(string: "https://example.com/config.json")!
        func copy(_ key: String, _ name: String, _ api: String) -> Site {
            Site(key: key, name: name, type: 3, api: api,
                 raw: ["key": .string(key), "name": .string(name), "type": .number(3),
                       "api": .string(api), "searchable": .number(1)])
        }
        let base = Subscription(origin: origin, importedAt: Date(), sites: [
            copy("my_pansou", "盘搜", "csp_YingxiaPanSou"),
            copy("BUILTIN.PANSOU", "盘搜", "csp_YingxiaPanSou"),
            copy("my_search", "频道搜索", "csp_YingxiaTelegram"),
        ], lives: [], raw: [:])
        let shown = base.withCloudFiles()
        #expect(shown.sites.filter(\.isPanSou).map(\.key) == ["my_pansou"])
        #expect(shown.sites.filter(\.isTelegramSearch).map(\.key) == ["my_search"])
    }

    @Test func defaultAddressesKeepShippedFirstAndWpssSecond() {
        #expect(PanSouSource.defaultEntries.map(\.url) == [
            "https://tgsou.lmentor.dpdns.org",
            "https://www.wpss.best",
            "https://so.252035.xyz",
            "https://pansou.app",
            "https://pansou.259952.xyz",
        ])
        #expect(PanSouSource.defaultEntries.allSatisfy { $0.enabled })
    }

    @Test func savedAddressesKeepOrderAndSwitches() {
        let defaults = UserDefaults(suiteName: "pansou.tests.\(UUID().uuidString)")!
        #expect(PanSouSource.entries(defaults: defaults) == PanSouSource.defaultEntries)
        PanSouSource.saveEntries([
            .init(url: "www.wpss.best/", enabled: true),
            .init(url: "https://tgsou.lmentor.dpdns.org", enabled: false),
            .init(url: "https://www.wpss.best", enabled: false),
            .init(url: "not an address", enabled: true),
        ], defaults: defaults)
        #expect(PanSouSource.entries(defaults: defaults).map(\.url)
                == ["https://www.wpss.best", "https://tgsou.lmentor.dpdns.org"])
        #expect(PanSouSource.enabledAddresses(defaults: defaults) == ["https://www.wpss.best"])
        #expect(PanSouSource.normalizedAddress("example.com") == "https://example.com")
        #expect(PanSouSource.normalizedAddress("https://") == nil)
    }
}

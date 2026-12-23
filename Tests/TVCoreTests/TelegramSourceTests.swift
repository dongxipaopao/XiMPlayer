import Foundation
import Testing
@testable import TVCore

@Test func telegramChannelAddressesNameTheirChannel() {
    #expect(TelegramSource.channel(URL(string: "https://t.me/RMDJ33")!) == "RMDJ33")
    #expect(TelegramSource.channel(URL(string: "https://t.me/s/RMDJ33")!) == "RMDJ33")
    #expect(TelegramSource.channel(URL(string: "https://telegram.me/RMDJ33/1175")!) == "RMDJ33")
    #expect(TelegramSource.channel(URL(string: "https://t.me/RMDJ33/1175?comment=38825")!) == "RMDJ33")
    // Invite links and private channels have no public preview.
    #expect(TelegramSource.channel(URL(string: "https://t.me/+AbCdEfGh")!) == nil)
    #expect(TelegramSource.channel(URL(string: "https://t.me/joinchat/AAAAAE")!) == nil)
    #expect(TelegramSource.channel(URL(string: "https://t.me/c/1234567/89")!) == nil)
    #expect(TelegramSource.channel(URL(string: "https://example.com/RMDJ33")!) == nil)
}

@Test func telegramChannelImportsAsOneBuiltInSource() {
    let subscription = TelegramSource.subscription("RMDJ33", origin: URL(string: "https://t.me/RMDJ33")!)
    #expect(subscription.sites.count == 1)
    let site = subscription.sites[0]
    #expect(site.key == "builtin.telegram.rmdj33")
    #expect(site.api == "csp_YingxiaTelegram")
    #expect(site.isTelegram)
    #expect(site.isBuiltIn)
    #expect(TelegramSource.channel(of: site) == "RMDJ33")
}

// The channel's subscription carries no spider, and its `csp_` api reads as a JAR class, so the
// source lists, the home row and search left it out (#2012).
@Test func telegramChannelIsBrowsableWithoutASpider() {
    let origin = URL(string: "https://t.me/RMDJ33")!
    let site = TelegramSource.subscription("RMDJ33", origin: origin).sites[0]
    #expect(site.canBrowse(jarURL: nil))
    // Merged with another subscription that has a JAR: the channel's own subscription still has none.
    var merged = site
    merged.provenance = SourceProvenance(origin: origin, spider: nil)
    #expect(merged.canBrowse(jarURL: URL(string: "https://example.com/spider.jar")))
    #expect(SourceLists.browsable([merged], jarURL: nil, userHidden: { _ in false }).map(\.key) == [site.key])
}

@Test func telegramPreviewPostsCarryTitlesPostersAndEpisodeLinks() {
    let posts = TelegramSource.posts(in: telegramPreview, channel: "RMDJ33")
    #expect(posts.count == 2)
    let drama = posts[0]
    #expect(drama.id == 1175)
    #expect(drama.title == "测试短剧")
    #expect(drama.poster == "https://cdn.example.com/poster.jpg")
    #expect(drama.date == "2026-11-20")
    #expect(drama.video == nil)
    #expect(drama.links.map(\.name) == ["第1集-第10集", "第11集-第20集", "主线路"])
    #expect(drama.links.last?.url == "https://bit.ly/example")
    #expect(drama.links[0].url == "https://t.me/RMDJ33/1175?comment=38825")
    let clip = posts[1]
    #expect(clip.id == 1176)
    #expect(clip.video == "https://cdn.example.com/movie.mp4")
}

@Test func telegramPostDetailsListCommentRangesAsEpisodes() throws {
    let drama = TelegramSource.posts(in: telegramPreview, channel: "RMDJ33")[0]
    let fields = try TelegramSource.details(drama, channel: "RMDJ33")
    #expect(fields["vod_play_from"]?.string == "Telegram")
    let episodes = fields["vod_play_url"]?.string ?? ""
    #expect(episodes.contains("第1集-第10集$https://t.me/RMDJ33/1175?comment=38825&embed=1"))
    #expect(episodes.contains("第11集-第20集$https://t.me/RMDJ33/1175?comment=38826&embed=1"))
    #expect(episodes.contains("https://bit.ly/example"))
}

@Test func telegramEmbedPagesGiveTheirDirectVideo() {
    let embed = #"<div class="tgme_widget_message" data-post="RMDJ33/1175"><video src="https://cdn.example.com/ep1.mp4" controls></video></div>"#
    #expect(TelegramSource.video(in: embed) == "https://cdn.example.com/ep1.mp4")
    #expect(TelegramSource.embedAddress("https://t.me/RMDJ33/1175?comment=38825") == "https://t.me/RMDJ33/1175?comment=38825&embed=1")
    #expect(TelegramSource.embedAddress("https://bit.ly/example") == "https://bit.ly/example")
}

private let telegramPreview = """
<div class="tgme_widget_message_wrap js-widget_message_wrap"><div class="tgme_widget_message text_not_supported_wrap js-widget_message" data-post="RMDJ33/1175">
<div class="tgme_widget_message_user"><a href="https://t.me/RMDJ33"><i class="tgme_widget_message_user_photo"><img src="https://cdn.example.com/avatar.jpg"></i></a></div>
<div class="tgme_widget_message_bubble">
<a class="tgme_widget_message_photo_wrap" href="https://t.me/RMDJ33/1175" style="background-image:url('https://cdn.example.com/poster.jpg')"></a>
<div class="tgme_widget_message_text js-message_text" dir="auto">测试短剧<br>简介内容<br>剧集选择：<a href="https://t.me/RMDJ33/1175?comment=38825">第1集-第10集</a> <a href="https://t.me/RMDJ33/1175?comment=38826">第11集-第20集</a><br>主线路： <a href="https://bit.ly/example" target="_blank">https://bit.ly/example</a></div>
<div class="tgme_widget_message_footer"><a class="tgme_widget_message_date" href="https://t.me/RMDJ33/1175"><time datetime="2026-11-20T12:00:00+00:00" class="time">12:00</time></a></div>
</div></div></div>
<div class="tgme_widget_message_wrap js-widget_message_wrap"><div class="tgme_widget_message js-widget_message" data-post="RMDJ33/1176">
<div class="tgme_widget_message_video_player"><video src="https://cdn.example.com/movie.mp4" poster="https://cdn.example.com/p.jpg"></video></div>
<div class="tgme_widget_message_text js-message_text" dir="auto">直发视频</div>
<time datetime="2026-11-21T08:30:00+00:00" class="time">08:30</time>
</div></div>
"""

@Test func telegramWebMirrorAddressNamesItsChannelAndHost() {
    let mirror = URL(string: "https://tg.gendago.cc/s/RMDJ33")!
    #expect(TelegramSource.channel(mirror) == "RMDJ33")
    #expect(TelegramSource.origin(of: mirror) == "tg.gendago.cc")
    // Only the preview's own address shape counts for a host that is not Telegram's.
    #expect(TelegramSource.channel(URL(string: "https://tg.gendago.cc/RMDJ33")!) == nil)
    #expect(TelegramSource.channel(URL(string: "http://tg.gendago.cc/s/RMDJ33")!) == nil)
    let site = TelegramSource.subscription("RMDJ33", origin: mirror).sites[0]
    #expect(TelegramSource.host(of: site) == "tg.gendago.cc")
    let official = TelegramSource.subscription("RMDJ33", origin: URL(string: "https://t.me/RMDJ33")!).sites[0]
    #expect(TelegramSource.host(of: official) == "t.me")
}

@Test func telegramPromotionPostsAreRecognised() {
    func post(_ text: String, video: String? = nil, links: [TelegramSource.Link] = []) -> TelegramSource.Post {
        TelegramSource.Post(id: 1, title: text, text: text, poster: nil, date: "", video: video, links: links)
    }
    #expect(TelegramSource.isPromo(post("广告位招租 联系 @someone")))
    #expect(TelegramSource.isPromo(post("加入我们 https://example.com/join")))
    #expect(TelegramSource.isPromo(post("【N1国际】U投首选平台 USDT平台 全网最高返水 每日返水3%")))
    #expect(TelegramSource.isPromo(post("新人注册即送体验金 大额秒出款")))
    #expect(TelegramSource.isPromo(post("官方网址 6G.com 专属客服 @kf")))
    #expect(TelegramSource.isPromo(post("😀😀😀😀😀😀")))
    #expect(!TelegramSource.isPromo(post("片名：侦战 【香港电影】 地区：香港 类型：剧情 / 悬疑 简介：一名嫌疑犯在警署羁押室内离奇消失")))
    #expect(!TelegramSource.isPromo(post("第1集 https://example.com/x", video: "https://v.example/1.mp4")))
    #expect(!TelegramSource.isPromo(post("某某剧 全集", links: [.init(name: "1-10", url: "https://t.me/RMDJ33/5?comment=1")])))
}

@Test func quarkShareAddressesNameTheirShareAndFile() {
    let plain = QuarkShare.address("https://pan.quark.cn/s/abc123def456")
    #expect(plain?.id == "abc123def456")
    #expect(plain?.fid == nil)
    let coded = QuarkShare.address("https://pan.quark.cn/s/abc123def456?pwd=Xy12#/list/share")
    #expect(coded?.passcode == "Xy12")
    #expect(QuarkShare.address("https://pan.quark.cn/list")  == nil)
    #expect(QuarkShare.address("https://example.com/s/abc123def456") == nil)
    let share = QuarkShare.Address(id: "abc123", passcode: "", fid: nil)
    let file = QuarkShare.fileAddress(share, fid: "f00d")
    #expect(QuarkShare.address(file)?.fid == "f00d")
    #expect(QuarkShare.address(file)?.id == "abc123")
}

@Test func telegramPagesTryProxiesBeforeTheOfficialSite() {
    // Tiered (R17): the mirror form and t.me race first; the prefix form and
    // Telegram's other spellings only run when the first tier settled empty.
    let tiers = TelegramSource.candidateTiers("s/ucquark", host: "t.me", proxies: ["https://tg.example"])
        .map { $0.map(\.absoluteString) }
    #expect(tiers == [["https://tg.example/s/ucquark", "https://t.me/s/ucquark"],
                      ["https://tg.example/https://t.me/s/ucquark",
                       "https://telegram.me/s/ucquark", "https://telegram.dog/s/ucquark"]])
    let urls = TelegramSource.candidates("s/ucquark", host: "t.me", proxies: ["https://tg.example"]).map(\.absoluteString)
    #expect(urls == tiers.flatMap { $0 })
    let post = TelegramSource.candidateTiers("ucquark/5", query: [URLQueryItem(name: "embed", value: "1")], host: "t.me", proxies: ["https://tg.example"])
        .map { $0.map(\.absoluteString) }
    #expect(post == [["https://tg.example/https://t.me/ucquark/5?embed=1", "https://t.me/ucquark/5?embed=1"],
                     ["https://telegram.me/ucquark/5?embed=1", "https://telegram.dog/ucquark/5?embed=1"]])
    // The four defaults: five routes in the first tier (gendago second), six behind them.
    let defaults = TelegramSource.candidateTiers("s/ucquark", host: "t.me", proxies: TelegramSource.defaultProxies)
        .map { $0.map(\.absoluteString) }
    #expect(defaults[0] == ["https://tg.beipao.dpdns.org/s/ucquark", "https://tg.gendago.cc/s/ucquark",
                            "https://tg1.beipao.dpdns.org/s/ucquark", "https://tg0.beipao.dpdns.org/s/ucquark",
                            "https://t.me/s/ucquark"])
    #expect(defaults[1] == ["https://tg.beipao.dpdns.org/https://t.me/s/ucquark",
                            "https://tg.gendago.cc/https://t.me/s/ucquark",
                            "https://tg1.beipao.dpdns.org/https://t.me/s/ucquark",
                            "https://tg0.beipao.dpdns.org/https://t.me/s/ucquark",
                            "https://telegram.me/s/ucquark", "https://telegram.dog/s/ucquark"])
    #expect(TelegramSource.candidates("s/ucquark", host: "mirror.example", proxies: ["https://tg.example"]).map(\.absoluteString) == ["https://mirror.example/s/ucquark"])
    #expect(TelegramSource.proxies("https://a.example/\nhttp://bad.example, https://b.example") == ["https://a.example", "https://b.example"])
    // Four defaults race together, tg.gendago.cc second.
    #expect(TelegramSource.defaultProxies == ["https://tg.beipao.dpdns.org", "https://tg.gendago.cc",
                                              "https://tg1.beipao.dpdns.org", "https://tg0.beipao.dpdns.org"])
    #expect(TelegramSource.proxies(TelegramSource.defaultProxy) == TelegramSource.defaultProxies)
    // An old saved list (the three beipao entries) gains tg.gendago.cc in second place.
    let oldDefault = "https://tg.beipao.dpdns.org\nhttps://tg1.beipao.dpdns.org\nhttps://tg0.beipao.dpdns.org"
    #expect(TelegramSource.migrated(oldDefault) == TelegramSource.defaultProxy)
    #expect(TelegramSource.proxies(oldDefault) == TelegramSource.defaultProxies)
    // tg.gendago.cc alone (the original default) completes to the four, itself second.
    #expect(TelegramSource.migrated("https://tg.gendago.cc") == TelegramSource.defaultProxy)
    #expect(TelegramSource.migrated("https://tg.gendago.cc/") == TelegramSource.defaultProxy)
    // The dead paobei default is dropped and replaced by the four.
    #expect(TelegramSource.migrated("https://tg.paobei.dpdns.org") == TelegramSource.defaultProxy)
    // Custom entries survive completion, after the defaults, in typed order.
    #expect(TelegramSource.migrated("https://a.example\nhttps://tg.gendago.cc/") == TelegramSource.defaultProxy + "\nhttps://a.example")
    #expect(TelegramSource.migrated(oldDefault + "\nhttps://a.example\nhttps://b.example")
            == TelegramSource.defaultProxy + "\nhttps://a.example\nhttps://b.example")
    // A purely custom list is left exactly as typed; a lookalike host is custom, not a default.
    #expect(TelegramSource.migrated("https://tg.gendago.cc.evil.example") == "https://tg.gendago.cc.evil.example")
    #expect(TelegramSource.migrated("https://a.example") == "https://a.example")
    #expect(TelegramSource.migrated("") == "")
}

@Test func ucDriveSharesAreRecognisedAlongsideQuarks() throws {
    let uc = try #require(QuarkShare.address("https://drive.uc.cn/s/abc123?pwd=ab12"))
    #expect(uc.uc && uc.id == "abc123" && uc.passcode == "ab12")
    #expect(try #require(QuarkShare.address("https://fast.uc.cn/s/abc123")).uc)
    #expect(try #require(QuarkShare.address("https://pan.quark.cn/s/abc123")).uc == false)
    #expect(QuarkShare.fileAddress(uc, fid: "f1") == "https://drive.uc.cn/s/abc123?fid=f1&pwd=ab12")
    #expect(QuarkShare.address("https://uc.cn.evil.example/s/abc123") == nil)
}

@Test func progressStallFiresAfterLimitAtOnePosition() {
    var stall = ProgressStall()
    // #expect wraps its expression in a closure: a mutating call on the captured var cannot live inside it.
    var fired = stall.update(active: true, position: 100, limit: 45, now: 0)
    #expect(!fired)
    fired = stall.update(active: true, position: 100.2, limit: 45, now: 44)
    #expect(!fired)
    fired = stall.update(active: true, position: 100.4, limit: 45, now: 46)
    #expect(fired)
    // Moving on starts the count again.
    fired = stall.update(active: true, position: 101.0, limit: 45, now: 47)
    #expect(!fired)
    fired = stall.update(active: true, position: 101.2, limit: 45, now: 91)
    #expect(!fired)
    fired = stall.update(active: true, position: 101.4, limit: 45, now: 93)
    #expect(fired)
    // Paused or loading never fires.
    fired = stall.update(active: false, position: 101.4, limit: 45, now: 200)
    #expect(!fired)
    fired = stall.update(active: false, position: 101.4, limit: 45, now: 300)
    #expect(!fired)
    // A custom limit applies; an unknown stored value falls back to 45.
    #expect(ProgressStallLimit.seconds(30) == 30)
    #expect(ProgressStallLimit.seconds(7) == ProgressStallLimit.standard)
}

@Test func typedChannelListsNameEveryChannel() {
    #expect(TelegramSource.channels(typed: "Aliyun_4K_Movies,baicaoZY,xvth5") == ["Aliyun_4K_Movies", "baicaoZY", "xvth5"])
    #expect(TelegramSource.channels(typed: "https://t.me/Aliyun_4K_Movies,baicaoZY,xvth5") == ["Aliyun_4K_Movies", "baicaoZY", "xvth5"])
    #expect(TelegramSource.channels(typed: "https://t.me/s/Aliyun_4K_Movies,baicaoZY") == ["Aliyun_4K_Movies", "baicaoZY"])
    #expect(TelegramSource.channels(typed: "@kuyupan, ucquark\nkuyupan，t.me/RMDJ33") == ["kuyupan", "ucquark", "RMDJ33"])
    #expect(TelegramSource.channels(typed: "baicaoZY") == ["baicaoZY"])
    // One full address, or anything that is not a channel, is left to the usual import.
    #expect(TelegramSource.channels(typed: "https://t.me/RMDJ33") == nil)
    #expect(TelegramSource.channels(typed: "https://example.com/a.json") == nil)
    #expect(TelegramSource.channels(typed: "baicaoZY,https://example.com/a.json") == nil)
    #expect(TelegramSource.channels(typed: "  ") == nil)
}

@Test func telegramChannelSpellingsShareOneIdentity() {
    // Case, @ prefix, t.me/telegram.me address, preview form, post address, trailing slash.
    for spelling in ["RMDJ33", "@rmdj33", "@RMDJ33/", "t.me/RMDJ33", "https://t.me/rmdj33/",
                     "https://telegram.me/s/RMDJ33", "https://www.t.me/@RMDJ33/1175?comment=1",
                     "https://tg.gendago.cc/s/rmdj33"] {
        #expect(TelegramSource.channelName(spelling)?.lowercased() == "rmdj33", "\(spelling)")
    }
    #expect(TelegramSource.identity(ofAddress: "https://t.me/RMDJ33/") == "rmdj33")
    #expect(TelegramSource.identity(ofAddress: "@Rmdj33") == "rmdj33")
    #expect(TelegramSource.identity(ofAddress: "https://tg.beipao.dpdns.org/s/RMDJ33") == "rmdj33")
    // An ordinary configuration at a /s/ address is not a channel and never dedups away.
    #expect(TelegramSource.identity(ofAddress: "https://example.com/s/RMDJ33") == nil)
    #expect(TelegramSource.identity(ofAddress: "https://example.com/config.json") == nil)
    #expect(TelegramSource.identity(ofAddress: "https://t.me/+AbCdEfGh") == nil)
    // Typed lists drop repeats across spellings, first spelling kept.
    #expect(TelegramSource.channels(typed: "@Kuyupan, https://t.me/kuyupan/, t.me/s/KUYUPAN, ucquark")
            == ["Kuyupan", "ucquark"])
    #expect(TelegramSource.channels(typed: "@kuyupan/") == ["kuyupan"])
    // Saved history likewise; an unrecognised entry is kept as written.
    #expect(TelegramSource.deduplicatedChannels(["Kuyupan", "@kuyupan", "https://t.me/KUYUPAN/", "ucquark", "ucquark"])
            == ["Kuyupan", "ucquark"])
}

@Test func telegramDeduplicationKeepsFirstSpellingAndOtherSources() {
    func site(_ key: String, _ name: String, api: String, ext: JSONValue? = nil) -> Site {
        var raw: [String: JSONValue] = ["key": .string(key), "name": .string(name), "type": .number(3),
                                        "api": .string(api), "searchable": .number(1)]
        if let ext { raw["ext"] = ext }
        return Site(key: key, name: name, type: 3, api: api, raw: raw)
    }
    let first = TelegramSource.site("Kuyupan")
    let sites = [
        first,
        site("builtin.telegram.KUYUPAN", "@KUYUPAN", api: "csp_YingxiaTelegram",
             ext: .object(["channel": .string("@kuyupan")])),
        site("tg_copy", "酷云盘", api: "csp_YingxiaTelegram", ext: .string("https://t.me/kuyupan/")),
        site("other_tg", "@ucquark", api: "csp_YingxiaTelegram", ext: .object(["channel": .string("UCQuark")])),
        // Not a Telegram channel: an ext channel word alone, and a plain repeat, both stay.
        site("plain", "Plain", api: "csp_Plain", ext: .object(["channel": .string("kuyupan")])),
        site("plain2", "Plain", api: "csp_Plain", ext: .object(["channel": .string("kuyupan")])),
        PanSouSource.site(),
        site("pansou_copy", "盘搜", api: "csp_YingxiaPanSou"),
        TelegramSource.searchSite(),
        site("search_copy", "频道搜索", api: "csp_YingxiaTelegram"),
    ]
    let deduped = TelegramSource.deduplicated(sites)
    #expect(deduped.map(\.key) == [first.key, "other_tg", "plain", "plain2",
                                   PanSouSource.key, TelegramSource.searchKey])
    #expect(deduped.first?.name == "@Kuyupan")
    #expect(TelegramSource.channel(of: sites[2]) == "kuyupan")
    #expect(sites[2].isTelegram)
    #expect(sites[7].isPanSou)
    #expect(sites[9].isTelegramSearch)
}

@Test func mirrorWrappedTelegramLinksAreUnwrapped() {
    #expect(TelegramSource.unwrapMirror("https://tg.paobei.dpdns.org/https://t.me/djya5") == "https://t.me/djya5")
    #expect(TelegramSource.unwrapMirror("https://tg.paobei.dpdns.org/https://t.me/RMDJ33/5?comment=1") == "https://t.me/RMDJ33/5?comment=1")
    #expect(TelegramSource.unwrapMirror("https://pan.baidu.com/s/1abc") == "https://pan.baidu.com/s/1abc")
    #expect(TelegramSource.unwrapMirror("https://t.me/djya5") == "https://t.me/djya5")
}

@Test func telegramMentionsBehindAMirrorAreNotEpisodes() throws {
    let html = """
    <div class="tgme_widget_message" data-post="RMDJ33/7"><div class="tgme_widget_message_text">疾风劲草 <a href="https://tg.paobei.dpdns.org/https://t.me/djya5">@djya5</a> <a href="https://pan.baidu.com/s/1abcdEF">https://pan.baidu.com/s/1abcdEF</a></div></div>
    """
    let post = try #require(TelegramSource.posts(in: html, channel: "RMDJ33").first)
    #expect(post.links.map(\.url) == ["https://pan.baidu.com/s/1abcdEF"])
    #expect(TelegramSource.linkLabel("https://pan.baidu.com/s/1abcdEF") == "Baidu Netdisk")
}

@Test func extractionCodesTypedBesideALinkJoinIt() {
    let bare = TelegramSource.Link(name: "百度链接", url: "https://pan.baidu.com/s/1abcdEF")
    let withCode = TelegramSource.Link(name: "夸克", url: "https://pan.quark.cn/s/abc123?pwd=zzzz")
    let other = TelegramSource.Link(name: "x", url: "https://example.com/a")
    let out = TelegramSource.withTypedCodes([bare, withCode, other], text: "疾风劲草 提取码：ab12")
    #expect(out[0].url == "https://pan.baidu.com/s/1abcdEF?pwd=ab12")
    #expect(out[0].name == "百度链接")
    #expect(out[1] == withCode)
    #expect(out[2] == other)
    #expect(TelegramSource.withTypedCodes([bare], text: "没有码").first == bare)
    #expect(TelegramSource.withTypedCodes([bare], text: "密码: toolongcode").first == bare)
}

@Test func aliyunDriveLinksAreNotListedAsEpisodes() throws {
    let html = """
    <div class="tgme_widget_message" data-post="RMDJ33/8"><div class="tgme_widget_message_text">某剧 <a href="https://www.alipan.com/s/oLrUvM2P8r1">阿里云盘</a> <a href="https://pan.quark.cn/s/abc123">夸克链接</a></div></div>
    """
    let post = try #require(TelegramSource.posts(in: html, channel: "RMDJ33").first)
    #expect(post.links.map(\.name) == ["夸克链接"])
}

@Test func subscriptionsWithoutACopyAreCategorisedByAddress() {
    #expect(SubscriptionCategory.of(address: "https://t.me/RMDJ33", document: nil) == .telegram)
    #expect(SubscriptionCategory.of(address: "https://example.com/a/0___555.py", document: nil) == .python)
    #expect(SubscriptionCategory.of(address: "https://example.com/live.m3u", document: nil) == .live)
    #expect(SubscriptionCategory.of(address: "https://example.com/tang.json", document: nil) == .tvbox)
}

@Test func keyValuePostsGiveTheirTitleAndDescription() {
    let text = """
    名称：炼气十万年 4K臻彩MAX [更新至401话]
    描述：十万年前，天岚宗叱咤修真界。
    谁知出关时，修真界已经没落！
    夸克：https://pan.quark.cn/s/52ea7f110396
    迅雷：https://pan.xunlei.com/s/VOr33Xvxhq9c1mG2hZqdzFy2A1?pwd=kurp#
    📁 大小：0.7 G
    🏷 标签：#国漫
    """
    let layout = TelegramSource.structured(text)
    #expect(layout.title == "炼气十万年 4K臻彩MAX [更新至401话]")
    #expect(layout.description == "十万年前，天岚宗叱咤修真界。\n谁知出关时，修真界已经没落！")
    let free = TelegramSource.structured("某某剧 全集\n他说：你好")
    #expect(free.title == nil)
    #expect(free.description == nil)
}

@Test func labelledLinkLinesNameTheirEpisodes() {
    let html = "名称：炼气十万年<br/>夸克：<a href=\"https://pan.quark.cn/s/52ea7f110396\">https://pan.quark.cn/s/52ea7f110396</a><br/>迅雷：<a href=\"https://pan.xunlei.com/s/VOr33X?pwd=kurp#\">https://pan.xunlei.com/s/VOr33X?pwd=kurp#</a><br/>📁 大小：0.7 G"
    let labels = TelegramSource.lineLabels(in: html)
    #expect(labels["https://pan.quark.cn/s/52ea7f110396"] == "夸克")
    #expect(labels["https://pan.xunlei.com/s/VOr33X?pwd=kurp#"] == "迅雷")
    #expect(labels.count == 2)
}

@Test func botStartAdsAreHiddenButResourcePostsStay() {
    func post(_ text: String, video: String? = nil, links: [TelegramSource.Link] = []) -> TelegramSource.Post {
        TelegramSource.Post(id: 1, title: text, text: text, poster: nil, date: "", video: video, links: links)
    }
    #expect(TelegramSource.isPromo(post("TG必备的搜索引擎，快搜kuai帮你发现有趣群组 机器人：@kuai https://t.me/kuai?start=a_2PGM2OR")))
    #expect(!TelegramSource.isPromo(post("名称：炼气十万年 夸克：https://pan.quark.cn/s/52ea7f110396", links: [.init(name: "夸克", url: "https://pan.quark.cn/s/52ea7f110396")])))
}

@Test func yun139AddressesKeepTheLinkOutOfTheFragment() {
    // The share's own spelling carries the id in the fragment.
    let raw = Yun139Share.address("https://yun.139.com/shareweb/#/w/i/2zwSff3ZaDYj2")
    #expect(raw?.id == "2zwSff3ZaDYj2")
    #expect(raw?.passcode == "")
    #expect(Yun139Share.address("https://yun.139.com/shareweb/?pwd=abc1#/w/i/2zwSff3ZaDYj2")?.passcode == "abc1")
    #expect(Yun139Share.address("https://yun.139.com/m") == nil)
    #expect(Yun139Share.address("https://example.com/#/w/i/2zwSff3ZaDYj2") == nil)
    // Ours carries it in the query: a `#` would split the episode list (T584).
    let line = Yun139Share.lineAddress("https://yun.139.com/shareweb/#/w/i/2zwSff3ZaDYj2")
    #expect(line == "https://yun.139.com/shareweb/?link=2zwSff3ZaDYj2")
    #expect(line?.contains("#") == false)
    #expect(Yun139Share.address(line ?? "")?.id == "2zwSff3ZaDYj2")
    #expect(Yun139Share.lineAddress("https://pan.quark.cn/s/abc123") == nil)
    let share = Yun139Share.Address(id: "2zwSff3ZaDYj2", passcode: "abc1")
    let file = Yun139Share.fileAddress(share, file: .init(coID: "co1", name: "e1.mp4", size: 1, folder: "root", presentURL: "https://x"))
    #expect(!file.contains("#"))
    let parsed = Yun139Share.address(file)
    #expect(parsed?.id == "2zwSff3ZaDYj2")
    #expect(parsed?.coID == "co1")
    #expect(parsed?.folder == "root")
    #expect(parsed?.passcode == "abc1")
    // The catalog path rides the file address: it is the name the original-download
    // request wants, and a bare coID does not answer for it.
    let named = Yun139Share.fileAddress(share, file: .init(coID: "co1", name: "e1.mp4", size: 1, folder: "ca9", presentURL: nil, path: "ca9/co1"))
    #expect(Yun139Share.address(named)?.path == "ca9/co1")
}

@Test func yun139ListingPagesFoldersAndMarkedVideos() {
    let data: [String: Any] = [
        "caLst": [["caID": "ca9", "caName": "第一季", "path": "root/ca9"]],
        "coLst": [
            ["coID": "co1", "coName": "第1集", "coType": 3, "coSize": 10, "path": "root/co1"],
            ["coID": "co2", "coName": "第2集.mp4", "coType": 1, "coSize": 20, "path": "root/co2"],
            ["coID": "co3", "coName": "说明.txt", "coType": 1, "coSize": 1, "path": "root/co3"],
        ],
    ]
    let parsed = Yun139Share.parseListing(data, folder: "root", folderName: "")
    #expect(parsed.folders.map(\.id) == ["ca9"])
    #expect(parsed.folders.first?.name == "第一季")
    #expect(parsed.files.map(\.coID) == ["co1", "co2"])
    #expect(parsed.files.first?.path == "root/co1")
    #expect(parsed.rawCount == 4)
}

@Test func telegramDetailsStoreYun139LinksWithoutAFragment() throws {
    let post = TelegramSource.Post(id: 1, title: "信号", text: "名称：信号", poster: nil, date: "", video: nil,
                                   links: [.init(name: "139云盘", url: "https://yun.139.com/shareweb/#/w/i/2zwSff3ZaDYj2")])
    let fields = try TelegramSource.details(post, channel: "RMDJ33")
    let list = fields["vod_play_url"]?.string ?? ""
    // One episode, and the only safe separator count: a fragment here made two broken episodes (T584).
    #expect(list.components(separatedBy: "#").count == 1)
    #expect(list.contains("link=2zwSff3ZaDYj2"))
    let two = try TelegramSource.details(TelegramSource.Post(id: 1, title: "信号", text: "名称：信号", poster: nil, date: "",
        video: "https://cdn4.telesco.pe/file/x.mp4",
        links: [.init(name: "139云盘", url: "https://yun.139.com/shareweb/#/w/i/2zwSff3ZaDYj2")]), channel: "RMDJ33")
    let pair = two["vod_play_url"]?.string ?? ""
    #expect(pair.components(separatedBy: "#").count == 2)
}

@Test func driveSharesClassifyAndSortByEpisode() {
    #expect(TelegramSource.driveShare("https://pan.quark.cn/s/1e02394ffd78") != nil)
    #expect(TelegramSource.driveShare("https://pan.baidu.com/s/1WdV4FUJYrjz_MIbx-Fq4PA?pwd=9527") != nil)
    #expect(TelegramSource.driveShare("https://pan.xunlei.com/s/VP8zH5tq03lZOjxCXNdDmzpAA1?pwd=jnqn") != nil)
    #expect(TelegramSource.driveShare("https://example.com/x.mp4") == nil)
    let names = ["23.4k-B", "S01E10", "S01E02", "第3集", "01"]
    #expect(names.sorted(by: TelegramSource.episodeOrder) == ["01", "S01E02", "第3集", "S01E10", "23.4k-B"])
    #expect(BaiduShareLink(url: URL(string: "https://pan.baidu.com/s/1abc?pwd=9527&fid=42")!)?.fid == "42")
    #expect(XunleiShare.address("https://pan.xunlei.com/s/abc?pwd=jnqn&fid=f1")?.fid == "f1")
}

@Test func multiTitlePostTagsEachDriveLinkWithItsTitle() throws {
    let text = """
    信号
    夸克：https://pan.quark.cn/s/aaaa1111
    百度：https://pan.baidu.com/s/1bbbb2222?pwd=9527
    暗黑
    夸克：https://pan.quark.cn/s/cccc3333
    迅雷：https://pan.xunlei.com/s/dddd4444?pwd=jnqn
    """
    let post = TelegramSource.Post(id: 2, title: "信号", text: text, poster: nil, date: "", video: nil, links: [
        .init(name: "夸克", url: "https://pan.quark.cn/s/aaaa1111"),
        .init(name: "百度", url: "https://pan.baidu.com/s/1bbbb2222?pwd=9527"),
        .init(name: "夸克", url: "https://pan.quark.cn/s/cccc3333"),
        .init(name: "迅雷", url: "https://pan.xunlei.com/s/dddd4444?pwd=jnqn"),
    ])
    let titles = TelegramSource.linkTitles(post)
    #expect(titles["https://pan.quark.cn/s/aaaa1111"] == "信号")
    #expect(titles["https://pan.baidu.com/s/1bbbb2222?pwd=9527"] == "信号")
    #expect(titles["https://pan.quark.cn/s/cccc3333"] == "暗黑")
    #expect(titles["https://pan.xunlei.com/s/dddd4444?pwd=jnqn"] == "暗黑")
    let fields = try TelegramSource.details(post, channel: "RMDJ33")
    let list = fields["vod_play_url"]?.string ?? ""
    #expect(list.contains("信号" + TelegramSource.titleSeparator + "夸克$"))
    #expect(list.contains("暗黑" + TelegramSource.titleSeparator + "迅雷$"))
    // One title only: no tagging, an ordinary post stays as it was.
    let single = TelegramSource.Post(id: 3, title: "信号", text: "信号\n夸克：https://pan.quark.cn/s/aaaa1111",
                                     poster: nil, date: "", video: nil,
                                     links: [.init(name: "夸克", url: "https://pan.quark.cn/s/aaaa1111")])
    #expect(TelegramSource.linkTitles(single).isEmpty)
}

// A channel whose preview Telegram withholds from some egresses answers with the
// join page there and the posts elsewhere (hanguo684, measured 2026-12-20): the
// race must tell the page shapes apart so a fast join page never beats a slower
// page with posts, and a search with no matches still answers at once.
@Test func telegramPageShapesAreToldApart() {
    let join = #"<div class="tgme_page"><div class="tgme_page_title">频道</div><a href="/s/RMDJ33">Preview channel</a></div>"#
    #expect(TelegramSource.pageKind(join) == .join)
    let preview = #"<div class="tgme_channel_info"><div class="tgme_channel_info_header_title">频道</div></div>"#
    #expect(TelegramSource.pageKind(preview) == .preview)
    let noMatches = preview + #"<div class="tme_no_messages_found">No messages found</div>"#
    #expect(TelegramSource.pageKind(noMatches) == .preview)
    #expect(TelegramSource.pageKind(telegramPreview) == .posts)
    #expect(TelegramSource.pageKind("<html><body>Access denied</body></html>") == .other)
    // The preview is read as a browser: a complete user agent with a browser token.
    #expect(TelegramSource.userAgent.contains("Chrome/"))
    #expect(TelegramSource.userAgent.contains("Safari/"))
}

// A mirror that rewrites the page may single-quote or unquote attributes, nest
// divs inside the message text, and carry the drive links in inline keyboard
// buttons instead of the text; all of it still parses.
@Test func telegramMirrorSpellingsStillParse() throws {
    let html = """
    <div class='tgme_widget_message' data-post='RMDJ33/42'>
    <a class="tgme_widget_message_photo_wrap" style="background-image:url(&quot;https://cdn.example.com/cover.jpg&quot;)"></a>
    <div class="tgme_widget_message_text js-message_text" dir="auto">某剧<div class="quote">引用一段</div>夸克：<a href='https://pan.quark.cn/s/abc123'>https://pan.quark.cn/s/abc123</a></div>
    <div class="tgme_widget_message_inline_keyboard"><a class="tgme_widget_message_inline_button" href="https://pan.baidu.com/s/1abcdEF"><span class="tgme_widget_message_inline_button_text">百度网盘</span></a><a class="tgme_widget_message_inline_button" href="https://t.me/somebot?start=x"><span>机器人</span></a></div>
    <video data-src=https://cdn.example.com/movie.mp4 poster='https://cdn.example.com/p.jpg'></video>
    <time datetime='2026-12-20T08:30:00+00:00' class="time">08:30</time>
    </div>
    <div class="tgme_widget_message" data-post=RMDJ33/43><div class="tgme_widget_message_text">第二条</div></div>
    """
    let posts = TelegramSource.posts(in: html, channel: "RMDJ33")
    #expect(posts.map(\.id) == [42, 43])
    let post = try #require(posts.first)
    #expect(post.poster == "https://cdn.example.com/cover.jpg")
    #expect(post.date == "2026-12-20")
    #expect(post.video == "https://cdn.example.com/movie.mp4")
    // The text link after the nested div, then the button's drive link; the bot
    // button stays out.
    #expect(post.links.map(\.url) == ["https://pan.quark.cn/s/abc123", "https://pan.baidu.com/s/1abcdEF"])
    #expect(post.links.first?.name == "夸克")
    #expect(post.links.last?.name == "百度网盘")
    #expect(TelegramSource.video(in: #"<meta property='og:video:secure_url' content='https://cdn.example.com/og.mp4'>"#) == "https://cdn.example.com/og.mp4")
}

// R17: a join page never wins, the second tier runs only when the first
// settled with nothing usable, and a withheld preview says so with the
// channel's address instead of reporting an empty channel.
@Test func telegramTieredRaceAndWithheldPreview() async throws {
    // Only a winning page (posts / definitive-empty) stops the tiers.
    #expect(!TelegramSource.needsNextTier(.won(telegramPreview)))
    #expect(TelegramSource.needsNextTier(.fallback("<div class=\"tgme_page_title\">x</div>")))
    #expect(TelegramSource.needsNextTier(.failed(TVError.invalidURL)))
    // Browser headers: Chinese first, html accept, the asked site's own referer.
    let headers = TelegramSource.requestHeaders(referer: "https://tg.example/")
    #expect(headers["Accept-Language"] == "zh-CN,zh;q=0.9,en;q=0.8")
    #expect(headers["Accept"]?.contains("text/html") == true)
    #expect(headers["Referer"] == "https://tg.example/")
    #expect(headers["User-Agent"] == TelegramSource.userAgent)
    // The withheld wording carries the channel address; an empty real preview keeps the old one.
    let withheld = TelegramSource.withheldError(channel: "RMDJ33").errorDescription ?? ""
    #expect(withheld.contains("https://t.me/RMDJ33"))
    #expect(withheld.contains("withholding") || withheld.contains("扣留"))
    #expect(TelegramSource.channelAddress(in: withheld)?.absoluteString == "https://t.me/RMDJ33")
    #expect(TelegramSource.channelAddress(in: "no address here") == nil)
    let join = "<div class=\"tgme_page_title\">频道</div>"
    #expect(TelegramSource.emptyPreviewError(channel: "RMDJ33", html: join).errorDescription == withheld)
    let shell = "<div class=\"tgme_channel_info\"></div>"
    #expect(TelegramSource.emptyPreviewError(channel: "RMDJ33", html: shell).errorDescription != withheld)

    let joinPage = "<html><head><title>Telegram: Contact @RMDJ33</title></head><body>"
        + "<div class=\"tgme_page\"><div class=\"tgme_page_title\">频道</div>"
        + "<a href=\"/s/RMDJ33\">Preview channel</a></div></body></html>"
    let proxies = ["https://tg.example"]
    func http() -> HTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TelegramStubProtocol.self]
        return HTTPClient(session: URLSession(configuration: configuration))
    }

    // First tier all join pages; a second-tier spelling carries the posts.
    TelegramStubProtocol.reset { url in url.host() == "telegram.me" ? telegramPreview : joinPage }
    let info = try await TelegramSource.lookup("RMDJ33", http: http(), proxies: proxies)
    #expect(info.posts == 2)
    let asked = TelegramStubProtocol.requests
    #expect(asked.contains { $0.url?.host() == "telegram.me" })
    #expect(asked.contains { $0.url?.absoluteString == "https://tg.example/https://t.me/s/RMDJ33" })
    // Every request went out as a Chinese-first browser navigation.
    for request in asked {
        #expect(request.value(forHTTPHeaderField: "Accept-Language") == "zh-CN,zh;q=0.9,en;q=0.8")
        #expect(request.value(forHTTPHeaderField: "Accept")?.contains("text/html") == true)
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://\(request.url!.host()!)/")
    }

    // Posts in the first tier win at once: the second tier never runs.
    TelegramStubProtocol.reset { url in url.host() == "tg.example" ? telegramPreview : joinPage }
    let direct = try await TelegramSource.lookup("RMDJ33", http: http(), proxies: proxies)
    #expect(direct.posts == 2)
    #expect(!TelegramStubProtocol.requests.contains {
        $0.url?.host() == "telegram.me" || $0.url?.host() == "telegram.dog"
            || $0.url?.absoluteString.contains("/https://") == true
    })

    // Every route a join page: the withheld error, address included.
    TelegramStubProtocol.reset { _ in joinPage }
    do {
        _ = try await TelegramSource.lookup("RMDJ33", http: http(), proxies: proxies)
        Issue.record("a withheld preview must not look like a channel")
    } catch {
        #expect(error.localizedDescription.contains("https://t.me/RMDJ33"))
    }

    // A search with no matches is still an ordinary empty result, not an error;
    // the same search against join pages reports the withheld preview.
    let site = TelegramSource.browseSite("RMDJ33")
    let noMatches = "<div class=\"tgme_channel_info\"></div><div class=\"tme_no_messages_found\">No messages found</div>"
    TelegramStubProtocol.reset { _ in noMatches }
    let empty = try await TelegramSource.request(site, params: ["wd": "不存在"], http: http())
    #expect(empty["list"]?.array?.isEmpty == true)
    TelegramStubProtocol.reset { _ in joinPage }
    do {
        _ = try await TelegramSource.request(site, params: ["wd": "不存在"], http: http())
        Issue.record("a withheld preview must not look like a search with no matches")
    } catch {
        #expect(error.localizedDescription.contains("https://t.me/RMDJ33"))
    }
    TelegramStubProtocol.reset { _ in joinPage }
}

/// Answers every request from a handler the test installs, recording what was asked.
private final class TelegramStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URL) -> String)?
    private nonisolated(unsafe) static var recorded: [URLRequest] = []

    static func reset(_ handler: @escaping @Sendable (URL) -> String) {
        lock.withLock { self.handler = handler; recorded = [] }
    }
    static var requests: [URLRequest] { lock.withLock { recorded } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (handler, url) = Self.lock.withLock { () -> ((@Sendable (URL) -> String)?, URL?) in
            Self.recorded.append(request)
            return (Self.handler, request.url)
        }
        guard let handler, let url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let body = handler(url)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
                                                               httpVersion: "HTTP/1.1", headerFields: [:])!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// Signed-in browsing configuration: validation, the route a withheld channel
// takes, and the exact next step its error names in each state.
@Test func telegramLoginSettingsValidateAndRoute() {
    let empty = TelegramLoginSettings()
    #expect(!empty.isConfigured)
    #expect(empty.route == .needsConfiguration(missing: ["api_id", "api_hash"]))
    #expect(!empty.apiConfigured && empty.missingAPI == ["api_id", "api_hash"])
    // QR sign-in needs only the api pair, no phone number.
    let qrOnly = TelegramLoginSettings(apiID: "1234567", apiHash: "0123456789abcdef0123456789abcdef")
    #expect(qrOnly.apiConfigured && !qrOnly.isConfigured)
    #expect(qrOnly.route == .configured)
    let bad = TelegramLoginSettings(apiID: "12a", apiHash: "xyz", phone: "13800138000")
    #expect(bad.apiIDValue == nil && !bad.apiHashValid && !bad.phoneValid)
    let good = TelegramLoginSettings(apiID: "1234567", apiHash: "0123456789abcdef0123456789abcdef", phone: "+86 138-0013-8000")
    #expect(good.isConfigured)
    #expect(good.route == .configured)
    // The withheld error names the next step for the state it is in.
    let unconfigured = TelegramSource.withheldError(channel: "RMDJ33", settings: empty).errorDescription ?? ""
    #expect(unconfigured.contains("my.telegram.org"))
    #expect(unconfigured.contains("https://t.me/RMDJ33"))
    let configured = TelegramSource.withheldError(channel: "RMDJ33", settings: good).errorDescription ?? ""
    #expect(configured.contains("MTProto"))
    #expect(!configured.contains("my.telegram.org"))
}

// A UC share as posted carries `#/list/share`; stored as-is it split the
// episode list and never reached the UC play route (its loading never named
// UC either). Stored canonical, labelled UC, it plays the UC route.
@Test func telegramUCShareLinksAreStoredCanonicalAndNamedUC() throws {
    #expect(QuarkShare.lineAddress("https://drive.uc.cn/s/abc123?pwd=ab12#/list/share")
            == "https://drive.uc.cn/s/abc123?pwd=ab12")
    #expect(QuarkShare.lineAddress("https://fast.uc.cn/s/abc123#/list/share")
            == "https://drive.uc.cn/s/abc123")
    #expect(TelegramSource.linkLabel("https://drive.uc.cn/s/abc123") == "UC")
    let post = TelegramSource.Post(id: 9, title: "某剧", text: "某剧", poster: nil, date: "", video: nil,
                                   links: [.init(name: "", url: "https://drive.uc.cn/s/abc123?pwd=ab12#/list/share")])
    let fields = try TelegramSource.details(post, channel: "RMDJ33")
    let list = fields["vod_play_url"]?.string ?? ""
    #expect(list.components(separatedBy: "#").count == 1)
    #expect(list.contains("UC$https://drive.uc.cn/s/abc123?pwd=ab12"))
}

// A music channel's album post (the U2 FLAC sample): recognized, tagged, and its
// share expands to song tracks; a film post mentioning music stays a film.
@Test func telegramMusicPostsAreRecognizedAndTagged() throws {
    let text = """
    名称：U2 - 2026 - Carnaval De Luz (Deluxe) (FLAC 24bit 48kHz qobuz
    描述：爱尔兰最大牌乐队 U2 摇滚新专 豪华版
    链接：https://pan.quark.cn/s/8b4764f6a0ff
    📁 大小：1.2GB
    🏷 标签：#无损音乐 #音乐 #欧美摇滚
    """
    let post = TelegramSource.Post(id: 1, title: "U2 - 2026 - Carnaval De Luz (Deluxe) (FLAC 24bit 48kHz qobuz",
                                   text: text, poster: nil, date: "", video: nil,
                                   links: [.init(name: "链接", url: "https://pan.quark.cn/s/8b4764f6a0ff")])
    #expect(TelegramSource.isMusicPost(post))
    let fields = try TelegramSource.details(post, channel: "music")
    #expect(fields["vod_tag"]?.string == TelegramSource.musicTag)
    #expect(fields["vod_name"]?.string?.contains("U2") == true)
    // A song keeps its format in the episode list; a video loses its extension.
    #expect(TelegramSource.episodeName("01. Vertigo.flac") == "01. Vertigo.flac")
    #expect(TelegramSource.episodeName("Album/02. City.mp3") == "02. City.mp3")
    #expect(TelegramSource.episodeName("第1集.mp4") == "第1集")
    // A film whose plot mentions music, and an MV post carrying its own video, are not music.
    let film = TelegramSource.Post(id: 2, title: "音乐之声", text: "名称：音乐之声\n描述：音乐老师的故事\n夸克：https://pan.quark.cn/s/aaaa1111",
                                   poster: nil, date: "", video: nil,
                                   links: [.init(name: "夸克", url: "https://pan.quark.cn/s/aaaa1111")])
    #expect(!TelegramSource.isMusicPost(film))
    let mv = TelegramSource.Post(id: 3, title: "新歌 MV", text: "新歌 MV #音乐", poster: nil, date: "",
                                 video: "https://cdn.example.com/mv.mp4", links: [])
    #expect(!TelegramSource.isMusicPost(mv))
    // A song attachment is music whatever its caption says.
    var song = mv; song.audio = true
    #expect(TelegramSource.isMusicPost(song))
    #expect(CloudFile.isAudioTrack("a.flac") && CloudFile.isAudioTrack("a.mp3") && !CloudFile.isAudioTrack("a.ape"))
}

// R32: a detail whose drive share never expanded is placeholder-only, so the
// cache must not serve it and the page re-expands once the share answers.
@Test func placeholderOnlyDetailsAreRecognised() {
    let placeholder = [Episode(id: "0", name: "广州风云 (2026)【更16集】", address: "https://pan.quark.cn/s/abc123", flag: "夸克", videoID: "1")]
    #expect(DriveShareProbe.isPlaceholderOnly(placeholder))
    let expanded = placeholder + [Episode(id: "1", name: "第1集", address: "https://pan.quark.cn/s/abc123?fid=9", flag: "夸克", videoID: "1")]
    #expect(!DriveShareProbe.isPlaceholderOnly(expanded))
    let plain = [Episode(id: "0", name: "第1集", address: "https://cdn.example.com/1.m3u8", flag: "线路", videoID: "1")]
    #expect(!DriveShareProbe.isPlaceholderOnly(plain))
    #expect(!DriveShareProbe.isPlaceholderOnly([]))
    // The card note reads 「更16集」 as its update progress.
    #expect(TelegramSource.episodeNote("广州风云 (2026)【更16集】【4K.SDR】") != nil)
}

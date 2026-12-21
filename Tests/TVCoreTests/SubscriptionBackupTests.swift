import Foundation
import Testing
@testable import TVCore

private func backupEntry(_ address: String, _ name: String = "", enabled: Bool = true, rank: Int) -> SubscriptionBackup.Entry {
    SubscriptionBackup.Entry(address: address, name: name, enabled: enabled, rank: rank)
}

@Test func mergeKeepsTheCurrentListAndAppendsNewAddressesInRankOrder() {
    let current = [SubscriptionEntry(address: "https://a/x.json", name: "A", enabled: true),
                   SubscriptionEntry(address: "https://b/y.json", name: "B", enabled: false)]
    let backup = [backupEntry("https://c/z.json", "C", rank: 0),
                  backupEntry("https://a/x.json", "A renamed", rank: 1),
                  backupEntry("https://d/w.m3u", "D", enabled: false, rank: 2)]
    let merged = SubscriptionBackup.merged(current: current, with: backup)
    #expect(merged.map(\.address) == ["https://a/x.json", "https://b/y.json", "https://c/z.json", "https://d/w.m3u"])
    // An address the device has keeps its own name and on/off state; only new ones take the backup's.
    #expect(merged[0].name == "A" && merged[0].enabled)
    #expect(merged[2].name == "C" && merged[2].enabled)
    #expect(merged[3].name == "D" && !merged[3].enabled)
}

@Test func mergeDeduplicatesInsideTheBackupItself() {
    var backup = SubscriptionBackup()
    backup.subscriptions = [backupEntry("https://a/x.json", "Later", rank: 1),
                            backupEntry("https://a/x.json", "Earlier", enabled: false, rank: 0)]
    let merged = SubscriptionBackup.merged(current: [], with: backup.subscriptions)
    #expect(merged.map(\.name) == ["Earlier"])
    #expect(merged.first?.enabled == false)
    #expect(backup.addedSubscriptions(current: []) == 1)
}

@Test func addedSubscriptionsCountsOnlyWhatIsNew() {
    let current = [SubscriptionEntry(address: "https://a/x.json")]
    var backup = SubscriptionBackup()
    backup.subscriptions = [backupEntry("https://a/x.json", rank: 0), backupEntry("https://b/y.json", rank: 1)]
    #expect(backup.addedSubscriptions(current: current) == 1)
}

@Test func backupRoundTripsAndRejectsOtherFiles() throws {
    var backup = SubscriptionBackup()
    backup.platform = "tvos"
    backup.subscriptions = [backupEntry("https://a/x.json", "A", rank: 0)]
    backup.importedFiles = ["list.txt": "channel,http://x/y"]
    var accounts = CloudDriveAccounts()
    accounts.ucCookie = "__pus=abc"
    backup.cloudDriveAccounts = accounts
    backup.alistServers = [AListServer(name: "nas", address: "http://192.168.1.5:5244", username: "u", password: "p")]
    let text = String(decoding: try backup.encoded(), as: UTF8.self)
    let decoded = SubscriptionBackup.decode(text)
    #expect(decoded?.subscriptions == backup.subscriptions)
    #expect(decoded?.importedFiles == backup.importedFiles)
    #expect(decoded?.cloudDriveAccounts?.ucCookie == "__pus=abc")
    #expect(decoded?.alistServers?.first?.password == "p")
    #expect(decoded?.containsSignIns == true)
    #expect(SubscriptionBackup.decode("{\"not\": \"a backup\"}") == nil)
    #expect(SubscriptionBackup.decode("not json at all") == nil)
}

@Test func driveAccountsMergeTakesHeldFieldsAndKeepsTheRest() {
    var current = CloudDriveAccounts()
    current.baiduCookie = "BDUSS=old"
    current.ucCookie = "__pus=keep"
    var backup = CloudDriveAccounts()
    backup.baiduCookie = "BDUSS=new"
    backup.quarkCookie = "__pus=q"
    // `#expect` wraps its expression in a closure, where a mutating call on the value won't compile.
    let merged = current.merge(from: backup)
    #expect(merged)
    #expect(current.baiduCookie == "BDUSS=new")
    #expect(current.quarkCookie == "__pus=q")
    #expect(current.ucCookie == "__pus=keep")
    // An empty backup changes nothing.
    var untouched = current
    let changed = untouched.merge(from: CloudDriveAccounts())
    #expect(!changed)
    #expect(untouched.baiduCookie == "BDUSS=new")
}

@Test func oldXiPlayerBackupDecodes() {
    // Pre-rename backup: app XiPlayer, and fields added since (importedFiles, ucToken) missing.
    let text = """
    {"app":"XiPlayer","kind":"subscriptions-backup","version":1,
     "created":"2026-12-10T06:15:00Z","platform":"tvos",
     "subscriptions":[{"address":"https://a/x.json","name":"A","enabled":true,"rank":0}],
     "cloudDriveAccounts":{"quarkCookie":"__pus=q","ucCookie":"__pus=u","token":""}}
    """
    let decoded = SubscriptionBackup.decode(text)
    #expect(decoded?.subscriptions.first?.address == "https://a/x.json")
    #expect(decoded?.cloudDriveAccounts?.quarkCookie == "__pus=q")
    #expect(decoded?.importedFiles.isEmpty == true)
}

@Test func mergeDeduplicatesTelegramChannelsAcrossSpellings() {
    let current = [SubscriptionEntry(address: "https://t.me/Kuyupan/", name: "Mine", enabled: true)]
    let backup = [backupEntry("https://telegram.me/s/kuyupan", "Copy", rank: 0),
                  backupEntry("@UcQuark", "First", rank: 1),
                  backupEntry("https://t.me/ucquark/", "Again", rank: 2),
                  backupEntry("https://example.com/s/Kuyupan", "Config", rank: 3)]
    let merged = SubscriptionBackup.merged(current: current, with: backup)
    #expect(merged.map(\.name) == ["Mine", "First", "Config"])
    #expect(merged.first?.address == "https://t.me/Kuyupan/")
}

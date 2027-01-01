import Foundation
import Testing
@testable import TVCore

/// A profile list in its own defaults suite and folder, removed again by `clean`.
@MainActor private struct Sandbox {
    let name = "profiles-test-" + UUID().uuidString
    let defaults: UserDefaults
    let root: URL
    var prefix: String { name + "." }
    init() {
        defaults = UserDefaults(suiteName: name)!
        root = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
    }
    func profiles() -> Profiles { Profiles(defaults: defaults, root: root, suitePrefix: prefix) }
    func clean(_ profiles: Profiles) {
        for profile in profiles.all where !profile.isMain { profiles.defaults(for: profile).removePersistentDomain(forName: prefix + profile.id) }
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: root)
    }
}

@Test @MainActor func profilesKeepTheirLibrariesApart() throws {
    let sandbox = Sandbox(), profiles = sandbox.profiles()
    defer { sandbox.clean(profiles) }
    #expect(profiles.all == [.main] && profiles.current.isMain)
    // The main profile is the library the app always had.
    #expect(profiles.defaults(for: .main) === sandbox.defaults && profiles.folder(for: .main) == nil)
    let kid = profiles.add(named: "  Kid ")
    #expect(kid.name == "Kid" && kid.title == "Kid" && !kid.isMain)
    let own = profiles.defaults(for: kid)
    #expect(own !== sandbox.defaults && profiles.defaults(for: kid) === own)
    own.set(Data("x".utf8), forKey: "videoSearchHistory")
    #expect(sandbox.defaults.data(forKey: "videoSearchHistory") == nil)
    #expect(profiles.folder(for: kid) == sandbox.root.appending(path: kid.id, directoryHint: .isDirectory))
    // The list and the open profile outlast the app.
    profiles.select(kid)
    profiles.rename(kid, to: "Guest")
    let again = sandbox.profiles()
    #expect(again.all.map(\.id) == [Profile.mainID, kid.id] && again.current.id == kid.id && again.current.title == "Guest")
    #expect(again.currentDefaults.data(forKey: "videoSearchHistory") == Data("x".utf8))
}

@Test @MainActor func onlyAProfileThatIsNeitherMainNorOpenIsDeleted() throws {
    let sandbox = Sandbox(), profiles = sandbox.profiles()
    defer { sandbox.clean(profiles) }
    let kid = profiles.add(named: "Kid"), guest = profiles.add(named: "")
    #expect(guest.title == L10n.text("Profile"))
    let entries = [SubscriptionEntry(address: "https://example.com/a.json")]
    profiles.defaults(for: kid).set(try JSONEncoder().encode(entries), forKey: "subscriptions")
    let folder = try #require(profiles.folder(for: kid))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("[]".utf8).write(to: folder.appending(path: "playback-history-v1.json"))
    #expect(profiles.lists("https://example.com/a.json", besides: nil) && !profiles.lists("https://example.com/a.json", besides: kid))

    profiles.select(kid)
    profiles.remove(kid)
    profiles.remove(.main)
    #expect(profiles.all.count == 3)

    profiles.select(.main)
    profiles.remove(kid)
    #expect(profiles.all.map(\.id) == [Profile.mainID, guest.id])
    #expect(!FileManager.default.fileExists(atPath: folder.path) && !profiles.lists("https://example.com/a.json", besides: nil))
    #expect(UserDefaults(suiteName: sandbox.prefix + kid.id)?.data(forKey: "subscriptions") == nil)
}

@Test @MainActor func anUnknownOpenProfileFallsBackToTheMainOne() {
    let sandbox = Sandbox()
    sandbox.defaults.set("gone", forKey: Profiles.currentKey)
    let profiles = sandbox.profiles()
    defer { sandbox.clean(profiles) }
    #expect(profiles.current == .main)
}

@Test @MainActor func aProfilePasswordIsFourDigitsAndNeverReopensAtLaunch() throws {
    let sandbox = Sandbox(), profiles = sandbox.profiles()
    defer { sandbox.clean(profiles) }
    let kid = profiles.add(named: "Kid", pin: "1234")
    let open = profiles.add(named: "Open")
    let stored = try #require(profiles.all.first { $0.id == kid.id })
    #expect(stored.hasPIN && stored.accepts("1234") && !stored.accepts("1235") && stored.pinHash?.contains("1234") == false)
    #expect(!open.hasPIN && !Profile.main.hasPIN)
    // R103: a password-protected （加密） profile shows 🔒 after its name everywhere `title` is
    // shown; the stored name itself is untouched, and main/open profiles carry no lock.
    #expect(stored.title == "Kid 🔒" && stored.name == "Kid")
    #expect(open.title == "Open" && Profile.main.title == L10n.text("Main Profile"))
    // Only four digits are taken, and the main profile takes none.
    #expect(!profiles.setPIN("12345", for: open) && !profiles.setPIN("12a4", for: open) && !profiles.setPIN("123", for: open))
    #expect(!profiles.setPIN("1234", for: .main) && profiles.all[0].pinHash == nil)
    #expect(profiles.setPIN("0000", for: open))
    #expect(try #require(profiles.all.first { $0.id == open.id }).accepts("0000"))
    #expect(profiles.setPIN(nil, for: open) && !(profiles.all.first { $0.id == open.id }?.hasPIN ?? true))
    // A launch with the password profile open starts in the main profile; one without keeps its profile.
    profiles.select(kid)
    #expect(sandbox.profiles().current.isMain)
    profiles.select(open)
    #expect(sandbox.profiles().current.id == open.id)
    // The passwords survive a restart.
    #expect(sandbox.profiles().all.first { $0.id == kid.id }?.accepts("1234") == true)
}

@Test @MainActor func copyingSubscriptionsAddsOnlyWhatTheOtherLacks() throws {
    let sandbox = Sandbox(), profiles = sandbox.profiles()
    defer { sandbox.clean(profiles) }
    let kid = profiles.add(named: "Kid")
    func save(_ entries: [SubscriptionEntry], _ profile: Profile) {
        profiles.defaults(for: profile).set(try? JSONEncoder().encode(entries), forKey: "subscriptions")
    }
    func list(_ profile: Profile) -> [String] {
        (profiles.defaults(for: profile).data(forKey: "subscriptions").flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) } ?? []).map(\.address)
    }
    save([SubscriptionEntry(address: "https://a.example/1"), SubscriptionEntry(address: "https://a.example/2")], .main)
    save([SubscriptionEntry(address: "https://a.example/2")], kid)
    #expect(profiles.copySubscriptions(from: .main, to: kid) == 1)
    #expect(list(kid) == ["https://a.example/2", "https://a.example/1"])
    // The source keeps its own list; a second copy adds nothing; a profile cannot copy into itself.
    #expect(list(.main) == ["https://a.example/1", "https://a.example/2"])
    #expect(profiles.copySubscriptions(from: .main, to: kid) == 0 && profiles.copySubscriptions(from: kid, to: kid) == 0)
}

@Test @MainActor func copyingOneSubscriptionKeepsTheOriginalAndSkipsDuplicates() throws {
    let sandbox = Sandbox(), profiles = sandbox.profiles()
    defer { sandbox.clean(profiles) }
    let kid = profiles.add(named: "Kid")
    let entry = SubscriptionEntry(address: "https://a.example/1", name: "One")
    #expect(profiles.copySubscription(entry, from: .main, to: kid))
    #expect(!profiles.copySubscription(entry, from: .main, to: kid))
    #expect(!profiles.copySubscription(entry, from: kid, to: kid))
    let saved = profiles.defaults(for: kid).data(forKey: "subscriptions").flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) }
    #expect(saved == [entry])
}

import SwiftUI
import TVCore
#if os(tvOS)
import TVServices
#endif

@main struct XiMPlayerApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var leftPasswordProfile = false
    #if os(iOS) || os(tvOS)
    @State private var store = Store.shared
    #else
    @State private var store = Store()
    #endif
    @State private var updates = Updates()
    @State private var announcements = Announcements()
    #if os(iOS)
    /// An Apple TV's Douyin code, scanned with the Camera.
    @State private var douyinHandoff: DouyinHandoff.Link?
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    #if os(iOS) || os(macOS)
    /// A link or an opened file that asks to add a subscription, waiting for the viewer to agree (#167, #983).
    /// Apple TV opens no such links or files.
    @State private var subscriptionRequest: SubscriptionImportRequest?
    #endif
    #if os(tvOS)
    /// A Top Shelf pick: open its detail the way Discover does (TMDBCatalog.Item's the detail's input, and
    /// TVTopShelfCarouselItem's identifier alone couldn't rebuild one, so the link carries its fields).
    @State private var shelfItem: TMDBCatalog.Item?
    #endif
    init() {
        #if os(macOS)
        // Use thin overlay scrollers app-wide. With "Show scroll bars: Always" or a mouse attached,
        // AppKit otherwise draws wide legacy scrollers that crowd poster grids and the episode rail.
        // The app's own defaults domain takes precedence over the global setting.
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
        #endif
        #if os(iOS) || os(tvOS)
        // The system Now Playing card (Control Center): cover, previous and next, and the pause button.
        _ = MusicRemoteControl.shared
        #endif
        #if os(iOS)
        DownloadsLifecycle.install()
        #endif
        // R106: brightness/volume slides are the standard player gesture; restore a stored-off switch once.
        if PictureLevel.restoreStandardSlides() {
            Diagnostics.shared.record(.info, "player", "level slides restored on (R106)")
        }
        SubtitleTranslationSetup.install()
        // Signed-in Telegram browsing (MTProto) for withheld-preview channels.
        TelegramAccount.install()
        // Rex was removed in build 78: drop the subscription list it saved and its module caches.
        UserDefaults.standard.removeObject(forKey: "rex.collections")
        ScriptRuntime.removeRexLeftovers()
        // Quark copies saved by the last-resort fallback are deleted 24 hours after saving.
        Task { await QuarkShare.purgeExpiredTransfers() }
        // Every two days the transfer folders empty themselves (Settings can turn it off).
        Task { await TransferCleanup.runIfDue() }
    }
    var body: some Scene {
        WindowGroup {
            // Store, Updates and Announcements go in last, below: sheets attached here show outside RootView.
            RootView()
                #if DEBUG
                // `-qaBadgeWidth 1` lists the network-speed badge with different numbers and units, for the width test.
                .overlay(alignment: .topLeading) {
                    if UserDefaults.standard.bool(forKey: "qaBadgeWidth") {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(["↓5KB/s", "↓88KB/s", "↓888KB/s", "↓1.2MB/s", "↓88MB/s"], id: \.self) { PlaybackBadge(tag: $0, height: 60, font: 28) }
                        }.padding(80)
                    }
                }
                #endif
                // Opening another profile starts every page again, so none of the last profile's stays on screen (#1456).
                .id(store.profile.id)
                #if !os(tvOS)
                // tvOS draws plain buttons and section links in the tint, so it keeps the neutral default.
                .modifier(ThemeTint())
                #endif
                .task {
                    let info = Bundle.main.infoDictionary
                    let version = (info?["CFBundleShortVersionString"] as? String) ?? "?", build = (info?["CFBundleVersion"] as? String) ?? "?"
                    Diagnostics.shared.record(.info, "app", "Application scene opened version=\(version) build=\(build)")
                }
                .task { await ErrorReports.shared.start() }
                .task {
                    LXSourceLibrary.shared.ensureBuiltIns()
                    await LXSourceLibrary.shared.ensureBundled()
                }
                .task {
                    #if DEBUG
                    if QALaunch.section != nil || QALaunch.page != nil { await QALaunch.start(store); return }
                    #endif
                    await store.restoreSubscription()
                    // After the saved subscriptions load, so the ones another device added load beside them.
                    store.cloudSync?.start()
                }
                .task {
                    #if DEBUG
                    if QALaunch.section != nil, UserDefaults.standard.string(forKey: "qaReleaseFeed") == nil { return }
                    #endif
                    // Builds before 1.1 recorded no version, so earlier use shows as a saved subscription.
                    await updates.launched(returning: UserDefaults.standard.string(forKey: "subscriptionAddress") != nil)
                }
                .task {
                    #if DEBUG
                    if QALaunch.section != nil, UserDefaults.standard.string(forKey: "qaMessageFeed") == nil { return }
                    #endif
                    await announcements.check()
                }
                // A Bilibili account from an earlier session shows the entry by default (#T263).
                .task { if BilibiliAccount.load().signedIn { SectionLayout.unhideBilibiliAfterSignIn() } }
                #if os(tvOS) || os(macOS)
                .task { BilibiliCastController.shared.start(store) }
                .onChange(of: store.extrasUnlocked) { _, unlocked in if unlocked { BilibiliCastController.shared.start(store) } }
                #endif
                #if os(tvOS) || os(macOS)
                .task { PlayOnController.shared.start(store) }
                #endif
                #if os(macOS)
                // The Dock icon picked in Settings › App Icon; the bundle's own shows until here.
                .task { AppIcons.shared.apply() }
                #endif
                #if os(iOS)
                // Both links carry the app's one scheme, and only the action's host tells them apart.
                .onOpenURL { url in
                    // A .json, .m3u, .txt, .py or .js file from the share sheet or Open In (the document types in project.yml).
                    if let file = OpenedSubscriptionFile(url) { subscriptionRequest = .file(file) }
                    else if let link = DouyinHandoff.Link(url) { douyinHandoff = link }
                    else if let link = SubscriptionImportLink(url) { subscriptionRequest = .link(link) }
                }
                .sheet(item: $douyinHandoff) { DouyinHandoffView(link: $0) }
                .sheet(item: $subscriptionRequest) { SubscriptionImportView(request: $0) }
                #elseif os(macOS)
                .onOpenURL { url in
                    // A file opened with Yingxia from Finder (the document types in project.yml).
                    if let file = OpenedSubscriptionFile(url) { subscriptionRequest = .file(file) }
                    else if let link = SubscriptionImportLink(url) { subscriptionRequest = .link(link) }
                }
                .sheet(item: $subscriptionRequest) { SubscriptionImportView(request: $0) }
                // Without this, every link opened a second main window, and the sheet showed in both.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                #else
                // Top Shelf: open the picked title's detail full-screen (#631's carousel).
                .onOpenURL { if let item = TopShelfLink.fields($0)?.catalogItem() { shelfItem = item } }
                .fullScreenCover(item: $shelfItem) { item in
                    NavigationStack { DiscoverDetailView(item: item).routeDestinations() }
                        .onExitCommand { shelfItem = nil }
                }
                #endif
                // A launch that ends while active, without passing through here, crashed or was ended.
                .onChange(of: scenePhase, initial: true) { _, phase in ErrorReports.shared.onScreen(phase == .active) }
                // A day of use earns a point while signed in (Settings › Account).
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { Task { await AccountStore.shared.markActiveDay() } }
                }
                .onChange(of: scenePhase) { _, phase in
                    // A profile with a password does not outlast leaving the app: the next time it is open, the main
                    // profile is. Music keeps playing in the background until then.
                    if phase == .background, store.profile.hasPIN { leftPasswordProfile = true }
                    if phase == .active, leftPasswordProfile {
                        leftPasswordProfile = false
                        if store.profile.hasPIN { store.openProfile(.main, forced: true) }
                    }
                    if phase == .background {
                        Task { _ = await Diagnostics.shared.snapshot(); ErrorReports.shared.save() }
                        store.cloudSync?.flushPending()
                    }
                    if phase == .active {
                        Task { await ErrorReports.shared.sendIfDue() }
                        // Another viewer may have taken over the Apple TV: ask iCloud for what changed (#584).
                        store.cloudSync?.refresh()
                    }
                    #if os(tvOS) || os(macOS)
                    // Phones only see the TV while the app is open.
                    if phase == .background { BilibiliCastController.shared.stop() }
                    if phase == .active { BilibiliCastController.shared.start(store) }
                    #endif
                    #if os(tvOS)
                    // As for Bilibili casts: other devices only see the TV while the app is open.
                    if phase == .background { PlayOnController.shared.stop() }
                    if phase == .active { PlayOnController.shared.start(store) }
                    // R28: ask the system to re-query the Top Shelf extension when the app is opened and
                    // when it leaves, so an update or a first install does not keep the static image the
                    // system cached before the extension could answer.
                    if phase == .active || phase == .background { TVTopShelfContentProvider.topShelfContentDidChange() }
                    #endif
                    #if !os(macOS)
                    if phase == .background { DownloadsLifecycle.enteredBackground() }
                    if phase == .active { DownloadsLifecycle.becameActive() }
                    #endif
                    // Apple TV and Mac sessions run for days; look again when the app comes back.
                    if phase == .active { Task { await updates.check(); await announcements.check() } }
                }
                #if os(tvOS)
                .preferredColorScheme(.dark)
                #endif
                #if os(macOS)
                .frame(minWidth: 920, minHeight: 640)
                #endif
                // Outside every modifier above, so the import and Douyin sheets get them too: on RootView alone, a
                // yingxia://import link stopped the app ("No Observable object of type Store found", TestFlight 49-51).
                .environment(store).environment(updates).environment(announcements)
        }
        #if os(macOS)
        .defaultSize(width: 1240, height: 820)
        .commands {
            CommandGroup(after: .appInfo) {
                if Updates.channel != .none {
                    Button(L10n.text("Check for Updates…")) { Task { await updates.check(manual: true) } }
                        .disabled(updates.checking)
                }
            }
        }
        #endif
        #if os(macOS)
        // The music mini player, floating over other apps at the bottom right; also in the Window menu.
        Window(L10n.text("Mini Player"), id: MusicMacMiniPlayer.windowID) {
            MusicMacMiniPlayer().environment(store).modifier(ThemeTint())
        }
        .windowStyle(.plain)
        .windowLevel(.floating)
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultWindowPlacement { content, context in
            let size = content.sizeThatFits(.unspecified)
            let screen = context.defaultDisplay.visibleRect
            return WindowPlacement(CGPoint(x: screen.maxX - size.width - 20, y: screen.maxY - size.height - 20), size: size)
        }
        .keyboardShortcut("m", modifiers: [.command, .shift])
        #endif
    }
}

#if os(iOS)
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Wrap the window root so it answers the status-bar query (App/StatusBarContainer.swift).
    /// The window may not exist yet at launch, so retry briefly; RootView also installs.
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        for delay in [0.0, 0.1, 0.5, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { StatusBarContainer.install() }
            }
        }
        return true
    }

    /// The player's rotate button narrows this to landscape (see PlayerOrientation).
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { PlayerOrientation.mask }
    }
}
#endif

#if !os(tvOS)
/// What a `yingxia://import?url=` link opens: the subscription it names, and the viewer's agreement. A page
/// can point at a subscription, but nothing is downloaded before Add (#167).
#if os(iOS) || os(macOS)
#endif

/// What asks to add a subscription: a web page's link, or a file opened with the app.
enum SubscriptionImportRequest: Identifiable {
    case link(SubscriptionImportLink)
    case file(OpenedSubscriptionFile)
    var id: String {
        switch self {
        case .link(let link): "link " + link.id
        case .file(let file): "file " + file.id
        }
    }
}

/// A file handed to the app by the share sheet, Open In or Finder (#983). It is copied at once: the permission to
/// read it may not outlast this call, and Open In's own copy in Documents/Inbox shouldn't stay behind.
struct OpenedSubscriptionFile: Identifiable {
    let id = UUID().uuidString
    let name: String
    /// The copy in the temporary folder, under the file's own name, which the subscription is named after.
    let copy: URL?
    /// Why the file couldn't be read.
    let failure: String?

    init?(_ url: URL) {
        guard url.isFileURL else { return nil }
        name = url.lastPathComponent
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let folder = URL.temporaryDirectory.appending(path: "OpenedFiles/" + id, directoryHint: .isDirectory)
        do {
            let data = try ImportedFiles.read(url)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appending(path: url.lastPathComponent)
            try data.write(to: target, options: .atomic)
            copy = target; failure = nil
        } catch {
            Diagnostics.shared.failure("subscription", "open file ext=\(url.pathExtension)", error)
            copy = nil; failure = L10n.text("Import failed: %@", error.localizedDescription)
        }
        if url.pathComponents.suffix(3).first == "Inbox" { try? FileManager.default.removeItem(at: url) }
    }

    /// Removes the temporary copy; an added subscription keeps its own (`ImportedFiles`).
    func discard() {
        if let copy { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
    }
}

struct SubscriptionImportView: View {
    let request: SubscriptionImportRequest
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var failure: String?
    /// What the import added, shown before the sheet closes: a directory's subscriptions arrive switched off.
    @State private var added: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: symbol)
                    .font(.system(size: 40)).foregroundStyle(Brand.accent)
                    .frame(maxWidth: .infinity)
                Text(L10n.text("Add This Subscription?"))
                    .font(.title3.weight(.bold)).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 10) {
                    switch request {
                    case .link(let link):
                        field(L10n.text("Subscription URL"), link.address.absoluteString)
                        if let name = link.name { field(L10n.text("Name"), name) }
                    case .file(let file):
                        field(L10n.text("File"), file.name)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentPanel(cornerRadius: 16)
                // Gone once the result shows, which the half-height sheet then has room for.
                if added == nil {
                    Text(note)
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Brand.amber)
                }
                if let added {
                    Label(added, systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green)
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background { Backdrop() }
            .navigationTitle(L10n.text("Subscription"))
            .toolbar {
                if added == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("Cancel")) { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if added != nil { Button(L10n.text("Done")) { dismiss() }.fontWeight(.semibold) }
                    // Settings may be importing already, and the store takes one import at a time.
                    else if adding || store.importing { ProgressView() }
                    else { Button(L10n.text("Add"), action: add).fontWeight(.semibold).disabled(unreadable) }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
        .onAppear { if case .file(let file) = request, let reason = file.failure { failure = reason } }
        .onDisappear { if case .file(let file) = request { file.discard() } }
    }

    /// An opened file that couldn't be read, which there is nothing to add from.
    private var unreadable: Bool {
        if case .file(let file) = request { return file.copy == nil }
        return false
    }

    private var symbol: String {
        if case .file = request { return "doc.badge.plus" }
        return "link.badge.plus"
    }

    private var note: String {
        switch request {
        case .link: L10n.text("A page can only ask: Yingxia adds this subscription after you agree, never on its own.")
        case .file: L10n.text("Yingxia keeps its own copy of this file. Later changes to the original don't reach the app; open it again to update it.")
        }
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.callout).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
        }
    }

    private func add() {
        adding = true; failure = nil
        Task {
            switch request {
            case .link(let link): await store.importSubscription(address: link.address.absoluteString, name: link.name)
            case .file(let file): if let copy = file.copy { await store.importSubscriptionFile(copy) }
            }
            adding = false
            // Settings shows these too; here they say what did or did not arrive.
            if let error = store.importError { failure = error } else { added = store.notice ?? L10n.text("Done") }
        }
    }
}
#endif

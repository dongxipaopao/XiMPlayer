import SwiftUI
import TVCore

/// Live TV: the live playlists of the subscriptions (a TVBox configuration's `lives`, or an M3U / TXT playlist added as a
/// subscription of its own), and the channels each one lists. Apple TV first.
struct LiveTVView: View {
    @Environment(Store.self) private var store
    @State private var adding = false
    @State private var address = ""
    @State private var listName = ""
    @State private var removing: SubscriptionEntry?
    @State private var editingList: LiveListEditTarget?
    @State private var editingSource: LiveSourceEditTarget?
    @State private var removingOverride: LiveSourceRemoval?
    /// R68: this device's edits to sources a configuration lists (a TVBox
    /// `lives` playlist, a live spider): renamed/repointed/removed here,
    /// since the configuration itself is not ours to rewrite. A source added
    /// as its own subscription edits its subscription instead.
    @State private var overrides: [String: LiveSourceOverride] = [:]
    /// Bumped when a source's loading timeout changes, so its menu
    /// label reads the new value next time it opens.
    @State private var timeoutRevision = 0

    private var playlists: [LiveSource] {
        (store.subscription?.lives ?? []).filter { overrides[$0.id]?.removed != true }
    }
    /// The playlist as edited on this device (its own name/address when the
    /// viewer changed them in Edit Source); the original keys every saved
    /// state (hidden, order, the override itself).
    private func shownPlaylist(_ original: LiveSource) -> LiveSource {
        guard let edit = overrides[original.id] else { return original }
        return LiveSource(name: edit.name.flatMap { $0.isEmpty ? nil : $0 } ?? original.name,
                          url: edit.address.flatMap(URL.init(string:)) ?? original.url,
                          headers: original.headers, guide: original.guide,
                          inline: edit.address == nil ? original.inline : nil)
    }
    private func shownSite(_ original: Site) -> Site {
        guard let edit = overrides[spiderID(original)] else { return original }
        return original.with(name: edit.name, api: edit.api, ext: edit.ext)
    }
    private func reloadOverrides() {
        overrides = LiveSourceOverrideStore.load(defaults: store.playbackDefaults)
    }
    /// The subscription a configuration playlist/spider came from, for Refresh.
    private func containingEntry(playlist original: LiveSource) -> SubscriptionEntry? {
        store.subscriptions.first { store.documents[$0.address]?.lives.contains { $0.id == original.id } == true }
    }
    private func containingEntry(site original: Site) -> SubscriptionEntry? {
        store.subscriptions.first { store.documents[$0.address]?.sites.contains { $0.key == original.key } == true }
    }
    private func refresh(_ entry: SubscriptionEntry?) {
        Task {
            if let entry { await store.refreshSubscription(entry) }
            else { await store.refreshSubscriptions() }
        }
    }

    /// R32: live-classified spiders (live_all.py and anything moved to live)
    /// belong in the Live section itself, not a category of the on-demand
    /// source list. Derived from the synced subscription + classification,
    /// so a move on the phone shows here on the TV and the other way round.
    private var spiderSites: [Site] {
        _ = store.liveSiteClassification.revision
        guard let config = store.subscription else { return [] }
        return config.sites.filter {
            store.liveSiteClassification.isLive($0, origin: config.origin)
                && overrides[spiderID($0)]?.removed != true
        }
    }
    private func spiderID(_ site: Site) -> String {
        LiveSiteClassification.identity(site, origin: store.subscription?.origin)
    }
    private var shownSpiders: [Site] {
        spiderSites.filter { editing || showsHidden || !hiddenIDs.contains(spiderID($0)) }
    }

    /// The subscription that is just this playlist (an M3U or TXT address added on its own); removing it removes the playlist.
    /// A TVBox configuration's playlists are managed in Settings with the configuration.
    private func ownSubscription(_ source: LiveSource) -> SubscriptionEntry? {
        store.subscriptions.first { entry in
            guard let document = store.documents[entry.address] else { return false }
            return document.sites.isEmpty && document.lives.count == 1 && document.lives[0].url == source.url
        }
    }

    /// Hides or shows one playlist (this device only: nothing is removed, and the eye button brings hidden ones back).
    private func toggleHidden(_ source: LiveSource) {
        var next = hiddenIDs
        if next.contains(source.id) { next.remove(source.id) } else { next.insert(source.id) }
        setHidden(next)
    }

    /// R68: every live source long-presses to the same five items, in this
    /// order — Edit Source first, then the four an own playlist always had
    /// (Hide/Show, Edit List, Refresh, Remove Playlist). A configuration
    /// playlist or a live spider refreshes/removes through its override
    /// instead of a subscription of its own; the menu does not change.
    @ViewBuilder private func liveSourceMenu(sourceID: String, hidden: Bool, edit: @escaping () -> Void,
                                             toggle: @escaping () -> Void, editList: @escaping () -> Void,
                                             refresh: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        let _ = timeoutRevision
        let timeout = store.liveTimeout(source: sourceID)
        Button(action: edit) { Label(L10n.text("Edit Source"), systemImage: "pencil") }
            .accessibilityIdentifier("live.source.edit")
        Button(action: toggle) {
            Label(L10n.text(hidden ? "Show" : "Hide"), systemImage: hidden ? "eye" : "eye.slash")
        }
        .accessibilityIdentifier("live.playlist.hide")
        Button(action: editList) { Label(L10n.text("Edit List"), systemImage: "checklist") }
            .accessibilityIdentifier("live.source.editList")
        Button(action: refresh) { Label(L10n.text("Refresh"), systemImage: "arrow.clockwise") }
        Menu {
            Button { store.setLiveTimeout(source: sourceID, seconds: timeout + 5); timeoutRevision += 1 } label: {
                Label(L10n.text("Increase by 5 Seconds"), systemImage: "plus")
            }
            .disabled(timeout >= 60)
            Button { store.setLiveTimeout(source: sourceID, seconds: timeout - 5); timeoutRevision += 1 } label: {
                Label(L10n.text("Decrease by 5 Seconds"), systemImage: "minus")
            }
            .disabled(timeout <= 5)
            Button { store.setLiveTimeout(source: sourceID, seconds: 20); timeoutRevision += 1 } label: {
                Label(L10n.text("Reset to 20 Seconds"), systemImage: "arrow.counterclockwise")
            }
        } label: {
            Label(L10n.text("Loading Timeout: %lld Seconds", timeout), systemImage: "timer")
        }
        .accessibilityIdentifier("live.source.timeout")
        Button(role: .destructive, action: remove) {
            Label(L10n.text("Remove Playlist"), systemImage: "trash")
        }
    }

    @ViewBuilder private func playlistMenu(_ original: LiveSource) -> some View {
        let shown = shownPlaylist(original)
        let own = ownSubscription(shown) ?? ownSubscription(original)
        liveSourceMenu(sourceID: original.id, hidden: hiddenIDs.contains(original.id),
                       edit: { editingSource = own.map { .own(entry: $0, source: shown) }
                                   ?? .playlist(original: original, shown: shown) },
                       toggle: { toggleHidden(original) },
                       editList: { editingList = LiveListEditTarget(source: shown) },
                       refresh: { refresh(own ?? containingEntry(playlist: original)) },
                       remove: {
                           if let own { removing = own }
                           else { removingOverride = LiveSourceRemoval(id: original.id, title: title(shown)) }
                       })
    }

    @ViewBuilder private func playlistTile(_ original: LiveSource) -> some View {
        let source = shownPlaylist(original)
        let hidden = hiddenIDs.contains(original.id)
        if editing {
            Button { toggleHidden(original) } label: {
                LivePlaylistTile(source: source, title: title(source), switchState: !hidden)
            }
            .tileButton()
            .accessibilityValue(L10n.text(hidden ? "Hidden" : "Shown"))
        } else {
            #if os(tvOS)
            // A playlist plays at once: the channel it played last, or its first when there is no record (T425).
            Button { Task { await store.playLive(source: source) } } label: { LivePlaylistTile(source: source, title: title(source), hidden: hidden) }
                .tileButton()
                .disabled(store.liveOpening)
                .accessibilityIdentifier("live.playlist")
                .accessibilityValue(L10n.text(hidden ? "Hidden" : "Shown"))
                .contextMenu { playlistMenu(original) }
            #else
            RouteLink { LiveChannelsView(source: source) } label: { LivePlaylistTile(source: source, title: title(source), hidden: hidden) }
                .tileButton()
                .accessibilityIdentifier("live.playlist")
                .accessibilityValue(L10n.text(hidden ? "Hidden" : "Shown"))
                .contextMenu { playlistMenu(original) }
            #endif
        }
    }

    @ViewBuilder private func spiderMenu(_ original: Site) -> some View {
        let shown = shownSite(original)
        liveSourceMenu(sourceID: spiderID(original), hidden: hiddenIDs.contains(spiderID(original)),
                       edit: { editingSource = .spider(original: original, shown: shown) },
                       toggle: {
                           var next = hiddenIDs
                           if next.contains(spiderID(original)) { next.remove(spiderID(original)) }
                           else { next.insert(spiderID(original)) }
                           setHidden(next)
                       },
                       editList: { editingList = .spider(shown) },
                       refresh: { refresh(containingEntry(site: original)) },
                       remove: { removingOverride = LiveSourceRemoval(id: spiderID(original), title: shown.name) })
    }

    @ViewBuilder private func spiderTile(_ original: Site) -> some View {
        let site = shownSite(original)
        let hidden = hiddenIDs.contains(spiderID(original))
        let source = LiveSource(name: site.name, url: store.subscription?.origin ?? URL(string: "about:blank")!)
        if editing {
            Button {
                var next = hiddenIDs
                if hidden { next.remove(spiderID(original)) } else { next.insert(spiderID(original)) }
                setHidden(next)
            } label: { LivePlaylistTile(source: source, title: site.name, switchState: !hidden) }
            .tileButton()
            .accessibilityValue(L10n.text(hidden ? "Hidden" : "Shown"))
        } else {
            #if os(tvOS)
            Button { Task { await store.playLive(site: site) } } label: {
                LivePlaylistTile(source: source, title: site.name, hidden: hidden)
            }
            .tileButton()
            .disabled(store.liveOpening)
            .accessibilityIdentifier("live.spider")
            .accessibilityValue(L10n.text(hidden ? "Hidden" : "Shown"))
            .contextMenu { spiderMenu(original) }
            #else
            RouteLink { LiveChannelsView(source: source, site: site) } label: {
                LivePlaylistTile(source: source, title: site.name, hidden: hidden)
            }
            .tileButton()
            .accessibilityIdentifier("live.spider")
            .accessibilityValue(L10n.text(hidden ? "Hidden" : "Shown"))
            .contextMenu { spiderMenu(original) }
            #endif
        }
    }

    private func add(_ text: String, name: String = "") {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        Task { await store.importSubscription(address: typed, name: name) }
    }

    /// The name typed when the playlist was added, if it was added as a subscription of its own; otherwise the playlist's own.
    private func title(_ source: LiveSource) -> String {
        if let entry = ownSubscription(source) {
            let typed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty { return IPTVSource.shortenedTitle(typed) }
        }
        return IPTVSource.shortenedTitle(source.name)
    }

    /// Playlists the viewer hid (this device only: nothing is removed), by `LiveSource.id`.
    @State private var hiddenIDs = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [])
    @State private var editing = false
    @State private var showsHidden = false
    private static let hiddenKey = "liveHiddenPlaylists"
    private static let orderKey = "livePlaylistOrder"

    /// The playlists with the ones added since last time first; the rest keep the order they had.
    private var ordered: [LiveSource] {
        let all = playlists
        let known = UserDefaults.standard.stringArray(forKey: Self.orderKey) ?? []
        guard !known.isEmpty else { return all }
        let fresh = all.filter { !known.contains($0.id) }
        let rest = known.compactMap { id in all.first { $0.id == id } }
        return fresh + rest
    }
    private var shown: [LiveSource] { ordered.filter { editing || showsHidden || !hiddenIDs.contains($0.id) } }

    private func setHidden(_ ids: Set<String>) {
        hiddenIDs = ids
        UserDefaults.standard.set(Array(ids), forKey: Self.hiddenKey)
    }
    private func remember() { UserDefaults.standard.set(ordered.map(\.id), forKey: Self.orderKey) }

    @ViewBuilder private var topRow: some View {
        HStack(spacing: 20) {
            Button { adding = true } label: { Label(L10n.text("Add Live Playlist"), systemImage: "plus") }
                .livePill()
                .disabled(store.importing)
                .accessibilityIdentifier("live.add")
            Button { editing.toggle() } label: { Label(L10n.text(editing ? "Done" : "Edit"), systemImage: editing ? "checkmark" : "pencil") }
                .livePill()
            if editing {
                Button { setHidden(Set(playlists.map(\.id))) } label: { Text(L10n.text("Hide All")) }.livePill()
                Button { setHidden([]) } label: { Text(L10n.text("Show All")) }.livePill()
            }
            Button { showsHidden.toggle() } label: { Image(systemName: showsHidden ? "eye" : "eye.slash") }
                .livePill()
                .accessibilityLabel(L10n.text(showsHidden ? "Hide Hidden Playlists" : "Show Hidden Playlists"))
            if store.importing || store.liveOpening { ProgressView() }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                #if !os(tvOS)
                topRow
                #endif
                if let error = store.importError {
                    Text(error).foregroundStyle(Brand.amber).accessibilityIdentifier("live.error")
                } else if let notice = store.notice {
                    Text(notice).foregroundStyle(.secondary).accessibilityIdentifier("live.notice")
                }
                if playlists.isEmpty && spiderSites.isEmpty {
                    EmptyResults(symbol: "tv", title: L10n.text("No Live Playlists"),
                                 message: L10n.text("Add an M3U or TXT live playlist, or a TVBox subscription that lists live playlists."))
                } else {
                    VStack(alignment: .leading, spacing: Layout.headerSpacing) {
                        SectionHeader(title: L10n.text("Live Playlists"))
                        LazyVGrid(columns: Layout.cardColumns, spacing: Layout.cardSpacing) {
                            ForEach(shown) { source in
                                playlistTile(source)
                            }
                            ForEach(shownSpiders, id: \.key) { site in
                                spiderTile(site)
                            }
                        }.tvFocusSection()
                    }
                }
            }.pageContainer()
        }
        .screenBackdrop()
        #if os(tvOS)
        .tvTopRow(title: L10n.text("Live TV")) { topRow }
        #endif
        .task(id: (store.subscription?.lives ?? []).map(\.id)) { remember() }
        .tabTitle(L10n.text("Live TV"))
        .sheet(isPresented: $adding) {
            AddLivePlaylistSheet(onAdded: { target in
                // Loaded, and the list editor was left on: pop it now, as XiTV does —
                // for every live source, an ordinary M3U/TXT playlist included (R65:
                // only an Xtream/Stalker account used to pop it, so a plain playlist
                // like ilook's never showed the editor after adding).
                if let target { editingList = target }
            })
            .environment(store)
        }
        .sheet(item: $editingList) { target in
            EditLiveListSheet(target: target).environment(store)
        }
        .sheet(item: $editingSource) { target in
            AddLivePlaylistSheet(editing: target, onSaved: { reloadOverrides() }).environment(store)
        }
        .onAppear { reloadOverrides() }
        .confirmationDialog(removing.map { L10n.text("Remove the playlist %@?", $0.title) } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button(L10n.text("Remove Playlist"), role: .destructive) { if let removing { store.removeSubscription(removing) } }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("It was added as a subscription of its own, so the subscription is removed too."))
        }
        .confirmationDialog(removingOverride.map { L10n.text("Remove the playlist %@?", $0.title) } ?? "",
                            isPresented: Binding(get: { removingOverride != nil },
                                                 set: { if !$0 { removingOverride = nil } }), titleVisibility: .visible) {
            Button(L10n.text("Remove Playlist"), role: .destructive) {
                if let removal = removingOverride {
                    var edit = overrides[removal.id] ?? LiveSourceOverride()
                    edit.removed = true
                    LiveSourceOverrideStore.set(edit, for: removal.id, defaults: store.playbackDefaults)
                    reloadOverrides()
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("It was added as a subscription of its own, so the subscription is removed too."))
        }
        #if DEBUG
        // `-qaLiveAdd <url>` adds a playlist the way the Add Live Playlist dialog does, which a UI test can't type into.
        .task { if let text = UserDefaults.standard.string(forKey: "qaLiveAdd") { add(text) } }
        #endif
    }
}

/// A live playlist as a tile: its name, and where it lives.
struct LivePlaylistTile: View {
    @Environment(\.isFocused) private var isFocused
    let source: LiveSource
    var title: String? = nil
    /// While editing: whether the playlist is shown (green) or hidden (grey, the tile dimmed).
    var switchState: Bool? = nil
    /// Hidden by a long press and shown again with the eye button: dimmed, with an eye.slash mark, so it can be found and unhidden.
    var hidden = false
    var body: some View {
        HStack(spacing: 20) {
            Image(systemName: "tv").font(.system(size: 40)).frame(width: 72, height: 72)
            VStack(alignment: .leading, spacing: 4) {
                Text(title ?? source.name).font(.headline).lineLimit(1)
                Text(source.url.host() ?? source.url.lastPathComponent).font(.subheadline).lineLimit(1)
                    .foregroundStyle(isFocused ? Color.black.opacity(0.6) : Color.secondary)
            }
            Spacer(minLength: 0)
            if let switchState {
                Capsule().fill(switchState ? Color.green : Color.gray.opacity(0.5)).frame(width: 84, height: 48)
                    .overlay(alignment: switchState ? .trailing : .leading) { Circle().fill(.white).frame(width: 40, height: 40).padding(4) }
                    .accessibilityHidden(true)
            } else if hidden {
                Image(systemName: "eye.slash").font(.title3).accessibilityHidden(true)
            }
        }
        .foregroundStyle(isFocused ? Color.black : Color.primary)
        .opacity(switchState == false || hidden ? 0.55 : 1)
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background { TileSurface(focused: isFocused, radius: 28) }
        .accessibilityElement(children: .combine)
    }
}

/// One playlist's channels: its groups as chips, the channels as tiles; a channel plays in the player.
struct LiveChannelsView: View {
    let source: LiveSource
    /// R32: a live-classified spider instead of a playlist; its channels load
    /// through the spider (`CatalogClient.liveChannels`), not a playlist URL.
    var site: Site? = nil
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.inDiscover) private var inDiscover
    @State private var channels: [Channel] = []
    @State private var group: String?
    @State private var query = ""
    @State private var loading = false
    @State private var loaded = false
    @State private var error: String?
    @FocusState private var focusedChannel: String?
    /// R71: the group chip holding focus. On Apple TV the first Select
    /// press only landed focus on the chip and a second press was needed
    /// to load its channels ("得双击筛选才加载"); focus landing on a chip
    /// now opens that group by itself, after a short settle so walking
    /// across chips does not read every group passed.
    @FocusState private var focusedGroupChip: String?
    @State private var groupFocusTask: Task<Void, Never>?
    /// R54: only a window of the channel grid is rendered. A panel/portal
    /// source can carry tens of thousands of channels; building a tile (and
    /// a focus target) for every one froze the page. The window grows as
    /// focus nears its end, as the player's rail already does (R44/R50).
    /// R54: a panel/portal source opened by groups (Air Client shape):
    /// the shown groups, and each opened group's channels cached. Only the
    /// opened group is ever read; All reads the whole list on request.
    @State private var iptvGroups: [String]?
    @State private var groupCache: [String: [Channel]] = [:]
    private var iptvSource: IPTVSource? { site == nil ? IPTVSource.parse(source.url) : nil }
    @State private var renderedCount = 240
    private var rendered: [Channel] { Array(filtered.prefix(renderedCount)) }

    /// The subscription that is just this playlist (an M3U or TXT address added on its own); removing it removes the playlist.
    /// A TVBox configuration's playlists are managed in Settings with the configuration.
    private func ownSubscription(_ source: LiveSource) -> SubscriptionEntry? {
        store.subscriptions.first { entry in
            guard let document = store.documents[entry.address] else { return false }
            return document.sites.isEmpty && document.lives.count == 1 && document.lives[0].url == source.url
        }
    }

    /// What a long press asked to delete, until it is confirmed.
    @State private var deleting: LiveDelete?
    /// R29: long-press move — the viewer's own channel/group order for this playlist, kept on
    /// this device. Ids not in the list keep the playlist's order after the moved ones.
    @State private var channelOrder: [String] = []
    @State private var groupOrder: [String] = []
    /// The identity hidden channels and the last channel are kept under: a
    /// spider's classification identity, a playlist's own id.
    private var entryID: String {
        site.map { LiveSiteClassification.identity($0, origin: store.subscription?.origin) } ?? source.id
    }
    private var orderKey: String { "live.order." + entryID }
    private func loadOrder() {
        guard let data = UserDefaults.standard.data(forKey: orderKey),
              let saved = try? JSONDecoder().decode([String: [String]].self, from: data) else { return }
        channelOrder = saved["channels"] ?? []; groupOrder = saved["groups"] ?? []
    }
    private func saveOrder() {
        if let data = try? JSONEncoder().encode(["channels": channelOrder, "groups": groupOrder]) {
            UserDefaults.standard.set(data, forKey: orderKey)
        }
    }
    private func moveChannel(_ channel: Channel, by delta: Int) {
        var ids = visible.map(\.id)
        guard let at = ids.firstIndex(of: channel.id) else { return }
        let to = min(max(at + delta, 0), ids.count - 1)
        ids.remove(at: at); ids.insert(channel.id, at: to)
        channelOrder = ids; saveOrder()
    }
    private func pinChannel(_ channel: Channel) {
        channelOrder = [channel.id] + visible.map(\.id).filter { $0 != channel.id }
        saveOrder()
    }
    private func moveGroup(_ name: String, by delta: Int) {
        var names = groups
        guard let at = names.firstIndex(of: name) else { return }
        let to = min(max(at + delta, 0), names.count - 1)
        names.remove(at: at); names.insert(name, at: to)
        groupOrder = names; saveOrder()
    }
    /// The channels the viewer did not delete (`Store.LiveHidden`), in the viewer's order.
    private var visible: [Channel] {
        let listed = channels.filter { !store.liveHidden.hides($0) }
        guard !channelOrder.isEmpty else { return listed }
        let rank = Dictionary(channelOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return listed.enumerated().sorted {
            (rank[$0.element.id] ?? Int.max, $0.offset) < (rank[$1.element.id] ?? Int.max, $1.offset)
        }.map(\.element)
    }
    /// The groups in the viewer's order, else the playlist's.
    private var groups: [String] {
        if let iptvGroups { return iptvGroups }
        var seen = Set<String>()
        let listed = visible.map(\.group).filter { seen.insert($0).inserted }
        guard !groupOrder.isEmpty else { return listed }
        let rank = Dictionary(groupOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return listed.enumerated().sorted {
            (rank[$0.element] ?? Int.max, $0.offset) < (rank[$1.element] ?? Int.max, $1.offset)
        }.map(\.element)
    }
    private var filtered: [Channel] {
        visible.filter { (group == nil || $0.group == group) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    /// The group chips: on Apple TV they sit in the top row, level with the tab's own title.
    @ViewBuilder private var groupChips: some View {
        if (!channels.isEmpty || iptvGroups != nil), groups.count > 1 {
            ChipRow {
                HStack(spacing: 12) {
                    Chip(title: L10n.text("All"), selected: group == nil) { selectGroup(nil) }
                    ForEach(groups, id: \.self) { value in
                        Chip(title: value.isEmpty ? L10n.text("Ungrouped") : value, selected: group == value) { selectGroup(value) }
                            .focused($focusedGroupChip, equals: value)
                            .contextMenu {
                                Button { moveGroup(value, by: -1) } label: { Label(L10n.text("Move Left"), systemImage: "arrow.left") }
                                Button { moveGroup(value, by: 1) } label: { Label(L10n.text("Move Right"), systemImage: "arrow.right") }
                                Button(role: .destructive) { deleting = .group(value) } label: { Label(L10n.text("Delete Group"), systemImage: "trash") }
                            }
                    }
                }
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.headerSpacing) {
                // R29: the category chips were iOS-only in the body, so on Apple TV the live
                // page had no categories to move to at all. They sit above the channel grid
                // on every platform now; Up from the grid reaches them, Left/Right walks them.
                groupChips.tvFocusSection()
                if let error {
                    EmptyResults(symbol: "exclamationmark.triangle", title: L10n.text("Unable to Load Channels"), message: error) {
                        AnyView(HStack(spacing: 12) {
                            Button { Task { await load() } } label: { Label(L10n.text("Refresh"), systemImage: "arrow.clockwise").padding(.horizontal, 8) }
                                .controlButton()
                            // A dead playlist can be removed right here (#3120), but only when it was added as its own
                            // subscription: a TVBox configuration's playlists are managed with the configuration.
                            if let entry = ownSubscription(source) {
                                Button(role: .destructive) { store.removeSubscription(entry); dismiss() } label: {
                                    Label(L10n.text("Remove Playlist"), systemImage: "trash").padding(.horizontal, 8)
                                }.controlButton()
                            }
                        })
                    }
                }
                if loaded && !loading && visible.isEmpty && error == nil {
                    // Every group hidden in Edit List: say so instead of a blank page.
                    EmptyResults(symbol: "eye.slash", title: L10n.text("Edit List"),
                                 message: L10n.text("Hidden lists are not shown, and refresh only reads the shown ones."))
                }
                if loading || !channels.isEmpty {
                    // R69: while the playlist/group is still loading, a
                    // spinning indicator sits right before the channel
                    // count, so the wait is visible where the eye already
                    // is; it goes away the moment loading ends.
                    HStack(spacing: 10) {
                        if loading { ProgressView().controlSize(.small) }
                        Text(L10n.text("Channels: %lld", filtered.count)).font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("live.count")
                    }
                    if !store.liveHidden.isEmpty {
                        Button { store.restoreLiveHidden() } label: { Label(L10n.text("Restore Deleted Channels"), systemImage: "arrow.uturn.backward") }
                            .accessibilityIdentifier("live.restore")
                    }
                    LazyVGrid(columns: Layout.cardColumns, spacing: Layout.cardSpacing) {
                        ForEach(rendered) { channel in
                            Button { store.loadLiveHidden(source: entryID); store.adoptLiveList(channels: visible, groups: iptvGroups, group: group, iptv: iptvSource, cache: groupCache); store.playing = channel } label: { LiveChannelTile(channel: channel) }
                                .tileButton().accessibilityIdentifier("live.channel")
                                .focused($focusedChannel, equals: channel.id)
                                .contextMenu {
                                    Button { pinChannel(channel) } label: { Label(L10n.text("Pin to Top"), systemImage: "arrow.up.to.line") }
                                    Button { moveChannel(channel, by: -1) } label: { Label(L10n.text("Move Up"), systemImage: "arrow.up") }
                                    Button { moveChannel(channel, by: 1) } label: { Label(L10n.text("Move Down"), systemImage: "arrow.down") }
                                    Button(role: .destructive) { deleting = .channel(channel) } label: { Label(L10n.text("Delete Channel"), systemImage: "trash") }
                                }
                        }
                    }.tvFocusSection()
                }
            }.pageContainer()
        }
        .screenBackdrop()
        #if !os(tvOS)
        // R28: swipe sideways in the channel list to change group (left: next, right: previous,
        // All included, wrapping). Vertical scrolling and the chips' own sideways scroll keep
        // working: only a clearly sideways drag that ends past the threshold steps a group.
        .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { value in
            guard groups.count > 1, value.startLocation.x > 24, abs(value.translation.width) > 70,
                  abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
            group = Store.steppedLiveGroup(current: group, groups: groups,
                                           delta: value.translation.width < 0 ? 1 : -1)
        })
        #endif
        // The Discover tab's Live tile opens this page on Apple TV. Its top row has no button left of the magnifier,
        // so the magnifier stays reachable by the engine as before (T600).
        .tvSearchEntry(text: $query, prompt: L10n.text("Search channels"), lift: 92, trailingPadding: inDiscover ? 50 : nil, top: inDiscover ? 47 : TVTopRowMetrics.top) // R49: in Discover the magnifier keeps the TMDB row centre (76) and right edge (50)
        .onChange(of: group) { renderedCount = 240 }
        .onChange(of: focusedGroupChip) { _, focused in
            groupFocusTask?.cancel()
            guard let focused, focused != group else { return }
            groupFocusTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, focusedGroupChip == focused, group != focused else { return }
                selectGroup(focused)
            }
        }
        .onChange(of: query) { renderedCount = 240 }
        .onChange(of: focusedChannel) { _, focused in
            guard let focused, let index = filtered.firstIndex(where: { $0.id == focused }) else { return }
            if index >= renderedCount - 60 { renderedCount = min(filtered.count, renderedCount + 240) }
        }
        .task(id: entryID) { store.loadLiveHidden(source: entryID); loadOrder(); if !loaded { await load() } }
        .liveDeleteConfirmation($deleting, count: { name in channels.filter { $0.group == name && !store.liveHidden.hides($0) }.count }) { item in
            switch item {
            case .channel(let channel): store.hideLiveChannel(channel)
            case .group(let name): store.hideLiveGroup(name); if group == name { group = nil }
            }
        }
    }

    /// Open a group: its channels are read now (cached after); All reads
    /// the whole shown list, only when explicitly picked.
    private func selectGroup(_ value: String?) {
        group = value
        guard let iptv = iptvSource else { return }
        if let value, let cached = groupCache[value] {
            channels = cached
            renderedCount = 240
            prefetchAdjacentGroups(iptv, around: value)
            return
        }
        Task { await loadGroup(iptv, value) }
    }

    /// R66: the groups beside the opened one are read in the background,
    /// so stepping to the next group shows its channels at once instead
    /// of waiting on the panel/portal after the tap. Two neighbours only,
    /// low priority, and a group already cached is never read again.
    private func prefetchAdjacentGroups(_ iptv: IPTVSource, around value: String?) {
        guard let value, let groups = iptvGroups,
              let at = groups.firstIndex(of: value) else { return }
        let neighbours = [at - 1, at + 1].filter { groups.indices.contains($0) }
            .map { groups[$0] }.filter { groupCache[$0] == nil }
        guard !neighbours.isEmpty else { return }
        Task(priority: .utility) { @MainActor in
            // R96: as in Store — no background panel asks beside an
            // opening/playing panel stream (one-connection account).
            try? await Task.sleep(for: .seconds(2))
            for neighbour in neighbours where groupCache[neighbour] == nil {
                if PanelPlaybackGate.isActive(host: iptv.host) { return }
                let read = try? await Task.detached(priority: .utility) {
                    try await HTTPClient().iptvChannels(iptv, group: neighbour)
                }.value
                if let read, groupCache[neighbour] == nil { groupCache[neighbour] = read }
            }
        }
    }

    private func loadGroup(_ iptv: IPTVSource, _ value: String?) async {
        loading = true; error = nil
        defer { loading = false }
        do {
            let read = try await Task.detached(priority: .userInitiated) {
                if let value { return try await HTTPClient().iptvChannels(iptv, group: value) }
                return try await HTTPClient().iptvChannels(iptv)
            }.value
            guard group == value else { return }
            channels = read
            if let value { groupCache[value] = read }
            renderedCount = 240
            // R71: focus stays on the group chip; stealing it to the
            // first channel made the next group need a press to get
            // focus back and another to load.
            prefetchAdjacentGroups(iptv, around: value)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func load() async {
        guard !loading else { return }
        loading = true; error = nil
        defer { loading = false; if !Task.isCancelled { loaded = true } }
        // R54: panel/portal sources open by groups — read the shown groups,
        // then only the first group's channels.
        if let iptv = iptvSource {
            do {
                let shown = try await Task.detached(priority: .userInitiated) {
                    try await HTTPClient().iptvShownLiveGroups(iptv)
                }.value
                iptvGroups = shown
                if let first = shown.first {
                    group = first
                    await loadGroup(iptv, first)
                    focusedChannel = channels.first?.id
                } else {
                    channels = []
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            return
        }
        do {
            if let site, let config = store.subscription {
                let client = CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL)
                store.liveSpiderClient = client
                channels = try await client.liveChannels()
            } else {
                store.liveSpiderClient = nil
                // R54: downloading and parsing tens of thousands of channels
                // on the main actor froze the whole page; do it detached.
                let source = source
                channels = try await Task.detached(priority: .userInitiated) {
                    try await HTTPClient().liveChannels(source)
                }.value
            }
            renderedCount = 240
            focusedChannel = channels.first?.id
            if let group, !groups.contains(group) { self.group = nil }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            Diagnostics.shared.record(.warning, "live", "playlist host=\(source.url.host() ?? "-") failed")
            self.error = error.localizedDescription
        }
    }
}

/// A channel or group a long press asked to delete.
enum LiveDelete: Identifiable, Equatable {
    case channel(Channel)
    case group(String)
    var id: String {
        switch self {
        case .channel(let channel): "c:" + channel.id
        case .group(let name): "g:" + name
        }
    }
}

extension View {
    /// Asks before a channel or group is deleted. Deleting only hides it on this device: the playlist is not changed.
    func liveDeleteConfirmation(_ item: Binding<LiveDelete?>, count: @escaping (String) -> Int, confirm: @escaping (LiveDelete) -> Void) -> some View {
        let title: String = {
            switch item.wrappedValue {
            case .channel(let channel)?: return L10n.text("Delete the channel %@?", channel.name)
            case .group(let name)?: return L10n.text("Delete the group %@ and its %lld channels?", name.isEmpty ? L10n.text("Ungrouped") : name, count(name))
            case nil: return ""
            }
        }()
        return confirmationDialog(title, isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }), titleVisibility: .visible) {
            Button(L10n.text("Delete"), role: .destructive) { if let value = item.wrappedValue { confirm(value) }; item.wrappedValue = nil }
            Button(L10n.text("Cancel"), role: .cancel) { item.wrappedValue = nil }
        } message: {
            Text(L10n.text("It is hidden on this device only. The playlist is not changed, and it stays hidden after the playlist refreshes."))
        }
    }
}

struct LiveChannelTile: View {
    @Environment(\.isFocused) private var isFocused
    let channel: Channel
    var body: some View {
        HStack(spacing: 20) {
            ChannelLogo(channel: channel)
            VStack(alignment: .leading, spacing: 4) {
                Text(channel.name).font(.headline).lineLimit(1)
                Text((channel.group.isEmpty ? L10n.text("Ungrouped") : channel.group)).font(.subheadline).lineLimit(1)
                    .foregroundStyle(isFocused ? Color.black.opacity(0.6) : Color.secondary)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(isFocused ? Color.black : Color.primary)
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background { TileSurface(focused: isFocused, radius: 28) }
        .accessibilityElement(children: .combine)
    }
}

#if os(tvOS)
/// The channel list as a tab of the player's info panel (T426): a live-list on-demand video gives the centre press
/// and the swipes to the bar and its seeking, so the tab is the way to the channels that is always in reach.
struct TVLiveChannelsPanel: View {
    @Environment(Store.self) private var store
    /// R44: a window around the playing channel, as in the rail — thousands of
    /// rows made the panel unresponsive too.
    private var renderedChannels: [Channel] {
        let list = store.liveList
        guard list.count > 160 else { return list }
        let centre = store.playing.flatMap { playing in list.firstIndex { $0.id == playing.id } } ?? 0
        let start = min(max(0, centre - 80), list.count - 160)
        return Array(list[start..<(start + 160)])
    }
    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Button { store.pickLiveGroup(nil) } label: { RailLabel(text: L10n.text("All"), width: 200) }
                        .font(.callout).buttonStyle(RailRowStyle(selected: store.liveGroup == nil))
                        .accessibilityIdentifier("live.panel.group")
                    ForEach(store.liveGroups, id: \.self) { name in
                        Button { store.pickLiveGroup(name) } label: { RailLabel(text: name.isEmpty ? L10n.text("Ungrouped") : name, width: 200) }
                            .font(.callout).buttonStyle(RailRowStyle(selected: store.liveGroup == name))
                            .accessibilityIdentifier("live.panel.group")
                    }
                }
            }.frame(width: 240).tvFocusSection()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(renderedChannels) { channel in
                        Button { store.playing = channel } label: {
                            RailLabel(text: channel.name, width: 400, playing: channel.id == store.playing?.id)
                        }
                        .font(.callout).buttonStyle(RailRowStyle(selected: channel.id == store.playing?.id))
                        .accessibilityIdentifier("live.panel.channel")
                    }
                }
            }.frame(width: 440).tvFocusSection()
        }
        .frame(width: 728, height: 560)
        .padding(24)
    }
}

/// A row of the channel and category lists (T405): flat, no rounded corners, a thin line under it; focus turns it into a
/// plain light block with dark text. The same look as the music lists.
private struct RailRowStyle: ButtonStyle {
    /// The currently selected list/group (or playing channel): its
    /// background is lightened so it can be told apart at a glance,
    /// distinct from the focus highlight (R82) — focus is the plain
    /// light block with dark text, selection a mid-grey wash with
    /// light semibold text.
    var selected = false
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration, selected: selected) }
    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .fontWeight(selected && !focused ? .semibold : .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 14).padding(.horizontal, 12)
                .foregroundStyle(focused ? Color.black : Color.white.opacity(0.92))
                .background(focused ? Color.white.opacity(0.95)
                            : selected ? Color.white.opacity(0.24) : Color.clear)
                .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.12)).frame(height: 1) }
        }
    }
}

/// A name in the lists: it shows `width` points from its start, and only while focused and longer than that it scrolls to
/// its end and back. The position is worked out from the time since focus, never left to a repeating animation: one
/// that was cancelled by moving focus away kept the name where it stopped (T423).
private struct RailLabel: View {
    let text: String
    let width: CGFloat
    var playing = false
    @Environment(\.isFocused) private var focused
    @State private var full: CGFloat = 0
    @State private var since: Date?
    private var window: CGFloat { width - (playing ? 36 : 0) }
    private var overflow: CGFloat { max(0, full - window) }
    var body: some View {
        HStack(spacing: 8) {
            TimelineView(.animation(paused: !(focused && overflow > 0))) { context in
                Text(text).lineLimit(1).fixedSize()
                    .background(GeometryReader { box in Color.clear.onAppear { full = box.size.width }.onChange(of: box.size.width) { _, new in full = new } })
                    .offset(x: focused && overflow > 0 ? -overflow * Self.progress(since.map { context.date.timeIntervalSince($0) } ?? 0, overflow: overflow) : 0)
                    .frame(width: window, alignment: .leading).clipped()
            }
            if playing { Image(systemName: "play.fill") }
        }
        .frame(width: width, alignment: .leading)
        .onChange(of: focused, initial: true) { _, now in since = now ? Date() : nil }
    }
    /// 0 to 1 and back: a pause at each end, 45 points a second between them.
    private static func progress(_ seconds: Double, overflow: CGFloat) -> CGFloat {
        let pause = 0.8, travel = Double(overflow) / 45
        let period = 2 * (pause + travel)
        let u = seconds.truncatingRemainder(dividingBy: period)
        if u < pause { return 0 }
        if u < pause + travel { return CGFloat((u - pause) / travel) }
        if u < 2 * pause + travel { return 1 }
        return CGFloat(1 - (u - 2 * pause - travel) / travel)
    }
}

/// While a live channel plays: a list floating over the left third of the picture, the channels with the categories
/// beside them. Opened by a swipe right (or the centre click) while the channel list is known. Up, Down, Left and Right
/// move inside the lists (they never change channel here); Select on a channel plays it; Menu closes the lists, and so
/// do ten seconds without a press.
struct LiveRail: View {
    @Environment(Store.self) private var store
    let close: () -> Void
    /// Left with the focus already on the channels, the rail's left edge: playback leaves for the sections sidebar (T404).
    let exit: () -> Void
    @FocusState private var focus: String?
    @State private var channelProxy: ScrollViewProxy?
    @State private var groupProxy: ScrollViewProxy?
    @State private var pendingGroupFocus: String?
    /// A channel id a focusChannel call is still trying to land: the nil-focus recovery must not pre-empt it.
    @State private var pendingChannelFocus: String?
    @State private var lastTouch = Date()
    @State private var lastFocus: String?
    @State private var deleting: LiveDelete?
    /// The channel the viewer just chose: while no remote press follows, the focus stays on its name. The channel's
    /// picture loading (the list redrawn, the player swapping its item) moved the focus off it on its own.
    @State private var pinned: String?
    /// When the channel was chosen: the focus is only held on it for a short while after that, long enough for the picture's
    /// redraw to be over. A light swipe reaches the focus engine before onMoveCommand runs, so `lastPress` alone took it
    /// for the engine's own move and put the focus back on the chosen channel (a swipe between the two lists failed).
    @State private var pinnedAt = Date.distantPast
    @State private var lastPress = Date.distantPast
    /// When the focus last moved: Left leaves for the sections only when it was already on the channels a moment before.
    @State private var focusMovedAt = Date.distantPast
    /// Seconds without a press after which the lists close.
    static let idleSeconds = 10.0
    /// R44: only a window of the channels is rendered. A source with thousands of
    /// entries made the whole rail unresponsive — Left/Right could not leave the
    /// channel column (few-entry sources were fine). The window follows the focus.
    @State private var windowStart = 0
    private static let windowSize = 160
    private var renderedChannels: [Channel] {
        let list = store.liveList
        guard list.count > Self.windowSize else { return list }
        let start = min(max(0, windowStart), list.count - Self.windowSize)
        return Array(list[start..<(start + Self.windowSize)])
    }
    /// Centres the rendered window on a channel index, clamped to the list.
    private func centreWindow(on index: Int) {
        let count = store.liveList.count
        guard count > Self.windowSize else { windowStart = 0; return }
        windowStart = min(max(0, index - Self.windowSize / 2), count - Self.windowSize)
    }
    private func ensureWindowContains(_ channelID: String) {
        guard let index = store.liveList.firstIndex(where: { $0.id == channelID }) else { return }
        if index < windowStart || index >= windowStart + Self.windowSize { centreWindow(on: index) }
    }
    /// R50: the group column gets the same window as the channels. With hundreds of
    /// groups the row Right aims at was not rendered, the focus assignment was
    /// rejected and focus stayed on the channel — Right could not cross over.
    @State private var groupWindowStart = 0
    private var renderedGroups: [String] {
        let list = groups
        guard list.count > Self.windowSize else { return list }
        let start = min(max(0, groupWindowStart), list.count - Self.windowSize)
        return Array(list[start..<(start + Self.windowSize)])
    }
    private func centreGroupWindow(on index: Int) {
        let count = groups.count
        guard count > Self.windowSize else { groupWindowStart = 0; return }
        groupWindowStart = min(max(0, index - Self.windowSize / 2), count - Self.windowSize)
    }
    private func ensureGroupWindowContains(_ name: String) {
        guard let index = groups.firstIndex(of: name) else { return }
        if index < groupWindowStart || index >= groupWindowStart + Self.windowSize { centreGroupWindow(on: index) }
    }

    private var groups: [String] { store.liveGroups }
    private func touch() { lastTouch = Date() }
    /// The channel the focus goes to after a group is picked or Left is pressed: the playing one when the shown list has it,
    /// otherwise the list's first (a group the playing channel is not in).
    private var channelTarget: String? {
        if let id = store.playing?.id, store.liveIDs.contains(id), store.liveList.contains(where: { $0.id == id }) { return "c:" + id }
        return store.liveList.first.map { "c:" + $0.id }
    }
    /// A focus name that still names a row of the shown lists.
    private func focusExists(_ name: String) -> Bool {
        if name == "g:" { return true }
        if name.hasPrefix("g:") { return groups.contains(String(name.dropFirst(2))) }
        if name.hasPrefix("c:") { return store.liveList.contains { "c:" + $0.id == name } }
        return false
    }
    /// Picks a group, then puts the focus on a channel name of its list (the playing channel when it is in that group).
    private func pick(_ name: String?) {
        touch()
        pinned = nil
        store.pickLiveGroup(name)
        if let target = channelTarget { ensureWindowContains(String(target.dropFirst(2))) }
        DispatchQueue.main.async { if let target = channelTarget { focusChannel(target) } }
    }
    /// Focuses a channel row by id. A lazy list does not render an off-screen row, and focusing an unrendered row
    /// fails silently — focus then stays on the old row (not nil), so a retry that only runs while focus is nil
    /// abandons the crossing and Left/Right can never leave the column (the user's report). Scroll the row on
    /// screen and keep assigning until it lands, bounded; a crossing the other way cancels this one.
    private func focusChannel(_ target: String) {
        touch()
        ensureWindowContains(String(target.dropFirst(2)))
        pendingGroupFocus = nil
        pendingChannelFocus = target
        focus = target
        Task { @MainActor in
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(150))
                guard pendingChannelFocus == target else { return }
                if focus == target { pendingChannelFocus = nil; return }
                channelProxy?.scrollTo(String(target.dropFirst(2)), anchor: .center)
                try? await Task.sleep(for: .milliseconds(150))
                guard pendingChannelFocus == target else { return }
                focus = target
            }
            try? await Task.sleep(for: .milliseconds(150))
            if pendingChannelFocus == target { pendingChannelFocus = nil }
        }
    }

    /// Focuses a category row by name, same crossing as `focusChannel`: window the
    /// group column on the target first so its row is rendered, scroll it on screen
    /// without animation (an animated scroll raced the assignment), then keep
    /// assigning until it lands instead of giving up while focus sits on a channel.
    private func focusGroup(_ target: String) {
        touch()
        pinned = nil
        if target != "g:" { ensureGroupWindowContains(String(target.dropFirst(2))) }
        pendingChannelFocus = nil
        pendingGroupFocus = target
        groupProxy?.scrollTo(target, anchor: .center)
        focus = target
        Task { @MainActor in
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(150))
                guard pendingGroupFocus == target else { return }
                if focus == target { pendingGroupFocus = nil; return }
                if target != "g:" { ensureGroupWindowContains(String(target.dropFirst(2))) }
                groupProxy?.scrollTo(target, anchor: .center)
                try? await Task.sleep(for: .milliseconds(150))
                guard pendingGroupFocus == target else { return }
                focus = target
            }
            try? await Task.sleep(for: .milliseconds(150))
            if pendingGroupFocus == target { pendingGroupFocus = nil }
        }
    }

    var body: some View {
        GeometryReader { screen in
            let panel = screen.size.width / 3
            let inner = panel - 48
            let groupColumn = (inner * 0.36).rounded(), channelColumn = inner - groupColumn - 25
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(store.playing?.name ?? "").font(.callout).lineLimit(1).accessibilityIdentifier("live.rail.now")
                    HStack(alignment: .top, spacing: 12) {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(renderedChannels) { channel in
                                        Button { touch(); pinned = "c:" + channel.id; pinnedAt = Date(); store.playing = channel } label: {
                                            RailLabel(text: channel.name, width: channelColumn - 68, playing: channel.id == store.playing?.id)
                                        }
                                        .font(.callout).buttonStyle(RailRowStyle(selected: channel.id == store.playing?.id))
                                        .accessibilityIdentifier("live.rail.channel")
                                        .contextMenu {
                                            Button(role: .destructive) { touch(); deleting = .channel(channel) } label: { Label(L10n.text("Delete Channel"), systemImage: "trash") }
                                        }
                                        .focused($focus, equals: "c:" + channel.id).id(channel.id)
                                    }
                                }
                            }
                            .onAppear { channelProxy = proxy; if let id = store.playing?.id { proxy.scrollTo(id, anchor: .center) } }
                        }.contentMargins(.horizontal, 12, for: .scrollContent).scrollClipDisabled()
                        .frame(width: channelColumn).frame(maxHeight: .infinity, alignment: .top).tvFocusSection()
                        Rectangle().fill(Color.white.opacity(0.18)).frame(width: 1).frame(maxHeight: .infinity)
                        ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                Button { pick(nil) } label: { RailLabel(text: L10n.text("All"), width: groupColumn - 68) }
                                    .font(.callout).buttonStyle(RailRowStyle(selected: store.liveGroup == nil))
                                    .accessibilityIdentifier("live.rail.group").focused($focus, equals: "g:").id("g:")
                                ForEach(renderedGroups, id: \.self) { name in
                                    Button { pick(name) } label: { RailLabel(text: name.isEmpty ? L10n.text("Ungrouped") : name, width: groupColumn - 68) }
                                        .font(.callout).buttonStyle(RailRowStyle(selected: store.liveGroup == name))
                                        .accessibilityIdentifier("live.rail.group").focused($focus, equals: "g:" + name).id("g:" + name)
                                        .contextMenu {
                                            Button(role: .destructive) { touch(); deleting = .group(name) } label: { Label(L10n.text("Delete Group"), systemImage: "trash") }
                                        }
                                }
                            }
                        }.contentMargins(.horizontal, 12, for: .scrollContent).scrollClipDisabled()
                        .onAppear { groupProxy = proxy }
                        }
                        .frame(width: groupColumn).frame(maxHeight: .infinity, alignment: .top).tvFocusSection()
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 40)
                .frame(width: panel, height: screen.size.height, alignment: .topLeading)
                .background(Color.black.opacity(0.7))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("live.rail.panel")
                Spacer(minLength: 0)
            }
        }
        .ignoresSafeArea()
        .liveDeleteConfirmation($deleting, count: { name in store.liveAll.filter { $0.group == name }.count }) { item in
            touch()
            switch item {
            case .channel(let channel): store.hideLiveChannel(channel)
            case .group(let name): store.hideLiveGroup(name)
            }
        }
        .onAppear {
            touch()
            // Reopening always lands on the channel playing and its group (T427): a group picked last time without a
            // channel chosen used to stay, and the focused name was in a list that was not shown, so nothing was lit.
            if let id = store.playing?.id, let current = store.liveAll.first(where: { $0.id == id }) {
                if store.liveGroup != current.group { store.liveGroup = current.group }
                ensureWindowContains(id)
                // R50: the group Right aims at must already be rendered when pressed.
                if let index = groups.firstIndex(of: current.group) { centreGroupWindow(on: index) }
                focusChannel("c:" + id)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if deleting == nil, Date().timeIntervalSince(lastTouch) >= Self.idleSeconds { close(); break }
                // A redraw (a channel change, a refresh) can leave nothing focused, and the remote then does nothing
                // (T427): put the focus back on a name, the one it was on when its row is still shown.
                if focus == nil, pendingChannelFocus == nil, pendingGroupFocus == nil, deleting == nil {
                    if let last = lastFocus, focusExists(last) { focus = last }
                    else if let target = channelTarget { focusChannel(target) }
                }
            }
        }
        .onExitCommand(perform: close)
        .onChange(of: focus) { _, new in
            touch()
            focusMovedAt = Date()
            // The rendered window follows the focus before it reaches an edge, so
            // Up/Down keeps moving through a list of thousands (R44).
            if let new, new.hasPrefix("c:"),
               let index = store.liveList.firstIndex(where: { "c:" + $0.id == new }),
               index < windowStart + 24 || index >= windowStart + Self.windowSize - 24 {
                centreWindow(on: index)
            }
            if let new, new.hasPrefix("g:"), new != "g:",
               let index = groups.firstIndex(of: String(new.dropFirst(2))),
               index < groupWindowStart + 24 || index >= groupWindowStart + Self.windowSize - 24 {
                centreGroupWindow(on: index)
            }
            if let new, let pinned, new != pinned, new.hasPrefix("c:"), Date().timeIntervalSince(pinnedAt) < 1.5,
               Date().timeIntervalSince(lastPress) > 0.6 {
                // Nothing was pressed and the channel was just chosen: the focus engine moved it. Put it back at once, with no
                // animation (a deferred, animated move back showed as the focus flashing).
                var instant = Transaction(animation: nil)
                instant.disablesAnimations = true
                withTransaction(instant) { focus = pinned }
                return
            }
            if let new { lastFocus = new } else {
                // Focus read nothing (a list that was replaced under it): put it back on a name, so Menu stays with the lists.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(200))
                    guard focus == nil, pendingChannelFocus == nil, pendingGroupFocus == nil else { return }
                    if let last = lastFocus, last.hasPrefix("g:") { focusGroup(last) } else if let target = channelTarget { focusChannel(target) }
                }
            }
            #if DEBUG
            qaPlayerPost("rail focus=\(new ?? "nil")")
            #endif
        }
        // Right goes to the category list and Left back to the channels, by name: the focus engine alone left focus on nothing here.
        .onMoveCommand { direction in
            touch()
            lastPress = Date()
            if pinned != nil { pinned = nil }
            #if DEBUG
            qaPlayerPost("rail move \(direction) focus=\(focus ?? "nil")")
            #endif
            switch direction {
            // Right drops focus off the buttons (focus reads nil): set it by name whatever it was.
            // R28: right again while on the category column steps to the next group (All included,
            // wrapping) and stays on the category column, so repeated right swipes cycle the groups;
            // left still returns to the channels, and left again still leaves for the sections.
            case .right:
                if focus?.hasPrefix("g:") == true {
                    // R54: a panel/portal source cycles its groups only —
                    // the All stop would read the whole account on a swipe.
                    let next: String? = store.liveIPTV == nil
                        ? Store.steppedLiveGroup(current: store.liveGroup, groups: groups, delta: 1)
                        : groups.firstIndex(of: store.liveGroup ?? "").map { groups[($0 + 1) % groups.count] } ?? groups.first
                    pinned = nil
                    store.pickLiveGroup(next)
                    focusGroup("g:" + (next ?? ""))
                } else {
                    focusGroup("g:" + (store.liveGroup ?? ""))
                }
            case .left:
                // On a category (or nowhere): back to the channels. Only a press with the focus already settled on a
                // channel for over a second leaves for the sections (a swipe that just crossed over must not).
                if focus?.hasPrefix("c:") == true {
                    if Date().timeIntervalSince(focusMovedAt) > 1.0 { exit() }
                } else if let target = channelTarget { focusChannel(target) }
            default: break
            }
        }
    }
}
#endif

extension View {
    @ViewBuilder func livePill() -> some View {
        #if os(tvOS)
        glassPill()
        #else
        buttonStyle(.bordered)
        #endif
    }
}

#if os(tvOS)
extension View {
    /// A row pinned at the top, level with the tab's own title at the left (the title is the system's, so its width is estimated
    /// from the text) and never over it; it does not move the page's content.
    func tvTopRow<Bar: View>(title: String, @ViewBuilder _ bar: () -> Bar) -> some View {
        modifier(TVTopRowBar(title: title, row: bar()))
    }
}

/// The row of `tvTopRow`. Like the magnifier's row it belongs to the page's first row: scrolled down, it fades out and
/// cannot take focus, instead of staying against the screen's top edge (T422).
struct TVTopRowBar<Row: View>: ViewModifier {
    let title: String
    let row: Row
    @State private var scrolled = false
    func body(content: Content) -> some View {
        let clearance = max(230, CGFloat(title.count) * 28 + 150)
        content
            .modifier(TVTopRowScroll(scrolled: $scrolled))
            .modifier(TVTopRowSlot(row: HStack(spacing: 0) {
                Color.clear.frame(width: clearance, height: 1)
                row
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            .padding(.leading, Layout.gutter).padding(.trailing, Layout.gutter), hidden: scrolled))
    }
}
#endif

extension IPTVSource: Identifiable {
    public var id: String { address.absoluteString }
}

/// Adding a live list, the only place Xtream/Stalker live (R53, as XiTV):
/// a playlist address (an Xtream get.php m3u_plus link reads as the account),
/// an Xtream server with username/password, or a Stalker portal with its MAC.
/// Live/movies/series loading and the list editor are checkboxes; an
/// encrypted list is pulled with the list password, 0000 by default.
struct AddLivePlaylistSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// R68: nil adds a source; a target edits that source in this same form,
    /// prefilled with its current parameters. Cancel changes nothing; Save
    /// persists and the source loads by the new parameters from then on.
    var editing: LiveSourceEditTarget? = nil
    var onAdded: (LiveListEditTarget?) -> Void = { _ in }
    var onSaved: () -> Void = {}
    @State private var kind: Int   // 0 address, 1 Xtream, 2 Stalker, 3 live spider (edit only)
    @State private var address: String
    @State private var server: String
    @State private var username: String
    @State private var password: String
    @State private var mac: String
    @State private var name: String
    @State private var ext: String
    @State private var live: Bool
    @State private var movies: Bool
    @State private var series: Bool
    @State private var editList: Bool
    @State private var listPassword: String
    @State private var busy = false
    @State private var saveError: String?

    init(editing: LiveSourceEditTarget? = nil,
         onAdded: @escaping (LiveListEditTarget?) -> Void = { _ in },
         onSaved: @escaping () -> Void = {}) {
        self.editing = editing; self.onAdded = onAdded; self.onSaved = onSaved
        var kind = 0, address = "", server = "", username = "", password = "", mac = "", name = "", ext = ""
        var options = IPTVSource.Options()
        let editedSource: LiveSource? = switch editing {
        case .own(_, let source), .playlist(_, let source): source
        case .spider, nil: nil
        }
        if case .own(let entry, _) = editing { name = entry.name }
        if let source = editedSource {
            if editing?.isOwn != true { name = source.name }
            if let iptv = IPTVSource.parse(source.url) {
                options = iptv.options
                switch iptv {
                case .xtream(let host, let user, let pass, _):
                    kind = 1; server = host.absoluteString; username = user; password = pass
                case .stalker(let portal, let addressMAC, _):
                    kind = 2; server = portal.absoluteString; mac = addressMAC
                }
            } else {
                address = source.url.absoluteString
            }
        }
        if case .spider(_, let site) = editing {
            kind = 3; name = site.name; address = site.api
            ext = site.raw["ext"]?.string ?? ""
        }
        _kind = State(initialValue: kind); _address = State(initialValue: address)
        _server = State(initialValue: server); _username = State(initialValue: username)
        _password = State(initialValue: password); _mac = State(initialValue: mac)
        _name = State(initialValue: name); _ext = State(initialValue: ext)
        _live = State(initialValue: options.live); _movies = State(initialValue: options.movies)
        _series = State(initialValue: options.series); _editList = State(initialValue: options.editList)
        _listPassword = State(initialValue: options.listPassword)
    }

    private var options: IPTVSource.Options {
        var options = IPTVSource.Options()
        options.live = live; options.movies = movies; options.series = series
        options.editList = editList
        options.listPassword = listPassword.trimmingCharacters(in: .whitespaces).isEmpty
            ? "0000" : listPassword.trimmingCharacters(in: .whitespaces)
        return options
    }
    /// The Xtream/Stalker source the form describes, when it describes one.
    private var iptv: IPTVSource? {
        switch kind {
        case 1:
            return IPTVSource.xtream(server: server, username: username, password: password)?
                .with(options: options)
        case 2:
            return IPTVSource.stalker(portal: server, mac: mac)?.with(options: options)
        default:
            // A get.php / player_api.php / portal?mac= address is the account.
            let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = URL(string: typed) ?? (try? WebAddress.resolve(typed: typed))
            return url.flatMap(IPTVSource.parse)?.with(options: options)
        }
    }
    private var canAdd: Bool {
        guard !busy, !store.importing else { return false }
        if kind == 0 || kind == 3 { return !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return iptv != nil
    }

    var body: some View {
        NavigationStack {
            Group {
                #if os(tvOS)
                tvContent
                #else
                formContent
                #endif
            }
            .navigationTitle(L10n.text(editing == nil ? "Add Live Playlist" : "Edit Source"))
            #if !os(tvOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy || store.importing { ProgressView() }
                    else if editing == nil { Button(L10n.text("Add"), action: add).fontWeight(.semibold).disabled(!canAdd) }
                    else { Button(L10n.text("Save"), action: save).fontWeight(.semibold).disabled(!canAdd) }
                }
            }
        }
        // R75: a bigger popup with margin around it, as the list editor
        // got in R74. The old tvOS sheet was a small Form whose section
        // border and row pills ran into each other at both ends (two
        // rounded frames, edge to edge) and squeezed the title between
        // Cancel and Add until it truncated.
        #if os(tvOS)
        .frame(width: 1320, height: 880)
        #elseif os(macOS)
        .frame(minWidth: 760, minHeight: 680)
        #else
        .presentationDetents([.large])
        #endif
    }

    #if os(tvOS)
    /// The TV form (R75): its own rows instead of a Form's, whose section
    /// border plus row pill made two rounded frames interfering at the
    /// edges. Every row is inset from the popup's edges by the list's
    /// own padding, so a focused control's pill never meets a border.
    private var tvContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if kind != 3 {
                    tvRow {
                        Picker(L10n.text("Type"), selection: $kind) {
                            Text(L10n.text("Playlist Address")).tag(0)
                            Text("Xtream").tag(1)
                            Text("Stalker").tag(2)
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                }
                if kind == 3 {
                    tvRow { TextField("https://…", text: $address).autocorrectionDisabled() }
                    tvRow { TextField("ext", text: $ext).autocorrectionDisabled() }
                } else if kind == 0 {
                    tvRow { TextField("https://…", text: $address).autocorrectionDisabled() }
                } else if kind == 1 {
                    tvRow { TextField(L10n.text("Server (host:port)"), text: $server).autocorrectionDisabled() }
                    tvRow { TextField(L10n.text("Username"), text: $username).autocorrectionDisabled() }
                    tvRow { SecureField(L10n.text("Password"), text: $password) }
                } else {
                    tvRow { TextField(L10n.text("Portal (host:port/c)"), text: $server).autocorrectionDisabled() }
                    tvRow { TextField("MAC (00:1A:79:…)", text: $mac).autocorrectionDisabled() }
                }
                tvRow { TextField(L10n.text("Name (optional)"), text: $name) }
                if let error = saveError ?? store.importError {
                    Text(error).foregroundStyle(Brand.amber).padding(.horizontal, 28)
                } else {
                    Text(L10n.text("An M3U or TXT playlist, a TVBox subscription with live playlists, or an Xtream get.php link."))
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 28)
                }
                if kind != 3 {
                    tvRow { Toggle(isOn: $live) { Text(L10n.text("Live TV")) } }
                    tvRow { Toggle(isOn: $movies) { Text(L10n.text("Movies")) } }
                    tvRow { Toggle(isOn: $series) { Text(L10n.text("Series")) } }
                    tvRow { Toggle(isOn: $editList) { Text(L10n.text("Edit List After Loading")) } }
                    tvRow {
                        HStack {
                            Text(L10n.text("List Password"))
                            Spacer()
                            TextField("0000", text: $listPassword)
                                .multilineTextAlignment(.trailing)
                                .autocorrectionDisabled()
                                .frame(width: 220)
                        }
                    }
                    Text(L10n.text("Unchecked kinds are not loaded. A password-protected list is pulled with the list password."))
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 28)
                }
            }
            .padding(.horizontal, 40).padding(.vertical, 24)
        }
    }

    private func tvRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 13).padding(.horizontal, 24)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            // One focus layer only: the system's own focus frame over
            // the row's background read as a double frame (R79).
            .focusEffectDisabled()
    }
    #endif

    private var formContent: some View {
            Form {
                Section {
                    if kind != 3 {
                        Picker(L10n.text("Type"), selection: $kind) {
                            Text(L10n.text("Playlist Address")).tag(0)
                            Text("Xtream").tag(1)
                            Text("Stalker").tag(2)
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                    if kind == 3 {
                        TextField("https://…", text: $address)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            #endif
                        TextField("ext", text: $ext)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    } else if kind == 0 {
                        TextField("https://…", text: $address)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            #endif
                    } else if kind == 1 {
                        TextField(L10n.text("Server (host:port)"), text: $server)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            #endif
                        TextField(L10n.text("Username"), text: $username)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        SecureField(L10n.text("Password"), text: $password)
                    } else {
                        TextField(L10n.text("Portal (host:port/c)"), text: $server)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            #endif
                        TextField("MAC (00:1A:79:…)", text: $mac)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .textInputAutocapitalization(.characters)
                            #endif
                    }
                    TextField(L10n.text("Name (optional)"), text: $name)
                } footer: {
                    if let error = saveError ?? store.importError { Text(error).foregroundStyle(Brand.amber) }
                    else {
                        Text(L10n.text("An M3U or TXT playlist, a TVBox subscription with live playlists, or an Xtream get.php link."))
                    }
                }
                if kind != 3 { Section {
                    Toggle(L10n.text("Live TV"), isOn: $live)
                    Toggle(L10n.text("Movies"), isOn: $movies)
                    Toggle(L10n.text("Series"), isOn: $series)
                    Toggle(L10n.text("Edit List After Loading"), isOn: $editList)
                    HStack {
                        Text(L10n.text("List Password"))
                        Spacer()
                        TextField("0000", text: $listPassword)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            #if !os(tvOS)
                            .keyboardType(.numberPad)
                            #endif
                    }
                } footer: {
                    Text(L10n.text("Unchecked kinds are not loaded. A password-protected list is pulled with the list password."))
                } }
            }
    }

    private func add() {
        guard canAdd else { return }
        busy = true
        let source = iptv
        let typed = source?.address.absoluteString
            ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await store.importSubscription(address: typed, name: name)
            busy = false
            if store.importError == nil {
                // R65: the editor pops for any live source just added when
                // "Edit List After Loading" is on — a panel/portal account, or
                // the playlist the address imported as (M3U/TXT included, its
                // groups edited exactly as a Stalker source's genres are).
                let target: LiveListEditTarget?
                if let source {
                    target = editList ? .iptv(source) : nil
                } else if editList {
                    let resolved = try? WebAddress.resolve(typed: typed)
                    let lives = resolved.flatMap { store.documents[$0.absoluteString]?.lives } ?? []
                    target = (lives.first { $0.url == resolved } ?? lives.first)
                        .map { LiveListEditTarget(source: $0) }
                } else { target = nil }
                dismiss()
                onAdded(target)
            }
        }
    }
    /// R68: save the edited parameters. An own source rewrites its
    /// subscription (the new address must load, as a changed subscription
    /// address always had to; nothing changes when it does not). A
    /// configuration playlist/spider saves this device's override. Either
    /// way the edit-list hidden groups follow the source to its new
    /// identity, so a group switched off stays off after the edit.
    private func save() {
        guard canAdd, let editing else { return }
        busy = true; saveError = nil
        let typedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            switch editing {
            case .own(let entry, let source):
                let typed = iptv?.address.absoluteString
                    ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
                if typed != entry.address {
                    if let failure = await store.changeSubscriptionAddress(entry, to: typed) {
                        saveError = failure; return
                    }
                    if let moved = store.documents[typed]?.lives.first {
                        preserveEditState(from: source, to: moved)
                    }
                }
                if let current = store.subscriptions.first(where: { $0.address == typed }) {
                    store.renameSubscription(current, to: typedName)
                }
            case .playlist(let original, let shown):
                let typed = iptv?.address.absoluteString
                    ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: typed) ?? (try? WebAddress.resolve(typed: typed)) else {
                    saveError = TVError.invalidURL.errorDescription; return
                }
                var edit = LiveSourceOverrideStore.load(defaults: store.playbackDefaults)[original.id]
                    ?? LiveSourceOverride()
                edit.name = typedName.isEmpty ? nil : typedName
                edit.address = url.absoluteString
                LiveSourceOverrideStore.set(edit, for: original.id, defaults: store.playbackDefaults)
                preserveEditState(from: shown, to: LiveSource(name: edit.name ?? original.name, url: url,
                                                              headers: original.headers, guide: original.guide))
            case .spider(let original, let shown):
                let origin = store.subscription?.origin
                var edit = LiveSourceOverrideStore.load(defaults: store.playbackDefaults)[
                    LiveSiteClassification.identity(original, origin: origin)] ?? LiveSourceOverride()
                edit.name = typedName.isEmpty ? nil : typedName
                edit.api = address.trimmingCharacters(in: .whitespacesAndNewlines)
                edit.ext = ext
                LiveSourceOverrideStore.set(edit, for: LiveSiteClassification.identity(original, origin: origin),
                                            defaults: store.playbackDefaults)
                let moved = shown.with(name: edit.name, api: edit.api, ext: edit.ext)
                let oldGroups = LiveGroupEditStore.hiddenGroups(
                    for: LiveSiteClassification.identity(shown, origin: origin), defaults: store.playbackDefaults)
                if !oldGroups.isEmpty {
                    LiveGroupEditStore.setHiddenGroups(
                        oldGroups, for: LiveSiteClassification.identity(moved, origin: origin),
                        defaults: store.playbackDefaults)
                }
            }
            onSaved()
            dismiss()
        }
    }

    /// The edit-list state (hidden groups, panel/portal hidden lists) and the
    /// tile's hidden/order place follow a source whose identity the edit
    /// changed, so nothing the viewer switched off comes back.
    private func preserveEditState(from old: LiveSource, to new: LiveSource) {
        guard old.id != new.id else { return }
        let groups = LiveGroupEditStore.hiddenGroups(for: old.id, defaults: store.playbackDefaults)
        if !groups.isEmpty {
            LiveGroupEditStore.setHiddenGroups(groups, for: new.id, defaults: store.playbackDefaults)
        }
        let lists = IPTVEditStore.hidden(for: old.url.absoluteString)
        if !lists.isEmpty { IPTVEditStore.setHidden(lists, for: new.url.absoluteString) }
        for key in ["liveHiddenPlaylists", "livePlaylistOrder"] {
            if var ids = UserDefaults.standard.stringArray(forKey: key), let at = ids.firstIndex(of: old.id) {
                ids[at] = new.id
                UserDefaults.standard.set(ids, forKey: key)
            }
        }
    }
}

/// R64: what the list editor is editing — any live source, not only an
/// Xtream/Stalker panel/portal. An ordinary playlist (M3U/TXT, a TVBox
/// configuration's `lives`, an inline list) and a live-classified spider
/// (py/cat/TG) edit their channel groups exactly as a Stalker source edits
/// its genres.
enum LiveListEditTarget: Identifiable {
    case iptv(IPTVSource)
    case playlist(LiveSource)
    case spider(Site)
    init(source: LiveSource) {
        if let iptv = IPTVSource.parse(source.url) { self = .iptv(iptv) } else { self = .playlist(source) }
    }
    var id: String {
        switch self {
        case .iptv(let source): return "iptv:" + source.address.absoluteString
        case .playlist(let source): return "playlist:" + source.id
        case .spider(let site): return "spider:" + site.key
        }
    }
}

/// The list editor that pops after an Xtream/Stalker source loads and from
/// every live source's long-press menu (R64): every live group (and, for a
/// panel/portal, movie/series category) with a switch, hide/show all.
/// A switched-off group is never shown in the opened source — not on
/// refresh, re-entry or restart — until it is switched back on here.
struct EditLiveListSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let target: LiveListEditTarget
    @State private var rows: [IPTVSource.ListRow] = []
    @State private var hidden: Set<String> = []
    /// The eye switch: whether lists already hidden are shown in this editor,
    /// so a hidden group can be found and switched back on. It only changes
    /// what this editor lists: it is never saved and never reaches the opened
    /// source, whose list shows the switched-on groups only, however this
    /// switch stands when the editor is left.
    @State private var showsHidden = true
    @State private var loading = true
    @State private var error: String?
    /// R74: which kind of list is being edited. A panel/portal's live
    /// groups, movie categories and series categories used to run on in one
    /// long list; the filter row above the list picks one kind at a time.
    @State private var kind: Kind = .live
    #if os(tvOS)
    /// Where focus sits in the editor, so Back from a list row returns
    /// to the current kind chip （直播/电影/剧集） instead of leaving.
    @FocusState private var editFocus: String?
    #endif

    enum Kind: String, CaseIterable {
        case live, movie, series
        var title: String {
            switch self {
            case .live: L10n.text("Live TV")
            case .movie: L10n.text("Movies")
            case .series: L10n.text("Series")
            }
        }
        func matches(_ id: String) -> Bool {
            switch self {
            case .live: id.hasPrefix("live:")
            case .movie: id.hasPrefix("m:")
            case .series: id.hasPrefix("s:")
            }
        }
    }

    /// The kinds this source actually offers, in filter-row order.
    private var kinds: [Kind] {
        Kind.allCases.filter { kind in rows.contains { kind.matches($0.id) } }
    }
    private var filteredRows: [IPTVSource.ListRow] {
        rows.filter { kind.matches($0.id) }
    }
    private var shownRows: [IPTVSource.ListRow] {
        showsHidden ? filteredRows : filteredRows.filter { !hidden.contains($0.id) }
    }

    /// Every change is saved at once, so leaving with Menu (not only Done)
    /// keeps it — and the next channel load already honours it.
    private func setHidden(_ next: Set<String>) {
        hidden = next
        switch target {
        case .iptv(let source):
            IPTVEditStore.setHidden(next, for: source.address.absoluteString)
        case .playlist(let source):
            LiveGroupEditStore.setHiddenGroups(Self.groups(from: next), for: source.id,
                                               defaults: store.playbackDefaults)
        case .spider(let site):
            LiveGroupEditStore.setHiddenGroups(Self.groups(from: next), for: spiderID(site),
                                               defaults: store.playbackDefaults)
        }
    }

    private func spiderID(_ site: Site) -> String {
        LiveSiteClassification.identity(site, origin: store.subscription?.origin)
    }

    /// The group names behind the editor's `live:` row ids.
    private static func groups(from ids: Set<String>) -> Set<String> {
        Set(ids.compactMap { $0.hasPrefix("live:") ? String($0.dropFirst(5)) : nil })
    }

    /// One editor row per channel group, in the source's own order. A source
    /// with no groups at all gets the single Ungrouped row, so the editor is
    /// never blank and Hide All still means an empty list when opened.
    nonisolated private static func groupRows(_ channels: [Channel]) -> [IPTVSource.ListRow] {
        var seen = Set<String>()
        return channels.map(\.group).filter { seen.insert($0).inserted }.map { group in
            IPTVSource.ListRow(id: "live:" + group,
                               title: group.isEmpty ? L10n.text("Ungrouped") : group)
        }
    }

    /// The 直播 / 电影 / 剧集 filter row above the first list (R74), only
    /// when the source offers more than one kind.
    @ViewBuilder private var filterRow: some View {
        if kinds.count > 1 {
            HStack(spacing: 16) {
                ForEach(kinds, id: \.self) { option in
                    #if os(tvOS)
                    EditListChip(title: option.title, selected: kind == option,
                                 focus: $editFocus, focusID: "kind." + option.rawValue) { kind = option }
                    #else
                    EditListChip(title: option.title, selected: kind == option) { kind = option }
                    #endif
                }
                Spacer()
            }
        }
    }

    /// Hide All / Show All act on the kind being edited (R74), so trimming
    /// the movie categories never switches the live groups off with them.
    private func hideAll() { setHidden(hidden.union(filteredRows.map(\.id))) }
    private func showAll() { setHidden(hidden.subtracting(filteredRows.map(\.id))) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                filterRow
                    .padding(.horizontal, 40).padding(.top, 24)
                if loading {
                    HStack { ProgressView(); Text(L10n.text("Loading channels…")) }
                        .padding(.horizontal, 40)
                    Spacer()
                } else if let error {
                    Text(error).foregroundStyle(Brand.amber).padding(.horizontal, 40)
                    Spacer()
                } else {
                    #if os(tvOS)
                    tvContent
                    #else
                    formContent
                    #endif
                }
            }
            .navigationTitle(L10n.text("Edit List"))
            #if !os(tvOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Done")) { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        // R74: a bigger popup, with margin left around it — the lists are
        // long and the old sheet crowded them against its own edges.
        #if os(tvOS)
        .frame(width: 1320, height: 880)
        #elseif os(macOS)
        .frame(minWidth: 760, minHeight: 680)
        #else
        .presentationDetents([.large])
        #endif
        #if os(tvOS)
        .onExitCommand {
            // Back from a list row lands on the current filter chip
            // （直播/电影/剧集）; Back there leaves the editor.
            let chip = "kind." + kind.rawValue
            if kinds.count > 1, editFocus != chip { editFocus = chip } else { dismiss() }
        }
        #endif
        .task {
            do {
                switch target {
                case .iptv(let source):
                    hidden = IPTVEditStore.hidden(for: source.address.absoluteString)
                    rows = try await source.listRows(http: HTTPClient())
                case .playlist(let source):
                    hidden = Set(LiveGroupEditStore.hiddenGroups(for: source.id, defaults: store.playbackDefaults)
                        .map { "live:" + $0 })
                    // R54's lesson: downloading and parsing tens of thousands of
                    // channels on the main actor froze the page. Only the group
                    // names come back; the channels are never rendered here.
                    rows = try await Task.detached(priority: .userInitiated) {
                        Self.groupRows(try await HTTPClient().liveChannels(source))
                    }.value
                case .spider(let site):
                    hidden = Set(LiveGroupEditStore.hiddenGroups(for: spiderID(site), defaults: store.playbackDefaults)
                        .map { "live:" + $0 })
                    guard let config = store.subscription else { throw TVError.invalidConfiguration }
                    let client = CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL)
                    rows = Self.groupRows(try await client.liveChannels())
                }
                if !kinds.contains(kind) { kind = kinds.first ?? .live }
            } catch { self.error = error.localizedDescription }
            loading = false
        }
    }

    #if os(tvOS)
    /// The TV editor (R74): its own rows instead of a Form's, whose focus
    /// pill ran into the section border at both ends and left the focused
    /// title unreadable. A focused row is a plain light rounded block with
    /// dark semibold text, inset from the popup's edges on every side.
    private var tvContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                EditListChip(title: L10n.text("Hide All"), symbol: "eye.slash", selected: false) { hideAll() }
                EditListChip(title: L10n.text("Show All"), symbol: "eye", selected: false) { showAll() }
                EditListChip(title: L10n.text(showsHidden ? "Hide Hidden Playlists" : "Show Hidden Playlists"),
                             symbol: showsHidden ? "eye" : "eye.slash", selected: false) {
                    showsHidden.toggle()
                }
                Spacer()
            }
            .padding(.horizontal, 40)
            ScrollView {
                LazyVStack(spacing: 10) {
                    if shownRows.isEmpty {
                        Text(L10n.text("No Matching Channels")).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 18)
                    }
                    ForEach(shownRows) { row in
                        Button {
                            var next = hidden
                            if next.contains(row.id) { next.remove(row.id) } else { next.insert(row.id) }
                            setHidden(next)
                        } label: {
                            HStack(spacing: 16) {
                                Text(row.title).font(.body).lineLimit(1)
                                Spacer()
                                Image(systemName: hidden.contains(row.id) ? "circle" : "checkmark.circle.fill")
                                    .font(.body)
                            }
                        }
                        .buttonStyle(EditListRowStyle())
                        .focused($editFocus, equals: row.id)
                        .focusEffectDisabled()
                    }
                }
                .padding(.horizontal, 40).padding(.vertical, 8)
            }
            Text(L10n.text("Hidden lists are not shown, and refresh only reads the shown ones."))
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 40).padding(.bottom, 24)
        }
    }
    #else
    private var formContent: some View {
        Form {
            // R54: the first three controls are each their own row.
            // Hide All and Show All used to share one HStack row,
            // which tvOS merges into a single focus row — neither
            // button could be reached or clicked, so a huge list
            // could never be trimmed and the channels froze.
            Section {
                Button { hideAll() } label: {
                    Label(L10n.text("Hide All"), systemImage: "eye.slash")
                }
                Button { showAll() } label: {
                    Label(L10n.text("Show All"), systemImage: "eye")
                }
                Toggle(isOn: $showsHidden) {
                    Label(L10n.text(showsHidden ? "Hide Hidden Playlists" : "Show Hidden Playlists"),
                          systemImage: showsHidden ? "eye" : "eye.slash")
                }
            }
            Section {
                if shownRows.isEmpty {
                    Text(L10n.text("No Matching Channels")).foregroundStyle(.secondary)
                }
                ForEach(shownRows) { row in
                    Toggle(row.title, isOn: Binding(
                        get: { !hidden.contains(row.id) },
                        set: { shown in
                            var next = hidden
                            if shown { next.remove(row.id) } else { next.insert(row.id) }
                            setHidden(next)
                        }))
                    // R74: rows inset from the section border, so the
                    // rounded focus pill never touches it.
                    .listRowInsets(EdgeInsets(top: 8, leading: 28, bottom: 8, trailing: 28))
                }
            } footer: {
                Text(L10n.text("Hidden lists are not shown, and refresh only reads the shown ones."))
            }
        }
        .contentMargins(.horizontal, 20, for: .scrollContent)
    }
    #endif
}

/// A pill in the list editor's filter/control rows (R74): the chosen kind
/// is filled with the accent, focus is a plain light block with dark text,
/// so the focused word is always readable.
private struct EditListChip: View {
    let title: String
    var symbol: String? = nil
    let selected: Bool
    #if os(tvOS)
    var focus: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    #endif
    let action: () -> Void
    @Environment(\.isFocused) private var focused
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol) }
                Text(title).font(.body.weight(.medium)).lineLimit(1)
            }
            .padding(.horizontal, 22).padding(.vertical, 11)
            .foregroundStyle(focused ? Color.black : selected ? Brand.onAccent : Color.primary)
            .background(focused ? Color.white.opacity(0.95)
                        : selected ? Brand.accent : Color.primary.opacity(0.10),
                        in: Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        #if os(tvOS)
        .modifier(EditListChipFocus(focus: focus, focusID: focusID))
        #endif
    }
}

#if os(tvOS)
/// Binds a filter chip to the editor's focus state when it has an id,
/// so Back from a row can land on the current kind chip.
private struct EditListChipFocus: ViewModifier {
    var focus: FocusState<String?>.Binding?
    var focusID: String?
    func body(content: Content) -> some View {
        if let focus, let focusID { content.focused(focus, equals: focusID) }
        else { content }
    }
}
#endif

/// A row of the TV list editor (R74): focus is a light rounded block with
/// dark semibold text, inset by the list's own padding so its rounded
/// ends never meet the popup's border.
private struct EditListRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }
    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12).padding(.horizontal, 24)
                .foregroundStyle(focused ? Color.black : Color.white.opacity(0.92))
                .background(focused ? Color.white.opacity(0.95) : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

/// R64: the hidden channel groups of an ordinary live source (a playlist or
/// a live spider), kept where the opened source already honours them:
/// `Store.LiveHidden` (`xiLiveHidden` in the profile's playback defaults),
/// whose groups every live load, direct play and player list filters out —
/// so a switched-off group cannot come back on refresh, re-entry or
/// restart. The editor writes only the groups, leaving individually deleted
/// channels as they were; a group deleted from the channel page shows
/// switched off here, and switching it on brings it back.
enum LiveGroupEditStore {
    private struct Entry: Codable {
        var channels: Set<String> = []
        var groups: Set<String> = []
        init() {}
        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            channels = try box.decodeIfPresent(Set<String>.self, forKey: .channels) ?? []
            groups = try box.decodeIfPresent(Set<String>.self, forKey: .groups) ?? []
        }
        private enum CodingKeys: String, CodingKey { case channels, groups }
    }
    private static let key = "xiLiveHidden"
    private static func all(_ defaults: UserDefaults) -> [String: Entry] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }
    static func hiddenGroups(for id: String, defaults: UserDefaults) -> Set<String> {
        all(defaults)[id]?.groups ?? []
    }
    static func setHiddenGroups(_ groups: Set<String>, for id: String, defaults: UserDefaults) {
        var entries = all(defaults)
        var entry = entries[id] ?? Entry()
        entry.groups = groups
        entries[id] = (entry.channels.isEmpty && entry.groups.isEmpty) ? nil : entry
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }
}

/// R68: what Edit Source is editing — a source added as its own
/// subscription (its entry is rewritten), or one a configuration lists
/// (this device's override is saved; `shown` is the source as edited so
/// far, `original` the configuration's own, keying the override).
enum LiveSourceEditTarget: Identifiable {
    case own(entry: SubscriptionEntry, source: LiveSource)
    case playlist(original: LiveSource, shown: LiveSource)
    case spider(original: Site, shown: Site)
    var isOwn: Bool { if case .own = self { return true }; return false }
    var id: String {
        switch self {
        case .own(let entry, _): return "own:" + entry.address
        case .playlist(let original, _): return "playlist:" + original.id
        case .spider(let original, _): return "spider:" + original.key
        }
    }
}

/// A configuration source the viewer removed from the Live section on this
/// device (the configuration itself is untouched).
struct LiveSourceRemoval: Identifiable {
    let id: String
    let title: String
}

/// R68: this device's edit of a configuration live source. Only the fields
/// the viewer changed are kept; the rest stays the configuration's, so a
/// refreshed configuration still flows through underneath.
struct LiveSourceOverride: Codable, Equatable {
    var name: String? = nil
    var address: String? = nil
    var api: String? = nil
    var ext: String? = nil
    var removed = false
}

enum LiveSourceOverrideStore {
    private static let key = "liveSourceOverrides"
    static func load(defaults: UserDefaults) -> [String: LiveSourceOverride] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: LiveSourceOverride].self, from: data)) ?? [:]
    }
    static func set(_ edit: LiveSourceOverride, for id: String, defaults: UserDefaults) {
        var all = load(defaults: defaults)
        all[id] = edit
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }
}
